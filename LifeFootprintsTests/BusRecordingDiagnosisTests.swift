import XCTest
import CoreLocation
import SwiftData
@testable import LifeFootprints

@MainActor private final class BusManager: LocationManaging {
 weak var delegate: CLLocationManagerDelegate?
 var authorizationStatus: CLAuthorizationStatus = .authorizedAlways
 var accuracyAuthorization: CLAccuracyAuthorization = .fullAccuracy
 var locationServicesAvailable = true
 var desiredAccuracy: CLLocationAccuracy = 0
 var distanceFilter: CLLocationDistance = 0
 var activityType: CLActivityType = .other
 var pausesLocationUpdatesAutomatically = true
 var allowsBackgroundLocationUpdates = false
 var showsBackgroundLocationIndicator = false
 func startUpdatingLocation() {}
 func stopUpdatingLocation() {}
 func startMonitoringVisits() {}
 func stopMonitoringVisits() {}
 func startMonitoringSignificantLocationChanges() {}
 func stopMonitoringSignificantLocationChanges() {}
 func requestWhenInUseAuthorization() {}
 func requestAlwaysAuthorization() {}
}

@MainActor final class BusRecordingDiagnosisTests: XCTestCase {
 private func replay(movingAccuracy: Double, cadence: Int = 5, walkingDeparture: Bool = false) async throws -> (Int, Int, Int) {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bus-diagnosis-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let journal = try LocationJournal(url: directory.appendingPathComponent("recording.sqlite"))
  let store = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
  let writer = TrackPointBatchWriter(); writer.configure(container: store)
  let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
  let suite = "bus-test-" + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defaults.set(true, forKey: "bgFootprints")
  defer { defaults.removePersistentDomain(forName: suite) }
  let manager = BusManager()
  let service = LocationService(manager: manager, defaults: defaults, writer: writer,
   appIsActive: false, recording: engine)
  service.start()
  XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
  XCTAssertFalse(manager.pausesLocationUpdatesAutomatically)
  let start = Date().addingTimeInterval(-550)
  var locations: [CLLocation] = [], moving = Set<Date>()
  if walkingDeparture {
   for index in 0..<24 {
    let north = index <= 15 ? 0 : Double(index - 15) * 5
    let time = start.addingTimeInterval(Double(index) * 5)
    if index > 15 { moving.insert(time) }
    locations.append(CLLocation(coordinate: .init(latitude: 31 + north / 111000, longitude: 121),
     altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 0,
     speed: index <= 15 ? 0 : 1, timestamp: time))
   }
  }
  var north = 0.0, east = 0.0
  for second in 0...540 where !walkingDeparture {
   let phase = second % 180
   let speed = phase < 30 || phase >= 170 ? 0 : phase < 40 ? Double(phase - 30) * 2 : phase < 160 ? 20 : Double(170 - phase) * 2
   if (second / 180) % 2 == 0 { east += speed } else { north += speed }
   guard second % cadence == 0 else { continue }
   let time = start.addingTimeInterval(Double(second))
   if speed > 0 { moving.insert(time) }
   locations.append(CLLocation(coordinate: .init(latitude: 31 + north / 111000,
    longitude: 121 + east / (111000 * cos(31 * .pi / 180))), altitude: 0,
    horizontalAccuracy: speed > 0 ? movingAccuracy : 5, verticalAccuracy: 5,
    course: -1, speed: speed, timestamp: time))
  }
  // A delayed native batch follows the real service -> journal -> outbox -> SwiftData path.
  service.locationManager(CLLocationManager(), didUpdateLocations: locations)
  try await engine.recover(); engine.flush(); try await engine.recover()
  let deadline = ContinuousClock.now + .seconds(5)
  while try !journal.pendingDrafts().isEmpty, ContinuousClock.now < deadline {
   try await Task.sleep(for: .milliseconds(10))
  }
  XCTAssertTrue(try journal.pendingDrafts().isEmpty)
  let raw = try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 2000)
  XCTAssertEqual(raw.count, locations.count, "Every received moving fix must reach the journal before filtering")
  let snapshots = try FootprintReadProjection.load(container: store).snapshots
  let movingSaved = snapshots.filter { moving.contains($0.t) }.count
  if walkingDeparture {
   XCTAssertEqual(manager.distanceFilter, kCLDistanceFilterNone)
   XCTAssertEqual(Set(snapshots.filter { moving.contains($0.t) }.compactMap(\.segmentID)).count, 1,
    "The journal and SwiftData must retain one measured departure segment")
  }
  let routes = MapScreen.makeRoutes(from: snapshots, workout: false, presentationSystem: .wgs84,
   usesPersistentLODCache: false, matchedSegments: [:], includes: { _ in true }).routes
  service.disableBackgroundLocation()
  try await engine.recover()
  await writer.discardPendingAndWait()
  return (moving.count, movingSaved, routes.count)
 }

 func testSlowWalkingDepartureSurvivesJournalAndModelMaterialization() async throws {
  let (input, saved, routes) = try await replay(movingAccuracy: 5, walkingDeparture: true)
  XCTAssertEqual(input, 8)
  XCTAssertEqual(saved, input)
  XCTAssertEqual(routes, 1)
 }

 private func verifyBatchReceipt(count: Int, interval: Double = 1) async throws {
  let directory = FileManager.default.temporaryDirectory.appendingPathComponent("bus-batch-" + UUID().uuidString)
  defer { try? FileManager.default.removeItem(at: directory) }
  let journal = try LocationJournal(url: directory.appendingPathComponent("recording.sqlite"))
  let store = try ModelContainer(for: FootprintPoint.self, configurations: ModelConfiguration(isStoredInMemoryOnly: true))
  let writer = TrackPointBatchWriter(); writer.configure(container: store)
  let engine = RecordingRecoveryCoordinator(writer: writer) { try LocationJournal(url: journal.url) }
  let suite = "bus-batch-" + UUID().uuidString
  let defaults = UserDefaults(suiteName: suite)!
  defaults.set(true, forKey: "bgFootprints")
  defer { defaults.removePersistentDomain(forName: suite) }
  let service = LocationService(manager: BusManager(), defaults: defaults, writer: writer,
   appIsActive: false, recording: engine)
  service.start()
  let start = Date().addingTimeInterval(-300)
  let moving = (0..<count).map { index in
   CLLocation(coordinate: .init(latitude: 31, longitude: 121 + Double(index) * interval * 20 / 95000),
    altitude: 0, horizontalAccuracy: 5, verticalAccuracy: 5, course: 90, speed: 20,
    timestamp: start.addingTimeInterval(Double(index) * interval))
  }
  service.locationManager(CLLocationManager(), didUpdateLocations: moving)
  try await engine.recover(); engine.flush(); try await engine.recover()
  // A later small stop callback is accepted even though the moving batch was lost.
  let stop = CLLocation(coordinate: .init(latitude: moving.last!.coordinate.latitude,
   longitude: moving.last!.coordinate.longitude + 20 / 95000), altitude: 0,
   horizontalAccuracy: 5, verticalAccuracy: 5, timestamp: Date())
  service.locationManager(CLLocationManager(), didUpdateLocations: [stop])
  try await engine.recover(); engine.flush(); try await engine.recover()
  let deadline = ContinuousClock.now + .seconds(5)
  while try !journal.pendingDrafts().isEmpty, ContinuousClock.now < deadline {
   try await Task.sleep(for: .milliseconds(10))
  }
  let raw = try journal.pendingRaw(after: 0, epoch: journal.state().epoch, limit: 2000)
  let points = try FootprintReadProjection.load(container: store).snapshots
  let savedMoving = points.filter { $0.t < stop.timestamp }.count
  XCTAssertTrue(points.contains { $0.t == stop.timestamp }, "The small stop callback is saved")
  XCTAssertEqual(raw.count, count + 1, "Every received location must reach the journal")
  XCTAssertEqual(savedMoving, count, "The moving batch must not disappear while the later stop survives")
  service.disableBackgroundLocation(); try await engine.recover()
  await writer.discardPendingAndWait()
 }

 func testExactly256MovingFixesAndLaterStopAreAllPreserved() async throws {
  try await verifyBatchReceipt(count: 256)
 }
 func test257MovingFixesMustNotDisappearWhileLaterStopSurvives() async throws {
  try await verifyBatchReceipt(count: 257)
 }

 func test1024MovingFixesAndLaterStopArePreserved() async throws {
  try await verifyBatchReceipt(count: 1024, interval: 0.2)
 }

 func testBackgroundBusMovingFixesReachStorageAndMapRoutes() async throws {
  let (input, saved, routes) = try await replay(movingAccuracy: 20)
  XCTAssertEqual(saved, input)
  XCTAssertGreaterThan(routes, 0)
 }
 func testDegradedBusFixesAreSavedButDoNotCreateTrustedRoutes() async throws {
  let (input, saved, routes) = try await replay(movingAccuracy: 80)
  XCTAssertEqual(saved, input)
  XCTAssertEqual(routes, 0)
 }
 func testPoorMovingAccuracyCanLeaveOnlyStopsAfterQualityFiltering() async throws {
  let (input, saved, routes) = try await replay(movingAccuracy: 120)
  XCTAssertGreaterThan(input, 0)
  XCTAssertEqual(saved, 0)
  XCTAssertEqual(routes, 0)
 }
}
