import XCTest
@testable import LifeFootprints

final class RecordedActivityPlannerTests: XCTestCase {
    func testInferredWalkingToVehicleChangeStartsAnotherActivity() {
        let base = Date(timeIntervalSince1970: 1_795_000_000)
        let samples = (0..<6).map { index in
            TrajectorySample(id: "mode-\(index)", source: .coreLocation,
                sessionID: "auto", segmentID: index < 3 ? "walk" : "vehicle",
                latitude: 22.68, longitude: 113.99 + Double(index) * 0.0002,
                timestamp: base.addingTimeInterval(Double(index) * 15),
                horizontalAccuracy: 5, speed: index < 3 ? 1.4 : 12)
        }
        let plan = RecordedActivityPlanner.plan(trajectories: TrajectoryBuilder.build(samples: samples))
        XCTAssertEqual(plan.activities.count, 2)
        XCTAssertEqual(plan.activities.map(\.activityType), ["walking", "vehicle"])
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .activityChanged)
        XCTAssertTrue(plan.roadBridges.isEmpty)
    }
    func testOneWalkSurvivesLocationRestartAndRequestsShortRoadBridge() {
        let samples = [
            sample("a", seconds: 0, longitude: 113.9900,
                   session: "before-restart", segment: "first"),
            sample("b", seconds: 15, longitude: 113.9902,
                   session: "before-restart", segment: "first"),
            sample("c", seconds: 65, longitude: 113.9909,
                   session: "after-restart", segment: "second"),
            sample("d", seconds: 80, longitude: 113.9911,
                   session: "after-restart", segment: "second"),
        ]

        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: samples))

        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertEqual(plan.activities[0].segmentIDs.count, 2)
        XCTAssertEqual(plan.roadBridges.count, 1)
        XCTAssertEqual(plan.roadBridges[0].from.id, "b")
        XCTAssertEqual(plan.roadBridges[0].to.id, "c")
        XCTAssertEqual(plan.boundaryDecisions[0].reason, .shortRoadGap)
    }

    func testStopRemainsInActivityWithoutInventingTravel() {
        let samples = [
            sample("a", seconds: 0, longitude: 113.9900,
                   session: "s", segment: "one"),
            sample("b", seconds: 300, longitude: 113.99002,
                   session: "s", segment: "two"),
        ]

        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: samples))

        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions[0].reason, .nearbyStop)
    }

    func testDifferentOutingsAndTeleportAreNotBridged() {
        let samples = [
            sample("a", seconds: 0, longitude: 113.9900,
                   session: "s1", segment: "one"),
            sample("b", seconds: 60, longitude: 114.0300,
                   session: "s2", segment: "teleport"),
            sample("c", seconds: 4_000, longitude: 114.0301,
                   session: "s3", segment: "later"),
        ]

        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: samples))

        XCTAssertEqual(plan.activities.count, 3)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions.map(\.continuesActivity),
                       [false, false])
    }

    func testSuppressedEndpointCannotCreateVisibleBridge() {
        let samples = [
            sample("a", seconds: 0, longitude: 113.9900,
                   session: "s", segment: "one"),
            sample("b", seconds: 60, longitude: 113.9907,
                   session: "s", segment: "two"),
        ]

        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: samples),
            visiblePointIDs: ["a"])

        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertTrue(plan.roadBridges.isEmpty)
    }

    func testCyclingCanBridgeLongerShortGapThanWalking() {
        let walking = [
            sample("walk-a", seconds: 0, longitude: 113.9900,
                   session: "walk1", segment: "walk1", activity: "walking"),
            sample("walk-b", seconds: 60, longitude: 113.99245,
                   session: "walk2", segment: "walk2", activity: "walking"),
        ]
        let cycling = [
            sample("cycle-a", seconds: 0, longitude: 113.9900,
                   session: "cycle1", segment: "cycle1", activity: "cycling"),
            sample("cycle-b", seconds: 60, longitude: 113.99245,
                   session: "cycle2", segment: "cycle2", activity: "cycling"),
        ]

        let walkPlan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: walking))
        let cyclePlan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: cycling))

        XCTAssertEqual(walkPlan.activities.count, 1)
        XCTAssertTrue(walkPlan.roadBridges.isEmpty)
        XCTAssertEqual(walkPlan.boundaryDecisions[0].reason, .uncertainPath)
        XCTAssertEqual(cyclePlan.activities.count, 1)
        XCTAssertEqual(cyclePlan.roadBridges.count, 1)
    }

    func testExplicitModeChangeStartsAnotherActivity() {
        let samples = [
            sample("walk", seconds: 0, longitude: 113.9900,
                   session: "walk", segment: "walk", activity: "walking"),
            sample("cycle", seconds: 50, longitude: 113.9903,
                   session: "cycle", segment: "cycle", activity: "cycling"),
        ]

        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: samples))

        XCTAssertEqual(plan.activities.count, 2)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .activityChanged)
    }

    func testLargeRadiusVehicleTurnAfterSlowApproachRemainsOneActivity() {
        let before = (-2...0).map {
            turnSample("slow-\($0)", seconds: Double($0) * 10,
                       x: 600, y: Double($0) * 15, segment: "slow", speed: 1.5)
        }
        let turn = (0..<6).map { index in
            let seconds = 45.0 + Double(index) * 5
            let angle = seconds * 12 / 600
            return turnSample("curve-\(index)", seconds: seconds,
                              x: 600 * cos(angle), y: 600 * sin(angle),
                              segment: "curve", speed: 12)
        }
        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: before + turn))

        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertEqual(plan.activities.first?.segmentIDs.count, 2)
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .shortRoadGap)
        XCTAssertEqual(plan.roadBridges.count, 1)
        XCTAssertEqual(plan.roadBridges.first?.activityType, "vehicle")
    }

    func testUnclassifiedFastBusWithConsistentLocalGeometryRemainsOneActivity() {
        let before = turnSample("start", seconds: 0, x: 0, y: 0,
                                segment: "first", speed: nil)
        let moving = (0..<5).map { index in
            turnSample("moving-\(index)", seconds: 40 + Double(index) * 5,
                       x: 1_200 + Double(index) * 150, y: 0,
                       segment: "moving", speed: nil)
        }
        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: [before] + moving))

        XCTAssertEqual(plan.activities.count, 1)
        XCTAssertEqual(plan.activities.first?.segmentIDs.count, 2)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .uncertainPath)
    }

    func testOneHighSpeedFixCannotReclassifyWalkingAndMergeJump() {
        let before = (-2...0).map {
            turnSample("walk-\($0)", seconds: Double($0) * 10,
                       x: Double($0) * 15, y: 0, segment: "walk", speed: 1.5)
        }
        let jump = turnSample("jump", seconds: 40, x: 900, y: 0,
                              segment: "jump", speed: 30)
        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: before + [jump]))

        XCTAssertEqual(plan.activities.count, 2)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .implausibleMovement)
    }

    func testOneIncorrectSpeedAmongWalkingFixesDoesNotPromoteVehicleMode() {
        let before = (-2...0).map {
            turnSample("walk-\($0)", seconds: Double($0) * 10,
                       x: Double($0) * 15, y: 0, segment: "walk", speed: 1.5)
        }
        let after = (0..<3).map { index in
            turnSample("after-\(index)", seconds: 40 + Double(index) * 5,
                       x: 900 + Double(index) * 7.5, y: 0, segment: "after",
                       speed: index == 0 ? 15 : 1.5)
        }
        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: before + after))

        XCTAssertEqual(plan.activities.count, 2)
        XCTAssertTrue(plan.roadBridges.isEmpty)
        XCTAssertEqual(plan.boundaryDecisions.first?.reason, .implausibleMovement)
    }

    func testVehicleEvidenceDoesNotMergeLongPauseOrExtremeJump() {
        let before = (-2...0).map {
            turnSample("before-\($0)", seconds: Double($0) * 10,
                       x: Double($0) * 120, y: 0, segment: "before", speed: 12)
        }
        for (gap, distance, expectedReason) in [
            (601.0, 1_000.0, ActivityBoundaryReason.longPause),
            (40.0, 3_000.0, ActivityBoundaryReason.implausibleMovement),
        ] {
            let after = (0..<4).map { index in
                turnSample("after-\(index)", seconds: gap + Double(index) * 5,
                           x: distance + Double(index) * 60, y: 0,
                           segment: "after", speed: 12)
            }
            let plan = RecordedActivityPlanner.plan(
                trajectories: TrajectoryBuilder.build(samples: before + after))
            XCTAssertEqual(plan.activities.count, 2)
            XCTAssertTrue(plan.roadBridges.isEmpty)
            XCTAssertEqual(plan.boundaryDecisions.first?.reason, expectedReason)
        }
    }

    func testExplicitWalkingIsNotOverriddenByIncomingVehicleSpeeds() {
        let before = (-2...0).map {
            turnSample("walk-\($0)", seconds: Double($0) * 10,
                       x: Double($0) * 15, y: 0, segment: "walk", speed: 1.5,
                       activity: "walking")
        }
        let moving = (0..<4).map { index in
            turnSample("fast-\(index)", seconds: 40 + Double(index) * 5,
                       x: 900 + Double(index) * 150, y: 0,
                       segment: "moving", speed: 30)
        }
        let plan = RecordedActivityPlanner.plan(
            trajectories: TrajectoryBuilder.build(samples: before + moving))

        XCTAssertEqual(plan.activities.count, 2)
        XCTAssertTrue(plan.roadBridges.isEmpty)
    }

    private func turnSample(_ id: String, seconds: Double, x: Double, y: Double,
                            segment: String, speed: Double?,
                            activity: String? = nil) -> TrajectorySample {
        TrajectorySample(
            id: id, source: .coreLocation, sessionID: "synthetic-turn",
            segmentID: segment, activityType: activity,
            latitude: 22.68 + y / 111_195,
            longitude: 113.99 + x / (111_195 * cos(22.68 * .pi / 180)),
            timestamp: Date(timeIntervalSince1970: 1_795_000_000 + seconds),
            horizontalAccuracy: 5, speed: speed)
    }

    private func sample(_ id: String, seconds: TimeInterval, longitude: Double,
                        session: String, segment: String,
                        activity: String? = nil) -> TrajectorySample {
        TrajectorySample(
            id: id, source: .coreLocation, sessionID: session,
            segmentID: segment, activityType: activity,
            latitude: 22.68, longitude: longitude,
            timestamp: Date(timeIntervalSince1970: 1_795_000_000 + seconds),
            horizontalAccuracy: 5, speed: 1.5)
    }
}
