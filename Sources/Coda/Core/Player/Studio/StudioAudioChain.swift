import AVFoundation
import AudioToolbox
import Foundation

/// Immutable, thread-safe snapshot combining active FX preset, custom EQ tweaks,
/// device optimization profile, dynamics mode, anti-clipping limiter, and Pro Tuning DSP.
struct StudioRenderConfiguration: Equatable, Sendable {
    var fxEnabled: Bool = false
    var eqGains: [Float] = [Float](repeating: 0, count: 10)
    var preampDB: Float = 0
    var reverbKind: AudioReverbKind = .off
    var reverbWetMix: Float = 0
    var dynamicsMode: DynamicsMode = .off
    var antiClippingEnabled: Bool = true
    var spatialSnapshot: StudioDSPSnapshot = .identity
    var rate: Float = 1.0
    var pitchCents: Float = 0.0
    var varispeedRate: Float = 1.0

    static let bypass = StudioRenderConfiguration(antiClippingEnabled: false, spatialSnapshot: .identity)

    var isEQActive: Bool {
        fxEnabled && (eqGains.contains { abs($0) >= 0.05 } || abs(preampDB) >= 0.05)
    }

    var isReverbActive: Bool {
        fxEnabled && reverbKind != .off && reverbWetMix >= 0.5
    }

    var isDynamicsActive: Bool {
        fxEnabled && dynamicsMode != .off
    }

    var isSpatialActive: Bool {
        !spatialSnapshot.isTransparent
    }

    var isVarispeedActive: Bool {
        abs(varispeedRate - 1.0) >= 0.001
    }

    var isTimePitchActive: Bool {
        abs(rate - 1.0) >= 0.001 || abs(pitchCents) >= 0.1
    }

    var hasAnyActiveNode: Bool {
        isEQActive || isReverbActive || isDynamicsActive || isSpatialActive || isVarispeedActive || isTimePitchActive
    }
}

/// Reusable, cross-platform (macOS + iOS) `AVAudioEngine` master DSP chain.
/// Every node stays bypassed (`bypass = true`) whenever inactive so default
/// playback keeps zero extra CPU, battery, or latency overhead.
final class StudioAudioChain: @unchecked Sendable {
    let eq: AVAudioUnitEQ
    let reverb: AVAudioUnitReverb
    let dynamics: AVAudioUnitEffect
    let spatial: AVAudioUnitEffect
    let limiter: AVAudioUnitEffect?

    var allNodes: [AVAudioNode] {
        if let limiter {
            return [eq, reverb, dynamics, spatial, limiter]
        }
        return [eq, reverb, dynamics, spatial]
    }

    // The streaming engine is manually rendered. Never route dry PCM
    // through a disabled reverb or a host-bypassed third-party AU.
    func streamingNodes(for config: StudioRenderConfiguration) -> [AVAudioNode] {
        var nodes: [AVAudioNode] = []
        if config.isEQActive { nodes.append(eq) }
        if config.isReverbActive { nodes.append(reverb) }
        if config.isDynamicsActive { nodes.append(dynamics) }
        if config.isSpatialActive { nodes.append(spatial) }
        // Avoid double-limiting: CodaSpatialAUAudioUnit already applies a transparent
        // soft-knee limiter when active. Only append Apple's AUPeakLimiter when spatial
        // DSP is inactive (e.g. EQ-only / reverb-only chains).
        let needsExternalLimiter = config.antiClippingEnabled
            && config.hasAnyActiveNode
            && !(config.isSpatialActive && config.spatialSnapshot.softLimiterEnabled)
        if let limiter, needsExternalLimiter { nodes.append(limiter) }
        return nodes
    }

    private var loadedReverb: AudioReverbKind?
    init(includeOutputLimiter: Bool) {
        eq = AVAudioUnitEQ(numberOfBands: AudioEffectPreset.bandFrequencies.count)
        for (idx, freq) in AudioEffectPreset.bandFrequencies.enumerated() {
            let band = eq.bands[idx]
            if idx == 0 {
                band.filterType = .lowShelf
            } else if idx == AudioEffectPreset.bandFrequencies.count - 1 {
                band.filterType = .highShelf
            } else {
                band.filterType = .parametric
                band.bandwidth = 1.0
            }
            band.frequency = freq
            band.gain = 0
            band.bypass = false
        }
        eq.globalGain = 0
        eq.bypass = true

        reverb = AVAudioUnitReverb()
        reverb.loadFactoryPreset(.mediumHall)
        reverb.wetDryMix = 0
        reverb.bypass = true

        let dynDesc = AudioComponentDescription(
            componentType: kAudioUnitType_Effect,
            componentSubType: kAudioUnitSubType_DynamicsProcessor,
            componentManufacturer: kAudioUnitManufacturer_Apple,
            componentFlags: 0, componentFlagsMask: 0
        )
        dynamics = AVAudioUnitEffect(audioComponentDescription: dynDesc)
        dynamics.bypass = true

        spatial = CodaSpatialAUAudioUnit.makeEffectNode()
        spatial.bypass = false

        if includeOutputLimiter {
            let limDesc = AudioComponentDescription(
                componentType: kAudioUnitType_Effect,
                componentSubType: kAudioUnitSubType_PeakLimiter,
                componentManufacturer: kAudioUnitManufacturer_Apple,
                componentFlags: 0, componentFlagsMask: 0
            )
            let lim = AVAudioUnitEffect(audioComponentDescription: limDesc)
            // Transparent 0 dB pre-gain peak guard (never boost +1 dB into a 1 ms brickwall,
            // which squashes transients and dulls soundstage clarity).
            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_AttackTime, kAudioUnitScope_Global, 0, 0.004, 0)
            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_DecayTime, kAudioUnitScope_Global, 0, 0.06, 0)
            AudioUnitSetParameter(lim.audioUnit, kLimiterParam_PreGain, kAudioUnitScope_Global, 0, 0.0, 0)
            lim.bypass = true
            limiter = lim
        } else {
            limiter = nil
        }
    }

    func apply(_ config: StudioRenderConfiguration) {
        // 1. 10-Band EQ
        if config.isEQActive {
            for idx in 0..<min(eq.bands.count, config.eqGains.count) {
                eq.bands[idx].gain = min(max(config.eqGains[idx], -12), 12)
            }
            eq.globalGain = min(max(config.preampDB, -12), 6)
            eq.bypass = false
        } else {
            eq.bypass = true
        }

        // 2. Acoustic Environment Reverb
        if config.isReverbActive {
            if loadedReverb != config.reverbKind {
                reverb.loadFactoryPreset(Self.reverbPreset(for: config.reverbKind))
                loadedReverb = config.reverbKind
            }
            reverb.wetDryMix = min(max(config.reverbWetMix, 0), 100)
            reverb.bypass = false
        } else {
            reverb.wetDryMix = 0
            reverb.bypass = true
        }

        // 3. Dynamics Processor (Loudness Leveling / Night Mode / Punch)
        if config.isDynamicsActive {
            configureDynamics(config.dynamicsMode)
            dynamics.bypass = false
        } else {
            dynamics.bypass = true
        }

        // 4. Custom Spatial / 3D / 8D / Formant / Bass / Exciter / Balance / Width AU
        if let spatialAU = spatial.auAudioUnit as? CodaSpatialAUAudioUnit {
            spatialAU.snapshot = config.spatialSnapshot
        }
        // The custom AU always pulls input and handles transparent snapshots itself.

        // 5. Output Peak Limiter (only when spatial soft-limiter isn't already active)
        if let limiter {
            let engageLimiter = config.antiClippingEnabled
                && config.hasAnyActiveNode
                && !(config.isSpatialActive && config.spatialSnapshot.softLimiterEnabled)
            limiter.bypass = !engageLimiter
        }
    }

    func reset() {
        eq.reset()
        reverb.reset()
        dynamics.reset()
        spatial.reset()
        limiter?.reset()
    }

    private static func reverbPreset(for kind: AudioReverbKind) -> AVAudioUnitReverbPreset {
        switch kind {
        case .off, .studio: return .smallRoom
        case .jazzClub: return .mediumChamber
        case .concertHall: return .largeHall
        case .liveArena: return .largeHall2
        case .cinema: return .largeRoom2
        case .cathedral: return .cathedral
        }
    }

    private func configureDynamics(_ mode: DynamicsMode) {
        let au = dynamics.audioUnit
        let threshold: Float
        let headRoom: Float
        let attack: Float
        let release: Float
        let masterGain: Float
        switch mode {
        case .off:
            return
        case .balanced:
            threshold = -20; headRoom = 6; attack = 0.008; release = 0.14; masterGain = 2.0
        case .night:
            threshold = -28; headRoom = 4; attack = 0.005; release = 0.18; masterGain = 3.5
        case .punch:
            threshold = -14; headRoom = 8; attack = 0.015; release = 0.08; masterGain = 1.5
        }
        AudioUnitSetParameter(au, kDynamicsProcessorParam_Threshold, kAudioUnitScope_Global, 0, threshold, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_HeadRoom, kAudioUnitScope_Global, 0, headRoom, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_AttackTime, kAudioUnitScope_Global, 0, attack, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_ReleaseTime, kAudioUnitScope_Global, 0, release, 0)
        AudioUnitSetParameter(au, kDynamicsProcessorParam_OverallGain, kAudioUnitScope_Global, 0, masterGain, 0)
    }
}
