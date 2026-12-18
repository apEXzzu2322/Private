// SPDX-License-Identifier: GPL-3.0-only
// Adapted from MeloX a41ea0e1 (GPL-3.0-only). See ThirdPartyNotices/MeloX.md.
@preconcurrency import AVFoundation

enum AudioPlaybackFormat {
    /// The render pipeline is mono/stereo float32. Anything else (surround
    /// layouts, absurd sample rates from a crafted header) must fall back to
    /// the player's default stereo format instead of reaching the engine,
    /// where a mismatched format traps inside AVAudioEngine/AudioUnit.
    static let maximumSampleRate: Double = 384_000

    static func validated(sampleRate: Double, channels: UInt32) -> AVAudioFormat? {
        guard sampleRate.isFinite, sampleRate > 0, sampleRate <= maximumSampleRate,
              (1...2).contains(channels) else { return nil }
        return AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                             channels: channels, interleaved: true)
    }

    static func load(from url: URL) async -> AVAudioFormat? {
        if !url.isFileURL,
           ContentDecryption.scheme(of: url) == .qmc,
           let ekey = EncryptedAudio.key(in: url), !ekey.isEmpty,
           let decryptor = try? QMCDecryptor(ekey: ekey) {
            guard let header = await EncryptedAudio.probeQMCStart(ContentDecryption.remote(url), decryptor: decryptor),
                  let info = flacStreamInfo(from: header) else { return nil }
            return validated(sampleRate: info.sampleRate, channels: info.channels)
        }
        if !url.isFileURL, ContentDecryption.scheme(of: url) == .qishui {
            guard let context = await EncryptedAudio.resolveQishuiStream(for: url),
                  let info = context.decryptor.audioFormatInfo else { return nil }
            return validated(sampleRate: info.sampleRate, channels: info.channels)
        }
        let format: AVAudioFormat
        if url.isFileURL {
            guard let file = try? AVAudioFile(forReading: url) else { return nil }
            format = file.processingFormat
        } else {
            let asset = AVURLAsset(url: url)
            guard let track = try? await asset.loadTracks(withMediaType: .audio).first,
                  let description = try? await track.load(.formatDescriptions).first else { return nil }
            // Surround files (QQ Music and KuGou atmos tiers) crash the
            // conversion below; the player's default stereo output plays
            // them, downmixed by its converter.
            guard let basic = CMAudioFormatDescriptionGetStreamBasicDescription(description)?.pointee,
                  basic.mSampleRate > 0, basic.mSampleRate <= maximumSampleRate,
                  (1...2).contains(basic.mChannelsPerFrame) else { return nil }
            format = AVAudioFormat(cmAudioFormatDescription: description)
        }
        // Local files reach here unvalidated: a surround or extreme-rate
        // file must take the same default-format fallback as remote ones,
        // not carry its layout into the engine.
        guard (1...2).contains(format.channelCount) else { return nil }
        if let layout = format.channelLayout, layout.channelCount == format.channelCount,
           format.sampleRate.isFinite, format.sampleRate > 0, format.sampleRate <= maximumSampleRate {
            return AVAudioFormat(
                commonFormat: .pcmFormatFloat32,
                sampleRate: format.sampleRate,
                interleaved: true,
                channelLayout: layout
            )
        }
        return validated(sampleRate: format.sampleRate, channels: format.channelCount)
    }

    /// Reads sample rate and channel count from a decrypted FLAC header
    /// (looking past a leading ID3v2 tag if present).
    static func flacStreamInfo(from data: Data) -> (sampleRate: Double, channels: UInt32)? {
        var bytes = [UInt8](data)
        if let tagEnd = AudioContainer.id3End(bytes) {
            guard bytes.count >= tagEnd + 42 else { return nil }
            bytes = Array(bytes[tagEnd...])
        }
        guard bytes.count >= 42,
              bytes[0] == 0x66, bytes[1] == 0x4C, bytes[2] == 0x61, bytes[3] == 0x43 else { return nil }
        var offset = 4
        while offset + 4 <= bytes.count {
            let header = bytes[offset]
            let isLast = (header & 0x80) != 0
            let type = header & 0x7F
            let length = (Int(bytes[offset + 1]) << 16) | (Int(bytes[offset + 2]) << 8) | Int(bytes[offset + 3])
            offset += 4
            if type == 0, length >= 18, offset + 18 <= bytes.count {
                let b10 = UInt32(bytes[offset + 10])
                let b11 = UInt32(bytes[offset + 11])
                let b12 = UInt32(bytes[offset + 12])
                let sampleRate = (b10 << 12) | (b11 << 4) | (b12 >> 4)
                let channels = ((b12 >> 1) & 0x07) + 1
                guard sampleRate > 0 else { return nil }
                return (Double(sampleRate), channels)
            }
            offset += length
            if isLast { break }
        }
        return nil
    }
}

