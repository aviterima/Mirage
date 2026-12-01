import Foundation

// Saved templates intentionally omit transit timetables. A recovery file represents
// a particular in-progress journey and must reproduce the original schedule.
extension TravelMotion: Codable {
    private enum Keys: String, CodingKey { case kind, from, to, startsAt, sections }
    private enum Kind: String, Codable { case flight, transit }

    public init(from decoder: Decoder) throws {
        let c = try decoder.container(keyedBy: Keys.self)
        switch try c.decode(Kind.self, forKey: .kind) {
        case .flight: self = .flight(try FlightProfile(from: c.decode(Coordinate.self, forKey: .from),
                                                      to: c.decode(Coordinate.self, forKey: .to)))
        case .transit:
            let rows = try c.decode([Section].self, forKey: .sections)
            self = .transit(try TransitJourney(startsAt: c.decode(Date.self, forKey: .startsAt),
                sections: rows.map { row in
                    let vehicle = row.vehicle.flatMap(TransitVehicle.init(rawValue:))
                    if row.vehicle != nil && vehicle == nil { throw PlaybackError.invalidRoute }
                    return TransitSection(points: row.points, departure: row.departure, arrival: row.arrival,
                                          label: row.label, vehicle: vehicle, originName: row.originName)
                }))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var c = encoder.container(keyedBy: Keys.self)
        switch self {
        case .flight(let f):
            try c.encode(Kind.flight, forKey: .kind)
            try c.encode(f.from, forKey: .from)
            try c.encode(f.to, forKey: .to)
        case .transit(let t):
            try c.encode(Kind.transit, forKey: .kind)
            try c.encode(t.startsAt, forKey: .startsAt)
            try c.encode(t.sections.map { Section(points: $0.points, departure: $0.departure, arrival: $0.arrival,
                label: $0.label, vehicle: $0.vehicle?.rawValue, originName: $0.originName) }, forKey: .sections)
        }
    }

    private struct Section: Codable {
        let points: [Coordinate]
        let departure: Date, arrival: Date
        let label: String, vehicle: String?, originName: String
    }
}

/// The geometry and the lightweight cursor share a revision. A partial write can
/// never combine a new route with the old route's elapsed time.
public final class TripRecoveryStore: @unchecked Sendable {
    public struct Plan: Codable, Sendable {
        public let revision: UUID, name: String, usesDevice: Bool, legs: [ItineraryLeg]
        public let departure: Date?
        public init(revision: UUID, name: String, usesDevice: Bool, legs: [ItineraryLeg], departure: Date?) {
            self.revision = revision; self.name = name; self.usesDevice = usesDevice; self.legs = legs; self.departure = departure
        }
    }
    private struct SavedCursor: Codable {
        let revision: UUID, name: String
        let cursor: ItineraryPlayback.Cursor
    }
    private let directory: URL
    private let queue = DispatchQueue(label: "com.mirage.trip-recovery", qos: .utility)
    public init(directory: URL) { self.directory = directory }
    public var pendingName: String? {
        queue.sync { (try? read(SavedCursor.self, file: "journey-progress", limit: 4096))?.name }
    }
    public func save(_ plan: Plan, cursor: ItineraryPlayback.Cursor) {
        queue.async {
            do {
                try FileManager.default.createDirectory(at: self.directory, withIntermediateDirectories: true)
                try self.write(plan, file: "journey-plan")
                try self.write(SavedCursor(revision: plan.revision, name: plan.name, cursor: cursor), file: "journey-progress")
            } catch { /* A later save retries; no partial pair is eligible to resume. */ }
        }
    }
    public func saveCursor(revision: UUID, name: String, _ cursor: ItineraryPlayback.Cursor) {
        queue.async { try? self.write(SavedCursor(revision: revision, name: name, cursor: cursor), file: "journey-progress") }
    }
    public func read() async throws -> (Plan, ItineraryPlayback.Cursor) {
        try await withCheckedThrowingContinuation { result in
            queue.async {
                result.resume(with: Result {
                    let plan = try self.read(Plan.self, file: "journey-plan", limit: 64*1024*1024)
                    let saved = try self.read(SavedCursor.self, file: "journey-progress", limit: 4096)
                    guard plan.revision == saved.revision else { throw PlaybackError.invalidTransition }
                    return (plan, saved.cursor)
                })
            }
        }
    }
    public func clear() {
        queue.async {
            for file in ["journey-plan", "journey-progress"] {
                try? FileManager.default.removeItem(at: self.directory.appendingPathComponent(file))
            }
        }
    }
    private func read<T: Decodable>(_ type: T.Type, file: String, limit: Int) throws -> T {
        let handle = try FileHandle(forReadingFrom: directory.appendingPathComponent(file))
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: limit + 1), data.count <= limit else { throw PlaybackError.invalidRoute }
        return try PropertyListDecoder().decode(type, from: data)
    }
    private func write<T: Encodable>(_ value: T, file: String) throws {
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        var options: Data.WritingOptions = [.atomic]
        #if os(iOS)
        options.insert(.completeFileProtectionUntilFirstUserAuthentication)
        #endif
        try encoder.encode(value).write(to: directory.appendingPathComponent(file), options: options)
    }
}

public enum PlaybackSignal: String, CaseIterable, Sendable {
    case good = "Good", urban = "Urban", poor = "Poor", indoor = "Indoor"
    public func jittered(_ coordinate: Coordinate, at time: Double) -> Coordinate {
        guard coordinate.isValid, time.isFinite else { return coordinate }
        let radius: Double
        switch self { case .good: return coordinate; case .urban: radius = 4; case .poor: radius = 12; case .indoor: radius = 20 }
        let distance = radius * (0.5 + 0.5*sin(time * 0.7))
        let bearing = time * 1.7, delta = distance / 6_371_000
        let lat = coordinate.lat * .pi / 180, lon = coordinate.lng * .pi / 180
        let resultLat = asin(max(-1,min(1,sin(lat)*cos(delta)+cos(lat)*sin(delta)*cos(bearing))))
        let resultLon = lon + atan2(sin(bearing)*sin(delta)*cos(lat), cos(delta)-sin(lat)*sin(resultLat))
        return Coordinate(lat: resultLat * 180 / .pi, lng: (resultLon*180 / .pi + 540).truncatingRemainder(dividingBy: 360) - 180)
    }
}
