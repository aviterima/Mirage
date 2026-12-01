import Foundation
import XCTest
import MirageCore
@testable import Mirage

private actor FixtureDeviceOutput: LocationOutput {
    enum Operation: String { case connect, send, clear }
    nonisolated let capabilities = LocationOutputCapabilities(name: "Test device fixture", mode: .device)
    private let blockedOperation: Operation?
    private let failSends: Bool
    private let onFirstSend: (@Sendable () -> Void)?
    private let onBlocked: (@Sendable () -> Void)?
    private var gate: CheckedContinuation<Void, Never>?
    private var released = false
    private var sentOnce = false
    private var events: [String] = []

    init(block: Operation? = nil, failSends: Bool = false, onBlocked: (@Sendable () -> Void)? = nil,
         onFirstSend: (@Sendable () -> Void)? = nil) {
        self.failSends = failSends
        self.blockedOperation = block
        self.onBlocked = onBlocked
        self.onFirstSend = onFirstSend
    }

    func connect() async throws { await perform(.connect) }
    func send(_ coordinate: Coordinate) async throws {
        await perform(.send)
        if failSends { throw PlaybackError.invalidTransition }
    }
    func clear() async throws { await perform(.clear) }
    func log() -> [String] { events }
    func release() { released = true; gate?.resume(); gate = nil }

    private func perform(_ operation: Operation) async {
        events.append("\(operation.rawValue).begin")
        if operation == .send && !sentOnce { sentOnce = true; onFirstSend?() }
        if operation == blockedOperation && !released {
            await withCheckedContinuation { continuation in
                gate = continuation
                onBlocked?()
            }
        }
        events.append("\(operation.rawValue).end")
    }
}

private final class FixtureObservationClock: @unchecked Sendable {
    private let lock = NSLock()
    private var seconds: Double = 100
    func now() -> Date { lock.lock(); defer { lock.unlock() }; return Date(timeIntervalSince1970: seconds) }
    func set(_ value: Double) { lock.lock(); defer { lock.unlock() }; seconds = value }
}

@MainActor
final class ProofModelTests: XCTestCase {
    private let recoveryKey = "deviceOutputMayNeedRecovery"
    private let point = Coordinate(lat: 32.2, lng: -110.9)

    func testInteractionReportCorrelatesClearWithVerifiedRecoveryWithoutPrivateValues() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let report = InteractionReport(url: directory.appendingPathComponent("audit.json"))
        report.enable(true)
        let suite = "com.mirage.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let clock = FixtureObservationClock()
        let model = ProofModel(defaults: defaults, deviceOutputFactory: { FixtureDeviceOutput() },
            scenarioStore: ScenarioStore(fileURL: directory.appendingPathComponent("library.json")),
            interactionReport: report, observationClock: { clock.now() })
        model.host = "PRIVATE_HOST_SENTINEL"
        await model.connect()
        await model.stop()
        let clear = report.log.events.filter { $0.control == .clear }
        XCTAssertEqual(clear.map(\.result), [.request, .awaitingObservation])
        XCTAssertEqual(clear.last?.state?.recoveryRequired, true)
        clock.set(102)
        let location = Coordinate(lat: 32.23456789, lng: -110.98765432)
        await model.observe(LocationObservation(coordinate: location, timestamp: clock.now(), isSimulatedBySoftware: false,
                                               horizontalAccuracy: 5, isProducedByAccessory: false))
        let restored = try XCTUnwrap(report.log.events.last)
        XCTAssertEqual(restored.operation, try XCTUnwrap(clear.first?.operation))
        XCTAssertEqual(restored.result, .succeeded)
        XCTAssertEqual(restored.state?.recoveryRequired, false)
        let privateName = "PRIVATE_SAVED_NAME_SENTINEL"
        let item = SavedScenario(id: "PRIVATE_SCENARIO_ID", name: privateName, kind: .place, dest: location)
        _ = await model.saveScenario(item)
        _ = await model.saveScenario(item)
        XCTAssertEqual(report.log.events.last?.reason, .duplicateName)
        let exported = String(decoding: try report.log.data(), as: UTF8.self)
        for secret in [model.host, privateName, item.id, "32.23456789", "-110.98765432"] {
            XCTAssertFalse(exported.contains(secret))
        }
    }

    func testDirectIsDefaultOnlyWithoutExistingTunnelSettingsAndPersistsChoice() throws {
        let name = "com.mirage.tests." + UUID().uuidString
        let defaults = try XCTUnwrap(UserDefaults(suiteName: name))
        defer { defaults.removePersistentDomain(forName: name) }
        let output = FixtureDeviceOutput()
        let model = ProofModel(defaults: defaults, deviceOutputFactory: { output })
        XCTAssertEqual(model.deviceMethod, .direct)
        model.setupChanged()
        XCTAssertNil(defaults.string(forKey: "remotePairingHost"))
        XCTAssertNil(defaults.string(forKey: "remotePairingPort"))
        model.deviceMethod = .tunnel
        model.host = "192.0.2.101"; model.port = "1234"; model.setupChanged()
        XCTAssertEqual(ProofModel(defaults: defaults, deviceOutputFactory: { output }).deviceMethod, .tunnel)
        model.deviceMethod = .direct
        model.setupChanged()
        let restored = ProofModel(defaults: defaults, deviceOutputFactory: { output })
        XCTAssertEqual(restored.deviceMethod, .direct)
        XCTAssertEqual(restored.host, "192.0.2.101")
        XCTAssertEqual(restored.port, "1234")
    }

    func testRemotePairingDefaultsDoNotReuseLegacyEndpointPreferences() async throws {
        let suiteName = "com.mirage.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defer { defaults.removePersistentDomain(forName: suiteName) }
        defaults.set("legacy.fixture.invalid", forKey: "deviceTunnelHost")
        defaults.set("62078", forKey: "deviceTunnelPort")
        let output = FixtureDeviceOutput()
        let model = ProofModel(defaults: defaults, deviceOutputFactory: { output })
        XCTAssertEqual(model.deviceMethod, .tunnel)
        XCTAssertEqual(model.host, "10.7.0.1")
        XCTAssertEqual(model.port, "49152")
        XCTAssertTrue(model.setupNotice.contains("are not used"))
        XCTAssertEqual(defaults.string(forKey: "deviceTunnelPort"), "62078", "Preserve earlier explicit settings")
        model.host = "fd00::1"
        model.port = "55555"
        model.setupChanged()
        let reloaded = ProofModel(defaults: defaults, deviceOutputFactory: { output })
        XCTAssertEqual(reloaded.host, "fd00::1")
        XCTAssertEqual(reloaded.port, "55555")
        XCTAssertEqual(defaults.string(forKey: "deviceTunnelPort"), "62078")
    }

    func testChangingOutputModeUsesOnlyTheSelectedTransport() async throws {
        let firstSend = expectation(description: "Device fixture received its first coordinate")
        let output = FixtureDeviceOutput(onFirstSend: { firstSend.fulfill() })
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        let manager = ObservedManager()
        let observer = LocationObserver(manager: manager)
        model.attachObserver(observer)

        model.mode = .preview
        model.outputModeChanged()
        await model.connect()
        await model.setPoint()
        await waitUntil("Preview emits a planned point") { model.sent != nil }
        await model.stop()
        let beforeDevice = await output.log()
        XCTAssertTrue(beforeDevice.isEmpty)
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))

        model.mode = .device
        model.outputModeChanged()
        XCTAssertNil(model.sent)
        await model.connect()
        XCTAssertTrue(model.connected)
        await model.setPoint()
        await fulfillment(of: [firstSend], timeout: 3)
        await waitUntil("Device coordinate is acknowledged before Stop") { model.sent != nil }
        await model.stop()
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates, "Keep receiving evidence for the acknowledged clear")
        await restore(context)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates, "Release location delivery when the phone reports recovery")
        XCTAssertFalse(model.recoveryNeeded)
        XCTAssertNotNil(model.sent, "Keep the prior sent coordinate as diagnostic history")
        await model.backgrounded()
        XCTAssertEqual(model.playbackStatus, "Stopped", "Historical output must not create a new recovery warning")
        XCTAssertFalse(model.recoveryNeeded)
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))
        let deviceEvents = await output.log()
        XCTAssertTrue(deviceEvents.contains("send.begin"))
        XCTAssertTrue(deviceEvents.contains("clear.end"))

        model.mode = .preview
        model.outputModeChanged()
        await model.connect()
        await model.setPoint()
        await waitUntil("Second preview emits a planned point") { model.sent != nil }
        await model.stop()
        let afterPreview = await output.log()
        XCTAssertEqual(afterPreview, deviceEvents, "Preview must never reuse the prior device session")
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))
    }

    func testConnectAlsoRejectsReusingSessionWhenModeChangesWithoutPickerCallback() async throws {
        let output = FixtureDeviceOutput()
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        model.mode = .preview
        await model.connect()
        await model.stop()
        // Exercise the defensive connect check separately from outputModeChanged().
        model.mode = .device
        await model.connect()
        let deviceEvents = await output.log()
        XCTAssertEqual(deviceEvents, ["connect.begin", "connect.end"])
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey))
        await model.stop()
    }

    func testStopDuringConnectCannotBecomeReadyOrLoseRecoveryMarker() async throws {
        let blocked = expectation(description: "Device connect is in flight")
        let output = FixtureDeviceOutput(block: .connect, onBlocked: { blocked.fulfill() })
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        let connection = Task { await model.connect() }
        await fulfillment(of: [blocked], timeout: 3)
        XCTAssertTrue(model.busy)
        XCTAssertTrue(model.canStop)
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey), "Persist before awaiting the device")

        let stop = Task { await model.stop() }
        await waitUntil("Stop invalidates the pending connection") { model.stopping }
        await model.connect()
        await model.setPoint()
        XCTAssertFalse(model.running)
        await output.release()
        await connection.value
        await stop.value

        XCTAssertFalse(model.connected)
        XCTAssertFalse(model.busy)
        XCTAssertFalse(model.stopping)
        XCTAssertFalse(model.canRun)
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey))
        let events = await output.log()
        XCTAssertEqual(events, ["connect.begin", "connect.end", "clear.begin", "clear.end"])
        await restore(context)
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))
    }

    func testRelaunchRecoveryConnectsOnlyForClearUntilFreshRealEvidence() async throws {
        let output = FixtureDeviceOutput()
        let context = try makeContext(output: output, recoveryNeeded: true)
        defer { context.cleanDefaults() }
        let model = context.model
        XCTAssertTrue(model.recoveryNeeded)
        await model.connect()
        XCTAssertFalse(model.connected)
        XCTAssertFalse(model.canRun)
        await model.setPoint()
        await model.playSynthetic()
        XCTAssertFalse(model.running)
        await model.stop()
        XCTAssertTrue(model.recoveryNeeded)

        context.clock.set(104)
        await model.observe(observation(at: 99, simulated: false))
        await model.observe(observation(at: 101, simulated: nil))
        await model.observe(observation(at: 102, simulated: true))
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey))
        await model.observe(observation(at: 103, simulated: false))
        XCTAssertFalse(model.recoveryNeeded)
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))
        XCTAssertFalse(model.connected, "Restoration must not implicitly restart output")
        let noWrites = await output.log()
        XCTAssertEqual(noWrites, ["connect.begin", "connect.end", "clear.begin", "clear.end"])
        await model.connect()
        XCTAssertTrue(model.canRun)
        await model.stop()
    }

    func testBackgroundWithoutLocationSessionSafelyClearsOutputAndPauseControls() async throws {
        let blocked = expectation(description: "Coordinate write is in flight")
        let output = FixtureDeviceOutput(block: .send, onBlocked: { blocked.fulfill() })
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        await model.connect()
        model.duration = "3600"
        await model.playSynthetic()
        await fulfillment(of: [blocked], timeout: 3)
        model.pauseOrResume()
        XCTAssertTrue(model.paused)

        let background = Task { await model.backgrounded() }
        await waitUntil("Clear requested while prior send is in flight") { model.stopping }
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey))
        await output.release()
        await background.value
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.paused)
        XCTAssertFalse(model.canPause)
        XCTAssertTrue(model.recoveryNeeded)
        let events = await output.log()
        XCTAssertEqual(events, ["connect.begin", "connect.end", "send.begin", "send.end", "clear.begin", "clear.end"])
    }

    func testSecondStartCannotReplacePlaybackAndStopDuringWriteClearsOnce() async throws {
        let blocked = expectation(description: "First playback owns the only write loop")
        let output = FixtureDeviceOutput(block: .send, onBlocked: { blocked.fulfill() })
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        await model.connect()
        model.duration = "3600"
        await model.playSynthetic()
        await fulfillment(of: [blocked], timeout: 3)
        let originalRoute = model.route
        await model.setPoint()
        await model.playSynthetic()
        XCTAssertEqual(model.route, originalRoute)
        XCTAssertTrue(model.running)
        XCTAssertFalse(model.canRun)
        let stop = Task { await model.stop() }
        await waitUntil("Stop is permitted while a coordinate write is pending") { model.stopping }
        await output.release()
        await stop.value
        XCTAssertFalse(model.running)
        XCTAssertFalse(model.canPause)
        XCTAssertTrue(model.recoveryNeeded)
        let events = await output.log()
        XCTAssertEqual(events, ["connect.begin", "connect.end", "send.begin", "send.end", "clear.begin", "clear.end"])
    }

    func testImportedSyntheticNameStillExposesAndPlaysItsArchivedGeometry() async throws {
        let output = FixtureDeviceOutput()
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        model.mode = .preview
        model.outputModeChanged()
        let points = [Coordinate(lat: 32.2, lng: -110.9), Coordinate(lat: 32.201, lng: -110.902)]
        let item = SavedScenario(id: "name-collision", name: "Synthetic test route", kind: .route,
            start: points[0], dest: points[1],
            frozenRoute: ArchivedRoute(points: points, distance: 210, seconds: 60))
        let imported = try XCTUnwrap(BackupCodec.decode(BackupCodec.encode([item])).first)

        model.load(imported)
        XCTAssertTrue(model.hasLoadedGeometry, "The playback control uses explicit state, not the imported name")
        XCTAssertEqual(model.routeName, "Synthetic test route")
        XCTAssertEqual(model.route, points)
        XCTAssertFalse(model.running, "Loading a template must not start playback")
        await model.connect()
        await model.playLoadedRoute()
        XCTAssertTrue(model.running)
        XCTAssertEqual(model.route, points, "Loaded playback must not regenerate synthetic geometry")
        await waitUntil("Loaded archived geometry emits a preview point") { model.sent != nil }
        await model.stop()
        XCTAssertTrue(model.hasLoadedGeometry, "Stop preserves the loaded geometry for replay")

        model.load(SavedScenario(id: "place", name: "Sample place", kind: .place, dest: points[0]))
        XCTAssertFalse(model.hasLoadedGeometry)
        model.load(imported)
        await model.connect()
        await model.playSynthetic()
        XCTAssertFalse(model.hasLoadedGeometry, "Generating a synthetic route clears loaded-geometry state")
        XCTAssertNotEqual(model.route, points)
        await model.stop()
        let events = await output.log()
        XCTAssertTrue(events.isEmpty, "This regression uses preview only")
    }

    func testScheduledTripSendsNothingBeforeDepartureAndCanBeCanceled() async throws {
        let output = FixtureDeviceOutput()
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        let other = Coordinate(lat: 32.21, lng: -110.9)
        let travel = ItineraryLeg(name: "Home", points: [point, other], travelSeconds: 60)
        await model.playItinerary([travel], name: "Scheduled",
                                  departure: Date().addingTimeInterval(3_600))
        await waitUntil("Scheduled state visible") { model.playbackStatus.hasPrefix("Scheduled") }
        XCTAssertFalse(model.canEditLiveItinerary)
        XCTAssertFalse(model.canPause)
        XCTAssertTrue(model.running)
        XCTAssertNil(model.sent)
        await model.stop()
        let events = await output.log()
        XCTAssertEqual(events, ["connect.begin", "connect.end", "clear.begin", "clear.end"])
    }

    func testLiveControlsAppendUndoSkipAndHoldDuringPreview() async throws {
        let context = try makeContext(output: FixtureDeviceOutput())
        defer { context.cleanDefaults() }
        let model = context.model
        model.mode = .preview
        let b = Coordinate(lat: 32.3, lng: -110.9), c = Coordinate(lat: 32.4, lng: -110.9)
        let initial = ItineraryLeg(name: "First", points: [point,b], travelSeconds: 900, stayUntilLeave: true)
        let extensionLeg = ItineraryLeg(name: "Second", points: [b,c], travelSeconds: 900)
        await model.playItinerary([initial], name: "Preview")
        await waitUntil("A real planned preview position is available") { model.sent != nil }
        let originalID = model.liveItineraryID
        model.appendItinerary([extensionLeg])
        XCTAssertEqual(model.endOfItinerary, c)
        model.undoItineraryEdit()
        XCTAssertEqual(model.endOfItinerary, b)
        model.appendItinerary([extensionLeg])
        model.skipTravel()
        XCTAssertTrue(model.canLeaveStop)
        XCTAssertEqual(model.liveCoordinate, b)
        model.leaveStop()
        XCTAssertTrue(model.canSkipTravel)
        model.hold()
        XCTAssertTrue(model.paused)
        model.pauseOrResume()
        XCTAssertFalse(model.paused)
        XCTAssertEqual(model.liveItineraryID, originalID)
        await model.stop()
        XCTAssertNil(model.liveItineraryID)
    }

    func testStaleUpcomingEditCannotUndoALaterEditOrNewSession() async throws {
        let context = try makeContext(output: FixtureDeviceOutput())
        defer { context.cleanDefaults() }
        let model = context.model
        model.mode = .preview
        let b = Coordinate(lat: 32.3, lng: -111)
        let first = ItineraryLeg(name: "Work", points: [point,b], travelSeconds: 1_000)
        let second = ItineraryLeg(name: "Home", points: [b,point], travelSeconds: 1_000)
        await model.playItinerary([first, second], name: "Day")
        model.pauseOrResume()
        let here = model.liveCoordinate, revision = model.livePlanRevision
        XCTAssertEqual(model.liveEditBoundary, 0)
        XCTAssertTrue(model.updateUpcomingItinerary([], after: 0, revision: revision))
        XCTAssertEqual(model.liveCoordinate, here)
        XCTAssertFalse(model.updateUpcomingItinerary([second], after: 0, revision: revision))
        model.undoItineraryEdit()
        XCTAssertEqual(model.activeItineraryLegs, [first,second])
        await model.stop()
        await model.playItinerary([first], name: "Another")
        XCTAssertFalse(model.updateUpcomingItinerary([second], after: 0, revision: revision))
        XCTAssertEqual(model.activeItineraryLegs.count, 1)
        await model.stop()
    }

    func testSetupIsLockedDuringOutputAndRestorationUnlocksOnlyForFreshRealFix() async throws {
        let context = try makeContext(output: FixtureDeviceOutput())
        defer { context.cleanDefaults() }
        let model = context.model
        await model.connect()
        await model.setPoint()
        await waitUntil("Device fix acknowledged") { model.sent != nil }
        XCTAssertFalse(model.canEditDeviceSetup)
        XCTAssertFalse(model.canChangeSetup)
        model.host = "edited-while-busy"
        model.setupChanged()
        XCTAssertNil(context.defaults.string(forKey: "remotePairingHost"))
        XCTAssertTrue(model.connected)
        await model.stop()
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertFalse(model.canChangeSetup)
        context.clock.set(105)
        await model.observe(observation(at: 100, simulated: false))
        await model.observe(observation(at: 101, simulated: nil))
        await model.observe(observation(at: 102, simulated: true))
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertTrue(context.defaults.bool(forKey: recoveryKey))
        await model.observe(observation(at: 104, simulated: false))
        XCTAssertFalse(model.recoveryNeeded)
        XCTAssertFalse(context.defaults.bool(forKey: recoveryKey))
        XCTAssertTrue(model.canChangeSetup)
        XCTAssertFalse(model.connected)
        XCTAssertFalse(model.running)
    }

    func testFailedSendClearsAndWaitsForVerifiedRealLocation() async throws {
        let output = FixtureDeviceOutput(failSends: true)
        let context = try makeContext(output: output)
        defer { context.cleanDefaults() }
        let model = context.model
        let next = Coordinate(lat: 32.3, lng: -110.8)
        await model.playItinerary([ItineraryLeg(name: "Work", points: [point,next], travelSeconds: 100)], name: "Work")
        await waitUntil("Clear finished after failed send") {
            model.playbackStatus.hasPrefix("Interrupted") && !model.running && !model.stopping
        }
        let events = await output.log()
        XCTAssertEqual(events, ["connect.begin","connect.end","send.begin","send.end","clear.begin","clear.end"])
        XCTAssertTrue(model.recoveryNeeded)
        XCTAssertFalse(model.canRun)
        await restore(context)
        XCTAssertFalse(model.recoveryNeeded)
    }

    func testInterruptedTripResumesOnlyOnRequestAndExplicitStopRemovesIt() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let store = TripRecoveryStore(directory: dir)
        let context = try makeContext(output: FixtureDeviceOutput())
        defer { context.cleanDefaults() }
        let first = ProofModel(defaults: context.defaults, deviceOutputFactory: { FixtureDeviceOutput() }, tripRecoveryStore: store)
        first.mode = .preview
        let end = Coordinate(lat: 34, lng: -111)
        await first.playItinerary([ItineraryLeg(name: "Test", points: [point,end], travelSeconds: 60)], name: "Day trip")
        first.hold()
        let held = first.liveCoordinate
        await first.stop(preservingTrip: true)
        let relaunched = ProofModel(defaults: context.defaults, deviceOutputFactory: { FixtureDeviceOutput() }, tripRecoveryStore: store)
        XCTAssertEqual(relaunched.recoverableTripName, "Day trip")
        XCTAssertFalse(relaunched.running)
        XCTAssertFalse(relaunched.connected)
        await relaunched.resumeInterruptedTrip()
        await waitUntil("Resumed held fix") { relaunched.sent == held && relaunched.paused }
        XCTAssertEqual(relaunched.mode, .preview)
        XCTAssertEqual(relaunched.endOfItinerary, end)
        await relaunched.stop()
        XCTAssertNil(relaunched.recoverableTripName)
        XCTAssertNil(store.pendingName)
    }

    private struct Context {
        let model: ProofModel
        let defaults: UserDefaults
        let suiteName: String
        let clock: FixtureObservationClock
        func cleanDefaults() { defaults.removePersistentDomain(forName: suiteName) }
    }

    private func makeContext(output: FixtureDeviceOutput, recoveryNeeded: Bool = false) throws -> Context {
        let suiteName = "com.mirage.tests.\(UUID().uuidString)"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suiteName))
        defaults.removePersistentDomain(forName: suiteName)
        defaults.set(recoveryNeeded, forKey: recoveryKey)
        let clock = FixtureObservationClock()
        let model = ProofModel(defaults: defaults, deviceOutputFactory: { output },
                               scenarioStore: nil, observationClock: { clock.now() })
        return Context(model: model, defaults: defaults, suiteName: suiteName, clock: clock)
    }

    private func restore(_ context: Context) async {
        context.clock.set(102)
        await context.model.observe(observation(at: 101, simulated: false))
    }

    private func observation(at time: Double, simulated: Bool?) -> LocationObservation {
        LocationObservation(coordinate: point, timestamp: Date(timeIntervalSince1970: time),
                            isSimulatedBySoftware: simulated, horizontalAccuracy: 2, isProducedByAccessory: false)
    }

    private func waitUntil(_ reason: String, predicate: @MainActor () -> Bool) async {
        for _ in 0..<10_000 {
            if predicate() { return }
            await Task.yield()
        }
        XCTFail(reason)
    }
}
