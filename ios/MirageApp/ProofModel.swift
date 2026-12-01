import Foundation
import Combine
import MirageCore

@MainActor
final class ProofModel: ObservableObject {
    enum Mode: String, CaseIterable { case device = "iPhone output", preview = "Preview only" }
    @Published var mode: Mode = .device
    @Published var latitude = "37.3349"
    @Published var longitude = "-122.0090"
    @Published var duration = "60"
    enum DeviceConnectionMethod: String, CaseIterable {
        case direct = "Direct to this iPhone"
        case tunnel = "Configured tunnel"
    }
    @Published var deviceMethod: DeviceConnectionMethod = .direct
    @Published var host = "10.7.0.1"
    @Published var port = "49152"
    @Published var setupNotice = "Use the Remote Pairing endpoint provided by your loopback tunnel. The service default is 49152."
    @Published var status = "Connect to start iPhone output"
    @Published var busy = false
    @Published var stopping = false
    @Published var connected = false
    @Published var running = false
    @Published var paused = false
    @Published var canPause = false
    @Published var playbackStatus = "Stopped"
    @Published var playbackProgress = 0.0
    @Published var recoveryNeeded: Bool
    @Published var planned: Coordinate?
    @Published var sent: Coordinate?
    @Published var route: [Coordinate] = []
    @Published var saved: [SavedScenario] = []
    @Published private(set) var canUndoLibrary = false
    @Published var libraryBusy = false
    @Published var savedName = "Test point"
    @Published var pairingImported = false
    @Published var routeName = "Synthetic test route"
    @Published private(set) var hasLoadedGeometry = false
    let recordings: JourneyRecordingsModel
    private var recordingObservation: AnyCancellable?
    private var recordedPlayback: RecordedJourney?
    private var recordedElapsed = 0.0
    private var recordedLastTime: Double?
    private var recordedHold = false
    private var session: LocationOutputSession?
    private var lastSnapshotRevision: UInt64 = 0
    private var awaitingClearEvidence = false
    @Published var plannerSelection: LibraryPlanSelection?
    @Published private(set) var canUndoItineraryEdit = false
    @Published private(set) var canLeaveStop = false
    @Published private(set) var liveScale = 1.0
    @Published private(set) var usesDriveEstimate = true
    @Published private(set) var driveOffsetMph = 5.0
    var canTuneDrive: Bool {
        guard canEditLiveItinerary, let itinerary else { return false }
        return itinerary.legs[itinerary.index].mode == .drive
    }
    private var itinerary: ItineraryPlayback?
    private var arrivalDate: Date?
    private var trackedStopIndex: Int?
    func currentForecast(now: Date = Date()) -> TripForecast? {
        itinerary?.forecast(now: now, scheduled: departure, actualArrival: arrivalDate)
    }
    private var departure: Date?
    private weak var observer: LocationObserver?
    private var outputID: UUID?
    private var resumeID: UUID?
    @Published private(set) var recoverableTripName: String?
    @Published private(set) var signalQuality: PlaybackSignal = .good
    @Published private(set) var signalGapActive = false
    private var signalReturnsAt: Double?
    private var checkpointRevision: UUID?
    private var lastCheckpointTime: Double = 0
    private let tripStore: TripRecoveryStore?
    var isPlayingItinerary: Bool { running && itinerary != nil }
    var endOfItinerary: Coordinate? { itinerary?.legs.last?.endPoint }
    var liveItineraryID: UUID? { isPlayingItinerary ? outputID : nil }
    private(set) var livePlanRevision: UInt64 = 0
    var liveEditBoundary: Int? { canEditLiveItinerary ? itinerary?.index : nil }
    var liveNextDeparture: Date? { itinerary?.secondsUntilNextDeparture.map { Date().addingTimeInterval($0) } }
    var canEditLiveItinerary: Bool { isPlayingItinerary && departure == nil && !stopping && !busy }
    var canSkipTravel: Bool { canEditLiveItinerary && itinerary?.phase == .traveling }
    var activeItineraryLegs: [ItineraryLeg] { itinerary?.legs ?? [] }
    var liveCoordinate: Coordinate? { itinerary?.coordinate ?? sent }

    func attachObserver(_ observer: LocationObserver) {
        self.observer = observer
        observer.onOutputUnavailable = { [weak self] in
            guard let self, running, !isConfiguredPreview, let id = outputID else { return }
            Task {
                guard self.outputID == id, !self.stopping else { return }
                await self.stop(preservingTrip: true)
                self.playbackStatus = "Interrupted · location access was removed"
            }
        }
    }

    private var loop: Task<Void, Never>?
    private var store: ScenarioStore?
    private var libraryRevision: UInt64 = 0
    private var isConfiguredPreview = false
    private let defaults: UserDefaults
    private let interactionReport: InteractionReport
    private var clearAudit: ActivityOperation?
    private var diagnosticState: ActivityState {
        ActivityState(output: mode == .preview ? .preview : (deviceMethod == .direct ? .direct : .tunnel),
            connected: connected, playing: running, paused: paused, recoveryRequired: recoveryNeeded,
            interruptedTrip: recoverableTripName != nil, recording: recordings.recording)
    }
    private func outcome(_ operation: ActivityOperation?, _ result: ActivityResult, _ reason: ActivityReason? = nil) {
        interactionReport.outcome(operation, result, reason, diagnosticState)
    }
    private let deviceOutputFactory: (() throws -> any LocationOutput)?
    private let observationClock: @Sendable () -> Date
    private static let recoveryKey = "deviceOutputMayNeedRecovery"

    init(defaults: UserDefaults = .standard,
         deviceOutputFactory: (() throws -> any LocationOutput)? = nil,
         scenarioStore: ScenarioStore? = nil,
         tripRecoveryStore: TripRecoveryStore? = nil,
         recordingsModel: JourneyRecordingsModel? = nil,
         interactionReport: InteractionReport? = nil,
         observationClock: @escaping @Sendable () -> Date = { Date() }) {
        self.defaults = defaults
        self.interactionReport = interactionReport ?? .shared
        self.deviceOutputFactory = deviceOutputFactory
        if let tripRecoveryStore { tripStore = tripRecoveryStore }
        else if deviceOutputFactory == nil, let directory = try? PrivateFiles.directory() {
            tripStore = TripRecoveryStore(directory: directory.appendingPathComponent("trip-recovery"))
        } else { tripStore = nil }
        recoverableTripName = tripStore?.pendingName
        self.observationClock = observationClock
        self.recordings = recordingsModel ?? JourneyRecordingsModel()
        recoveryNeeded = defaults.bool(forKey: Self.recoveryKey)
        host = defaults.string(forKey: "remotePairingHost") ?? "10.7.0.1"
        port = defaults.string(forKey: "remotePairingPort") ?? "49152"
        if defaults.string(forKey: "remotePairingPort") == nil,
           defaults.string(forKey: "deviceTunnelPort") != nil {
            setupNotice = "Previous developer-service settings are preserved but are not used. Enter this iPhone's Remote Pairing endpoint; the service default is 49152."
        }
        if recoveryNeeded { status = "Previous device output needs recovery. Connect, then Stop and verify real location." }
        if deviceOutputFactory != nil {
            pairingImported = true
            store = scenarioStore
        } else {
            pairingImported = (try? PrivateFiles.pairingURL()).map { FileManager.default.fileExists(atPath: $0.path) } ?? false
            do {
                if let scenarioStore { store = scenarioStore }
                else { store = ScenarioStore(fileURL: try PrivateFiles.directory().appendingPathComponent("saved-plans.json")) }
            }
            catch { status = "Local storage is unavailable" }
        }
        if let savedMethod = defaults.string(forKey: "deviceConnectionMethod"),
           let stored = DeviceConnectionMethod(rawValue: savedMethod) {
            deviceMethod = stored
        } else {
            let hadSettings = ["remotePairingHost", "remotePairingPort", "deviceTunnelHost", "deviceTunnelPort"].contains {
                defaults.object(forKey: $0) != nil
            }
            let previousPairing = deviceOutputFactory == nil && pairingImported
            deviceMethod = hadSettings || previousPairing || recoveryNeeded ? .tunnel : .direct
            defaults.set(deviceMethod.rawValue, forKey: "deviceConnectionMethod")
        }
        if deviceMethod == .direct { setupNotice = "Direct output is experimental and unverified on this iPhone." }
        recordingObservation = recordings.objectWillChange.sink { [weak self] _ in self?.objectWillChange.send() }
        Task { await reloadSaved() }
    }

    var coordinate: Coordinate? {
        guard let lat = Double(latitude), let lng = Double(longitude) else { return nil }
        let point = Coordinate(lat: lat, lng: lng)
        return point.isValid ? point : nil
    }
    private var canStartOutput: Bool { connected && !busy && !stopping && !running && !recoveryNeeded && !recordings.realActive }
    var canRun: Bool { canStartOutput && coordinate != nil }
    var canReplayRecording: Bool { connected && !busy && !stopping && !running && !recoveryNeeded && !recordings.recording }
    var canStartRealRecording: Bool { !connected && !busy && !stopping && !running && !recoveryNeeded && !recordings.recording }
    var canChangeSetup: Bool { !busy && !stopping && !connected && !running && !recoveryNeeded && !recordings.recording }
    var canEditDeviceSetup: Bool { !busy && !stopping && !connected && !running }
    var canStop: Bool { session != nil && !stopping }

    @discardableResult
    func startRealRecording() -> Bool {
        guard canStartRealRecording else {
            recordings.status = "Use Stop / Clear for the output connection and wait for real-location recovery before recording a real journey. Finish any current recording first."
            return false
        }
        recordings.start(.real)
        return recordings.realActive
    }

    func connect() async {
        let operation = interactionReport.begin(.output, .connect, diagnosticState)
        guard !recordings.realActive else { status = "Stop and save the real recording before connecting output"; outcome(operation, .blocked, .recordingActive); return }
        guard !busy, !stopping, !running else { outcome(operation, .blocked, .busy); return }
        busy = true
        defer { busy = false }
        do {
            if session != nil, isConfiguredPreview != (mode == .preview) {
                guard !recoveryNeeded else { status = "Recover the previous device output first"; outcome(operation, .blocked, .recoveryRequired); return }
                session = nil
                lastSnapshotRevision = 0
                planned = nil
                sent = nil
            }
            if session == nil {
                if mode == .preview {
                    guard !recoveryNeeded else { status = "Clear the previous device output before previewing"; outcome(operation, .blocked, .recoveryRequired); return }
                    session = LocationOutputSession(output: PreviewLocationOutput(), now: observationClock)
                    lastSnapshotRevision = 0
                    isConfiguredPreview = true
                } else {
                    guard DeviceTransport.isAvailable || deviceOutputFactory != nil else {
                        status = "This build supports preview only. Use a device-enabled build for iPhone output."
                        outcome(operation, .blocked, .unavailable)
                        return
                    }
                    guard pairingImported else { status = "Import this iPhone's Remote Pairing file in Setup first"; outcome(operation, .blocked, .pairingRequired); return }
                    let device: any LocationOutput
                    if let deviceOutputFactory { device = try deviceOutputFactory() }
                    else if deviceMethod == .direct { device = try DeviceTransport(directPairingRecordURL: PrivateFiles.pairingURL()) }
                    else {
                        guard let number = UInt16(port), number > 0 else { status = "Enter a valid Remote Pairing service port"; outcome(operation, .blocked, .invalidInput); return }
                        device = try DeviceTransport(pairingRecordURL: PrivateFiles.pairingURL(), host: host, port: number)
                    }
                    session = LocationOutputSession(output: device, recoveryNeeded: recoveryNeeded, now: observationClock)
                    lastSnapshotRevision = 0
                    isConfiguredPreview = false
                }
            }
            guard let session else { outcome(operation, .failed, .notReady); return }
            persistPossibleWrite()
            let snapshot = await session.connect()
            update(snapshot, from: session)
            if self.session !== session || lastSnapshotRevision != snapshot.revision || stopping {
                outcome(operation, .cancelled, .interrupted)
            } else {
                switch snapshot.state {
                case .ready, .active: outcome(operation, .succeeded)
                case .clearing, .restored, .awaitingRealLocation: outcome(operation, .cancelled, .interrupted)
                case .recoveryNeeded: outcome(operation, .recoveryPending, .recoveryRequired)
                default: outcome(operation, .failed, .transport)
                }
            }
            if !isConfiguredPreview && snapshot.state == .disconnected && !recoveryNeeded && self.session === session {
                self.session = nil
                lastSnapshotRevision = 0
            }
        } catch {
            outcome(operation, .failed, .unavailable)
            status = "Device setup could not start. Check this iPhone’s pairing file and Apple developer services."
        }
    }

    func resetConnection() async {
        guard !busy, !stopping, !running, !recoveryNeeded else { return }
        busy = true
        defer { busy = false }
        if let session {
            update(await session.stop(), from: session)
            finishOutputObservation()
        }
        guard !recoveryNeeded else { connected = false; return }
        session = nil
        lastSnapshotRevision = 0
        connected = false
        status = "Choose output and connect"
    }

    func setPoint() async {
        guard canRun, let coordinate else { return }
        beginPlayback(points: [coordinate, coordinate], seconds: 1)
    }

    func playSynthetic() async {
        guard canRun, let start = coordinate, let seconds = Double(duration), seconds.isFinite,
              (1...3600).contains(seconds) else { status = "Enter valid coordinates and a duration from 1 to 3,600 seconds"; return }
        let north = min(89.99, start.lat + 0.001)
        let east = start.lng > 179.99 ? start.lng - 0.001 : start.lng + 0.001
        route = [start, Coordinate(lat: north, lng: start.lng), Coordinate(lat: north, lng: east)]
        routeName = "Synthetic test route"
        hasLoadedGeometry = false
        beginPlayback(points: route, seconds: seconds)
    }

    func playLoadedRoute() async {
        guard canRun, hasLoadedGeometry, route.count >= 2, let seconds = Double(duration), seconds.isFinite,
              (1...3600).contains(seconds) else { status = "Load saved geometry and set a duration from 1 to 3,600 seconds"; return }
        beginPlayback(points: route, seconds: seconds)
    }

    func playStopSequence(_ points: [Coordinate], name: String) async {
        guard canRun, points.count >= 2, points.allSatisfy({ $0.isValid }),
              let seconds = Double(duration), seconds.isFinite, (1...3600).contains(seconds) else {
            status = "Connect output, add at least two stops and set a duration from 1 to 3,600 seconds"
            return
        }
        route = points; routeName = name; hasLoadedGeometry = true
        use(points[0])
        beginPlayback(points: points, seconds: seconds)
    }

    func replayRecording(_ id: String, speed: Double = 1) async {
        guard canReplayRecording, speed.isFinite, (1...10).contains(speed) else {
            status = "Stop recording, connect the selected output and stop current playback before replaying"
            return
        }
        busy = true
        let journey: RecordedJourney
        do { journey = try await recordings.read(id) }
        catch { busy = false; status = "This recording could not be read"; return }
        busy = false
        guard canReplayRecording, !journey.samples.isEmpty else {
            status = "No recorded locations are ready to replay"; return
        }
        recordedPlayback = journey
        recordedElapsed = 0; recordedLastTime = nil; recordedHold = false
        route = [] // Recording gaps must remain disconnected on the map.
        routeName = journey.summary.name; hasLoadedGeometry = false
        startOutputLoop(recordingSpeed: speed)
    }

    private func beginPlayback(points: [Coordinate], seconds: Double) {
        startTrip([ItineraryLeg(name: routeName, points: points, travelSeconds: seconds)], name: routeName)
    }

    func playItinerary(_ legs: [ItineraryLeg], name: String, departure: Date? = nil) async {
        if !connected { await connect() }
        startTrip(legs, name: name, departure: departure, updateGeometry: true)
    }

    private func startTrip(_ legs: [ItineraryLeg], name: String, departure: Date? = nil, updateGeometry: Bool = false) {
        guard canStartOutput else { return }
        do {
            let trip = try ItineraryPlayback(legs: legs, at: ProcessInfo.processInfo.systemUptime)
            itinerary = trip
            self.departure = departure.flatMap { $0 > Date() ? $0 : nil }
            if updateGeometry {
                route = trip.displayPoints; routeName = name; hasLoadedGeometry = true
                checkpointPlan()
            }
            recordings.markGap("New output sequence")
            startOutputLoop()
        } catch { status = "This route cannot be played: invalid geometry or timing." }
    }

    private func startOutputLoop(recordingSpeed: Double = 1) {
        guard let session else { return }
        let id = UUID()
        outputID = id
        arrivalDate = nil; trackedStopIndex = nil
        livePlanRevision &+= 1
        running = true; paused = false; canPause = departure == nil
        if !isConfiguredPreview { observer?.beginOutputObservation() }
        loop = Task { [weak self] in
            var lastWrite: TimeInterval?
            while !Task.isCancelled {
                guard let self, self.outputID == id else { return }
                let now = ProcessInfo.processInfo.systemUptime
                do {
                    if let lastWrite, now - lastWrite > 10 {
                        // An expired execution window cannot be represented as a continuously traveled route.
                        throw PlaybackError.invalidTime
                    }
                    lastWrite = now
                    if let wait = self.departure, wait > Date() {
                        self.playbackStatus = "Scheduled for " + wait.formatted(date: .abbreviated, time: .shortened)
                    } else {
                        if self.departure != nil {
                            if let trip = self.itinerary {
                                var prepared = trip
                                try prepared.restartClock(at: now)
                                self.itinerary = prepared
                            }
                            self.departure = nil
                            if self.checkpointRevision != nil { self.checkpointPlan() }
                        }
                        let planned = try self.nextPoint(at: now, recordingSpeed: recordingSpeed)
                        if let until = self.signalReturnsAt {
                            if until > now {
                                self.playbackStatus = "Signal paused · resuming in " + String(Int(ceil(until-now))) + " s"
                                try await Task.sleep(nanoseconds: 200_000_000)
                                continue
                            }
                            self.signalReturnsAt = nil; self.signalGapActive = false
                        }
                        let point = self.itinerary == nil ? planned : self.signalQuality.jittered(planned, at: now)
                        self.persistPossibleWrite()
                        let snapshot = await session.send(point)
                        guard !Task.isCancelled, self.outputID == id else { return }
                        self.update(snapshot, from: session)
                        guard snapshot.state == .active, let sent = snapshot.sentCoordinate else {
                            await self.endFailedOutput(session, reason: snapshot.message); return
                        }
                        self.recordings.captureOutput(sent, mode: snapshot.capabilities.mode)
                        if now - self.lastCheckpointTime > 2 { self.checkpointCursor(at: now) }
                    }
                    try await Task.sleep(nanoseconds: 200_000_000)
                } catch {
                    if !Task.isCancelled && self.outputID == id {
                        await self.endFailedOutput(session, reason: "Playback timing interrupted")
                    }
                    return
                }
            }
        }
    }

    private func nextPoint(at now: Double, recordingSpeed: Double) throws -> Coordinate {
        if let journey = recordedPlayback {
            if let recordedLastTime, !paused && !recordedHold {
                recordedElapsed = min(journey.replayDuration, recordedElapsed + max(0, now - recordedLastTime) * recordingSpeed)
            }
            recordedLastTime = now
            let frame = try journey.frame(at: recordedElapsed)
            playbackProgress = journey.replayDuration > 0 ? recordedElapsed / journey.replayDuration : 1
            canPause = !recordedHold && recordedElapsed < journey.replayDuration
            playbackStatus = paused ? "Recording replay paused" : recordedHold ? "Holding recorded location" :
                recordedElapsed >= journey.replayDuration ? "Replay complete · holding final location" :
                frame.isGap ? "Recording gap · holding last location" : "Replaying " + journey.summary.name
            return frame.coordinate
        }
        guard itinerary != nil else { throw PlaybackError.invalidTransition }
        try itinerary?.advance(to: now)
        updateItineraryStatus()
        guard let point = itinerary?.coordinate else { throw PlaybackError.invalidRoute }
        return point
    }

    private func endFailedOutput(_ source: LocationOutputSession, reason: String) async {
        // Called from inside the loop. Never await the loop from itself.
        guard !stopping else { return }
        beginClearAudit(for: .recovery)
        stopping = true
        defer { stopping = false }
        recordings.markGap(reason)
        checkpointCursor(at: ProcessInfo.processInfo.systemUptime)
        resetPlayer()
        let snapshot = await source.stop()
        update(snapshot, from: source)
        playbackStatus = "Interrupted · " + reason
        connected = false
        recordClearStatus(snapshot.state)
        finishOutputObservation()
    }

    private func resetPlayer() {
        checkpointRevision = nil
        signalReturnsAt = nil; signalGapActive = false; signalQuality = .good
        outputID = nil; itinerary = nil; recordedPlayback = nil; departure = nil; loop = nil
        running = false; paused = false; canPause = false
        canUndoItineraryEdit = false; canLeaveStop = false; liveScale = 1
    }

    private func finishOutputObservation() {
        guard !isConfiguredPreview else { return }
        observer?.finishOutputObservation(awaitingEvidence: awaitingClearEvidence)
    }

    private func updateItineraryStatus() {
        guard let trip = itinerary else { return }
        let name = trip.legs[trip.index].name
        if trip.phase == .traveling { trackedStopIndex = trip.index; arrivalDate = nil }
        else if let previous = trackedStopIndex, previous != trip.index || arrivalDate == nil {
            arrivalDate = Date()
            trackedStopIndex = trip.index
        }
        let isPaused = trip.paused || trip.held
        if paused != isPaused { paused = isPaused }
        let pauseAllowed = departure == nil && (trip.phase != .arrived || isPaused)
        if canPause != pauseAllowed { canPause = pauseAllowed }
        let leaveAllowed = departure == nil && trip.phase == .staying
        if canLeaveStop != leaveAllowed { canLeaveStop = leaveAllowed }
        if canUndoItineraryEdit != trip.canUndo { canUndoItineraryEdit = trip.canUndo }
        if liveScale != trip.scale { liveScale = trip.scale }
        if usesDriveEstimate != trip.usesDriveEstimate { usesDriveEstimate = trip.usesDriveEstimate }
        if driveOffsetMph != trip.driveOffsetMph { driveOffsetMph = trip.driveOffsetMph }
        let progress = (Double(trip.index) + trip.legProgress) / Double(trip.legs.count)
        if playbackProgress != progress { playbackProgress = progress }
        let label: String
        if trip.held { label = "Holding current point" }
        else if trip.paused { label = "Paused" }
        else if trip.arrivalPinTooFar { label = "At route endpoint · arrival pin over 150 m from access point" }
        else {
            switch trip.phase {
            case .traveling:
                if let sample = trip.travelSample {
                    var detail = sample.label + " · " + String(format: "%.0f", sample.speedMetersPerSecond * 2.23694) + " mph"
                    if trip.legs[trip.index].mode == .fly { detail += " · " + String(format: "%.0f", sample.altitudeMeters * 3.28084) + " ft" }
                    label = detail
                } else { label = trip.walkingToDoor ? "Walking through the entrance · " + name : "Traveling to " + name }
            case .staying:
                label = trip.legs[trip.index].stayUntilLeave ? "Staying at " + name : "At " + name + " · " + String(Int(ceil(trip.remainingStay / 60))) + " min left"
            case .arrived: label = "Playback arrived at " + name
            }
        }
        let missed = trip.phase != .traveling && !trip.arrivalPinTooFar &&
            trip.legs[trip.index].requestedStop?.arriveByMillis.flatMap { millis in
                arrivalDate.map { $0.timeIntervalSince1970 > Double(millis)/1000 }
            } == true
        let message = missed ? label + " · playback missed the arrival target" : label
        if playbackStatus != message { playbackStatus = message }
    }

    @discardableResult
    private func editTrip(changesPlan: Bool = false, _ action: (inout ItineraryPlayback, Double) throws -> Void) -> Bool {
        guard var trip = itinerary, canEditLiveItinerary else { return false }
        do {
            try action(&trip, ProcessInfo.processInfo.systemUptime)
            itinerary = trip
            if changesPlan { livePlanRevision &+= 1 }
            if checkpointRevision != nil {
                if changesPlan { checkpointPlan() } else { checkpointCursor(at: ProcessInfo.processInfo.systemUptime) }
            }
            updateItineraryStatus()
            return true
        } catch {
            status = "The trip changed or the route no longer connects. Review the active stop before applying this edit."
            return false
        }
    }

    func pauseOrResume() {
        guard running, canPause, !stopping else { return }
        if recordedPlayback != nil {
            paused.toggle(); recordedLastTime = ProcessInfo.processInfo.systemUptime
        } else { editTrip { try $0.togglePause(at: $1) } }
    }

    func hold() {
        guard running, !busy, !stopping else { return }
        if recordedPlayback != nil { recordedHold = true; paused = false; canPause = false }
        else { editTrip { try $0.hold(at: $1) } }
    }

    func appendItinerary(_ legs: [ItineraryLeg]) {
        editTrip(changesPlan: true) { try $0.append(legs, at: $1) }
        if let trip = itinerary { route = trip.displayPoints }
    }

    func replaceItinerary(_ legs: [ItineraryLeg]) {
        editTrip(changesPlan: true) { try $0.replace(legs, at: $1) }
        if let trip = itinerary { route = trip.displayPoints }
    }

    @discardableResult
    func updateUpcomingItinerary(_ upcoming: [ItineraryLeg], after index: Int, revision: UInt64) -> Bool {
        guard revision == livePlanRevision, index == liveEditBoundary else {
            status = "The active plan changed. Reopen upcoming stops before applying this edit."
            return false
        }
        let applied = editTrip(changesPlan: true) { try $0.updateUpcoming(upcoming, after: index, at: $1) }
        if applied, let itinerary { route = itinerary.displayPoints }
        return applied
    }

    func undoItineraryEdit() {
        editTrip(changesPlan: true) { try $0.undoEdit(at: $1) }
        if let trip = itinerary { route = trip.displayPoints }
    }

    func skipTravel() { editTrip { try $0.skipTravel(at: $1) } }
    func leaveStop() { editTrip { try $0.leave(at: $1) } }
    func useDriveEstimate(_ enabled: Bool) {
        guard canTuneDrive else { return }
        editTrip { try $0.setDriveTiming(useEstimate: enabled, offsetMph: driveOffsetMph, at: $1) }
    }
    func setDriveOffset(_ mph: Double) {
        guard canTuneDrive, !usesDriveEstimate else { return }
        editTrip { try $0.setDriveTiming(useEstimate: false, offsetMph: mph, at: $1) }
    }
    func setTimeScale(_ scale: Double) { editTrip { try $0.setScale(scale, at: $1) } }
    func adjustStay(by seconds: Double) { editTrip(changesPlan: true) { try $0.adjustStay(by: seconds, at: $1) } }

    func setSignalQuality(_ value: PlaybackSignal) {
        guard canEditLiveItinerary else { return }
        signalQuality = value
    }
    func dropSignal(for seconds: Double) {
        guard canEditLiveItinerary, seconds.isFinite, (1...600).contains(seconds) else { return }
        if !signalGapActive { recordings.markGap("Signal dropout") }
        signalReturnsAt = ProcessInfo.processInfo.systemUptime + seconds
        signalGapActive = true
    }

    private func checkpointPlan() {
        guard let itinerary, let tripStore else { return }
        let revision = UUID()
        checkpointRevision = revision
        tripStore.save(.init(revision: revision, name: routeName, usesDevice: !isConfiguredPreview,
                             legs: itinerary.legs, departure: departure), cursor: itinerary.cursor)
        lastCheckpointTime = ProcessInfo.processInfo.systemUptime
        recoverableTripName = routeName
    }

    private func checkpointCursor(at now: Double) {
        guard let checkpointRevision, let cursor = itinerary?.cursor else { return }
        tripStore?.saveCursor(revision: checkpointRevision, name: routeName, cursor)
        lastCheckpointTime = now
    }

    func discardInterruptedTrip() {
        guard !running, !busy else { return }
        checkpointRevision = nil; recoverableTripName = nil
        tripStore?.clear()
    }

    func resumeInterruptedTrip() async {
        let operation = interactionReport.begin(.recovery, .restoreTrip, diagnosticState)
        guard let tripStore, recoverableTripName != nil, !running, !busy, !stopping, !recoveryNeeded,
              !recordings.realActive else {
            outcome(operation, .blocked, recoveryNeeded ? .recoveryRequired : .notReady)
            return
        }
        let id = UUID()
        resumeID = id
        busy = true
        defer { if resumeID == id { resumeID = nil } }
        do {
            let (plan, cursor) = try await tripStore.read()
            var trip = try await Task.detached {
                try ItineraryPlayback(legs: plan.legs, restoring: cursor, at: 0)
            }.value
            busy = false
            guard resumeID == id, !stopping, !recoveryNeeded else { outcome(operation, .cancelled, .interrupted); return }
            let wanted: Mode = plan.usesDevice ? .device : .preview
            if mode != wanted {
                if connected { await resetConnection() }
                guard resumeID == id, !stopping, !recoveryNeeded else { outcome(operation, .cancelled, .interrupted); return }
                mode = wanted
                outputModeChanged()
            }
            if !connected { await connect() }
            guard resumeID == id, canStartOutput else { outcome(operation, .blocked, .notReady); return }
            try trip.restartClock(at: ProcessInfo.processInfo.systemUptime)
            itinerary = trip
            departure = plan.departure
            routeName = plan.name; route = trip.displayPoints; hasLoadedGeometry = true
            checkpointRevision = plan.revision
            recordings.markGap("Resumed interrupted trip")
            startOutputLoop()
            outcome(operation, .succeeded)
        } catch {
            outcome(operation, .failed, .storage)
            busy = false
            status = "The interrupted trip could not be restored. You can discard it and use the saved planner draft."
        }
    }

    func stop(preservingTrip: Bool = false) async {
        guard !stopping else {
            let operation = interactionReport.begin(.output, .clear, diagnosticState)
            outcome(operation, .blocked, .busy)
            return
        }
        beginClearAudit(for: preservingTrip ? .recovery : .output)
        stopping = true
        resumeID = nil
        recordings.markGap("Output stopped")
        defer { stopping = false }
        if checkpointRevision != nil {
            if preservingTrip { checkpointCursor(at: ProcessInfo.processInfo.systemUptime) }
            else { tripStore?.clear(); recoverableTripName = nil }
        }
        let stoppingSession = session
        let clearing = Task { await stoppingSession?.stop() }
        outputID = nil
        loop?.cancel()
        await loop?.value
        resetPlayer()
        playbackStatus = "Stopped"
        let snapshot = await clearing.value
        if let snapshot, let stoppingSession { update(snapshot, from: stoppingSession) }
        else { status = recoveryNeeded ? "Connect to clear the previous device output" : "Stopped" }
        connected = false
        recordClearStatus(snapshot?.state)
        finishOutputObservation()
    }

    private func beginClearAudit(for category: ActivityCategory) {
        outcome(clearAudit, .cancelled, .interrupted)
        clearAudit = interactionReport.begin(category, .clear, diagnosticState)
    }

    private func recordClearStatus(_ state: LocationOutputState?) {
        switch state {
        case .awaitingRealLocation:
            outcome(clearAudit, .awaitingObservation)
            return
        case .disconnected, .restored: outcome(clearAudit, .succeeded)
        case nil: outcome(clearAudit, .blocked, recoveryNeeded ? .recoveryRequired : .notReady)
        default: outcome(clearAudit, .failed, .transport)
        }
        clearAudit = nil
    }

    func backgrounded() async {
        // Only the user's active location session may request background delivery.
        // Interruption detection in the sender records an execution gap and clears output.
        guard running, !isConfiguredPreview, !stopping, observer?.canContinueOutput != true else { return }
        await stop(preservingTrip: true)
        playbackStatus = "Interrupted · background location access unavailable"
    }

    func observe(_ observation: LocationObservation) async {
        recordings.captureReal(observation, simulationActive: running || recoveryNeeded || busy)
        guard let session else { return }
        await session.observe(observation)
        update(await session.snapshot(), from: session)
    }

    private func update(_ snapshot: LocationOutputSnapshot, from source: LocationOutputSession) {
        guard source === session, snapshot.revision > lastSnapshotRevision else { return }
        lastSnapshotRevision = snapshot.revision
        awaitingClearEvidence = snapshot.state == .awaitingRealLocation
        if !awaitingClearEvidence { observer?.finishRecoveryObservation() }
        let wasRecovering = recoveryNeeded
        if status != snapshot.message { status = snapshot.message }
        if planned != snapshot.plannedCoordinate { planned = snapshot.plannedCoordinate }
        if sent != snapshot.sentCoordinate { sent = snapshot.sentCoordinate }
        // Active device output also needs cleanup after process death, but should not block its next write.
        let needsRecovery = snapshot.state == .recoveryNeeded || snapshot.state == .awaitingRealLocation
        if recoveryNeeded != needsRecovery { recoveryNeeded = needsRecovery }
        if recoveryNeeded && connected { connected = false }
        else if (snapshot.state == .ready || snapshot.state == .active) && !connected { connected = true }
        else if (snapshot.state == .disconnected || snapshot.state == .restored) && connected { connected = false }
        if !isConfiguredPreview, defaults.bool(forKey: Self.recoveryKey) != snapshot.recoveryNeeded {
            defaults.set(snapshot.recoveryNeeded, forKey: Self.recoveryKey)
        }
        if wasRecovering && snapshot.state == .restored {
            if clearAudit != nil { recordClearStatus(.restored) }
            else { interactionReport.event(.recovery, .succeeded, state: diagnosticState) }
        }
    }

    private func persistPossibleWrite() {
        if !isConfiguredPreview, !defaults.bool(forKey: Self.recoveryKey) { defaults.set(true, forKey: Self.recoveryKey) }
    }

    func use(_ point: Coordinate) {
        guard !running, !busy else { return }
        latitude = String(format: "%.7f", point.lat)
        longitude = String(format: "%.7f", point.lng)
    }

    @discardableResult
    func reviseSaved(at index: Int, expected: SavedScenario, replacement: SavedScenario?) async -> Bool {
        let operation = interactionReport.begin(.saved, replacement == nil ? .deleteSaved : .updateSaved, diagnosticState)
        guard !libraryBusy, let store else { status = "Saved library is busy or unavailable"; outcome(operation, .blocked, libraryBusy ? .busy : .storage); return false }
        libraryBusy = true
        libraryRevision &+= 1
        defer { libraryBusy = false }
        do {
            saved = try await store.revise(at: index, expected: expected, replacement: replacement)
            canUndoLibrary = (try? await store.canUndo()) == true
            status = replacement == nil ? "Item deleted" : "Saved changes"
            outcome(operation, .succeeded)
            return true
        } catch {
            outcome(operation, .failed, error is SavedLibraryError ? .duplicateName : (error is BackupError ? .invalidInput : .storage))
            status = error.localizedDescription
            return false
        }
    }

    @discardableResult func saveScenario(_ item: SavedScenario) async -> Bool {
        let operation = interactionReport.begin(.saved, .saveCopy, diagnosticState)
        guard !libraryBusy, let store else { status = "Local storage is busy or unavailable"; outcome(operation, .blocked, libraryBusy ? .busy : .storage); return false }
        libraryBusy = true; libraryRevision &+= 1
        defer { libraryBusy = false }
        do {
            saved = try await store.append(item, requireUniqueName: true)
            canUndoLibrary = (try? await store.canUndo()) == true
            status = "Saved " + item.name
            outcome(operation, .succeeded)
            return true
        } catch let error as SavedLibraryError {
            outcome(operation, .blocked, .duplicateName); status = error.localizedDescription; return false
        } catch {
            outcome(operation, .failed, error is BackupError ? .invalidInput : .storage); status = "Could not save " + item.name; return false
        }
    }

    func undoLibrary() async {
        guard !libraryBusy, let store else { return }
        let operation = interactionReport.begin(.saved, .updateSaved, diagnosticState)
        libraryBusy = true; libraryRevision &+= 1
        defer { libraryBusy = false }
        do {
            saved = try await store.undo(expected: saved)
            canUndoLibrary = false; status = "Last library change undone"
            outcome(operation, .succeeded)
        } catch {
            await reloadSaved()
            status = error.localizedDescription
            outcome(operation, .failed, .storage)
        }
    }

    func savePoint() async {
        guard let point = coordinate, !savedName.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty,
              savedName.count <= 160 else { status = "Enter a name and valid coordinates before saving"; return }
        let item = SavedScenario(id: UUID().uuidString, name: savedName, kind: .place,
            createdAt: Int64(Date().timeIntervalSince1970 * 1000), dest: point, destName: savedName)
        if await saveScenario(item) { status = "Place saved; playback has not started" }
    }

    func load(_ item: SavedScenario) {
        guard !running, !busy, !recoveryNeeded else { return }
        if item.kind == .place, let dest = item.dest {
            hasLoadedGeometry = false
            use(dest); route = []; routeName = "Synthetic test route"; status = "Saved place loaded; press Set test point to send it"
        } else if let archived = item.frozenRoute, !archived.points.isEmpty {
            hasLoadedGeometry = true
            use(archived.points[0]); route = archived.points; routeName = item.name
            duration = String(Int(min(3600, max(1, archived.seconds))))
            status = "Route loaded in output diagnostics. Open it under Saved to run its planner settings."
        } else { status = "Open this item in Saved to prepare its route in the planner." }
    }

    func importBackup(from url: URL) async {
        let operation = interactionReport.begin(.backup, .importBackup, diagnosticState)
        guard !libraryBusy, let store else { status = "Local storage is busy or unavailable"; outcome(operation, .blocked, libraryBusy ? .busy : .storage); return }
        libraryBusy = true
        libraryRevision &+= 1
        defer { libraryBusy = false }
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        do {
            let values = try url.resourceValues(forKeys: [.fileSizeKey])
            guard let size = values.fileSize, size <= 2 * 1024 * 1024 else { throw CocoaError(.fileReadTooLarge) }
            let file = try FileHandle(forReadingFrom: url)
            defer { try? file.close() }
            saved = try await store.importBackup(file.read(upToCount: 2 * 1024 * 1024 + 1) ?? Data())
            canUndoLibrary = (try? await store.canUndo()) == true
            status = "Backup imported; no playback started"
            outcome(operation, .succeeded)
        } catch {
            outcome(operation, .failed, error is BackupError ? .invalidBackup : .storage)
            status = "Invalid or unreadable backup. The previous saved library is unchanged."
        }
    }

    func exportBackup() async -> Data? {
        let operation = interactionReport.begin(.backup, .exportBackup, diagnosticState)
        guard let store else { outcome(operation, .blocked, .storage); return nil }
        do {
            let data = try await store.exportBackup()
            outcome(operation, .succeeded)
            return data
        } catch { outcome(operation, .failed, .storage); status = "Unable to export saved plans"; return nil }
    }

    func importPairing(from url: URL) {
        guard canEditDeviceSetup else { return }
        do { try PrivateFiles.importPairing(from: url); pairingImported = true; setupChanged(); status = "Remote Pairing file stored privately on this device" }
        catch let error as RemotePairingFileError { status = error.localizedDescription }
        catch { status = "Remote Pairing file could not be imported. Select a readable file prepared for this iPhone." }
    }

    func setupChanged() {
        guard canEditDeviceSetup else { return }
        awaitingClearEvidence = false
        observer?.finishRecoveryObservation()
        // Retain the durable recovery marker. A replacement session may connect only for clear.
        defaults.set(deviceMethod.rawValue, forKey: "deviceConnectionMethod")
        if deviceMethod == .tunnel {
            defaults.set(host, forKey: "remotePairingHost")
            defaults.set(port, forKey: "remotePairingPort")
        }
        session = nil
        lastSnapshotRevision = 0
        connected = false
    }

    func outputModeChanged() {
        guard canChangeSetup else { return }
        session = nil
        lastSnapshotRevision = 0
        planned = nil
        sent = nil
        status = mode == .preview ? "Preview selected. Connect to begin; device location will not change." : "iPhone output selected. Connect with device setup to begin."
    }

    private func reloadSaved() async {
        let revision = libraryRevision
        do {
            let items = try await store?.load() ?? []
            let undoAvailable = (try? await store?.canUndo()) == true
            if revision == libraryRevision { saved = items; canUndoLibrary = undoAvailable }
        } catch {
            if revision == libraryRevision { status = "Saved library cannot be read. It has been preserved; import a valid backup to replace it." }
        }
    }
}
