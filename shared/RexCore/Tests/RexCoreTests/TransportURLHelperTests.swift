import Foundation
import XCTest

@testable import RexCore

/// 2026-12-10: the iOS "Host unreachable" banner read "Cannot reach 127.0.0.1", leaving out the
/// one part of the address that was wrong.
final class TransportURLHelperTests: XCTestCase {
    func testHostAndPortNamesThePortWhenTheURLHasOne() {
        let local = TransportURLHelper.normalizedBaseURL("127.0.0.1:7460")
        let tailnet = TransportURLHelper.normalizedBaseURL("https://my-mac.example.ts.net:8443/")

        XCTAssertEqual(TransportURLHelper.hostAndPort(of: local), "127.0.0.1:7460")
        XCTAssertEqual(TransportURLHelper.hostAndPort(of: tailnet), "my-mac.example.ts.net:8443")
    }

    func testHostAndPortIsJustTheHostOnADefaultPort() {
        let hosted = TransportURLHelper.normalizedBaseURL("https://bridge.example.com")

        XCTAssertEqual(TransportURLHelper.hostAndPort(of: hosted), "bridge.example.com")
    }
}
