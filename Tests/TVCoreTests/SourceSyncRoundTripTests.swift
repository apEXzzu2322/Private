import Foundation
import Testing
@testable import TVCore

@Test func differentValuesStampedAlikeSettleOnOne() {
    let stamp = Date(timeIntervalSince1970: 1_800_000_000)
    var phone = CloudSyncLedger<String>(), mac = CloudSyncLedger<String>()
    phone.records["a"] = CloudSyncRecord(value: "一", stamp: stamp)
    mac.records["a"] = CloudSyncRecord(value: "二", stamp: stamp)
    let before = phone
    phone.merge(mac)
    mac.merge(before)
    #expect(phone == mac)
    // Settled: neither has anything new for the other, so neither sends again.
    let phoneTook = phone.merge(mac), macTook = mac.merge(phone)
    #expect(!phoneTook && !macTook)
}
