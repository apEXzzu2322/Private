import AVFoundation
import AudioToolbox
import Foundation
import os

/// Atomic, lock-free-friendly snapshot of custom real-time DSP parameters
/// rendered inside `CodaSpatialAUAudioUnit` on both macOS and iOS.
struct StudioDSPSnapshot: Equatable, Sendable {
    var stereoWidth: Float = 1.0          // 0.0 (mono) ... 2.0 (ultra wide)
    var balance: Float = 0.0              // -1.0 (L) ... +1.0 (R)
    var spatialMode: AudioSpatialMode = .off
    var spatialDepth: Float = 0.0         // 0.0 ... 1.0
    var headphoneCrossfeed: Float = 0.0   // 0.0 ... 0.5
    var bassPunch: Float = 0.0            // 0.0 ... 1.0
    var detailExciter: Float = 0.0        // 0.0 ... 1.0
    var tubeWarmth: Float = 0.0           // 0.0 ... 1.0 (asymmetric triode analog warmth)
    var transientClarity: Float = 0.0     // 0.0 ... 1.0 (mastering transient & M/S air shaper)
    var formantShift: Float = 0.0         // -6.0 ... +6.0
    var dspVocalSuppression: Float = 0.0  // 0.0 ... 1.0
    var softLimiterEnabled: Bool = true

    static let identity = StudioDSPSnapshot(softLimiterEnabled: false)

    var isTransparent: Bool {
        abs(stereoWidth - 1.0) < 0.005
            && abs(balance) < 0.005
            && (spatialMode == .off || spatialDepth < 0.005)
            && headphoneCrossfeed < 0.005
            && bassPunch < 0.005
            && detailExciter < 0.005
            && tubeWarmth < 0.005
            && transientClarity < 0.005
            && abs(formantShift) < 0.05
            && dspVocalSuppression < 0.005
            && !softLimiterEnabled
    }
}

/// Real-time in-process Apple `AUAudioUnit` performing stereo width, L/R balance,
/// 3D Haas/crossfeed spatialization, 8D orbital auto-pan, harmonic sub-bass punch,
/// high-frequency detail exciter, vocal formant shaping, optional DSP center-vocal
/// suppression, and anti-pop soft limiting.
///
/// Works identically inside `AVAudioEngine` on both macOS and iOS with zero
/// heap allocations on the audio render thread and transparent bypass at unity.
final class CodaSpatialAUAudioUnit: AUAudioUnit, @unchecked Sendable {
    static let componentDescription = AudioComponentDescription(
        componentType: kAudioUnitType_Effect,
        componentSubType: 0x63537074, // 'cSpt'
        componentManufacturer: 0x436F6461, // 'Coda'
        // This in-process DSP only reads/writes audio buffers and its
        // parameter snapshot. Without this registration flag sandboxed
        // hosts reject component instantiation (-3000), even when bypassed.
        componentFlags: AudioComponentFlags.sandboxSafe.rawValue,
        componentFlagsMask: 0
    )

    private static let registrationOnce: Void = {
        AUAudioUnit.registerSubclass(
            CodaSpatialAUAudioUnit.self,
            as: componentDescription,
            name: "Coda: Studio Spatial & Timbre DSP",
            version: 1
        )
    }()

    static func registerIfNeeded() {
        _ = registrationOnce
    }

    static func makeEffectNode() -> AVAudioUnitEffect {
        registerIfNeeded()
        return AVAudioUnitEffect(audioComponentDescription: componentDescription)
    }

    private var _inputBusses: AUAudioUnitBusArray!
    private var _outputBusses: AUAudioUnitBusArray!
    private var inputBus: AUAudioUnitBus!
    private var outputBus: AUAudioUnitBus!

    private let stateLock = OSAllocatedUnfairLock<StudioDSPSnapshot>(initialState: .identity)
    private var dsp = RenderDSPState()

    var snapshot: StudioDSPSnapshot {
        get { stateLock.withLock { $0 } }
        set {
            stateLock.withLock { $0 = newValue }
            // The render block implements transparent pass-through after pulling input.
        }
    }

    override init(componentDescription: AudioComponentDescription,
                  options: AudioComponentInstantiationOptions = []) throws {
        try super.init(componentDescription: componentDescription, options: options)
        let format = AVAudioFormat(standardFormatWithSampleRate: 44100, channels: 2)!
        inputBus = try AUAudioUnitBus(format: format)
        outputBus = try AUAudioUnitBus(format: format)
        _inputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .input, busses: [inputBus])
        _outputBusses = AUAudioUnitBusArray(audioUnit: self, busType: .output, busses: [outputBus])
        maximumFramesToRender = 8192
        shouldBypassEffect = false
    }

    override var inputBusses: AUAudioUnitBusArray { _inputBusses }
    override var outputBusses: AUAudioUnitBusArray { _outputBusses }

    override func allocateRenderResources() throws {
        try super.allocateRenderResources()
        let sr = outputBus.format.sampleRate
        dsp.prepare(sampleRate: sr > 0 ? sr : 44100, maxFrames: Int(maximumFramesToRender))
    }

    override func deallocateRenderResources() {
        super.deallocateRenderResources()
        // Never mutate DSP state directly here: reset/deallocate can race a
        // render block still in flight. Flag it; the render thread (or the
        // next allocateRenderResources/prepare) performs the actual reset.
        dsp.requestReset()
    }

    override func reset() {
        super.reset()
        dsp.requestReset()
    }

    override var internalRenderBlock: AUInternalRenderBlock {
        let lock = self.stateLock
        let dsp = self.dsp
        return { actionFlags, timestamp, frameCount, outputBusNumber, outputData, _, pullInputBlock in
            guard let pullInputBlock else { return kAudioUnitErr_NoConnection }
            var pullFlags = AudioUnitRenderActionFlags()
            let status = pullInputBlock(&pullFlags, timestamp, frameCount, 0, outputData)
            guard status == noErr else { return status }

            let params = lock.withLock { $0 }
            if params.isTransparent { return noErr }

            let abl = UnsafeMutableAudioBufferListPointer(outputData)
            guard abl.count >= 2,
                  abl[0].mDataByteSize >= frameCount * 4, abl[1].mDataByteSize >= frameCount * 4,
                  let leftPtr = abl[0].mData?.assumingMemoryBound(to: Float.self),
                  let rightPtr = abl[1].mData?.assumingMemoryBound(to: Float.self) else {
                // Mono or interleaved fallback: apply soft limiter only if needed.
                if abl.count == 1, params.softLimiterEnabled,
                   let ptr = abl[0].mData?.assumingMemoryBound(to: Float.self) {
                    let count = Int(abl[0].mDataByteSize) / MemoryLayout<Float>.size
                    for i in 0..<count {
                        ptr[i] = RenderDSPState.softLimit(ptr[i])
                    }
                }
                return noErr
            }
            dsp.processStereo(left: leftPtr, right: rightPtr, frames: Int(frameCount), params: params)
            return noErr
        }
    }
}

// MARK: - Lock-Free Real-Time Stereo DSP Kernel

private final class RenderDSPState: @unchecked Sendable {
    private var sampleRate: Double = 44100
    /// Set from any thread by requestReset(); consumed at the top of
    /// processStereo so state is only ever mutated on the render thread.
    private let pendingReset = OSAllocatedUnfairLock<Bool>(initialState: false)

    func requestReset() {
        pendingReset.withLock { $0 = true }
    }

    // Short ring buffer for 3D Haas delay & crossfeed (up to 48ms @ 96kHz).
    private let delayCapacity = 4096
    private var delayL: [Float]
    private var delayR: [Float]
    private var delayWrite = 0

    // 8D orbital phase accumulator (radians).
    private var orbitalPhase: Double = 0

    // One-pole filter states for bass punch, exciter, crossfeed, vocal band,
    // triode tube warmth DC-blocker, mastering transient shaper, and M/S side-air shelf.
    private var bassLP_L: Float = 0
    private var bassLP_R: Float = 0
    private var exciterLP_L: Float = 0
    private var exciterLP_R: Float = 0
    private var xfeedLP_L: Float = 0
    private var xfeedLP_R: Float = 0
    private var directLP_L: Float = 0
    private var directLP_R: Float = 0
    private var vocalLowLP: Float = 0
    private var vocalHighLP: Float = 0
    private var tubeDC_L: Float = 0
    private var tubeDC_R: Float = 0
    private var transLP_L: Float = 0
    private var transLP_R: Float = 0
    private var transFastEnv: Float = 0
    private var transSlowEnv: Float = 0
    private var sideAirLP: Float = 0

    // 3-band formant biquads (stereo).
    private var lastFormantShift: Float = .nan
    private var f1 = StereoBiquad()
    private var f2 = StereoBiquad()
    private var f3 = StereoBiquad()

    init() {
        delayL = [Float](repeating: 0, count: delayCapacity)
        delayR = [Float](repeating: 0, count: delayCapacity)
    }

    func prepare(sampleRate: Double, maxFrames: Int) {
        self.sampleRate = sampleRate
        lastFormantShift = .nan
        pendingReset.withLock { $0 = false }
        reset()
    }

    func reset() {
        for i in 0..<delayCapacity {
            delayL[i] = 0
            delayR[i] = 0
        }
        delayWrite = 0
        orbitalPhase = 0
        bassLP_L = 0; bassLP_R = 0
        exciterLP_L = 0; exciterLP_R = 0
        xfeedLP_L = 0; xfeedLP_R = 0
        directLP_L = 0; directLP_R = 0
        vocalLowLP = 0; vocalHighLP = 0
        tubeDC_L = 0; tubeDC_R = 0
        transLP_L = 0; transLP_R = 0
        transFastEnv = 0; transSlowEnv = 0
        sideAirLP = 0
        f1.reset(); f2.reset(); f3.reset()
        lastFormantShift = .nan
    }

    @inline(__always)
    static func softLimit(_ x: Float) -> Float {
        // Transparent below ~0.89 (-1 dBFS), smooth tanh knee above 0.89 capping at 0.99.
        let threshold: Float = 0.89
        let ax = abs(x)
        guard ax > threshold else { return x }
        let excess = (ax - threshold) / (1.0 - threshold)
        let limited = threshold + (1.0 - threshold) * tanhf(excess) * 0.98
        return x >= 0 ? limited : -limited
    }

    func processStereo(left: UnsafeMutablePointer<Float>, right: UnsafeMutablePointer<Float>,
                       frames: Int, params: StudioDSPSnapshot) {
        if pendingReset.withLock({ let requested = $0; $0 = false; return requested }) {
            reset()
        }
        let sr = Float(sampleRate)
        let bassAlpha = min(1.0, (2.0 * Float.pi * 115.0) / sr)
        let exciterAlpha = min(1.0, (2.0 * Float.pi * 4600.0) / sr)
        let xfeedAlpha = min(1.0, (2.0 * Float.pi * 700.0) / sr)
        let vLowAlpha = min(1.0, (2.0 * Float.pi * 220.0) / sr)
        let vHighAlpha = min(1.0, (2.0 * Float.pi * 4200.0) / sr)
        let dcAlpha = min(1.0, (2.0 * Float.pi * 18.0) / sr)
        let transLowAlpha = min(1.0, (2.0 * Float.pi * 1650.0) / sr)
        let sideAirAlpha = min(1.0, (2.0 * Float.pi * 6500.0) / sr)
        let fastAtkAlpha = min(1.0, 1.0 / max(1.0, sr * 0.0025))
        let fastRelAlpha = min(1.0, 1.0 / max(1.0, sr * 0.018))
        let slowEnvAlpha = min(1.0, 1.0 / max(1.0, sr * 0.048))

        let useFormant = abs(params.formantShift) >= 0.05
        if useFormant && (!lastFormantShift.isFinite || abs(params.formantShift - lastFormantShift) >= 0.01) {
            updateFormants(shift: params.formantShift)
            lastFormantShift = params.formantShift
        }

        let width = min(max(params.stereoWidth, 0.0), 2.0)
        let balance = min(max(params.balance, -1.0), 1.0)
        let balL: Float = balance > 0 ? (1.0 - balance) : 1.0
        let balR: Float = balance < 0 ? (1.0 + balance) : 1.0

        let bassAmt = min(max(params.bassPunch, 0.0), 1.0)
        let exciterAmt = min(max(params.detailExciter, 0.0), 1.0)
        let tubeAmt = min(max(params.tubeWarmth, 0.0), 1.0)
        let clarityAmt = min(max(params.transientClarity, 0.0), 1.0)
        let vocalSuppress = min(max(params.dspVocalSuppression, 0.0), 1.0)

        let tubeDrive: Float = 1.0 + tubeAmt * 1.45
        let tubeBias: Float = 0.16 * tubeAmt
        let tubeBiasZero: Float = tanhf(tubeBias)
        let tubeNorm: Float = 1.0 / (1.0 + tubeAmt * 0.42)

        let spatialDepth = min(max(params.spatialDepth, 0.0), 1.0)
        let use3D = (params.spatialMode == .surround3D || params.spatialMode == .cinemaWide) && spatialDepth > 0.005
        let use8D = params.spatialMode == .orbital8D && spatialDepth > 0.005
        let xfeedAmt = min(max(params.headphoneCrossfeed + (use3D ? 0.14 * spatialDepth : 0), 0), 0.45)

        let haasDelaySamples = max(1, min(delayCapacity - 2, Int(sampleRate * (params.spatialMode == .cinemaWide ? 0.00085 : 0.00048))))
        let xfeedDelaySamples = max(1, min(delayCapacity - 2, Int(sampleRate * 0.00026)))
        let orbitalStep = (2.0 * Double.pi * 0.14) / sampleRate // ~7.1s smooth full orbit

        for i in 0..<frames {
            var l = left[i]
            var r = right[i]

            // 1. Optional band-limited DSP center-vocal suppression (preserves sub-bass mono).
            if vocalSuppress > 0.005 {
                let mid = 0.5 * (l + r)
                let side = 0.5 * (l - r)
                vocalLowLP += vLowAlpha * (mid - vocalLowLP)
                vocalHighLP += vHighAlpha * (mid - vocalHighLP)
                let vocalBand = vocalHighLP - vocalLowLP
                let newMid = mid - vocalBand * (vocalSuppress * 0.92)
                l = newMid + side
                r = newMid - side
            }

            // 2. Vocal formant / timbre coloration.
            if useFormant {
                (l, r) = f1.process(l, r)
                (l, r) = f2.process(l, r)
                (l, r) = f3.process(l, r)
            }

            // 3. Harmonic Sub-Bass Punch (psychoacoustic low-end warmth for small speakers/AirPods).
            if bassAmt > 0.005 {
                bassLP_L += bassAlpha * (l - bassLP_L)
                bassLP_R += bassAlpha * (r - bassLP_R)
                let drive: Float = 1.8
                let harmL = tanhf(bassLP_L * drive) - bassLP_L * 0.65
                let harmR = tanhf(bassLP_R * drive) - bassLP_R * 0.65
                l += harmL * (bassAmt * 0.48)
                r += harmR * (bassAmt * 0.48)
            }

            // 4. High-frequency detail exciter.
            if exciterAmt > 0.005 {
                exciterLP_L += exciterAlpha * (l - exciterLP_L)
                exciterLP_R += exciterAlpha * (r - exciterLP_R)
                let hiL = l - exciterLP_L
                let hiR = r - exciterLP_R
                l += tanhf(hiL * 2.2) * (exciterAmt * 0.28)
                r += tanhf(hiR * 2.2) * (exciterAmt * 0.28)
            }

            // 4b. Asymmetric Triode Tube Warmth (even-order analog harmonics + DC-blocked blend).
            if tubeAmt > 0.005 {
                let satL = (tanhf(l * tubeDrive + tubeBias) - tubeBiasZero) * tubeNorm
                let satR = (tanhf(r * tubeDrive + tubeBias) - tubeBiasZero) * tubeNorm
                let deltaL = satL - l
                let deltaR = satR - r
                tubeDC_L += dcAlpha * (deltaL - tubeDC_L)
                tubeDC_R += dcAlpha * (deltaR - tubeDC_R)
                l += (deltaL - tubeDC_L) * (tubeAmt * 0.72)
                r += (deltaR - tubeDC_R) * (tubeAmt * 0.72)
            }

            // 4c. Mastering Micro-Transient Shaper & M/S Side-Air Polish.
            if clarityAmt > 0.005 {
                transLP_L += transLowAlpha * (l - transLP_L)
                transLP_R += transLowAlpha * (r - transLP_R)
                let hiMidL = l - transLP_L
                let hiMidR = r - transLP_R
                let envIn = max(abs(hiMidL), abs(hiMidR))
                transFastEnv += (envIn > transFastEnv ? fastAtkAlpha : fastRelAlpha) * (envIn - transFastEnv)
                transSlowEnv += slowEnvAlpha * (envIn - transSlowEnv)
                let attackDelta = max(0, transFastEnv - transSlowEnv)
                let boost = min(attackDelta * 3.2, 0.45) * clarityAmt
                l += hiMidL * boost
                r += hiMidR * boost

                // Abbey Road style M/S side-channel air shelf (>6.5 kHz) keeps center vocals phase-pure.
                let side = 0.5 * (l - r)
                sideAirLP += sideAirAlpha * (side - sideAirLP)
                let sideAir = side - sideAirLP
                let airGain = clarityAmt * 0.28
                l += sideAir * airGain
                r -= sideAir * airGain
            }

            // Write into short delay ring for Haas 3D / Bauer bs2b headphone crossfeed.
            delayL[delayWrite] = l
            delayR[delayWrite] = r

            // 5. 3D Haas spatial expansion + Bauer bs2b dual-shelf headphone crossfeed.
            if use3D || xfeedAmt > 0.005 {
                if use3D {
                    let idx = (delayWrite - haasDelaySamples + delayCapacity) & (delayCapacity - 1)
                    let sideDelayed = 0.5 * (delayL[idx] - delayR[idx])
                    let mix = spatialDepth * 0.28
                    l += sideDelayed * mix
                    r -= sideDelayed * mix
                }
                if xfeedAmt > 0.005 {
                    let idx = (delayWrite - xfeedDelaySamples + delayCapacity) & (delayCapacity - 1)
                    xfeedLP_L += xfeedAlpha * (delayL[idx] - xfeedLP_L)
                    xfeedLP_R += xfeedAlpha * (delayR[idx] - xfeedLP_R)
                    directLP_L += xfeedAlpha * (l - directLP_L)
                    directLP_R += xfeedAlpha * (r - directLP_R)
                    let directHiL = l - directLP_L
                    let directHiR = r - directLP_R
                    l = l * (1.0 - xfeedAmt * 0.34) + xfeedLP_R * xfeedAmt + directHiL * (xfeedAmt * 0.14)
                    r = r * (1.0 - xfeedAmt * 0.34) + xfeedLP_L * xfeedAmt + directHiR * (xfeedAmt * 0.14)
                }
            }

            delayWrite = (delayWrite + 1) & (delayCapacity - 1)

            // 6. Mid/Side Stereo Width.
            if abs(width - 1.0) >= 0.005 {
                let mid = 0.5 * (l + r)
                let side = 0.5 * (l - r)
                l = mid + side * width
                r = mid - side * width
            }

            // 7. 8D Orbital Auto-Panner.
            if use8D {
                let pan = Float(sin(orbitalPhase)) * spatialDepth * 0.72
                let frontBack = Float(cos(orbitalPhase)) * spatialDepth * 0.14
                let gainL = (1.0 - max(0, pan)) * (1.0 + frontBack)
                let gainR = (1.0 + min(0, pan)) * (1.0 + frontBack)
                l *= gainL
                r *= gainR
                orbitalPhase += orbitalStep
                if orbitalPhase >= 2.0 * Double.pi { orbitalPhase -= 2.0 * Double.pi }
            }

            // 8. L/R Balance.
            l *= balL
            r *= balR

            // 9. Anti-pop soft limiter.
            if params.softLimiterEnabled {
                l = Self.softLimit(l)
                r = Self.softLimit(r)
            }

            left[i] = l
            right[i] = r
        }
    }

    private func updateFormants(shift: Float) {
        // Shift formant emphasis frequencies smoothly while preserving pitch:
        // positive shift -> brighter/lighter vocal timbre; negative -> deeper/warmer timbre.
        let ratio = powf(2.0, shift / 12.0)
        let gainScale = min(abs(shift) / 6.0, 1.0)
        let dir: Float = shift >= 0 ? 1.0 : -1.0
        f1.configurePeaking(sampleRate: sampleRate, frequency: Double(600 * ratio), q: 1.4, gainDB: Double(-2.5 * dir * gainScale))
        f2.configurePeaking(sampleRate: sampleRate, frequency: Double(1850 * ratio), q: 1.5, gainDB: Double(4.2 * dir * gainScale))
        f3.configurePeaking(sampleRate: sampleRate, frequency: Double(3500 * ratio), q: 1.3, gainDB: Double(3.6 * dir * gainScale))
    }
}

private struct StereoBiquad {
    private var b0: Float = 1, b1: Float = 0, b2: Float = 0
    private var a1: Float = 0, a2: Float = 0
    private var z1L: Float = 0, z2L: Float = 0
    private var z1R: Float = 0, z2R: Float = 0

    mutating func reset() {
        z1L = 0; z2L = 0; z1R = 0; z2R = 0
    }

    mutating func configurePeaking(sampleRate: Double, frequency: Double, q: Double, gainDB: Double) {
        let clampedFreq = min(max(frequency, 80), sampleRate * 0.45)
        let a = pow(10.0, gainDB / 40.0)
        let w0 = 2.0 * Double.pi * clampedFreq / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / (2.0 * max(q, 0.2))
        let a0 = 1.0 + alpha / a
        b0 = Float((1.0 + alpha * a) / a0)
        b1 = Float((-2.0 * cosW0) / a0)
        b2 = Float((1.0 - alpha * a) / a0)
        a1 = Float((-2.0 * cosW0) / a0)
        a2 = Float((1.0 - alpha / a) / a0)
    }

    @inline(__always)
    mutating func process(_ inL: Float, _ inR: Float) -> (Float, Float) {
        let outL = b0 * inL + z1L
        z1L = b1 * inL - a1 * outL + z2L
        z2L = b2 * inL - a2 * outL

        let outR = b0 * inR + z1R
        z1R = b1 * inR - a1 * outR + z2R
        z2R = b2 * inR - a2 * outR
        return (outL, outR)
    }
}
