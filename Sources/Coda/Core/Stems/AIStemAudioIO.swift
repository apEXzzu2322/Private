// SPDX-License-Identifier: AGPL-3.0-only
// AI 分轨的音频文件 IO：把本地歌曲解码/重采样成 44.1 kHz 立体声
// Float32 WAV 工作文件，再按窗口读、按帧段写人声/伴奏、流式导出
// 混音。全程分块，整首歌不驻留内存；只读写分轨自己的缓存目录，
// 不碰主播放的缓存/下载文件（源文件只读，lease 由调用方持有）。
import AVFoundation
import Foundation

enum AIStemAudioIO {
    static let sampleRate: Double = 44_100
    static let channels = 2
    /// Float32 立体声每帧字节数，磁盘预检估算用。
    static let bytesPerFrame: Int64 = 8

    static var stereoFormat: AVAudioFormat {
        // 44.1 kHz 立体声 Float32 是标准格式，构造不会失败；
        // 万一失败也用同参数的 AVAudioFormat 兜底而不是 trap。
        AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
                      channels: AVAudioChannelCount(channels), interleaved: false)
            ?? AVAudioFormat(standardFormatWithSampleRate: sampleRate,
                             channels: AVAudioChannelCount(channels))!
    }

    private static var wavSettings: [String: Any] {
        [
            AVFormatIDKey: kAudioFormatLinearPCM,
            AVSampleRateKey: sampleRate,
            AVNumberOfChannelsKey: channels,
            AVLinearPCMBitDepthKey: 32,
            AVLinearPCMIsFloatKey: true,
            AVLinearPCMIsBigEndianKey: false,
            AVLinearPCMIsNonInterleaved: false,
        ]
    }

    /// 分轨缓存根目录：Caches 下（可被系统回收，不占用户数据），
    /// 一首歌一个子目录，见 AIStemCacheKey。
    static var cacheRoot: URL { CodaDirectories.caches("AIStems") }

    static func trackDirectory(identityKey: String) -> URL {
        cacheRoot.appendingPathComponent(
            AIStemCacheKey.directoryName(identityKey: identityKey), isDirectory: true)
    }

    // MARK: - 解码转换

    /// 把任意本地音频（mp3/aac/flac/wav，任意采样率，单/双声道）
    /// 转成 44.1 kHz 立体声工作 WAV，返回总帧数。失败抛 decodeFailed，
    /// 半成品文件由调用方清理。响应 Task 取消（逐块检查）。
    static func convertToWorkingWAV(source: URL, destination: URL) throws -> Int {
        let input: AVAudioFile
        do {
            input = try AVAudioFile(forReading: source)
        } catch {
            throw AIStemError.decodeFailed(error.localizedDescription)
        }
        let sourceFormat = input.processingFormat
        guard sourceFormat.sampleRate > 0, sourceFormat.channelCount >= 1,
              input.length > 0
        else {
            throw AIStemError.decodeFailed(String(localized: "音频文件为空或格式不支持"))
        }
        // 单声道先转单声道再复制成双声道，不依赖转换器的声道映射猜测；
        // 多声道（>2）交给转换器下混到立体声，失败即明确报错。
        let targetChannels = sourceFormat.channelCount == 1 ? 1 : channels
        guard let targetFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32, sampleRate: sampleRate,
            channels: AVAudioChannelCount(targetChannels), interleaved: false),
            let converter = AVAudioConverter(from: sourceFormat, to: targetFormat)
        else {
            throw AIStemError.decodeFailed(String(localized: "不支持的音频格式"))
        }

        let output = try makeWriter(destination)
        let chunkFrames: AVAudioFrameCount = 16_384
        var totalWritten = 0
        var reachedEnd = false

        while !reachedEnd {
            if Task.isCancelled { throw CancellationError() }
            guard let outBuffer = AVAudioPCMBuffer(
                pcmFormat: targetFormat, frameCapacity: chunkFrames)
            else { throw AIStemError.decodeFailed(String(localized: "内存不足")) }

            var inputError: Error?
            let status = converter.convert(to: outBuffer, error: nil) { _, outStatus in
                // 每次回调喂一块源数据；读完明确报 endOfStream，
                // 否则转换器会一直等输入。
                let remaining = input.length - input.framePosition
                guard remaining > 0 else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                let wanted = AVAudioFrameCount(min(Int64(chunkFrames), remaining))
                guard let inBuffer = AVAudioPCMBuffer(
                    pcmFormat: sourceFormat, frameCapacity: wanted)
                else {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                do {
                    try input.read(into: inBuffer, frameCount: wanted)
                } catch {
                    inputError = error
                    outStatus.pointee = .endOfStream
                    return nil
                }
                if inBuffer.frameLength == 0 {
                    outStatus.pointee = .endOfStream
                    return nil
                }
                outStatus.pointee = .haveData
                return inBuffer
            }
            if let inputError {
                throw AIStemError.decodeFailed(inputError.localizedDescription)
            }
            switch status {
            case .haveData, .inputRanDry:
                if outBuffer.frameLength > 0 {
                    try write(buffer: outBuffer, duplicatingMono: targetChannels == 1,
                              to: output)
                    totalWritten += Int(outBuffer.frameLength)
                }
                if status == .inputRanDry, input.framePosition >= input.length {
                    reachedEnd = true
                }
            case .endOfStream:
                if outBuffer.frameLength > 0 {
                    try write(buffer: outBuffer, duplicatingMono: targetChannels == 1,
                              to: output)
                    totalWritten += Int(outBuffer.frameLength)
                }
                reachedEnd = true
            case .error:
                throw AIStemError.decodeFailed(String(localized: "重采样失败"))
            @unknown default:
                throw AIStemError.decodeFailed(String(localized: "重采样失败"))
            }
        }
        guard totalWritten > 0 else {
            throw AIStemError.decodeFailed(String(localized: "没有解码出音频"))
        }
        return totalWritten
    }

    // MARK: - 窗口读 / 帧段写

    /// 读工作 WAV 的一个窗口（每声道数组）。越界部分不补零，
    /// 返回实际读到的帧数（末窗可能短）。
    static func readWindow(file: AVAudioFile, start: Int, length: Int) throws -> [[Float]] {
        guard length > 0, start >= 0, Int64(start) < file.length else {
            return Array(repeating: [], count: channels)
        }
        let wanted = AVAudioFrameCount(min(Int64(length), file.length - Int64(start)))
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: wanted)
        else { throw AIStemError.decodeFailed(String(localized: "内存不足")) }
        file.framePosition = AVAudioFramePosition(start)
        do {
            try file.read(into: buffer, frameCount: wanted)
        } catch {
            throw AIStemError.decodeFailed(error.localizedDescription)
        }
        return channels(of: buffer)
    }

    static func openForReading(_ url: URL) throws -> AVAudioFile {
        do {
            return try AVAudioFile(forReading: url)
        } catch {
            throw AIStemError.decodeFailed(error.localizedDescription)
        }
    }

    static func makeWriter(_ url: URL) throws -> AVAudioFile {
        do {
            try FileManager.default.createDirectory(
                at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
            return try AVAudioFile(forWriting: url, settings: wavSettings,
                                   commonFormat: .pcmFormatFloat32, interleaved: false)
        } catch let error as AIStemError {
            throw error
        } catch {
            throw AIStemError.exportFailed(error.localizedDescription)
        }
    }

    /// 把每声道样本追加写进 WAV。空帧段直接跳过。
    static func append(samples: [[Float]], to file: AVAudioFile) throws {
        guard let frames = samples.first?.count, frames > 0 else { return }
        guard samples.count == channels,
              samples.allSatisfy({ $0.count == frames })
        else { throw AIStemError.separationFailed(String(localized: "声道数据不一致")) }
        guard let buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat,
                                            frameCapacity: AVAudioFrameCount(frames)),
              let channelData = buffer.floatChannelData
        else { throw AIStemError.exportFailed(String(localized: "内存不足")) }
        buffer.frameLength = AVAudioFrameCount(frames)
        for channel in 0..<channels {
            samples[channel].withUnsafeBufferPointer { source in
                if let base = source.baseAddress {
                    channelData[channel].update(from: base, count: frames)
                }
            }
        }
        do {
            try file.write(from: buffer)
        } catch {
            throw AIStemError.exportFailed(error.localizedDescription)
        }
    }

    // MARK: - 导出

    /// 流式渲染导出混音 WAV（按当前人声/伴奏增益）。逐秒读写，
    /// 响应取消；失败抛 exportFailed，半成品由调用方删除。
    static func exportMix(vocals: URL, accompaniment: URL, destination: URL,
                          vocalGain: Float, accompanimentGain: Float) throws {
        let vocalFile = try openForReading(vocals)
        let accompanimentFile = try openForReading(accompaniment)
        let output = try makeWriter(destination)
        let total = min(vocalFile.length, accompanimentFile.length)
        var position = 0
        let chunk = 44_100
        while Int64(position) < total {
            if Task.isCancelled { throw CancellationError() }
            let length = min(chunk, Int(total) - position)
            let vocalSamples = try readWindow(file: vocalFile, start: position, length: length)
            let accompanimentSamples = try readWindow(
                file: accompanimentFile, start: position, length: length)
            let mixed = AIStemMath.mix(vocals: vocalSamples,
                                       accompaniment: accompanimentSamples,
                                       vocalGain: vocalGain,
                                       accompanimentGain: accompanimentGain)
            try append(samples: mixed, to: output)
            position += length
        }
        guard position > 0 else {
            throw AIStemError.exportFailed(String(localized: "没有可导出的音频"))
        }
    }

    /// 导出文件名清洗：歌名里的路径分隔符等换成下划线，空名兜底。
    static func safeFileName(_ raw: String, fallback: String) -> String {
        let cleaned = raw.unicodeScalars.map { scalar -> Character in
            CharacterSet.alphanumerics.contains(scalar)
                || scalar == "-" || scalar == "_" || scalar == " "
                || scalar.value > 127
                ? Character(scalar) : "_"
        }
        let trimmed = String(cleaned).trimmingCharacters(in: .whitespaces)
        return trimmed.isEmpty ? fallback : String(trimmed.prefix(80))
    }

    // MARK: - 私有

    private static func channels(of buffer: AVAudioPCMBuffer) -> [[Float]] {
        guard let channelData = buffer.floatChannelData else {
            return Array(repeating: [], count: channels)
        }
        let frames = Int(buffer.frameLength)
        let available = Int(buffer.format.channelCount)
        return (0..<channels).map { channel in
            let source = channelData[min(channel, max(0, available - 1))]
            return Array(UnsafeBufferPointer(start: source, count: frames))
        }
    }

    private static func write(buffer: AVAudioPCMBuffer, duplicatingMono: Bool,
                              to output: AVAudioFile) throws {
        if !duplicatingMono {
            do {
                try output.write(from: buffer)
            } catch {
                throw AIStemError.decodeFailed(error.localizedDescription)
            }
            return
        }
        // 单声道复制成双声道再写。
        let mono = channels(of: buffer)
        guard let first = mono.first else { return }
        try append(samples: [first, first], to: output)
    }
}

/// 一首歌分轨缓存的元数据：源文件指纹（大小+修改时间）变了就失效，
/// 避免换了音质/文件还用旧分轨。模型文件名也记下，换模型自动重分。
struct AIStemCacheMeta: Codable, Equatable {
    var sourceByteCount: Int64
    var sourceModifiedAt: TimeInterval
    var modelFileName: String
    var frames: Int
    var sampleRate: Double

    static func load(from url: URL) -> AIStemCacheMeta? {
        guard let data = try? Data(contentsOf: url) else { return nil }
        return try? JSONDecoder().decode(AIStemCacheMeta.self, from: data)
    }

    func save(to url: URL) throws {
        let data = try JSONEncoder().encode(self)
        try data.write(to: url, options: .atomic)
    }
}
