import Foundation
import Testing
@testable import CodaCore

/// Plugin/script/file data is external input: pathological values must
/// degrade, never trap a numeric conversion or overflow the stack.
struct ExternalInputHardeningTests {
    @Test func hugeJSONNumbersDoNotTrap() {
        #expect(JSONValue.number(1e30).int == nil)
        #expect(JSONValue.number(.infinity).int == nil)
        #expect(JSONValue.number(.nan).int == nil)
        #expect(JSONValue.string("1e30").int == nil)
        #expect(JSONValue.number(1e30).string == String(1e30))
        #expect(JSONValue.number(42).int == 42)
        #expect(JSONValue.number(42).string == "42")
    }

    @Test func deeplyNestedJSONIsRejected() {
        var value: Any = "leaf"
        for _ in 0..<200 { value = [value] }
        #expect(JSONValue(any: value) == nil)
        var shallow: Any = "leaf"
        for _ in 0..<10 { shallow = [shallow] }
        #expect(JSONValue(any: shallow) != nil)
    }

    @Test func pluginDurationsAreClamped() {
        #expect(PluginModels.durationSeconds(nil) == 0)
        #expect(PluginModels.durationSeconds(.nan) == 0)
        #expect(PluginModels.durationSeconds(-5_000) == 0)
        #expect(PluginModels.durationSeconds(180_000) == 180)
        #expect(PluginModels.durationSeconds(1e30) == 604_800)
    }

    @Test func extendedBoxSizeDoesNotTrap() {
        // ftyp box claiming a 64-bit size of UInt64.max.
        var bytes = Data([0, 0, 0, 1])
        bytes.append(Data("ftyp".utf8))
        bytes.append(Data(repeating: 0xff, count: 8))
        #expect(QishuiAudio.headerLength(bytes) == nil)
        #expect(QishuiAudio.parseStreamHeader(from: bytes) == nil)
    }

    @Test func byteBufferOverwritePastRemainingSpace() {
        var buffer = ByteBuffer(data: Data([1, 2, 3, 4]))
        buffer.offset = 3
        buffer.writeBytes(Data([9, 9, 9]))
        #expect([UInt8](buffer.storage) == [1, 2, 3, 9, 9, 9])
        buffer.offset = 100
        buffer.writeBytes(Data([7]))
        #expect(buffer.storage.last == 7)
    }

    @Test func deeplyNestedTTMLIsRejected() {
        let open = String(repeating: "<div>", count: 200)
        let close = String(repeating: "</div>", count: 200)
        #expect(TTMLDocument.parse("<tt><body>\(open)text\(close)</body></tt>") == nil)
    }
}
