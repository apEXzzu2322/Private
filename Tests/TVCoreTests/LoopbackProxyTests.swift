import Foundation
import Testing
@testable import TVCore

@Test func loopbackAddressesAreRecognized() {
    for text in ["http://127.0.0.1:9978/proxy?do=js", "http://127.1.2.3/x", "http://localhost:9978/a",
                 "https://localhost/a", "http://0.0.0.0:9978/a", "http://[::1]:9978/a"] {
        #expect(LoopbackProxy.isLoopback(URL(string: text)!), "\(text)")
    }
    for text in ["https://example.com/proxy?do=js", "http://127.example.com/proxy", "http://192.168.1.5:8080/a.mp4",
                 "ftp://127.0.0.1/a", "proxy://do=js"] {
        #expect(!LoopbackProxy.isLoopback(URL(string: text)!), "\(text)")
    }
}

@Test func loopbackProxyParametersKeepUnencodedValues() {
    let items = LoopbackProxy.parameters("do=js&url=https://example.com/a?b=1&name=%E4%B8%AD%E6%96%87&flag")
    #expect(items.map(\.name) == ["do", "url", "name", "flag"])
    #expect(items[1].value == "https://example.com/a?b=1")
    #expect(items[2].value == "中文")
    #expect(items[3].value == nil)
}
