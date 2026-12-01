import Foundation
import MirageCore

enum RegionalFeed: String, CaseIterable, Identifiable {
    case phoenix, sanDiego
    var id: Self { self }
    var title: String { self == .phoenix ? "Phoenix · Valley Metro" : "San Diego · MTS" }
    var url: URL {
        switch self {
        case .phoenix: return URL(string: "https://www.phoenixopendata.com/dataset/3eae9a4a-98b9-40c8-8df7-8c00c1756235/resource/28ccc0a5-49c8-495c-b91f-193de5ce2cb7/download/googletransit.zip")!
        case .sanDiego: return URL(string: "https://www.sdmts.com/google_transit_files/google_transit.zip")!
        }
    }
    var source: URL {
        switch self {
        case .phoenix: return URL(string: "https://www.phoenixopendata.com/dataset/valley-metro-bus-schedule")!
        case .sanDiego: return URL(string: "https://www.sdmts.com/business-center/app-developers")!
        }
    }
    func covers(_ p: Coordinate) -> Bool {
        switch self {
        case .phoenix: return (32.80...34.02).contains(p.lat) && (-113.00 ... -111.25).contains(p.lng)
        case .sanDiego: return (32.50...33.51).contains(p.lat) && (-117.65 ... -116.00).contains(p.lng)
        }
    }
}

actor RegionalTransit {
    static let shared = RegionalTransit()
    static let imported = "imported"
    static let selection = "regionalTransitUseImport"
    private static let limit = 64 * 1024 * 1024
    private let directory = FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
        .appendingPathComponent("TransitSchedules", isDirectory: true)
    private var cached: (id: String, timetable: RegionalTimetable)?
    private var downloads: [RegionalFeed: Task<String, Error>] = [:]

    static func route(from origin: Coordinate, to destination: SavedStop, departure: Date) async throws -> ArchivedRoute {
        try await shared.makeRoute(from: origin, to: destination, departure: departure)
    }

    private func makeRoute(from origin: Coordinate, to destination: SavedStop, departure: Date) async throws -> ArchivedRoute {
        let end = destination.entrance ?? destination.point
        let table: RegionalTimetable
        if UserDefaults.standard.bool(forKey: Self.selection) {
            table = try load(Self.imported)
        } else if let feed = RegionalFeed.allCases.first(where: { $0.covers(origin) && $0.covers(end) }) {
            if !FileManager.default.fileExists(atPath: file(feed.rawValue).path) {
                _ = try await download(feed)
            }
            table = try load(feed.rawValue)
        } else {
            throw TransitError("For this region, import an agency’s GTFS timetable or enter its MOTIS service in Setup.")
        }
        try Task.checkCancellation()
        let deadline = destination.arriveByMillis.map { Date(timeIntervalSince1970: Double($0) / 1000) }
        return try table.journey(from: origin, to: end, departure: departure, arriveBy: deadline,
                                 preference: destination.routingTransitPref).archive()
    }

    private func file(_ id: String) -> URL { directory.appendingPathComponent(id + ".zip") }

    func findStops(_ text: String, near: Coordinate?) throws -> [(name: String, point: Coordinate)]? {
        let id: String
        if UserDefaults.standard.bool(forKey: Self.selection) { id = Self.imported }
        else if let near, let feed = RegionalFeed.allCases.first(where: { $0.covers(near) }) {
            id = feed.rawValue
        } else if let cached, cached.id != Self.imported {
            id = cached.id
        } else {
            let available = dates().filter { $0.key != Self.imported }
            guard let newest = available.max(by: { $0.value < $1.value }) else { return nil }
            id = newest.key
        }
        guard FileManager.default.fileExists(atPath: file(id).path) else { return nil }
        let table = try load(id)
        try Task.checkCancellation()
        return table.matchingStops(text, near: near)
    }

    private func read(_ url: URL) throws -> Data {
        guard let bytes = try url.resourceValues(forKeys: [.fileSizeKey]).fileSize, (1...Self.limit).contains(bytes) else {
            throw TransitError("Choose a GTFS ZIP file of 64 MB or less.")
        }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: Self.limit + 1), data.count == bytes else {
            throw TransitError("The timetable could not be read. Please try again.")
        }
        return data
    }

    private func load(_ id: String) throws -> RegionalTimetable {
        if let cached, cached.id == id { return cached.timetable }
        let timetable = try RegionalTimetable(zip: read(file(id)))
        cached = (id, timetable)
        return timetable
    }

    /// Validate a replacement before atomically replacing the previously usable timetable.
    private func store(_ data: Data, id: String) throws -> String {
        let table = try RegionalTimetable(zip: data)
        try Task.checkCancellation()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try data.write(to: file(id), options: [.atomic, .completeFileProtectionUntilFirstUserAuthentication])
        cached = (id, table)
        return table.agencyName
    }

    func install(_ url: URL) throws -> String {
        let access = url.startAccessingSecurityScopedResource()
        defer { if access { url.stopAccessingSecurityScopedResource() } }
        let name = try store(read(url), id: Self.imported)
        UserDefaults.standard.set(true, forKey: Self.selection)
        return name
    }

    func download(_ feed: RegionalFeed) async throws -> String {
        if let running = downloads[feed] { return try await running.value }
        let task = Task {
            var request = URLRequest(url: feed.url)
            request.timeoutInterval = 90
            let (url, response) = try await URLSession.shared.download(for: request)
            defer { try? FileManager.default.removeItem(at: url) }
            guard let http = response as? HTTPURLResponse, http.statusCode == 200 else {
                throw TransitError("The agency timetable could not be downloaded. Retry or import a GTFS ZIP in Setup.")
            }
            return try store(read(url), id: feed.rawValue)
        }
        downloads[feed] = task
        defer { downloads[feed] = nil }
        return try await task.value
    }

    func dates() -> [String: Date] {
        var dates: [String: Date] = [:]
        for id in RegionalFeed.allCases.map(\.rawValue) + [Self.imported] {
            dates[id] = try? file(id).resourceValues(forKeys: [.contentModificationDateKey]).contentModificationDate
        }
        return dates
    }
}
