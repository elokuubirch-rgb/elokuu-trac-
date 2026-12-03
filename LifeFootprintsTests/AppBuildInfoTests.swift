import XCTest
@testable import LifeFootprints

final class AppBuildInfoTests: XCTestCase {
    private func data(build: String = "2", hash: String = String(repeating: "a", count: 64)) throws -> Data {
        try JSONEncoder().encode(AppBuildManifest(formatVersion: 1, releaseID: "trace-0002",
            marketingVersion: "1.0", buildNumber: build, displayName: "记录恢复版",
            sourceVariant: "recovery", sourceSHA256: hash, gitCommit: String(repeating: "b", count: 40),
            builtAt: "2026-10-13T08:00:00+00:00", configuration: "Debug", deliveryStatus: "requiresIntegration"))
    }
    func testLegacyVersionAloneIsNotClaimedAsIdentified() {
        let info = AppBuildInfo(version: "1.0", build: "1", data: nil)
        XCTAssertEqual(info.state, .unmarked)
        XCTAssertNil(info.manifest)
        XCTAssertEqual(info.versionText, "1.0 (1)")
    }
    func testMatchingIdentityIncludesSourceAndBuildTime() throws {
        let info = AppBuildInfo(version: "1.0", build: "2", data: try data())
        XCTAssertEqual(info.state, .identified)
        XCTAssertEqual(info.manifest?.sourceVariant, "recovery")
        XCTAssertNotNil(info.builtAt)
    }
    func testMismatchedOrCorruptIdentityDoesNotDisplayUnverifiedSource() throws {
        for value in [try data(build: "1"), try data(hash: "bad"), Data("invalid".utf8)] {
            let info = AppBuildInfo(version: "1.0", build: "2", data: value)
            XCTAssertEqual(info.state, .invalid)
            XCTAssertNil(info.manifest)
        }
    }
}
