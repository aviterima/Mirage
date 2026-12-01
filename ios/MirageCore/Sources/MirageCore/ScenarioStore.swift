import Foundation

/// Local template persistence, serialized through an actor. Import never starts playback.
/// The whole candidate is validated and encoded before an atomic replacement of the old file.
public actor ScenarioStore {
    public let fileURL: URL
    private let atomicWriter: @Sendable (Data, URL) throws -> Void

    public init(fileURL: URL) {
        self.fileURL = fileURL
        atomicWriter = { data, url in try data.write(to: url, options: .atomic) }
    }

    /// Fault injection is internal so production callers cannot replace the atomic writer.
    init(fileURL: URL, atomicWriter: @escaping @Sendable (Data, URL) throws -> Void) {
        self.fileURL = fileURL
        self.atomicWriter = atomicWriter
    }

    public func load() throws -> [SavedScenario] {
        guard FileManager.default.fileExists(atPath: fileURL.path) else { return [] }
        let handle = try FileHandle(forReadingFrom: fileURL)
        defer { try? handle.close() }
        // Read at most the limit plus one byte even if an external process replaced the file.
        let data = try handle.read(upToCount: BackupCodec.maxBytes + 1) ?? Data()
        return try BackupCodec.decode(data)
    }

    public func save(_ items: [SavedScenario]) throws {
        let data = try BackupCodec.encode(items)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try atomicWriter(data, fileURL)
    }

    /// Read/modify/write stays inside this actor without suspension. A stale UI cache
    /// cannot erase another saved item, and a corrupt existing file is never replaced.
    @discardableResult
    public func append(_ item: SavedScenario, requireUniqueName: Bool = false) throws -> [SavedScenario] {
        var items = try load()
        if requireUniqueName { try checkName(item.name, against: items) }
        items.append(item)
        try save(items)
        return items
    }

    /// Match the exact row the user saw. Older Android backups may have repeated or empty IDs.
    public func revise(at index: Int, expected: SavedScenario, replacement: SavedScenario?) throws -> [SavedScenario] {
        var items = try load()
        guard items.indices.contains(index), items[index] == expected else {
            throw BackupError.invalid("The saved item changed. Open it again and retry.")
        }
        if let replacement {
            if expected.name != replacement.name {
                try checkName(replacement.name, against: items.enumerated().compactMap { $0.offset == index ? nil : $0.element })
            }
            items[index] = replacement
        }
        else { items.remove(at: index) }
        try save(items)
        return items
    }

    private func checkName(_ candidate: String, against items: [SavedScenario]) throws {
        let name = candidate.trimmingCharacters(in: .whitespacesAndNewlines)
        if items.contains(where: { $0.name.trimmingCharacters(in: .whitespacesAndNewlines).caseInsensitiveCompare(name) == .orderedSame }) {
            throw SavedLibraryError.nameInUse
        }
    }

    @discardableResult
    public func importBackup(_ data: Data) throws -> [SavedScenario] {
        let items = try BackupCodec.decode(data)
        try save(items)
        return items
    }

    public func exportBackup() throws -> Data { try BackupCodec.encode(load()) }
}

public enum SavedLibraryError: LocalizedError {
    case nameInUse
    public var errorDescription: String? { "That name is already saved. Choose another name or edit the existing item." }
}
