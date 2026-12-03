import XCTest
@testable import LifeFootprints

final class LocationContinuityPolicyTests: XCTestCase {
    func testMovingSilenceRecoversButFreshReceiptDoesNot() {
        let policy = LocationContinuityPolicy()
        XCTAssertFalse(policy.needsRecovery(now: 44, state: .moving, lastReceipt: 0, startedAt: 0))
        XCTAssertTrue(policy.needsRecovery(now: 45, state: .moving, lastReceipt: 0, startedAt: 0))
        XCTAssertFalse(policy.needsRecovery(now: 60, state: .moving, lastReceipt: 50, startedAt: 0))
    }

    func testRestartIsARecentActivityAndCooldownIsRespected() {
        let policy = LocationContinuityPolicy()
        XCTAssertFalse(policy.needsRecovery(now: 121, state: .lowPower, lastReceipt: 0, startedAt: 120))
        let short = LocationContinuityPolicy(configuration: .init(movingTimeout: 1, restartCooldown: 30))
        XCTAssertFalse(short.needsRecovery(now: 29, state: .moving, lastReceipt: nil, startedAt: 0))
        XCTAssertTrue(short.needsRecovery(now: 30, state: .moving, lastReceipt: nil, startedAt: 0))
    }

    func testStationaryReceiptsHaveLongerSilenceBudget() {
        let policy = LocationContinuityPolicy()
        XCTAssertFalse(policy.needsRecovery(now: 120, state: .stationary, lastReceipt: 0, startedAt: 0))
        XCTAssertTrue(policy.needsRecovery(now: 300, state: .stationary, lastReceipt: 0, startedAt: 0))
        XCTAssertNil(policy.deadline(state: .moving, lastReceipt: nil, startedAt: nil))
        XCTAssertFalse(policy.needsRecovery(now: .nan, state: .moving, lastReceipt: 0, startedAt: 0))
    }

    func testAcquisitionHasCooldownWithoutPretendingTheReceiverRestarted() {
        let policy = LocationContinuityPolicy()
        XCTAssertEqual(policy.deadline(state: .lowPower, lastReceipt: 0,
            startedAt: 0, lastAcquisition: 120), 210)
        XCTAssertFalse(policy.needsRecovery(now: 121, state: .lowPower,
            lastReceipt: 0, startedAt: 0, lastAcquisition: 120))
        XCTAssertTrue(policy.needsRecovery(now: 210, state: .lowPower,
            lastReceipt: 0, startedAt: 0, lastAcquisition: 120))
        XCTAssertEqual(policy.deadline(state: .lowPower, lastReceipt: 200,
            startedAt: 0, lastAcquisition: 120), 290)
    }
}
