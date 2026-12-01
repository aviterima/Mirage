import Foundation

/// Only these categories can enter a diagnostic report. Coordinates, user text,
/// pairing material and provider responses have no representation in the format.
public enum ActivityCategory: String, Codable, Sendable {
    case session, screen, output, recovery, search, plan, saved, stops, backup, recording, voice, marker
}

public enum ActivityResult: String, Codable, Sendable {
    case open, request, ready, active, interrupted, stop, pause, resume, load, edit, save, remove, move, mark
}

public struct ActivityEvent: Codable, Sendable {
    public var time: Date
    public var category: ActivityCategory
    public var result: ActivityResult
    public var marker: UUID?
}

public struct InteractionAudit: Codable, Sendable {
    public private(set) var events: [ActivityEvent] = []
    public private(set) var enabled = false
    public init() {}
    public mutating func setEnabled(_ value: Bool) { enabled = value }
    public mutating func clear() { events.removeAll() }

    @discardableResult
    public mutating func record(_ category: ActivityCategory, _ result: ActivityResult, at time: Date = Date()) -> UUID? {
        guard enabled else { return nil }
        let marker = category == .marker ? UUID() : nil
        events.append(ActivityEvent(time: time, category: category, result: result, marker: marker))
        if events.count > 300 { events.removeFirst(events.count - 300) }
        return marker
    }

    public func data() throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        encoder.outputFormatting = [.sortedKeys]
        return try encoder.encode(self)
    }

    public static func restore(from data: Data) throws -> Self {
        guard data.count <= 131_072 else { throw CocoaError(.fileReadTooLarge) }
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        let parsed = try decoder.decode(Self.self, from: data)
        guard parsed.events.count <= 300 else { throw CocoaError(.fileReadCorruptFile) }
        return parsed
    }
}
