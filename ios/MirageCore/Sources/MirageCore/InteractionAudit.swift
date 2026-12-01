import Foundation

/// An audit event accepts only closed categories, random correlation IDs and
/// bounded counters. Location samples, provider messages and user input have no field.
public enum ActivityCategory: String, Codable, Sendable {
    case session, screen, output, recovery, search, plan, saved, stops, backup, recording, voice, marker
}

public enum ActivityResult: String, Codable, Sendable {
    case open, request, ready, active, interrupted, stop, pause, resume, load, edit, save, remove, move, mark
    case succeeded, failed, blocked, cancelled, awaitingObservation, recoveryPending
}

public enum ActivityControl: String, Codable, Sendable {
    case connect, clear, restoreTrip, saveCopy, updateSaved, deleteSaved, importBackup, exportBackup
}

public enum ActivityReason: String, Codable, Sendable {
    case busy, recordingActive, recoveryRequired, pairingRequired, unavailable, invalidInput, transport, storage
    case invalidBackup, duplicateName, interrupted, notReady
}

public struct ActivityState: Codable, Sendable, Equatable {
    public enum Output: String, Codable, Sendable { case preview, direct, tunnel }
    public let output: Output
    public let connected: Bool
    public let playing: Bool
    public let paused: Bool
    public let recoveryRequired: Bool
    public let interruptedTrip: Bool
    public let recording: Bool

    public init(output: Output, connected: Bool, playing: Bool, paused: Bool, recoveryRequired: Bool,
                interruptedTrip: Bool, recording: Bool) {
        self.output = output; self.connected = connected; self.playing = playing; self.paused = paused
        self.recoveryRequired = recoveryRequired; self.interruptedTrip = interruptedTrip; self.recording = recording
    }
}

public struct ActivityOperation: Sendable {
    fileprivate let id: UUID, category: ActivityCategory, control: ActivityControl, uptime: Double
}

public struct ActivityEvent: Codable, Sendable {
    public let time: Date
    public let category: ActivityCategory
    public let result: ActivityResult
    public let marker: UUID?
    public let session: UUID?
    public let operation: UUID?
    public let control: ActivityControl?
    public let reason: ActivityReason?
    public let state: ActivityState?
    public let elapsedMs: Int?
}

public struct InteractionAudit: Codable, Sendable {
    public static let maximumBytes = 524_288
    public private(set) var events: [ActivityEvent] = []
    public private(set) var enabled = false
    private var session = UUID()
    private var pending: Set<UUID> = []
    private enum CodingKeys: CodingKey { case enabled, events }
    public init() {}
    public mutating func setEnabled(_ value: Bool) {
        if enabled != value { pending.removeAll(); session = UUID() }
        enabled = value
    }
    public mutating func clear() { events.removeAll(); pending.removeAll(); session = UUID() }

    private mutating func append(_ event: ActivityEvent) {
        events.append(event)
        if events.count > 300 {
            let old = events.removeFirst()
            if old.result == .request, let id = old.operation { pending.remove(id) }
        }
    }

    @discardableResult
    public mutating func record(_ category: ActivityCategory, _ result: ActivityResult, state: ActivityState? = nil,
                                at time: Date = Date()) -> UUID? {
        guard enabled else { return nil }
        let marker = category == .marker ? UUID() : nil
        append(ActivityEvent(time: time, category: category, result: result, marker: marker, session: session,
                             operation: nil, control: nil, reason: nil, state: state, elapsedMs: nil))
        return marker
    }

    public mutating func begin(_ category: ActivityCategory, control: ActivityControl, state: ActivityState,
                               uptime: Double = ProcessInfo.processInfo.systemUptime) -> ActivityOperation? {
        guard enabled else { return nil }
        let op = ActivityOperation(id: UUID(), category: category, control: control, uptime: uptime)
        pending.insert(op.id)
        append(ActivityEvent(time: Date(), category: category, result: .request, marker: nil, session: session,
                             operation: op.id, control: control, reason: nil, state: state, elapsedMs: nil))
        return op
    }

    /// A transport reply to clear keeps an operation open for independently observed
    /// recovery. Pause, clear and relaunch invalidate all in-flight tokens.
    @discardableResult
    public mutating func outcome(_ operation: ActivityOperation?, _ result: ActivityResult, reason: ActivityReason? = nil,
                                 state: ActivityState, uptime: Double = ProcessInfo.processInfo.systemUptime) -> Bool {
        guard enabled, let op = operation, pending.contains(op.id) else { return false }
        if result != .awaitingObservation { pending.remove(op.id) }
        let ms = (uptime - op.uptime) * 1000
        let elapsed = ms.isFinite ? Int(max(0, min(ms, 86_400_000))) : nil
        append(ActivityEvent(time: Date(), category: op.category, result: result, marker: nil, session: session,
                             operation: op.id, control: op.control, reason: reason, state: state, elapsedMs: elapsed))
        return true
    }

    public struct Build: Codable, Sendable {
        public let appMajor: UInt16, appMinor: UInt16, appPatch: UInt16, buildNumber: UInt32
        public let systemMajor: UInt16, systemMinor: UInt16
        public init?(appVersion: String, buildNumber: String, system: OperatingSystemVersion) {
            let parts = appVersion.split(separator: ".", omittingEmptySubsequences: false)
            guard (1...3).contains(parts.count), let build = UInt32(buildNumber),
                  let major = UInt16(exactly: system.majorVersion), let minor = UInt16(exactly: system.minorVersion) else { return nil }
            var version = parts.compactMap { UInt16($0) }
            guard version.count == parts.count else { return nil }
            while version.count < 3 { version.append(0) }
            appMajor = version[0]; appMinor = version[1]; appPatch = version[2]
            self.buildNumber = build; systemMajor = major; systemMinor = minor
        }
    }

    public func data(build: Build? = nil) throws -> Data {
        struct Report: Encodable {
            let schemaVersion: Int, enabled: Bool, events: [ActivityEvent], exportedWith: Build?
        }
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(Report(schemaVersion: 2, enabled: enabled, events: events, exportedWith: build))
    }

    public static func restore(from data: Data) throws -> Self {
        guard data.count <= maximumBytes else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let parsed = try decoder.decode(Self.self, from: data)
        guard parsed.events.count <= 300 else { throw CocoaError(.fileReadCorruptFile) }
        return parsed
    }
}
