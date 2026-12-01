import Foundation
import ZIPFoundation

/// Only named GTFS tables are read. No paths from a ZIP file are written to disk.
struct RegionalTransitArchive {
    private let archive: Archive
    private let entries: [String: Entry]
    private static let tables: Set<String> = ["agency", "routes", "stops", "trips", "stop_times", "shapes",
        "calendar", "calendar_dates", "transfers", "frequencies"]

    init(_ data: Data) throws {
        guard !data.isEmpty, data.count <= 96 * 1024 * 1024 else { throw TransitError("Choose a GTFS ZIP under 96 MB.") }
        let zip = try Archive(data: data, accessMode: .read)
        var selected: [String: Entry] = [:], total: UInt64 = 0
        for (i, entry) in zip.enumerated() {
            guard i < 1024 else { throw TransitError("This ZIP contains too many files.") }
            guard entry.path.hasSuffix(".txt") else { continue }
            let table = String(entry.path.dropLast(4))
            guard Self.tables.contains(table) else { continue }
            guard entry.type == .file, entry.uncompressedSize <= 256 << 20, entry.uncompressedSize <= (512 << 20) - total, selected[table] == nil else {
                throw TransitError("GTFS tables must be unique files within the supported size limit.")
            }
            total += entry.uncompressedSize
            selected[table] = entry
        }
        guard selected["calendar"] != nil || selected["calendar_dates"] != nil else { throw TransitError("The GTFS ZIP is missing its service calendar.") }
        self.archive = zip; entries = selected
    }

    struct Row {
        let columns: [String: Int]
        let fields: [String]
        subscript(_ key: String) -> String {
            guard let i = columns[key], fields.indices.contains(i) else { return "" }
            return fields[i]
        }
    }

    func read(_ table: String, requiring required: [String], optional: Bool = false,
              limit: Int = 250_000, _ consume: (Row) throws -> Void) throws {
        guard let entry = entries[table] else {
            if optional { return }
            throw TransitError("Missing GTFS table: " + table + ".txt")
        }
        let size = Int(entry.uncompressedSize)
        var data = Data(capacity: size)
        let crc = try archive.extract(entry, bufferSize: 65536) { chunk in
            try Task.checkCancellation()
            guard chunk.count <= size - data.count else { throw TransitError("GTFS ZIP sizes are inconsistent.") }
            data.append(chunk)
        }
        guard data.count == size, crc == entry.checksum else { throw TransitError("GTFS ZIP checksum failed.") }
        var columns: [String: Int] = [:], rows = 0
        try data.withUnsafeBytes { (raw: UnsafeRawBufferPointer) in
            let b = raw.bindMemory(to: UInt8.self)
            var i = b.starts(with: [0xEF,0xBB,0xBF]) ? 3 : 0
            while i < b.count {
                if b[i] == 10 || b[i] == 13 { i += 1; continue }
                var fields = [String]()
                while true {
                    guard fields.count < 200 else { throw TransitError("Too many columns in " + table) }
                    let quoted = i < b.count && b[i] == 34
                    if quoted { i += 1 }
                    let start = i
                    var doubled = false
                    while i < b.count {
                        let c = b[i]
                        if quoted && c == 34 {
                            if i + 1 < b.count && b[i+1] == 34 { doubled = true; i += 2; continue }
                            break
                        }
                        if !quoted && (c == 44 || c == 10 || c == 13) { break }
                        i += 1
                    }
                    guard i - start <= 65_536 else { throw TransitError("A field is too long in " + table) }
                    // Some agency exports align coordinates and times with spaces.
                    var first = start, end = i
                    while first < end && (b[first] == 32 || b[first] == 9) { first += 1 }
                    while end > first && (b[end-1] == 32 || b[end-1] == 9) { end -= 1 }
                    var field = String(decoding: b[first..<end], as: UTF8.self)
                    if doubled { field = field.replacingOccurrences(of: "\"\"", with: "\"") }
                    fields.append(field)
                    if quoted {
                        guard i < b.count else { throw TransitError("An incomplete CSV field was found in " + table) }
                        i += 1
                    }
                    if i == b.count { break }
                    let separator = b[i]; i += 1
                    if separator == 10 || separator == 13 { break }
                    guard separator == 44 else { throw TransitError("Malformed CSV in " + table) }
                }
                if columns.isEmpty {
                    for (index, name) in fields.enumerated() {
                        guard columns.updateValue(index, forKey: name) == nil else { throw TransitError("Duplicate GTFS column in " + table) }
                    }
                    guard required.allSatisfy({ columns[$0] != nil }) else { throw TransitError("Missing required columns in " + table) }
                } else {
                    rows += 1
                    guard rows <= limit else { throw TransitError("This " + table + " table exceeds the on-device limit.") }
                    if rows % 2048 == 0 { try Task.checkCancellation() }
                    try consume(Row(columns: columns, fields: fields))
                }
            }
        }
        guard !columns.isEmpty else { throw TransitError("Empty GTFS table: " + table) }
    }
}
