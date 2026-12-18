//
//  Created by Dimitrios Chatzieleftheriou on 16/06/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//
//  Inspired by Thong Nguyen's StreamingKit. All rights reserved.
//

import AVFoundation

enum AudioConvertStatus: Int32 {
    case done = 100
    case processed = 0
}

struct AudioConvertInfo {
    var done: Bool
    let numberOfPackets: UInt32
    var audioBuffer = AudioBuffer()
    let packDescription: UnsafeMutablePointer<AudioStreamPacketDescription>?
}

enum FileStreamProcessorEffect {
    case processSource
    case raiseError(AudioPlayerError)
}

/// An object that handles the processing of AudioFileStream, its packets etc.
final class AudioFileStreamProcessor {
    private let maxCompressedPacketForBitrate = 4096

    var fileStreamCallback: ((FileStreamProcessorEffect) -> Void)?

    private let playerContext: AudioPlayerContext
    private let rendererContext: AudioRendererContext
    private let outputAudioFormat: AudioStreamBasicDescription

    var audioFileStream: AudioFileStreamID?
    var audioConverter: AudioConverterRef?
    var discontinuous: Bool = false
    private var seekFramesToDiscard = 0
    private var seekDiscardBuffer: AVAudioPCMBuffer?
    var inputFormat = AudioStreamBasicDescription()

    var currentFileFormat: String = ""
    let fileFormatsForDelayedConverterCreation: Set = ["fa4m", "f4pm"]

    var isFileStreamOpen: Bool {
        audioFileStream != nil
    }

    init(playerContext: AudioPlayerContext,
         rendererContext: AudioRendererContext,
         outputAudioFormat: AudioStreamBasicDescription)
    {
        self.playerContext = playerContext
        self.rendererContext = rendererContext
        self.outputAudioFormat = outputAudioFormat
    }

    /// Opens the `AudioFileStream`
    ///
    /// - parameter fileHint: An `AudioFileTypeID` value indicating the file type.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.

    func openFileStream(with fileHint: AudioFileTypeID) -> OSStatus {
        let data = UnsafeMutableRawPointer.from(object: self)
        return AudioFileStreamOpen(data, _propertyListenerProc, _propertyPacketsProc, fileHint, &audioFileStream)
    }

    /// Closes the currently open `AudioFileStream` instance, if opened.
    func closeFileStreamIfNeeded() {
        guard let fileStream = audioFileStream else {
            StreamingLogger.debug("audio file stream not opened", category: .generic)
            return
        }
        AudioFileStreamClose(fileStream)
        audioFileStream = nil
    }

    /// Parses the given data using `AudioFileStreamParseBytes`
    ///
    /// - parameter data: A `Data` object containing the audio data to be parsed.
    ///
    /// - Returns: An `OSStatus` value indicating if an error occurred or not.
    func parseFileStreamBytes(data: Data) -> OSStatus {
        guard let stream = audioFileStream else { return 0 }
        guard !data.isEmpty else { return 0 }
        let flags: AudioFileStreamParseFlags = discontinuous ? .discontinuity : .init()
        // AudioFileStreamParseBytes takes a UInt32 length; chunk instead of
        // trapping on a >4 GiB buffer.
        var status: OSStatus = noErr
        var offset = 0
        while offset < data.count {
            let chunk = min(data.count - offset, 64 * 1024 * 1024)
            status = data.withUnsafeBytes { buffer -> OSStatus in
                guard let base = buffer.baseAddress else { return OSStatus(kAudioFileStreamError_InvalidFile) }
                return AudioFileStreamParseBytes(stream, UInt32(chunk), base + offset,
                                                 offset == 0 ? flags : .init())
            }
            if status != noErr { return status }
            offset += chunk
        }
        return status
    }

    func processSeek() {
        guard let stream = audioFileStream,
              let entry = playerContext.audioReadingEntry else { return }
        let rawTarget = entry.seekRequest.time
        let target = rawTarget.isFinite ? min(max(rawTarget, 0), 7 * 24 * 3600) : 0
        let inputRate = entry.audioStreamFormat.mSampleRate
        let priming = inputRate.isFinite && inputRate > 0
            ? Double(entry.audioStreamState.packetTableInfo?.mPrimingFrames ?? 0) / inputRate : 0
        var byteOffset: Int64 = 0
        var decodedStart: Double = 0

        // Warm the decoder before the target packet (MP3 uses a bit reservoir).
        if target > 0, entry.packetDuration.isFinite, entry.packetDuration > 0 {
            let packetValue = floor((target + priming) / entry.packetDuration)
            let packet = packetValue.isFinite
                ? max(Int64(min(packetValue, Double(Int64.max / 2))) - 10, 0) : 0
            var flags = AudioFileStreamSeekFlags()
            var offset: Int64 = 0
            if AudioFileStreamSeek(stream, packet, &offset, &flags) == noErr,
               !flags.contains(.offsetIsEstimated), packet > 0, offset >= 0,
               entry.audioStreamState.dataOffset <= UInt64(Int64.max - offset) {
                byteOffset = offset + Int64(entry.audioStreamState.dataOffset)
                decodedStart = Double(packet) * entry.packetDuration
            }
        }

        // FLAC offsets are only ever estimated; the stream's own seek table
        // names an exact frame and its sample, so decoding starts there.
        if byteOffset == 0, let table = entry.flacSeekTable,
           let point = table.point(atOrBefore: target + priming) {
            byteOffset = table.byteOffset(of: point)
            decodedStart = table.time(of: point)
        }

        // An estimated byte offset cannot identify a lyric timestamp in VBR or
        // FLAC. Decode from the beginning instead of publishing a guessed time.
        if byteOffset == 0 {
            closeFileStreamIfNeeded()
            entry.audioStreamState.processedDataFormat = false
            _ = openFileStream(with: entry.audioFileHint)
        }
        if let converter = audioConverter { AudioConverterReset(converter) }
        discontinuous = byteOffset > 0
        func frames(_ seconds: Double) -> Int {
            let value = (seconds * outputAudioFormat.mSampleRate).rounded()
            guard value.isFinite, value > 0 else { return 0 }
            return Int(min(value, Double(Int.max / 4)))
        }
        let targetFrame = frames(target) + frames(priming)
        let startFrame = frames(decodedStart)
        seekFramesToDiscard = max(targetFrame - startFrame, 0)
        prepareSeekDiscardBuffer()
        entry.lock.withLock { entry.seekTime = target }
        entry.reset()
        rendererContext.resetBuffers()
        rendererContext.waitingForDataAfterSeekFrameCount.write { $0 = 0 }
        playerContext.setInternalState(to: .waitingForDataAfterSeek)
        entry.seek(at: Int(min(max(byteOffset, 0), Int64(Int.max))))
    }

    /// Creates an `AudioConverter` instance to be used for converting the remote audio data to the canonical audio format
    ///
    /// - parameter fromFormat: An `AudioStreamBasicDescription` indicating the format of the remote audio
    /// - parameter toFormat: An `AudioStreamBasicDescription` indicating the local format in which the fromFormat will be converted to.
    func createAudioConverter(from fromFormat: AudioStreamBasicDescription, to toFormat: AudioStreamBasicDescription) {
        var inputFormat = fromFormat
        // Always rebuild the converter for each new stream so residual decoder
        // state or mismatched AAC magic cookies from the previous gapless track
        // cannot produce a click/pop on the first decoded packets.
        disposeAudioConverter()

        var classDesc = AudioClassDescription()
        var outputFormat = toFormat
        if getHardwareCodecClassDescription(formatId: inputFormat.mFormatID, classDesc: &classDesc) {
            AudioConverterNewSpecific(&inputFormat, &outputFormat, 1, &classDesc, &audioConverter)
        }

        if audioConverter == nil {
            let audioConverterStatus = AudioConverterNew(&inputFormat, &outputFormat, &audioConverter)
            guard audioConverterStatus == noErr else {
                let audioConverterError = AudioConverterError(osstatus: audioConverterStatus)
                fileStreamCallback?(.raiseError(.audioSystemError(.converterError(audioConverterError))))
                return
            }
        }
        self.inputFormat = inputFormat
        assignMagicCookieToConverterIfNeeded()
    }

    private func assignMagicCookieToConverterIfNeeded() {
        // magic cookie info
        if let fileStream = audioFileStream {
            var cookieSize: UInt32 = 0
            guard AudioFileStreamGetPropertyInfo(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, nil) == noErr,
                  cookieSize <= 1024 * 1024 else {
                return
            }
            var cookie: [UInt8] = Array(repeating: 0, count: Int(cookieSize))
            guard AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_MagicCookieData, &cookieSize, &cookie) == noErr else {
                return
            }
            guard let converter = audioConverter else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
            guard AudioConverterSetProperty(converter, kAudioConverterDecompressionMagicCookie, cookieSize, cookie) == noErr else {
                fileStreamCallback?(.raiseError(.audioSystemError(.fileStreamError(.unknownError))))
                return
            }
        }
    }

    /// Disposes the `AudioConverter` instance, if any.
    private func disposeAudioConverter() {
        guard let converter = audioConverter else { return }
        AudioConverterDispose(converter)
        audioConverter = nil
    }

    /// Parses any relevant properties as received by the opened `AudioFileStream`
    ///
    /// - parameter fileStream: An instance of `AudioFileStreamID` that is used to get information from.
    /// - parameter propertyId: A value of `AudioFileStreamPropertyID` indicating the file stream property.
    /// - parameter flags: A value of `UnsafeMutablePointer<AudioFileStreamPropertyFlags>`

    func propertyListenerProc(fileStream: AudioFileStreamID,
                              propertyId: AudioFileStreamPropertyID,
                              flags _: UnsafeMutablePointer<AudioFileStreamPropertyFlags>)
    {
        guard let entry = playerContext.audioReadingEntry else { return }
        switch propertyId {
        case kAudioFileStreamProperty_DataOffset:
            processDataOffset(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FileFormat:
            processFileFormat(fileStream: fileStream)
        case kAudioFileStreamProperty_DataFormat:
            processDataFormat(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataByteCount:
            processDataByteCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_AudioDataPacketCount:
            processAudioDataPacketCount(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_PacketTableInfo:
            processPacketTableInfo(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_ReadyToProducePackets:
            processPacketTableInfo(entry: entry, fileStream: fileStream)
            // check converter for discontinuous stream
            assignMagicCookieToConverterIfNeeded()
            processPacketUpperBoundAndMaxPacketSize(entry: entry, fileStream: fileStream)
            processReadyToProducePackets(entry: entry, fileStream: fileStream)
        case kAudioFileStreamProperty_FormatList:
            processFormatList(entry: entry, fileStream: fileStream)
        default:
            break
        }
    }

    // MARK: AudioFileStream properties Processing

    private func processDataOffset(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var offset: UInt64 = 0
        fileStreamGetProperty(value: &offset, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataOffset)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.processedDataFormat = true
        entry.audioStreamState.dataOffset = offset
    }

    private func prepareSeekDiscardBuffer() {
        var format = outputAudioFormat
        let layout = AVAudioChannelLayout(layoutTag: kAudioChannelLayoutTag_DiscreteInOrder | format.mChannelsPerFrame)
        if let pcmFormat = AVAudioFormat(streamDescription: &format, channelLayout: layout) {
            seekDiscardBuffer = AVAudioPCMBuffer(pcmFormat: pcmFormat, frameCapacity: 32768)
        }
    }

    private func processPacketTableInfo(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var table = AudioFilePacketTableInfo()
        var size = UInt32(MemoryLayout.size(ofValue: table))
        guard AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_PacketTableInfo, &size, &table) == noErr else { return }
        entry.lock.lock()
        entry.audioStreamState.packetTableInfo = table
        let beginsAtStart = entry.seekTime == 0 && entry.framesState.queued == 0
        entry.lock.unlock()
        if beginsAtStart, entry.audioStreamFormat.mSampleRate.isFinite, entry.audioStreamFormat.mSampleRate > 0 {
            let priming = (Double(table.mPrimingFrames)
                * outputAudioFormat.mSampleRate / entry.audioStreamFormat.mSampleRate).rounded()
            seekFramesToDiscard = priming.isFinite && priming > 0
                ? Int(min(priming, Double(outputAudioFormat.mSampleRate * 10))) : 0
            prepareSeekDiscardBuffer()
        }
    }

    private func processReadyToProducePackets(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetCount: UInt64 = 0
        var packetCountSize = UInt32(MemoryLayout.size(ofValue: packetCount))
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_AudioDataPacketCount, &packetCountSize, &packetCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketCount = Double(packetCount)
        let entryFormatID = entry.audioStreamFormat.mFormatID
        let isFLAC = entryFormatID == kAudioFormatFLAC
        if entryFormatID != kAudioFormatLinearPCM && !isFLAC {
            discontinuous = true
        }
    }

    private func processFileFormat(fileStream: AudioFileStreamID) {
        var fileFormat: [UInt8] = Array(repeating: 0, count: 4)
        var size = UInt32(4)
        AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FileFormat, &size, &fileFormat)
        if let stringFileFormat = String(data: Data(fileFormat), encoding: .utf8) {
            currentFileFormat = stringFileFormat
        }
    }

    private func processDataFormat(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioStreamFormat = AudioStreamBasicDescription()
        entry.lock.lock(); defer { entry.lock.unlock() }
        if !entry.audioStreamState.processedDataFormat {
            fileStreamGetProperty(value: &audioStreamFormat, fileStream: fileStream, propertyId: kAudioFileStreamProperty_DataFormat)

            if entry.audioStreamFormat.mFormatID == 0 {
                entry.audioStreamFormat = audioStreamFormat
            }

            entry.sampleRate = Float(audioStreamFormat.mSampleRate)
            entry.packetDuration = Double(audioStreamFormat.mFramesPerPacket) / Double(entry.sampleRate)

            var packetBufferSize: UInt32 = 0
            var status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
            if status != 0 || packetBufferSize == 0 {
                status = fileStreamGetProperty(value: &packetBufferSize,
                                               fileStream: fileStream,
                                               propertyId: kAudioFileStreamProperty_MaximumPacketSize)
                if status != 0 || packetBufferSize == 0 {
                    packetBufferSize = 2048 // default value
                }
            }

            entry.processedPacketsState.bufferSize = packetBufferSize

            if !fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
                createAudioConverter(from: entry.audioStreamFormat, to: outputAudioFormat)
            }
        }
    }

    private func processPacketUpperBoundAndMaxPacketSize(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var packetBufferSize: UInt32 = 0
        var status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_PacketSizeUpperBound)
        if status != 0 || packetBufferSize == 0 {
            status = fileStreamGetProperty(value: &packetBufferSize,
                                           fileStream: fileStream,
                                           propertyId: kAudioFileStreamProperty_MaximumPacketSize)
            if status != 0 || packetBufferSize == 0 {
                packetBufferSize = 2048 // default value
            }
        }
        entry.lock.withLock {
            entry.processedPacketsState.bufferSize = packetBufferSize
        }
    }

    private func processDataByteCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataByteCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataByteCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataByteCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataByteCount = audioDataByteCount
    }

    private func processAudioDataPacketCount(entry: AudioEntry, fileStream: AudioFileStreamID) {
        var audioDataPacketCount: UInt64 = 0
        fileStreamGetProperty(value: &audioDataPacketCount, fileStream: fileStream, propertyId: kAudioFileStreamProperty_AudioDataPacketCount)
        entry.lock.lock(); defer { entry.lock.unlock() }
        entry.audioStreamState.dataPacketOffset = audioDataPacketCount
    }

    private func processFormatList(entry: AudioEntry, fileStream: AudioFileStreamID) {
        entry.lock.lock(); defer { entry.lock.unlock() }
        let info = fileStreamGetPropertyInfo(fileStream: fileStream, propertyId: kAudioFileStreamProperty_FormatList)
        guard info.status == noErr else { return }
        let step = MemoryLayout<AudioFormatListItem>.size
        let itemCount = min(Int(info.size) / step, 1024)
        guard itemCount > 0 else { return }
        var list: [AudioFormatListItem] = Array(repeating: AudioFormatListItem(), count: itemCount)
        var size = UInt32(itemCount * step)
        let status = AudioFileStreamGetProperty(fileStream, kAudioFileStreamProperty_FormatList, &size, &list)
        guard status == noErr else { return }
        let validCount = min(itemCount, Int(size) / step)
        for i in 0 ..< validCount {
            let asbd = list[i].mASBD
            let formatId = asbd.mFormatID
            if formatId == kAudioFormatMPEG4AAC_HE || formatId == kAudioFormatMPEG4AAC_HE_V2 {
                playerContext.audioReadingEntry?.audioStreamFormat = asbd
                break
            }
        }

        if fileFormatsForDelayedConverterCreation.contains(currentFileFormat) {
            if let inputStreamFormat = playerContext.audioReadingEntry?.audioStreamFormat {
                createAudioConverter(from: inputStreamFormat, to: outputAudioFormat)
            }
        }
    }

    // MARK: Packets Proc

    func propertyPacketsProc(
        inNumberBytes: UInt32,
        inNumberPackets: UInt32,
        inInputData: UnsafeRawPointer,
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
    ) {
        guard let entry = playerContext.audioReadingEntry else { return }
        guard entry.audioStreamState.processedDataFormat else { return }

        guard let converter = audioConverter else {
            StreamingLogger.error("Couldn't find audio converter", category: .audioRendering)
            return
        }

        if let playingEntry = playerContext.audioPlayingEntry,
           playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0
        {
            fileStreamCallback?(.processSource)
            if rendererContext.waiting.value {
                rendererContext.packetsSemaphore.signal()
            }
            return
        }

        // reset discontinuity
        discontinuous = false

        var convertInfo = AudioConvertInfo(
            done: false,
            numberOfPackets: inNumberPackets,
            packDescription: inPacketDescriptions
        )
        convertInfo.audioBuffer.mData = UnsafeMutableRawPointer(mutating: inInputData)
        convertInfo.audioBuffer.mDataByteSize = inNumberBytes
        convertInfo.audioBuffer.mNumberChannels = entry.audioStreamFormat.mChannelsPerFrame

        updateProcessedPackets(
            inPacketDescriptions: inPacketDescriptions,
            inNumberPackets: inNumberPackets
        )

        // Frames decoded by this call belong to the current ring
        // generation; a reset (seek/stop/next) mid-call invalidates them.
        rendererContext.lock.lock()
        let generation = rendererContext.bufferContext.generation
        rendererContext.lock.unlock()
        func generationIsCurrent() -> Bool {
            rendererContext.lock.lock(); defer { rendererContext.lock.unlock() }
            return rendererContext.bufferContext.generation == generation
        }

        let localBufferList = AudioBufferList.allocate(maximumBuffers: 1)
        defer { localBufferList.unsafeMutablePointer.deallocate() }

        var status: OSStatus = noErr
        packetProcess: while status == noErr {
            if seekFramesToDiscard > 0, let scratch = seekDiscardBuffer {
                var frames = UInt32(min(seekFramesToDiscard, Int(scratch.frameCapacity)))
                scratch.frameLength = frames
                status = AudioConverterFillComplexBuffer(
                    converter, _converterCallback, &convertInfo, &frames,
                    scratch.mutableAudioBufferList, nil
                )
                seekFramesToDiscard -= Int(frames)
                if status == AudioConvertStatus.done.rawValue { return }
                guard status == noErr else {
                    fileStreamCallback?(.raiseError(.codecError))
                    return
                }
                if seekFramesToDiscard > 0 { continue packetProcess }
                seekDiscardBuffer = nil
            }
            rendererContext.lock.lock()
            let bufferContext = rendererContext.bufferContext
            var used = min(bufferContext.frameUsedCount, bufferContext.totalFrameCount)
            var start = bufferContext.totalFrameCount > 0
                ? bufferContext.frameStartIndex % bufferContext.totalFrameCount : 0
            var end = bufferContext.end

            var framesLeftInBuffer = bufferContext.framesFree
            rendererContext.lock.unlock()

            if framesLeftInBuffer == 0 {
                while true {
                    rendererContext.lock.lock()
                    let bufferContext = rendererContext.bufferContext
                    used = min(bufferContext.frameUsedCount, bufferContext.totalFrameCount)
                    start = bufferContext.totalFrameCount > 0
                        ? bufferContext.frameStartIndex % bufferContext.totalFrameCount : 0
                    end = bufferContext.end
                    framesLeftInBuffer = bufferContext.framesFree
                    rendererContext.lock.unlock()
                    if framesLeftInBuffer > 0 {
                        break
                    }
                    if playerContext.internalState == .disposed
                        || playerContext.internalState == .pendingNext
                        || playerContext.internalState == .stopped
                    {
                        return
                    }

                    if let playingEntry = playerContext.audioPlayingEntry,
                       playingEntry.seekRequest.requested, playingEntry.calculatedBitrate() > 0
                    {
                        fileStreamCallback?(.processSource)
                        if rendererContext.waiting.value {
                            rendererContext.packetsSemaphore.signal()
                        }
                        return
                    }

                    rendererContext.waiting.write { $0 = true }
                    rendererContext.packetsSemaphore.wait()
                    rendererContext.waiting.write { $0 = false }
                    if !generationIsCurrent() { return }
                }
            }

            if end >= start {
                var framesAdded: UInt32 = 0
                var framesToDecode: UInt32 = rendererContext.bufferContext.totalFrameCount - end

                let offset = Int(end * rendererContext.bufferContext.sizeInBytes)
                prefillLocalBufferList(
                    bufferList: localBufferList,
                    dataOffset: offset,
                    framesToDecode: framesToDecode
                )

                status = AudioConverterFillComplexBuffer(
                    converter,
                    _converterCallback,
                    &convertInfo,
                    &framesToDecode,
                    localBufferList.unsafeMutablePointer,
                    nil
                )

                framesAdded = framesToDecode

                if status == AudioConvertStatus.done.rawValue {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    return
                } else if status != 0 {
                    fileStreamCallback?(.raiseError(.codecError))
                    return
                }

                framesToDecode = start
                if framesToDecode == 0 {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    continue packetProcess
                }
                prefillLocalBufferList(
                    bufferList: localBufferList,
                    dataOffset: 0,
                    framesToDecode: framesToDecode
                )

                status = AudioConverterFillComplexBuffer(
                    converter,
                    _converterCallback,
                    &convertInfo,
                    &framesToDecode,
                    localBufferList.unsafeMutablePointer,
                    nil
                )

                framesAdded += framesToDecode

                if status == AudioConvertStatus.done.rawValue {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    return
                } else if status == AudioConvertStatus.processed.rawValue {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    continue packetProcess
                } else if status != 0 {
                    fileStreamCallback?(.raiseError(.codecError))
                    return
                }
            } else {
                var framesAdded: UInt32 = 0
                var framesToDecode: UInt32 = start - end

                let offset = Int(end * rendererContext.bufferContext.sizeInBytes)
                prefillLocalBufferList(
                    bufferList: localBufferList,
                    dataOffset: offset,
                    framesToDecode: framesToDecode
                )

                status = AudioConverterFillComplexBuffer(
                    converter,
                    _converterCallback,
                    &convertInfo,
                    &framesToDecode,
                    localBufferList.unsafeMutablePointer,
                    nil
                )

                framesAdded = framesToDecode
                if status == AudioConvertStatus.done.rawValue {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    return
                } else if status == AudioConvertStatus.processed.rawValue {
                    fillUsedFrames(framesCount: framesAdded, generation: generation)
                    continue packetProcess
                } else if status != 0 {
                    fileStreamCallback?(.raiseError(.codecError))
                    return
                }
            }
        }
    }

    /// Fills the `AudioBuffer` with data as required
    ///
    /// - parameter list: An `UnsafeMutableAudioBufferListPointer` object representing the buffer list be filled with data
    /// - parameter dataOffset: An `Int` value indicating any offset to be applied to the buffer data
    /// - parameter framesToDecode: An `UInt32` value indicating the frames to be decoded, used in calculating the data size of the buffer.
    @inline(__always)
    private func prefillLocalBufferList(
        bufferList: UnsafeMutableAudioBufferListPointer,
        dataOffset: Int,
        framesToDecode: UInt32
    ) {
        if let mData = rendererContext.audioBuffer.mData {
            bufferList[0].mData = dataOffset > 0 ? mData + dataOffset : mData
        }
        bufferList[0].mDataByteSize = framesToDecode * rendererContext.bufferContext.sizeInBytes
        bufferList[0].mNumberChannels = rendererContext.audioBuffer.mNumberChannels
    }

    /// Advances the processed frames for buffer and reading entry
    ///
    /// - parameter frameCount: An `UInt32` value to be added to the used count of the buffers.
    @inline(__always)
    private func fillUsedFrames(framesCount: UInt32, generation: UInt64) {
        guard let entry = playerContext.audioReadingEntry else { return }
        // Renderer lock before entry lock, matching the render thread's
        // order; the reverse order can deadlock against it.
        rendererContext.lock.lock()
        defer { rendererContext.lock.unlock() }
        let bufferContext = rendererContext.bufferContext
        // A reset since decoding started: these frames are stale, and
        // counting them would resurrect pre-seek audio in the new ring.
        guard bufferContext.generation == generation else { return }
        entry.lock.lock()
        defer { entry.lock.unlock() }
        var validFrames = min(framesCount, bufferContext.framesFree)
        if let table = entry.audioStreamState.packetTableInfo, table.mNumberValidFrames > 0,
           entry.audioStreamFormat.mSampleRate.isFinite, entry.audioStreamFormat.mSampleRate > 0 {
            let duration = Double(table.mNumberValidFrames) / entry.audioStreamFormat.mSampleRate
            let remainingValue = ((duration - entry.seekTime) * outputAudioFormat.mSampleRate).rounded()
            let remaining = remainingValue.isFinite
                ? max(min(remainingValue, Double(UInt32.max)) - Double(entry.framesState.queued), 0) : 0
            validFrames = min(validFrames, UInt32(remaining))
        }
        entry.framesState.queued += Int(validFrames)
        bufferContext.frameUsedCount = min(bufferContext.totalFrameCount,
                                           bufferContext.frameUsedCount + validFrames)
    }

    @inline(__always)
    private func updateProcessedPackets(
        inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?,
        inNumberPackets: UInt32
    ) {
        guard let inPacketDescriptions = inPacketDescriptions else { return }
        guard let readingEntry = playerContext.audioReadingEntry else { return }
        let processedPackCount = readingEntry.processedPacketsState.count
        if processedPackCount < maxCompressedPacketForBitrate {
            let count = min(Int(inNumberPackets), maxCompressedPacketForBitrate - Int(processedPackCount))
            guard count > 0 else { return }
            var addedBytes: UInt32 = 0
            for i in 0 ..< count {
                addedBytes &+= inPacketDescriptions[i].mDataByteSize
            }
            readingEntry.lock.lock()
            readingEntry.processedPacketsState.sizeTotal &+= addedBytes
            readingEntry.processedPacketsState.count &+= UInt32(count)
            readingEntry.lock.unlock()
        }
    }
}

// MARK: - AudioFileStream proc method

private func _propertyListenerProc(
    clientData: UnsafeMutableRawPointer,
    fileStream: AudioFileStreamID,
    propertyId: AudioFileStreamPropertyID,
    flags: UnsafeMutablePointer<AudioFileStreamPropertyFlags>
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyListenerProc(fileStream: fileStream,
                                   propertyId: propertyId,
                                   flags: flags)
}

private func _propertyPacketsProc(
    clientData: UnsafeMutableRawPointer,
    inNumberBytes: UInt32,
    inNumberPackets: UInt32,
    inInputData: UnsafeRawPointer,
    inPacketDescriptions: UnsafeMutablePointer<AudioStreamPacketDescription>?
) {
    let processor = clientData.to(type: AudioFileStreamProcessor.self)
    processor.propertyPacketsProc(inNumberBytes: inNumberBytes,
                                  inNumberPackets: inNumberPackets,
                                  inInputData: inInputData,
                                  inPacketDescriptions: inPacketDescriptions)
}

// MARK: - AudioConverterFillComplexBuffer callback method

private func _converterCallback(
    inAudioConverter _: AudioConverterRef,
    ioNumberDataPackets: UnsafeMutablePointer<UInt32>,
    ioData: UnsafeMutablePointer<AudioBufferList>,
    outDataPacketDescription: UnsafeMutablePointer<UnsafeMutablePointer<AudioStreamPacketDescription>?>?,
    inUserData: UnsafeMutableRawPointer?
) -> OSStatus {
    guard let convertInfo = inUserData?.assumingMemoryBound(to: AudioConvertInfo.self) else { return 0 }

    // we need to tell the converter to stop converting after it should stop converting
    if convertInfo.pointee.done {
        ioNumberDataPackets.pointee = 0
        return AudioConvertStatus.done.rawValue
    }
    // calculate the input buffer
    ioData.pointee.mNumberBuffers = 1
    ioData.pointee.mBuffers = convertInfo.pointee.audioBuffer

    // output the packet descriptions
    if outDataPacketDescription != nil {
        outDataPacketDescription?.pointee = convertInfo.pointee.packDescription
    }

    ioNumberDataPackets.pointee = convertInfo.pointee.numberOfPackets
    convertInfo.pointee.done = true

    return AudioConvertStatus.processed.rawValue
}

// MARK: HardwareCodedClass method

private func getHardwareCodecClassDescription(formatId: UInt32, classDesc: UnsafeMutablePointer<AudioClassDescription>) -> Bool {
    #if os(iOS)
        var size: UInt32 = 0
        let formatIdSize = UInt32(MemoryLayout.size(ofValue: formatId))
        var id = formatId
        if AudioFormatGetPropertyInfo(kAudioFormatProperty_Decoders, formatIdSize, &id, &size) != noErr {
            return false
        }
        let count = min(Int(size) / MemoryLayout<AudioClassDescription>.size, 1024)
        var encoderDescriptions = Array(repeating: AudioClassDescription(), count: count)
        if AudioFormatGetProperty(kAudioFormatProperty_Decoders, formatIdSize, &id, &size, &encoderDescriptions) != noErr {
            return false
        }

        for item in encoderDescriptions where item.mManufacturer == kAppleHardwareAudioCodecManufacturer {
            classDesc.pointee = item
            return true
        }
    #endif
    return false
}
