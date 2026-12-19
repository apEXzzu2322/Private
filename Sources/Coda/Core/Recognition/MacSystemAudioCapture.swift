#if os(macOS)
import AVFoundation
import CoreAudio
import Foundation

/// Captures live macOS system output audio natively via CoreAudio Process Tap (macOS 14.2+),
/// without requiring virtual audio drivers (BlackHole/Loopback) or Screen Recording video.
/// Emits non-interleaved Float32 `AVAudioPCMBuffer` chunks ready for ShazamKit & NetEase AFP.
@available(macOS 14.2, *)
final class MacSystemAudioCapture: @unchecked Sendable {
    enum CaptureError: LocalizedError {
        case createTapFailed(OSStatus)
        case readTapFormatFailed(OSStatus)
        case createAggregateDeviceFailed(OSStatus)
        case createIOProcFailed(OSStatus)
        case startDeviceFailed(OSStatus)
        case unsupportedFormat

        var errorDescription: String? {
            switch self {
            case .createTapFailed(let s):
                return "无法创建系统音频内录通道（状态码 \(s)），请在「系统设置 → 隐私与安全性 → 屏幕与系统音频录制」中允许 Coda 录制系统音频"
            case .readTapFormatFailed(let s):
                return "无法读取系统音频格式（状态码 \(s)）"
            case .createAggregateDeviceFailed(let s):
                return "无法创建临时内录聚合设备（状态码 \(s)）"
            case .createIOProcFailed(let s):
                return "无法绑定系统音频采集回调（状态码 \(s)）"
            case .startDeviceFailed(let s):
                return "启动系统音频采集失败（状态码 \(s)），请检查系统音频录制权限"
            case .unsupportedFormat:
                return "当前系统输出音频格式暂不支持内录识别"
            }
        }
    }

    private let ioQueue = DispatchQueue(label: "wow.caicai.coda.sys-audio-tap", qos: .userInitiated)
    private var tapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var aggregateDeviceID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
    private var ioProcID: AudioDeviceIOProcID?
    private var isRunning = false

    deinit {
        stop()
    }

    func start(onBuffer: @escaping @Sendable (AVAudioPCMBuffer) -> Void) throws {
        stop()

        let tapUUID = UUID()
        let desc = CATapDescription(stereoGlobalTapButExcludeProcesses: [])
        desc.uuid = tapUUID
        desc.name = "Coda System Audio Recognition"
        desc.isPrivate = true
        desc.muteBehavior = .unmuted

        var createdTapID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let tapStatus = AudioHardwareCreateProcessTap(desc, &createdTapID)
        guard tapStatus == noErr, createdTapID != AudioObjectID(kAudioObjectUnknown) else {
            throw CaptureError.createTapFailed(tapStatus)
        }
        tapID = createdTapID

        // Query the tap's actual audio stream format.
        var streamDesc = AudioStreamBasicDescription()
        var descSize = UInt32(MemoryLayout<AudioStreamBasicDescription>.size)
        var formatAddress = AudioObjectPropertyAddress(
            mSelector: kAudioTapPropertyFormat,
            mScope: kAudioObjectPropertyScopeGlobal,
            mElement: kAudioObjectPropertyElementMain
        )
        let fmtStatus = AudioObjectGetPropertyData(tapID, &formatAddress, 0, nil, &descSize, &streamDesc)
        guard fmtStatus == noErr, streamDesc.mSampleRate > 0, streamDesc.mChannelsPerFrame > 0 else {
            stop()
            throw CaptureError.readTapFormatFailed(fmtStatus)
        }

        let channels = max(1, min(Int(streamDesc.mChannelsPerFrame), 2))
        let isNonInterleaved = (streamDesc.mFormatFlags & kAudioFormatFlagIsNonInterleaved) != 0
        guard let outputFormat = AVAudioFormat(
            commonFormat: .pcmFormatFloat32,
            sampleRate: streamDesc.mSampleRate,
            channels: AVAudioChannelCount(channels),
            interleaved: false
        ) else {
            stop()
            throw CaptureError.unsupportedFormat
        }

        // Create a private aggregate device that reads strictly from our process tap.
        let aggregateUID = "wow.caicai.coda.tap.agg.\(UUID().uuidString)"
        let aggregateDesc: [String: Any] = [
            kAudioAggregateDeviceNameKey as String: "Coda System Audio Tap",
            kAudioAggregateDeviceUIDKey as String: aggregateUID,
            kAudioAggregateDeviceIsPrivateKey as String: true,
            kAudioAggregateDeviceIsStackedKey as String: false,
            kAudioAggregateDeviceTapAutoStartKey as String: true,
            kAudioAggregateDeviceTapListKey as String: [
                [
                    kAudioSubTapUIDKey as String: tapUUID.uuidString,
                    kAudioSubTapDriftCompensationKey as String: true
                ]
            ]
        ]

        var aggID: AudioObjectID = AudioObjectID(kAudioObjectUnknown)
        let aggStatus = AudioHardwareCreateAggregateDevice(aggregateDesc as CFDictionary, &aggID)
        guard aggStatus == noErr, aggID != AudioObjectID(kAudioObjectUnknown) else {
            stop()
            throw CaptureError.createAggregateDeviceFailed(aggStatus)
        }
        aggregateDeviceID = aggID

        let bytesPerFrame = max(1, Int(streamDesc.mBytesPerFrame))
        let sourceChannelCount = max(1, Int(streamDesc.mChannelsPerFrame))

        var procID: AudioDeviceIOProcID?
        let procStatus = AudioDeviceCreateIOProcIDWithBlock(&procID, aggregateDeviceID, ioQueue) { _, inInputData, _, _, _ in
            let bufferList = UnsafeMutableAudioBufferListPointer(UnsafeMutablePointer(mutating: inInputData))
            guard !bufferList.isEmpty else { return }

            let firstBuf = bufferList[0]
            guard firstBuf.mData != nil, firstBuf.mDataByteSize > 0 else { return }

            let frameCount: Int
            if isNonInterleaved {
                frameCount = Int(firstBuf.mDataByteSize) / MemoryLayout<Float>.size
            } else {
                frameCount = Int(firstBuf.mDataByteSize) / max(bytesPerFrame, sourceChannelCount * MemoryLayout<Float>.size)
            }
            guard frameCount > 0,
                  let pcm = AVAudioPCMBuffer(pcmFormat: outputFormat, frameCapacity: AVAudioFrameCount(frameCount)),
                  let dstChannels = pcm.floatChannelData else { return }
            pcm.frameLength = AVAudioFrameCount(frameCount)

            if isNonInterleaved {
                for ch in 0..<channels {
                    let srcIdx = min(ch, bufferList.count - 1)
                    if let srcPtr = bufferList[srcIdx].mData?.assumingMemoryBound(to: Float.self) {
                        memcpy(dstChannels[ch], srcPtr, frameCount * MemoryLayout<Float>.size)
                    }
                }
            } else if let interleavedPtr = firstBuf.mData?.assumingMemoryBound(to: Float.self) {
                for ch in 0..<channels {
                    let dst = dstChannels[ch]
                    let srcOffset = min(ch, sourceChannelCount - 1)
                    for frame in 0..<frameCount {
                        dst[frame] = interleavedPtr[frame * sourceChannelCount + srcOffset]
                    }
                }
            }

            onBuffer(pcm)
        }

        guard procStatus == noErr, let procID else {
            stop()
            throw CaptureError.createIOProcFailed(procStatus)
        }
        ioProcID = procID

        let startStatus = AudioDeviceStart(aggregateDeviceID, procID)
        guard startStatus == noErr else {
            stop()
            throw CaptureError.startDeviceFailed(startStatus)
        }
        isRunning = true
    }

    func stop() {
        if isRunning, let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceStop(aggregateDeviceID, procID)
        }
        isRunning = false

        if let procID = ioProcID, aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioDeviceDestroyIOProcID(aggregateDeviceID, procID)
        }
        ioProcID = nil

        if aggregateDeviceID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyAggregateDevice(aggregateDeviceID)
            aggregateDeviceID = AudioObjectID(kAudioObjectUnknown)
        }

        if tapID != AudioObjectID(kAudioObjectUnknown) {
            AudioHardwareDestroyProcessTap(tapID)
            tapID = AudioObjectID(kAudioObjectUnknown)
        }
    }
}
#endif
