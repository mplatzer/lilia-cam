import Foundation
import XCTest
@testable import CameraCore

final class SonyCompatibilityTests: XCTestCase {
    func testKnownModelsAreNotAllVerified() {
        XCTAssertTrue(SonyCompatibility.isVerified("Sony ZV-1A"))
        XCTAssertTrue(SonyCompatibility.isKnownCandidate("RX100M7"))
        XCTAssertFalse(SonyCompatibility.isVerified("RX100M7"))
        XCTAssertFalse(SonyCompatibility.isKnownCandidate("ZV-E10M2"))
        XCTAssertFalse(SonyCompatibility.isKnownCandidate("not a ZV-1A"))
    }

    func testDiscoveryAndSSID() {
        XCTAssertTrue(SonyCompatibility.isDiscoveryCandidate(name: "Unknown", manufacturer: Data([0x2d, 0x01, 0x03, 0x00]), advertisesCC00: false))
        XCTAssertTrue(SonyCompatibility.isDiscoveryCandidate(name: "", manufacturer: Data(), advertisesCC00: true))
        XCTAssertFalse(SonyCompatibility.isDiscoveryCandidate(name: "Headphones", manufacturer: Data(), advertisesCC00: false))
        XCTAssertEqual(SonyCompatibility.modelFromSSID("DIRECT-demo:RX100M7"), "DSC-RX100M7")
        XCTAssertNil(SonyCompatibility.modelFromSSID("DIRECT-demo:Random"))
    }

    func testLedgerMigrationIsScopedAndOneTime() throws {
        let suite = "CameraCoreTests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = UUID(), second = UUID()
        let ledger = CameraLedger(defaults: defaults)
        defaults.set(first.uuidString, forKey: CameraLedger.previousCamera)
        defaults.set(["photo-one"], forKey: CameraLedger.previousLedger)
        ledger.migrateLegacyIfNeeded()
        XCTAssertEqual(ledger.load(first), ["photo-one"])
        XCTAssertTrue(ledger.load(second).isEmpty)
        ledger.save(["video-two"], for: second)
        defaults.set(second.uuidString, forKey: CameraLedger.previousCamera)
        ledger.migrateLegacyIfNeeded()
        XCTAssertEqual(ledger.load(second), ["video-two"])
        XCTAssertEqual(ledger.load(first), ["photo-one"])
    }

    func testProgress() {
        let value = VideoTransferProgress(received: 25, expected: 100, elapsed: 5)
        XCTAssertEqual(value.fraction, 0.25)
        XCTAssertEqual(value.remainingSeconds, 15)
        XCTAssertNil(VideoTransferProgress(received: 25, expected: -1, elapsed: 5).fraction)
        XCTAssertNil(VideoTransferProgress(received: 25, expected: 100, elapsed: 1).remainingSeconds)
        XCTAssertEqual(VideoTransferProgress(received: 120, expected: 100, elapsed: 5).fraction, 1)
    }
}
