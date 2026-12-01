import Foundation

/// Private editor state. The Android library interchange continues to use BackupCodec.
public struct PlannerDraft: Codable, Equatable {
    var version = 1
    public let kind: ScenarioKind
    public let mode: TravelMode
    public let realism: Realism
    public let name: String
    public let query: String
    public let departure: Date?
    public let stops: [SavedStop]
    public let needsRealOrigin: Bool
    public let source: SavedScenario?
    public let originUsesReal: Bool?
    public let editingStart: Bool
    public let editingIndex: Int?

    public init(kind: ScenarioKind, mode: TravelMode, realism: Realism, name: String, query: String,
                departure: Date?, stops: [SavedStop], needsRealOrigin: Bool, source: SavedScenario?,
                editingStart: Bool, editingIndex: Int?, originUsesReal: Bool? = nil) {
        self.kind = kind
        self.mode = mode
        self.realism = realism
        self.name = name
        self.query = query
        self.departure = departure
        self.stops = stops
        self.needsRealOrigin = needsRealOrigin
        self.source = source
        self.editingStart = editingStart
        self.editingIndex = editingIndex
        self.originUsesReal = originUsesReal
    }
}

public struct PlannerDraftFile {
    let url: URL
    static let maxBytes = 8 * 1024 * 1024
    public init(url: URL) { self.url = url }

    public func read() throws -> PlannerDraft? {
        guard FileManager.default.fileExists(atPath: url.path) else { return nil }
        let file = try FileHandle(forReadingFrom: url)
        defer { try? file.close() }
        let data = try file.read(upToCount: Self.maxBytes + 1) ?? Data()
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileReadTooLarge) }
        let draft = try JSONDecoder().decode(PlannerDraft.self, from: data)
        guard draft.version == 1, draft.stops.count <= 101, draft.stops.allSatisfy({ $0.point.isValid }) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return draft
    }

    public func write(_ draft: PlannerDraft) throws {
        let data = try JSONEncoder().encode(draft)
        guard data.count <= Self.maxBytes else { throw CocoaError(.fileWriteOutOfSpace) }
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        #if os(iOS)
        try data.write(to: url, options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        var local = url
        var flags = URLResourceValues()
        flags.isExcludedFromBackup = true
        try local.setResourceValues(flags)
        #else
        try data.write(to: url, options: .atomic)
        #endif
    }
}
