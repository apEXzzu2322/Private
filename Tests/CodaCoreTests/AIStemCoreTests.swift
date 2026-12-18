import Foundation
import Testing
@testable import CodaCore

@Suite("AI stem separation core")
struct AIStemCoreTests {
    @Test func chunkPlannerCoversWholeSongWithOverlap() {
        // 25 s at 44.1 kHz, 10 s windows, 2 s overlap (8 s hop):
        // windows at 0, 8, 16 s; the last is 9 s and reaches the end.
        let planner = AIStemChunkPlanner(totalFrames: 25 * 44_100)
        let windows = planner.windows
        #expect(windows.count == 3)
        #expect(windows[0].start == 0)
        #expect(windows[1].start == 8 * 44_100)
        #expect(windows[2].start == 16 * 44_100)
        #expect(windows[2].start + windows[2].length == 25 * 44_100)
        // Adjacent windows overlap by exactly the overlap length.
        #expect(windows[0].start + windows[0].length - windows[1].start
            == planner.overlapFrames)
    }

    @Test func chunkPlannerHandlesShortAndEmptySongs() {
        #expect(AIStemChunkPlanner(totalFrames: 0).windows.isEmpty)
        let short = AIStemChunkPlanner(totalFrames: 44_100)
        #expect(short.windows.count == 1)
        #expect(short.windows[0].length == 44_100)
    }

    @Test func overlapAddRebuildsConstantSignalExactly() {
        // Every window returns the same constant; crossfades must sum
        // to unity so the rebuilt signal is that constant everywhere,
        // with no dips at window boundaries.
        let planner = AIStemChunkPlanner(totalFrames: 1_000, sampleRate: 100,
                                         windowSeconds: 3, overlapSeconds: 1)
        var accumulator = AIStemOverlapAdd(channels: 2,
                                           overlapFrames: planner.overlapFrames)
        var rebuilt: [[Float]] = [[], []]
        let windows = planner.windows
        for (index, window) in windows.enumerated() {
            let samples = Array(
                repeating: Array(repeating: Float(0.5), count: window.length),
                count: 2)
            let flushed = accumulator.add(
                window: samples, windowStart: window.start,
                isFirst: index == 0, isLast: index == windows.count - 1)
            #expect(flushed != nil)
            if let flushed {
                rebuilt[0] += flushed[0]
                rebuilt[1] += flushed[1]
            }
        }
        #expect(accumulator.flushedFrames == 1_000)
        #expect(rebuilt[0].count == 1_000)
        #expect(rebuilt[0].allSatisfy { abs($0 - 0.5) < 0.0001 })
        #expect(rebuilt[1].allSatisfy { abs($0 - 0.5) < 0.0001 })
    }

    @Test func overlapAddRejectsMisalignedWindows() {
        var accumulator = AIStemOverlapAdd(channels: 2, overlapFrames: 10)
        // Wrong start, wrong channel count and ragged channels all fail
        // loudly instead of splicing audio at the wrong offset.
        #expect(accumulator.add(window: [[1], [1]], windowStart: 5,
                                isFirst: true, isLast: true) == nil)
        #expect(accumulator.add(window: [[1]], windowStart: 0,
                                isFirst: true, isLast: true) == nil)
        #expect(accumulator.add(window: [[1, 2], [1]], windowStart: 0,
                                isFirst: true, isLast: true) == nil)
    }

    @Test func accompanimentIsExactResidual() {
        let original: [[Float]] = [[1, 0.5, -0.25], [0, 2, -1]]
        let vocals: [[Float]] = [[0.25, 0.5, 0.25], [0, 0.5, -0.5]]
        let accompaniment = AIStemMath.accompaniment(original: original, vocals: vocals)
        #expect(accompaniment == [[0.75, 0, -0.5], [0, 1.5, -0.5]])
        // Vocals + accompaniment rebuilds the mixture sample for sample.
        for channel in 0..<2 {
            for frame in 0..<3 {
                #expect(vocals[channel][frame] + accompaniment[channel][frame]
                    == original[channel][frame])
            }
        }
    }

    @Test func mixAppliesGainsAndClamps() {
        let vocals: [[Float]] = [[1, -1, .nan]]
        let accompaniment: [[Float]] = [[1, -1, 0.5]]
        let mixed = AIStemMath.mix(vocals: vocals, accompaniment: accompaniment,
                                   vocalGain: 1, accompanimentGain: 1)
        #expect(mixed == [[1, -1, 0.5]])
        let muted = AIStemMath.mix(vocals: vocals, accompaniment: accompaniment,
                                   vocalGain: 0, accompanimentGain: 0.5)
        #expect(muted == [[0.5, -0.5, 0.25]])
    }

    @Test func gainClampsPercent() {
        #expect(AIStemMath.gain(percent: 0) == 0)
        #expect(AIStemMath.gain(percent: 50) == 0.5)
        #expect(AIStemMath.gain(percent: 100) == 1)
        #expect(AIStemMath.gain(percent: 250) == 1)
        #expect(AIStemMath.gain(percent: -10) == 0)
        #expect(AIStemMath.gain(percent: .nan) == 0)
    }

    @Test func cacheKeyIsPathSafeAndStable() {
        let key = AIStemCacheKey.directoryName(identityKey: "netease-123/abc:def")
        #expect(!key.contains("/"))
        #expect(!key.contains(":"))
        #expect(key == AIStemCacheKey.directoryName(identityKey: "netease-123/abc:def"))
        // Keys that clean to the same string still differ by hash.
        #expect(AIStemCacheKey.directoryName(identityKey: "a/b")
            != AIStemCacheKey.directoryName(identityKey: "a:b"))
    }

    @Test func modelSpecMatchesArchivedManifest() {
        // Same file the archived StemKit/downloader used; drifting from
        // it would break SHA verification against the published asset.
        #expect(AIStemModelSpec.fileName == "mel_roformer_vocals.safetensors")
        #expect(AIStemModelSpec.byteCount == 67_402_202)
        #expect(AIStemModelSpec.sha256.count == 64)
        #expect(AIStemModelSpec.downloadURL.lastPathComponent
            == AIStemModelSpec.fileName)
    }
}
