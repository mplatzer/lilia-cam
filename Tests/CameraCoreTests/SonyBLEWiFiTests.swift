import Foundation
import XCTest
@testable import CameraCore

final class SonyBLEWiFiTests: XCTestCase {
    // All credentials are deliberately synthetic; no recorded values appear here.
    private func frame(_ value: String) -> Data {
        let bytes = Array(value.utf8)
        return Data([UInt8(bytes.count + 2), 0, 0] + bytes)
    }

    func testObservedStatus() {
        XCTAssertTrue(SonyBLEWiFi.isReadyStatus(Data([4, 0, 0, 1, 0])))
        XCTAssertFalse(SonyBLEWiFi.isReadyStatus(Data([4, 0, 0, 0, 0])))
        XCTAssertFalse(SonyBLEWiFi.isReadyStatus(Data()))
    }

    func testObservedCredentialFrameLengths() {
        XCTAssertEqual(SonyBLEWiFi.ssid(frame("DIRECT-TEST:ZV-1A")), "DIRECT-TEST:ZV-1A")
        XCTAssertEqual(SonyBLEWiFi.passphrase(frame("test1234")), "test1234")
    }

    func testEnforcesFrameLengthAndContent() {
        var malformed = frame("test1234")
        malformed[0] = 9
        XCTAssertNil(SonyBLEWiFi.passphrase(malformed))
        XCTAssertNil(SonyBLEWiFi.passphrase(frame("short")))
        XCTAssertNil(SonyBLEWiFi.passphrase(frame("a\u{0000}123456")))
        XCTAssertNil(SonyBLEWiFi.ssid(frame("other-network")))
        XCTAssertNil(SonyBLEWiFi.ssid(frame("DIRECT-" + String(repeating: "x", count: 26))))
    }

    func testUnframedCompatibility() {
        XCTAssertEqual(SonyBLEWiFi.ssid(Data("DIRECT-TEST:ZV-1A".utf8)), "DIRECT-TEST:ZV-1A")
        XCTAssertEqual(SonyBLEWiFi.passphrase(Data("test1234".utf8)), "test1234")
    }
}
