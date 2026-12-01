import Foundation

public struct TransitError: LocalizedError {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

/// Published MOTIS v6 plan response. Only operator-supplied times and geometry
/// enter the journey; walking-only suggestions and cancelled trips are skipped.
public enum TransitResponse {
    private struct Reply: Decodable {
        let itineraries: [Itinerary]
        struct Itinerary: Decodable { let legs: [Leg] }
        struct Leg: Decodable {
            let mode: String
            let from: Place
            let to: Place
            let startTime: Date
            let endTime: Date
            let legGeometry: Geometry
            let intermediateStops: [Place]?
            let cancelled: Bool?
            let displayName: String?
            let routeShortName: String?
        }
        struct Place: Decodable {
            let name: String
            let lat: Double
            let lon: Double
            let arrival: Date?
            let departure: Date?
            let cancelled: Bool?
            var point: Coordinate { Coordinate(lat: lat, lng: lon) }
        }
        struct Geometry: Decodable {
            let points: String
            let length: Int
            let precision: Int
        }
    }

    public static func parse(_ data: Data, departure: Date, from origin: Coordinate, to target: Coordinate) throws -> TransitJourney {
        guard data.count <= 4_000_000 else { throw TransitError("The transit response is too large.") }
        let decoder = JSONDecoder()
        let plain = ISO8601DateFormatter()
        let precise = ISO8601DateFormatter()
        precise.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        decoder.dateDecodingStrategy = .custom { decoder in
            let text = try decoder.singleValueContainer().decode(String.self)
            guard let date = plain.date(from: text) ?? precise.date(from: text) else { throw PlaybackError.invalidTime }
            return date
        }
        let reply = try decoder.decode(Reply.self, from: data)
        let alternatives = reply.itineraries.filter { itinerary in
            guard !itinerary.legs.isEmpty, itinerary.legs.count <= 100, let first = itinerary.legs.first else { return false }
            return first.startTime >= departure && !itinerary.legs.contains { $0.cancelled == true }
        }.sorted { $0.legs.last!.endTime < $1.legs.last!.endTime }
        for itinerary in alternatives {
            do {
                var sections: [TransitSection] = []
                var anchor = origin
                for (index, leg) in itinerary.legs.enumerated() {
                    if leg.endTime == leg.startTime, leg.legGeometry.length < 2,
                       HikingTrail.distance(anchor, leg.from.point) < 2, HikingTrail.distance(anchor, leg.to.point) < 2 {
                        continue
                    }
                    let line = try coordinates(leg.legGeometry)
                    let end = index == itinerary.legs.count - 1 ? target : line.last!
                    guard HikingTrail.distance(anchor, line[0]) <= 75, HikingTrail.distance(line.last!, end) <= 75 else {
                        throw PlaybackError.invalidRoute
                    }
                    var path = line
                    if anchor != path.first { path.insert(anchor, at: 0) }
                    if end != path.last { path.append(end) }
                    sections += try sectionsForLeg(leg, path: path)
                    anchor = end
                }
                return try TransitJourney(startsAt: departure, sections: sections)
            } catch { continue }
        }
        throw TransitError("No scheduled transit trip with a continuous mapped route was available for that place and time.")
    }

    private static func coordinates(_ geometry: Reply.Geometry) throws -> [Coordinate] {
        guard (2...50_000).contains(geometry.length), (5...7).contains(geometry.precision) else { throw PlaybackError.invalidRoute }
        let scale = pow(10.0, Double(geometry.precision))
        var bytes = geometry.points.utf8.makeIterator()
        func readDelta() throws -> Int {
            var value = 0
            for shift in stride(from: 0, through: 30, by: 5) {
                guard let byte = bytes.next(), (63...126).contains(byte) else { throw PlaybackError.invalidRoute }
                let next = Int(byte) - 63
                value |= (next & 31) << shift
                if next & 32 == 0 { return value & 1 == 0 ? value >> 1 : ~(value >> 1) }
            }
            throw PlaybackError.invalidRoute
        }
        var lat = 0, lon = 0
        var result: [Coordinate] = []
        for _ in 0..<geometry.length {
            lat += try readDelta()
            lon += try readDelta()
            let point = Coordinate(lat: Double(lat) / scale, lng: Double(lon) / scale)
            guard point.isValid else { throw PlaybackError.invalidRoute }
            result.append(point)
        }
        guard bytes.next() == nil else { throw PlaybackError.invalidRoute }
        return result
    }

    private static func vehicle(_ mode: String) throws -> TransitVehicle? {
        switch mode {
        case "WALK": return nil
        case "BUS", "COACH", "TROLLEYBUS": return .bus
        case "SUBWAY": return .subway
        case "TRAM": return .tram
        case "SUBURBAN", "METRO", "FUNICULAR": return .rail
        case "REGIONAL_RAIL", "REGIONAL_FAST_RAIL", "HIGH_SPEED_RAIL", "HIGHSPEED_RAIL", "LONG_DISTANCE", "NIGHT_RAIL": return .train
        case "FERRY": return .ferry
        case "OTHER", "GONDOLA", "AERIAL_LIFT": return .other
        default: throw PlaybackError.invalidRoute
        }
    }

    private static func sectionsForLeg(_ leg: Reply.Leg, path: [Coordinate]) throws -> [TransitSection] {
        let mode = try vehicle(leg.mode)
        guard leg.endTime >= leg.startTime else { throw PlaybackError.invalidTime }
        if leg.endTime == leg.startTime {
            guard HikingTrail.length(path) < 1 else { throw PlaybackError.invalidDuration }
            return []
        }
        let line = leg.displayName ?? leg.routeShortName ?? mode?.rawValue.capitalized ?? "Walk"
        let label = mode == nil ? "Walk to \(leg.to.name)" : "\(line) to \(leg.to.name) · \(leg.endTime.formatted(date: .omitted, time: .shortened))"
        let stops = (leg.intermediateStops ?? []).filter { $0.cancelled != true }
        guard stops.count <= 500, path.count * stops.count <= 4_000_000 else { throw PlaybackError.invalidRoute }
        var result: [TransitSection] = []
        var cursor = 0
        var first = path[0]
        var fromName = leg.from.name
        var start = leg.startTime
        for stop in stops where mode != nil {
            guard let arrival = stop.arrival ?? stop.departure, let departure = stop.departure ?? stop.arrival,
                  arrival > start, departure >= arrival, departure <= leg.endTime else { throw PlaybackError.invalidTime }
            let (segment, point) = try project(stop.point, onto: path, after: cursor, from: first)
            var points = [first]
            points.append(contentsOf: path[(cursor + 1)..<(segment + 1)])
            points.append(point)
            result.append(TransitSection(points: points, departure: start, arrival: arrival, label: label,
                                         vehicle: mode, originName: fromName))
            first = point
            cursor = segment
            fromName = stop.name
            start = departure
        }
        result.append(TransitSection(points: [first] + path[(cursor + 1)...], departure: start, arrival: leg.endTime,
                                     label: label, vehicle: mode, originName: fromName))
        return result
    }

    /// Project each station onto the remaining part of its own vehicle shape.
    /// Stops often sit on a platform several metres away from the rail geometry.
    private static func project(_ p: Coordinate, onto path: [Coordinate], after start: Int, from first: Coordinate) throws -> (Int, Coordinate) {
        guard p.isValid else { throw PlaybackError.invalidRoute }
        var best: (index: Int, point: Coordinate, error: Double)?
        let cosLat = cos(p.lat * .pi / 180)
        func delta(_ x: Double) -> Double {
            if x > 180 { return x - 360 }
            if x < -180 { return x + 360 }
            return x
        }
        for index in start..<(path.count - 1) {
            let a = index == start ? first : path[index]
            let b = path[index + 1]
            let dx = delta(b.lng - a.lng) * cosLat
            let dy = b.lat - a.lat
            let span = dx * dx + dy * dy
            let t = span > 0 ? max(0, min(1, (delta(p.lng - a.lng) * cosLat * dx + (p.lat - a.lat) * dy) / span)) : 0
            let point = Coordinate(lat: a.lat + dy * t, lng: delta(a.lng + delta(b.lng - a.lng) * t))
            let error = HikingTrail.distance(p, point)
            if best == nil || error < best!.error { best = (index, point, error) }
        }
        guard let best, best.error < 300 else { throw PlaybackError.invalidRoute }
        return (best.index, best.point)
    }
}
