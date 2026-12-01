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

    private struct UndoRecord: Codable {
        let before: Data
        let after: Data
    }

    private var undoFiles: [URL] {
        [fileURL.appendingPathExtension("undo"), fileURL.appendingPathExtension("undo-next")]
    }

    private func matchingUndo(_ current: Data) -> (file: URL, record: UndoRecord)? {
        for url in undoFiles {
            guard let handle = try? FileHandle(forReadingFrom: url) else { continue }
            defer { try? handle.close() }
            let maxSize = BackupCodec.maxBytes * 2 + 4096
            guard let data = try? handle.read(upToCount: maxSize + 1), data.count <= maxSize,
                  let record = try? PropertyListDecoder().decode(UndoRecord.self, from: data),
                  record.after == current, record.before != current else { continue }
            return (url, record)
        }
        return nil
    }

    public func canUndo() throws -> Bool { matchingUndo(try BackupCodec.encode(load())) != nil }

    public func undo(expected: [SavedScenario]) throws -> [SavedScenario] {
        let current = try load()
        guard current == expected, let match = matchingUndo(try BackupCodec.encode(current)) else {
            throw BackupError.invalid("The saved library changed. Refresh before restoring.")
        }
        let previous = try BackupCodec.decode(match.record.before)
        // Clear stale slots before the atomic rollback so a crash cannot enable a second undo.
        for file in undoFiles where file != match.file && FileManager.default.fileExists(atPath: file.path) {
            try FileManager.default.removeItem(at: file)
        }
        try atomicWriter(match.record.before, fileURL)
        try? FileManager.default.removeItem(at: match.file)
        return previous
    }

    private func writeChange(_ items: [SavedScenario], from previous: [SavedScenario], onlyRecency: Bool = false) throws {
        let before = try BackupCodec.encode(previous), after = try BackupCodec.encode(items)
        guard before != after else {
            if !FileManager.default.fileExists(atPath: fileURL.path) { try save(items) }
            return
        }
        let active = matchingUndo(before)
        if onlyRecency && active == nil { try save(items); return }
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        // Stage in the other slot. If writing the library fails, the previous undo still matches its contents.
        let slots = undoFiles
        let target = active?.file == slots[0] ? slots[1] : slots[0]
        let record = UndoRecord(before: onlyRecency ? (active?.record.before ?? before) : before, after: after)
        let encoder = PropertyListEncoder()
        encoder.outputFormat = .binary
        try atomicWriter(encoder.encode(record), target)
        try atomicWriter(after, fileURL)
        for file in slots where file != target { try? FileManager.default.removeItem(at: file) }
    }

    public func save(_ items: [SavedScenario]) throws {
        let data = try BackupCodec.encode(items)
        try FileManager.default.createDirectory(at: fileURL.deletingLastPathComponent(), withIntermediateDirectories: true)
        try atomicWriter(data, fileURL)
        for file in undoFiles { try? FileManager.default.removeItem(at: file) }
    }

    /// Read/modify/write stays inside this actor without suspension. A stale UI cache
    /// cannot erase another saved item, and a corrupt existing file is never replaced.
    @discardableResult
    public func append(_ item: SavedScenario, requireUniqueName: Bool = false) throws -> [SavedScenario] {
        let previous = try load()
        var items = previous
        if requireUniqueName { try checkName(item.name, against: items) }
        items.append(item)
        try writeChange(items, from: previous)
        return items
    }

    /// Match the exact row the user saw. Older Android backups may have repeated or empty IDs.
    public func revise(at index: Int, expected: SavedScenario, replacement: SavedScenario?) throws -> [SavedScenario] {
        let previous = try load()
        var items = previous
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
        var used = expected
        used.lastUsedAt = replacement?.lastUsedAt ?? expected.lastUsedAt
        try writeChange(items, from: previous, onlyRecency: replacement == used)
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
        // A valid import can also repair an unreadable existing database.
        if let previous = try? load() { try writeChange(items, from: previous) }
        else { try save(items) }
        return items
    }

    public func exportBackup() throws -> Data { try BackupCodec.encode(load()) }
}

public enum SavedLibraryError: LocalizedError {
    case nameInUse
    public var errorDescription: String? { "That name is already saved. Choose another name or edit the existing item." }
}
