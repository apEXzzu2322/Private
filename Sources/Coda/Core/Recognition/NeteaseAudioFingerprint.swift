// SPDX-License-Identifier: GPL-3.0-or-later
// Adapted from XiaoMengXinX/NeteaseCloudMusic-Audio-Recognize-Reverse (GPL-3.0),
// ported to native Swift using Accelerate (vDSP), zlib, and CommonCrypto.

import Accelerate
import CommonCrypto
import Foundation
import zlib

/// Native, zero-WASM, zero-dependency acoustic fingerprint generator and matcher
/// for NetEase Cloud Music's song recognition endpoint (`audio/match`).
///
/// Covers NetEase's full Chinese/global catalog (Mandopop, Douyin viral hits,
/// indie, Guofeng, DJ/Remix, ACG, covers, live versions) alongside Shazam.
enum NeteaseAudioFingerprint {
    static let sampleRate: Double = 8_000
    static let fftLength = 2_048
    static let hopLength = 160
    static let specBins = fftLength / 2 + 1 // 1025
    static let freqLoBin = 25               // ~100 Hz
    static let freqHiBin = 1_024            // ~4000 Hz (exclusive)
    static let bandBins = freqHiBin - freqLoBin // 999
    static let nmsFreqRad = 30
    static let nmsTimeRad = 8
    static let filterFreq = 10
    static let filterTime = 5

    private static let versionString = "hyai_1.2.0_client_1.0.0"
    private static let aesKeyBytes = Array("4B97221F27F02907".utf8)
    private static let matchEndpoint = URL(string: "https://interface.music.163.com/api/music/audio/match")!
    private static let adaptiveBuckets = [2, 3, 4, 6, 9, 12, 15]
    private static let adaptiveTolerance: Double = 1.0
    private static let adaptiveMaxSeconds: Double = 16.0
    private static let adaptiveMinSeconds: Double = 1.5

    private static let hammingWindow: [Float] = {
        (0..<fftLength).map { i in
            Float(0.54 - 0.46 * cos(2.0 * Double.pi * Double(i) / Double(fftLength - 1)))
        }
    }()

    private static let session: URLSession = {
        let cfg = URLSessionConfiguration.ephemeral
        cfg.httpCookieStorage = nil
        cfg.httpShouldSetCookies = false
        cfg.httpCookieAcceptPolicy = .never
        cfg.urlCache = nil
        cfg.timeoutIntervalForRequest = 10
        cfg.timeoutIntervalForResource = 12
        return URLSession(configuration: cfg)
    }()

    struct Peak: Sendable {
        let bin: Int32
        let frame: Int32
        let val: Float
    }

    struct EncodedFingerprint: Sendable {
        let base64: String
        let formDuration: Int
        let usedSeconds: Double
        let peakCount: Int
    }

    /// Chooses a server-accepted duration bucket (`2, 3, 4, 6, 9, 12, 15` s, within ±1s tolerance).
    static func chooseAdaptiveLength(_ seconds: Double) -> (used: Double, form: Int)? {
        guard seconds.isFinite, seconds >= adaptiveMinSeconds else { return nil }
        var bestBucket = 0
        var bestDiff = Double.infinity
        for bucket in adaptiveBuckets {
            let diff = abs(Double(bucket) - seconds)
            if diff <= adaptiveTolerance && diff <= bestDiff {
                bestBucket = bucket
                bestDiff = diff
            }
        }
        if bestBucket != 0 {
            return (seconds, bestBucket)
        }
        if seconds > adaptiveMaxSeconds {
            return (adaptiveMaxSeconds, adaptiveBuckets.last ?? 15)
        }
        var lowerBucket = 0
        var lowerTarget = 0.0
        var upperBucket = 0
        var upperTarget = 0.0
        for bucket in adaptiveBuckets {
            let b = Double(bucket)
            if b + adaptiveTolerance < seconds {
                lowerBucket = bucket
                lowerTarget = b + adaptiveTolerance
            }
            if b - adaptiveTolerance > seconds && upperBucket == 0 {
                upperBucket = bucket
                upperTarget = b - adaptiveTolerance
            }
        }
        if lowerBucket == 0 || upperBucket == 0 {
            return (adaptiveMaxSeconds, adaptiveBuckets.last ?? 15)
        }
        if upperTarget - seconds <= seconds - lowerTarget {
            return (upperTarget, upperBucket)
        }
        return (lowerTarget, lowerBucket)
    }

    /// Resamples mono Float32 PCM at `inputSampleRate` to `count` samples at 8,000 Hz
    /// with a 2nd-order Butterworth anti-aliasing low-pass filter (< 3600 Hz) and RMS normalization
    /// so quiet room recordings and high-rate captures (44.1/48/96 kHz) preserve clean fingerprint peaks.
    static func resampleTo8k(_ pcm: [Float], inputSampleRate: Double, offsetSeconds: Double = 0, count: Int) -> [Float] {
        guard count > 0, inputSampleRate > 0, !pcm.isEmpty else { return [] }
        let startIdx = max(0, Int((offsetSeconds * inputSampleRate).rounded(.down)))
        let step = inputSampleRate / sampleRate
        let neededIn = min(pcm.count - startIdx, max(1, Int(ceil(Double(count) * step)) + 4))
        guard startIdx < pcm.count, neededIn > 0 else { return [Float](repeating: 0, count: count) }

        var working = Array(pcm[startIdx..<(startIdx + neededIn)])
        if inputSampleRate > sampleRate * 1.15 {
            applyAntiAliasLowPass(&working, sampleRate: inputSampleRate, cutoffHz: 3_600)
        }

        var out = [Float](repeating: 0, count: count)
        let len = working.count
        for i in 0..<count {
            let pos = Double(i) * step
            let k = Int(pos)
            if k < 0 || k >= len { break }
            let frac = Float(pos - Double(k))
            if frac == 0 || k + 1 >= len {
                out[i] = working[k]
            } else {
                out[i] = working[k] * (1 - frac) + working[k + 1] * frac
            }
        }
        normalizeLevel(&out)
        return out
    }

    /// 2nd-order Butterworth low-pass biquad preventing >4 kHz room/music harmonics from
    /// aliasing into NetEase's 100–4000 Hz acoustic fingerprint band during decimation.
    static func applyAntiAliasLowPass(_ samples: inout [Float], sampleRate: Double, cutoffHz: Double = 3_600) {
        guard samples.count > 4, sampleRate > cutoffHz * 2.1 else { return }
        let w0 = 2.0 * Double.pi * cutoffHz / sampleRate
        let cosW0 = cos(w0)
        let alpha = sin(w0) / sqrt(2.0)
        let a0 = 1.0 + alpha
        let b0 = Float(((1.0 - cosW0) * 0.5) / a0)
        let b1 = Float((1.0 - cosW0) / a0)
        let b2 = b0
        let a1 = Float((-2.0 * cosW0) / a0)
        let a2 = Float((1.0 - alpha) / a0)

        var x1: Float = 0, x2: Float = 0
        var y1: Float = 0, y2: Float = 0
        for i in 0..<samples.count {
            let x0 = samples[i]
            let y0 = b0 * x0 + b1 * x1 + b2 * x2 - a1 * y1 - a2 * y2
            x2 = x1; x1 = x0
            y2 = y1; y1 = y0
            samples[i] = y0
        }
    }

    /// Gentle RMS gain lift for quiet microphone recordings without distorting loud music.
    static func normalizeLevel(_ samples: inout [Float]) {
        guard !samples.isEmpty else { return }
        var rms: Float = 0
        vDSP_rmsqv(samples, 1, &rms, vDSP_Length(samples.count))
        guard rms > 1e-5, rms < 0.14 else { return }
        let gain = min(18.0, 0.16 / rms)
        for i in 0..<samples.count {
            let v = samples[i] * gain
            samples[i] = abs(v) > 0.92 ? tanhf(v) : v
        }
    }

    /// Generates a NetEase `rawdata` Base64 fingerprint from arbitrary mono Float32 PCM.
    static func generate(fromMonoPCM pcm: [Float], inputSampleRate: Double, offsetSeconds: Double = 0, maxSeconds: Double = 0) -> EncodedFingerprint? {
        guard inputSampleRate > 0, !pcm.isEmpty else { return nil }
        let available = max(0, Double(pcm.count) / inputSampleRate - offsetSeconds)
        let requested = maxSeconds > 0 ? min(available, maxSeconds) : available
        guard let (usedSec, formDur) = chooseAdaptiveLength(requested) else { return nil }
        let sampleCount = max(fftLength, Int((usedSec * sampleRate).rounded()))
        let resampled = resampleTo8k(pcm, inputSampleRate: inputSampleRate, offsetSeconds: offsetSeconds, count: sampleCount)
        return generateFrom8k(resampled, formDuration: formDur)
    }

    /// Generates an encoded fingerprint directly from 8 kHz mono Float32 PCM.
    static func generateFrom8k(_ pcm8k: [Float], formDuration: Int) -> EncodedFingerprint? {
        guard pcm8k.count >= fftLength else { return nil }
        var normalized = pcm8k
        normalizeLevel(&normalized)
        let frames = 1 + (normalized.count - fftLength) / hopLength
        guard frames >= 3 else { return nil }

        let spec = computePowerSpectrogram(pcm8k: normalized, frames: frames)
        let peaks = extractPeaks(spec: spec, frames: frames)
        guard !peaks.isEmpty else { return nil }

        let durationFloat = Float(normalized.count) / Float(sampleRate)
        let plaintext = buildPlaintext(peaks: peaks, duration: durationFloat)
        guard let encrypted = compressAndEncrypt(plaintext), encrypted.count > 64 else { return nil }
        return EncodedFingerprint(
            base64: encrypted.base64EncodedString(),
            formDuration: formDuration,
            usedSeconds: Double(normalized.count) / sampleRate,
            peakCount: peaks.count
        )
    }

    /// Queries NetEase Cloud Music's public `audio/match` API and returns ranked recognized candidates.
    static func recognizeCandidates(
        fingerprint: EncodedFingerprint,
        sessionID: String = UUID().uuidString.lowercased(),
        attempt: Int = 1
    ) async throws -> [RecognizedSong] {
        let params: [(String, String)] = [
            ("sessionId", sessionID),
            ("algorithmCode", "shazam_v2"),
            ("duration", String(fingerprint.formDuration)),
            ("rawdata", fingerprint.base64),
            ("times", String(max(1, attempt))),
            ("decrypt", "1"),
        ]
        var allowed = CharacterSet.alphanumerics
        allowed.insert(charactersIn: "-._~")
        let bodyString = params.map { key, val in
            let k = key.addingPercentEncoding(withAllowedCharacters: allowed) ?? key
            let v = val.addingPercentEncoding(withAllowedCharacters: allowed) ?? val
            return "\(k)=\(v)"
        }.joined(separator: "&")

        var req = URLRequest(url: matchEndpoint, timeoutInterval: 10)
        req.httpMethod = "POST"
        req.setValue("*/*", forHTTPHeaderField: "Accept")
        req.setValue("zh-CN,zh-TW;q=0.9,zh;q=0.8", forHTTPHeaderField: "Accept-Language")
        req.setValue("application/x-www-form-urlencoded; charset=UTF-8", forHTTPHeaderField: "Content-Type")
        req.setValue("Mozilla/5.0 (iPhone; CPU iPhone OS 18_0 like Mac OS X) AppleWebKit/605.1.15 (KHTML, like Gecko) Mobile/15E148 NeteaseMusic/9.1.0", forHTTPHeaderField: "User-Agent")
        req.setValue("no-cache", forHTTPHeaderField: "Cache-Control")
        req.httpBody = Data(bodyString.utf8)

        let (data, response) = try await session.data(for: req)
        guard let http = response as? HTTPURLResponse, (200...299).contains(http.statusCode) else {
            return []
        }
        return parseMatchCandidates(data)
    }

    static func recognize(fingerprint: EncodedFingerprint) async throws -> RecognizedSong? {
        try await recognizeCandidates(fingerprint: fingerprint).first
    }

    static func parseMatchResponse(_ data: Data) -> RecognizedSong? {
        parseMatchCandidates(data).first
    }

    static func parseMatchCandidates(_ data: Data) -> [RecognizedSong] {
        guard let root = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              (root["code"] as? Int) == 200,
              let payload = root["data"] as? [String: Any],
              let results = payload["result"] as? [[String: Any]], !results.isEmpty else {
            return []
        }
        var parsed: [(song: RecognizedSong, isCoverOrInst: Bool, popularity: Double)] = []
        var seen = Set<String>()
        for entry in results.prefix(6) {
            guard let song = entry["song"] as? [String: Any],
                  let title = song["name"] as? String, !title.isEmpty else { continue }
            let artistsArray = (song["artists"] as? [[String: Any]]) ?? (song["ar"] as? [[String: Any]]) ?? []
            let artistNames = artistsArray.compactMap { $0["name"] as? String }.filter { !$0.isEmpty }.joined(separator: " / ")
            let dedupKey = "\(title.lowercased())::\(artistNames.lowercased())"
            guard seen.insert(dedupKey).inserted else { continue }
            let albumObj = (song["album"] as? [String: Any]) ?? (song["al"] as? [String: Any])
            let albumName = albumObj?["name"] as? String
            var cover = albumObj?["picUrl"] as? String
            if let c = cover, c.hasPrefix("http://") {
                cover = "https://" + c.dropFirst("http://".count)
            }
            var year: String?
            if let pubTime = albumObj?["publishTime"] as? Double, pubTime > 0 {
                let date = Date(timeIntervalSince1970: pubTime / 1000.0)
                let y = Calendar.current.component(.year, from: date)
                if y >= 1900 && y <= 2100 { year = String(y) }
            }
            let songID = (song["id"] as? Int).map(String.init) ?? UUID().uuidString
            let pop = (song["popularity"] as? Double) ?? (song["pop"] as? Double) ?? 0
            let lower = title.lowercased()
            let isCover = lower.contains("翻自") || lower.contains("cover") || lower.contains("伴奏")
            let recognized = RecognizedSong(
                id: "ncm-\(songID)-\(Int(Date().timeIntervalSince1970))",
                title: title,
                artist: artistNames,
                album: albumName,
                coverURL: cover,
                releaseYear: year,
                sourceEngine: .netease,
                recognizedAt: Date()
            )
            parsed.append((recognized, isCover, pop))
        }
        // Keep official non-cover studio versions ahead of fan covers when available.
        let ordered = parsed.sorted { a, b in
            if a.isCoverOrInst != b.isCoverOrInst { return !a.isCoverOrInst }
            return a.popularity > b.popularity
        }
        return ordered.map(\.song)
    }

    // MARK: - DSP Internals

    private static func computePowerSpectrogram(pcm8k: [Float], frames: Int) -> [Float] {
        let log2n = vDSP_Length(11) // 2^11 = 2048
        guard let setup = vDSP_create_fftsetup(log2n, FFTRadix(kFFTRadix2)) else { return [] }
        defer { vDSP_destroy_fftsetup(setup) }

        let half = fftLength / 2
        var spec = [Float](repeating: 0, count: frames * specBins)
        var windowed = [Float](repeating: 0, count: fftLength)
        var realPart = [Float](repeating: 0, count: half)
        var imagPart = [Float](repeating: 0, count: half)
        var magSq = [Float](repeating: 0, count: half)
        var scale: Float = 0.25 // Compensate vDSP_fft_zrip's 2x amplitude factor (2^2 = 4)

        pcm8k.withUnsafeBufferPointer { pcmPtr in
            guard let base = pcmPtr.baseAddress else { return }
            for f in 0..<frames {
                let offset = f * hopLength
                vDSP_vmul(base + offset, 1, hammingWindow, 1, &windowed, 1, vDSP_Length(fftLength))

                realPart.withUnsafeMutableBufferPointer { rBuf in
                    imagPart.withUnsafeMutableBufferPointer { iBuf in
                        var split = DSPSplitComplex(realp: rBuf.baseAddress!, imagp: iBuf.baseAddress!)
                        windowed.withUnsafeBytes { rawBytes in
                            let complexPtr = rawBytes.bindMemory(to: DSPComplex.self).baseAddress!
                            vDSP_ctoz(complexPtr, 2, &split, 1, vDSP_Length(half))
                        }
                        vDSP_fft_zrip(setup, &split, 1, log2n, FFTDirection(kFFTDirection_Forward))
                        // Packed real FFT puts DC in realp[0] and Nyquist in imagp[0].
                        let dc = rBuf[0] * 0.5
                        let nyq = iBuf[0] * 0.5
                        vDSP_zvmags(&split, 1, &magSq, 1, vDSP_Length(half))
                        vDSP_vsmul(magSq, 1, &scale, &magSq, 1, vDSP_Length(half))
                        let rowStart = f * specBins
                        spec[rowStart] = dc * dc
                        for b in 1..<half {
                            spec[rowStart + b] = magSq[b]
                        }
                        spec[rowStart + half] = nyq * nyq
                    }
                }
            }
        }
        return spec
    }

    private static func extractPeaks(spec: [Float], frames: Int) -> [Peak] {
        guard spec.count == frames * specBins else { return [] }
        let total = bandBins * frames
        var mat = [Float](repeating: 0, count: total)
        var idx = 0
        for b in 0..<bandBins {
            let off = b + freqLoBin
            for f in 0..<frames {
                mat[idx] = sqrtf(max(0, spec[f * specBins + off]))
                idx += 1
            }
        }

        let eps: Float = 1.119209287026024e-06
        var sum: Double = 0
        for i in 0..<total {
            let v = max(mat[i], eps)
            let l = logf(v)
            mat[i] = l
            sum += Double(l)
        }
        let mean = Float(sum / Double(total))
        for i in 0..<total {
            mat[i] -= mean
        }

        // 3x3 local maxima
        var peaks: [Peak] = []
        peaks.reserveCapacity(frames * 8)
        for b in 0..<bandBins {
            let b0 = max(0, b - 1)
            let b1 = min(bandBins, b + 2)
            let row = b * frames
            var f = 0
            while f < frames {
                let c = mat[row + f]
                let f0 = max(0, f - 1)
                let f1 = min(frames, f + 2)
                var hasGreater = false
                outer: for bb in b0..<b1 {
                    let r = bb * frames
                    for ff in f0..<f1 where mat[r + ff] > c {
                        hasGreater = true
                        break outer
                    }
                }
                if !hasGreater {
                    peaks.append(Peak(bin: Int32(b), frame: Int32(f), val: c))
                    f += 2
                } else {
                    f += 1
                }
            }
        }

        // Interference filter (±10 bin, ±5 frame neighborhood)
        var filtered: [Peak] = []
        filtered.reserveCapacity(peaks.count / 2)
        for p in peaks {
            let c = p.val
            if c <= 0 { continue }
            let b0 = max(0, Int(p.bin) - filterFreq)
            let b1 = min(bandBins, Int(p.bin) + filterFreq + 1)
            let f0 = max(0, Int(p.frame) - filterTime)
            let f1 = min(frames, Int(p.frame) + filterTime + 1)
            var nSum: Float = 0
            var count = 0
            for bb in b0..<b1 {
                let r = bb * frames
                for ff in f0..<f1 {
                    nSum += mat[r + ff]
                    count += 1
                }
            }
            let m = nSum / Float(max(1, count))
            if m > 2.0 || (c - m) > 1.0 {
                filtered.append(p)
            }
        }

        // Rival-maximum suppression (±30 bin, ±8 frame window)
        var survived: [Peak] = []
        survived.reserveCapacity(filtered.count / 2)
        for p in filtered {
            let c = p.val
            let b0 = max(0, Int(p.bin) - nmsFreqRad)
            let b1 = min(bandBins, Int(p.bin) + nmsFreqRad + 1)
            let f0 = max(0, Int(p.frame) - nmsTimeRad)
            let f1 = min(frames, Int(p.frame) + nmsTimeRad + 1)
            var shadowed = false
            outer: for bb in b0..<b1 {
                let r = bb * frames
                for ff in f0..<f1 where mat[r + ff] > c {
                    shadowed = true
                    break outer
                }
            }
            if !shadowed {
                survived.append(Peak(bin: p.bin + Int32(freqLoBin), frame: p.frame, val: c))
            }
        }

        survived.sort { lhs, rhs in
            if lhs.frame != rhs.frame { return lhs.frame < rhs.frame }
            return lhs.bin < rhs.bin
        }
        return survived
    }

    private static func buildPlaintext(peaks: [Peak], duration: Float) -> Data {
        var data = Data()
        data.reserveCapacity(128 + peaks.count * 12)
        func appendU32(_ v: UInt32) {
            var le = v.littleEndian
            withUnsafeBytes(of: &le) { data.append(contentsOf: $0) }
        }
        func appendF32(_ v: Float) {
            appendU32(v.bitPattern)
        }
        let verBytes = Array(versionString.utf8)
        appendU32(UInt32(verBytes.count))
        data.append(contentsOf: verBytes)
        appendU32(0)
        appendF32(0)
        appendF32(duration)
        data.append(contentsOf: "FPVER".utf8)
        appendU32(UInt32(verBytes.count))
        data.append(contentsOf: verBytes)
        data.append(contentsOf: "Peak".utf8)
        appendU32(UInt32(peaks.count))
        for p in peaks {
            appendU32(UInt32(bitPattern: p.bin))
            appendU32(UInt32(bitPattern: p.frame))
            appendF32(p.val)
        }
        return data
    }

    private static func compressAndEncrypt(_ plain: Data) -> Data? {
        guard !plain.isEmpty else { return nil }
        // Standard RFC-1950 zlib stream at level 6 (matching compress/zlib in afp.wasm).
        var destLen = compressBound(uLong(plain.count))
        var compressed = Data(count: Int(destLen))
        let zStatus = compressed.withUnsafeMutableBytes { dstPtr in
            plain.withUnsafeBytes { srcPtr in
                compress2(
                    dstPtr.bindMemory(to: Bytef.self).baseAddress!,
                    &destLen,
                    srcPtr.bindMemory(to: Bytef.self).baseAddress!,
                    uLong(plain.count),
                    6
                )
            }
        }
        guard zStatus == Z_OK else { return nil }
        compressed.count = Int(destLen)

        // AES-128-ECB with PKCS#7 padding.
        let outCap = compressed.count + kCCBlockSizeAES128
        var out = Data(count: outCap)
        var outMoved = 0
        let status = out.withUnsafeMutableBytes { dstPtr in
            compressed.withUnsafeBytes { srcPtr in
                aesKeyBytes.withUnsafeBytes { keyPtr in
                    CCCrypt(
                        CCOperation(kCCEncrypt),
                        CCAlgorithm(kCCAlgorithmAES128),
                        CCOptions(kCCOptionECBMode | kCCOptionPKCS7Padding),
                        keyPtr.baseAddress!,
                        kCCKeySizeAES128,
                        nil,
                        srcPtr.baseAddress!,
                        compressed.count,
                        dstPtr.baseAddress!,
                        outCap,
                        &outMoved
                    )
                }
            }
        }
        guard status == kCCSuccess else { return nil }
        out.count = outMoved
        return out
    }
}
