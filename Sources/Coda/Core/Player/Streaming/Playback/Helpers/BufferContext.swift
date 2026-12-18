//
//  Created by Dimitrios Chatzieleftheriou on 05/08/2020.
//  Copyright © 2020 Decimal. All rights reserved.
//

import Foundation

/// Ring-buffer bookkeeping. All access is serialized by
/// `AudioRendererContext.lock`; the invariants below are enforced here so a
/// stale writer/reader can never push the ring into a trapping state
/// (`total - used` underflow, `% 0`, out-of-allocation offsets).
final class BufferContext {
    let sizeInBytes: UInt32
    let totalFrameCount: UInt32

    /// Bumped on every reset. A writer that captured the generation before
    /// converting must not commit its frames after a reset (seek/stop/next
    /// track): they belong to the previous stream position.
    private(set) var generation: UInt64 = 0

    var frameStartIndex: UInt32 = 0 {
        didSet {
            if totalFrameCount > 0, frameStartIndex >= totalFrameCount {
                frameStartIndex %= totalFrameCount
            } else if totalFrameCount == 0, frameStartIndex != 0 {
                frameStartIndex = 0
            }
        }
    }
    var frameUsedCount: UInt32 = 0 {
        didSet {
            if frameUsedCount > totalFrameCount {
                frameUsedCount = totalFrameCount
            }
        }
    }

    var end: UInt32 {
        guard totalFrameCount > 0 else { return 0 }
        return (frameStartIndex % totalFrameCount
            + min(frameUsedCount, totalFrameCount)) % totalFrameCount
    }

    var framesFree: UInt32 {
        totalFrameCount - min(frameUsedCount, totalFrameCount)
    }

    init(sizeInBytes: UInt32, totalFrameCount: UInt32) {
        self.sizeInBytes = sizeInBytes
        self.totalFrameCount = totalFrameCount
    }

    func reset() {
        generation &+= 1
        frameStartIndex = 0
        frameUsedCount = 0
    }
}
