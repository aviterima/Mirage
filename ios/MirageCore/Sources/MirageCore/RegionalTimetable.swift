import Foundation

public struct RegionalTimetable: Sendable {
    public let agencyName: String
    public let timezone: TimeZone
    struct Station: Sendable { let name: String; let point: Coordinate }
    struct Line: Sendable { let name: String; let vehicle: TransitVehicle }
    struct Call: Sendable {
        let station: Int32, order: Int32, arrival: Int32, departure: Int32
        let distance: Double?
        let pickup: Bool, dropoff: Bool
    }
    struct ShapePoint: Sendable { let order: Int; let point: Coordinate; let distance: Double? }
    struct Trip: Sendable {
        let line: Line, service: String, shape: String
        var calls: [Call] = []
        var fixedStarts: [Int32]?
    }
    struct ServiceDay: Sendable {
        var first = 0, last = 0, weekdays = 0
        var exceptions: [Int: Bool] = [:]
        func runs(on date: Int, weekday: Int) -> Bool {
            exceptions[date] ?? (date >= first && date <= last && weekdays & (1 << weekday) != 0)
        }
    }
    let stops: [Station], trips: [Trip], shapes: [String: [ShapePoint]], services: [String: ServiceDay]
    let tripsAt: [[Int]]
    // Indexed by station ID. -1 prohibits same-station changes; absent means a default 2-minute connection.
    let changes: [Int: Int]

    /// Returns actual boarding points from the active feed, including separate
    /// platforms with the same name. A blank search lists nearby stops.
    public func matchingStops(_ text: String, near anchor: Coordinate?, limit: Int = 12) -> [(name: String, point: Coordinate)] {
        let words = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard limit > 0, !words.isEmpty || anchor?.isValid == true else { return [] }
        let options: String.CompareOptions = [.diacriticInsensitive,.caseInsensitive]
        var matches: [(rank: Int, distance: Double, station: Int)] = []
        for i in stops.indices where !tripsAt[i].isEmpty {
            let stop = stops[i], rank: Int
            if words.isEmpty { rank = 0 }
            else if stop.name.compare(words, options: options) == .orderedSame { rank = 0 }
            else if let match = stop.name.range(of: words, options: options) { rank = match.lowerBound == stop.name.startIndex ? 1 : 2 }
            else { continue }
            let distance = anchor.flatMap { $0.isValid ? RoutePlayback.distance($0,stop.point) : nil } ?? 0
            matches.append((rank, distance, i))
        }
        matches.sort { a, b in
            if a.rank != b.rank { return a.rank < b.rank }
            if a.distance != b.distance { return a.distance < b.distance }
            if stops[a.station].name != stops[b.station].name { return stops[a.station].name < stops[b.station].name }
            return a.station < b.station
        }
        return matches.prefix(min(limit, 100)).map { (stops[$0.station].name, stops[$0.station].point) }
    }

    public init(zip: Data) throws {
        let source = try RegionalTransitArchive(zip)
        var names = Set<String>(), zones = Set<String>()
        try source.read("agency", requiring: ["agency_name", "agency_timezone"]) { r in
            names.insert(r["agency_name"]); zones.insert(r["agency_timezone"])
        }
        guard zones.count == 1, let zone = zones.first, let tz = TimeZone(identifier: zone) else {
            throw TransitError("GTFS agencies must share a valid agency time zone.")
        }
        timezone = tz; agencyName = names.sorted().joined(separator: ", ")
        var stationIDs: [String: Int] = [:], stations: [Station] = []
        try source.read("stops", requiring: ["stop_id","stop_name","stop_lat","stop_lon"]) { r in
            guard ["","0"].contains(r["location_type"]), let lat = Double(r["stop_lat"]), let lng = Double(r["stop_lon"]) else { return }
            let p = Coordinate(lat: lat, lng: lng), id = r["stop_id"]
            guard p.isValid, !id.isEmpty, stationIDs[id] == nil else { throw TransitError("Invalid or duplicate GTFS stop.") }
            stationIDs[id] = stations.count; stations.append(Station(name: r["stop_name"], point: p))
        }
        var lines: [String: Line] = [:]
        try source.read("routes", requiring: ["route_id","route_type"]) { r in
            let short = r["route_short_name"], long = r["route_long_name"]
            let vehicle: TransitVehicle
            switch Int(r["route_type"]) ?? -1 {
            case 0, 900...999: vehicle = .tram
            case 1, 400...499: vehicle = .subway
            case 2, 100...199: vehicle = .train
            case 3, 11, 200...299, 700...899: vehicle = .bus
            case 4, 1000...1099, 1200: vehicle = .ferry
            case 5,7,12: vehicle = .rail
            default: vehicle = .other
            }
            lines[r["route_id"]] = Line(name: short.isEmpty ? long : short, vehicle: vehicle)
        }
        var days: [String: ServiceDay] = [:]
        try source.read("calendar", requiring: ["service_id","start_date","end_date","sunday","monday","tuesday","wednesday","thursday","friday","saturday"], optional: true) { r in
            var s = ServiceDay()
            s.first = Int(r["start_date"]) ?? 0; s.last = Int(r["end_date"]) ?? 0
            for (i, day) in ["sunday","monday","tuesday","wednesday","thursday","friday","saturday"].enumerated() where r[day] == "1" { s.weekdays |= 1 << i }
            days[r["service_id"]] = s
        }
        try source.read("calendar_dates", requiring: ["service_id","date","exception_type"], optional: true, limit: 1_000_000) { r in
            guard let date = Int(r["date"]), ["1","2"].contains(r["exception_type"]) else { throw TransitError("Invalid GTFS service exception.") }
            days[r["service_id"], default: ServiceDay()].exceptions[date] = r["exception_type"] == "1"
        }
        var frequencyTrips: [String: [Int32]] = [:], frequencyCount = 0
        try source.read("frequencies", requiring: ["trip_id","start_time","end_time","headway_secs"], optional: true) { r in
            let id = r["trip_id"]
            if frequencyTrips[id] == nil { frequencyTrips[id] = [] }
            // Only exact_times=1 specifies real scheduled departures. Other
            // headways cannot be turned into a published clock time.
            guard r["exact_times"] == "1", let first = Self.seconds(r["start_time"]), let end = Self.seconds(r["end_time"]),
                  let every = Int32(r["headway_secs"]), every > 0, end > first else { return }
            let count = Int((end - first - 1) / every + 1)
            guard count <= 2048, frequencyCount + count <= 250_000 else { throw TransitError("This fixed-frequency schedule exceeds the on-device limit.") }
            frequencyCount += count
            for n in 0..<count { frequencyTrips[id]!.append(first + Int32(n) * every) }
        }
        var paths: [String: [ShapePoint]] = [:]
        try source.read("shapes", requiring: ["shape_id","shape_pt_lat","shape_pt_lon","shape_pt_sequence"], limit: 2_000_000) { r in
            guard let lat = Double(r["shape_pt_lat"]), let lng = Double(r["shape_pt_lon"]), let order = Int(r["shape_pt_sequence"]) else { return }
            let p = Coordinate(lat: lat, lng: lng)
            if p.isValid { paths[r["shape_id"], default: []].append(ShapePoint(order: order, point: p, distance: Double(r["shape_dist_traveled"]))) }
        }
        for key in Array(paths.keys) { paths[key]!.sort { $0.order < $1.order } }
        var tripIDs: [String: Int] = [:], runs: [Trip] = []
        try source.read("trips", requiring: ["route_id","service_id","trip_id"], limit: 350_000) { r in
            let id = r["trip_id"], shape = r["shape_id"]
            guard frequencyTrips[id]?.isEmpty != true, let line = lines[r["route_id"]], days[r["service_id"]] != nil,
                  (paths[shape]?.count ?? 0) >= 2 else { return }
            guard tripIDs[id] == nil else { throw TransitError("Duplicate GTFS trip ID.") }
            tripIDs[id] = runs.count; runs.append(Trip(line: line, service: r["service_id"], shape: shape, fixedStarts: frequencyTrips[id]))
        }
        try source.read("stop_times", requiring: ["trip_id","stop_id","stop_sequence","arrival_time","departure_time"], limit: 3_000_000) { r in
            guard let i = tripIDs[r["trip_id"]], let s = stationIDs[r["stop_id"]], let seq = Int32(r["stop_sequence"]),
                  let arr = Self.seconds(r["arrival_time"]), let dep = Self.seconds(r["departure_time"]), dep >= arr else { return }
            let call = Call(station: Int32(s), order: seq, arrival: arr, departure: dep, distance: Double(r["shape_dist_traveled"]),
                            pickup: ["","0"].contains(r["pickup_type"]), dropoff: ["","0"].contains(r["drop_off_type"]))
            runs[i].calls.append(call)
        }
        var indexes = Array(repeating: [Int](), count: stations.count)
        for i in runs.indices {
            runs[i].calls.sort { $0.order < $1.order }
            let calls = runs[i].calls
            guard calls.count >= 2, Swift.zip(calls, calls.dropFirst()).allSatisfy({ $0.order < $1.order && $0.departure <= $1.arrival }) else {
                runs[i].calls = []; continue
            }
            for stop in Set(calls.map(\.station)) { indexes[Int(stop)].append(i) }
        }
        var transfers: [Int: Int] = [:]
        try source.read("transfers", requiring: ["from_stop_id","to_stop_id"], optional: true) { r in
            guard let from = stationIDs[r["from_stop_id"]], from == stationIDs[r["to_stop_id"]] else { return }
            let restricted = ["from_trip_id","to_trip_id","from_route_id","to_route_id"].contains { !r[$0].isEmpty }
            let kind = r["transfer_type"]
            if restricted || !["","0","1","2"].contains(kind) { transfers[from] = -1; return }
            if transfers[from] != -1 {
                let wait = kind == "2" ? max(0, Int(r["min_transfer_time"]) ?? 120) : (kind == "1" ? 0 : 120)
                transfers[from] = max(transfers[from] ?? 0, wait)
            }
        }
        guard !stations.isEmpty, indexes.contains(where: { !$0.isEmpty }) else {
            throw TransitError("This feed has no supported fixed-time trips with published shapes and stop times.")
        }
        stops = stations; trips = runs; shapes = paths; services = days; tripsAt = indexes; changes = transfers
    }

    private static func seconds(_ text: String) -> Int32? {
        var numbers = [Int32](), value: Int32 = 0, digits = 0
        for byte in text.utf8 {
            if byte == 58 && digits > 0 { numbers.append(value); value = 0; digits = 0 }
            else if (48...57).contains(byte), digits < 2 { value = value * 10 + Int32(byte - 48); digits += 1 }
            else { return nil }
        }
        guard digits > 0, numbers.count == 2, numbers[0] < 48, numbers[1] < 60, value < 60 else { return nil }
        return numbers[0] * 3600 + numbers[1] * 60 + value
    }
}
