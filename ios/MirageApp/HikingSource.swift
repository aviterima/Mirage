import Foundation
import MirageCore

private struct OSMPoint: Decodable {
    let lat: Double
    let lon: Double
    var point: Coordinate { Coordinate(lat: lat, lng: lon) }
}

private struct OSMMember: Decodable {
    let type: String
    let ref: Int64
    let geometry: [OSMPoint]?
}

private struct OSMElement: Decodable {
    let type: String
    let id: Int64
    let lat: Double?
    let lon: Double?
    let center: OSMPoint?
    let geometry: [OSMPoint]?
    let tags: [String: String]?
    let members: [OSMMember]?
    var key: String { "\(type)/\(id)" }
    var name: String { tags?["name"] ?? "" }
    var centerPoint: Coordinate? {
        if let center { return center.point }
        guard let lat, let lon else { return nil }
        return Coordinate(lat: lat, lng: lon)
    }
    var allowed: Bool {
        !["no","private"].contains(tags?["access"] ?? "") && !["no","private"].contains(tags?["foot"] ?? "")
    }
}

private struct OSMReply: Decodable {
    let elements: [OSMElement]
    let remark: String?
}

actor HikingSource {
    static let shared = HikingSource()
    private var cache: [String: (date: Date, elements: [OSMElement])] = [:]
    private var retryAfter: [String: Date] = [:]
    private let endpoints = ["https://overpass-api.de/api/interpreter", "https://maps.mail.ru/osm/tools/overpass/api/interpreter"]
    private let session: URLSession

    init(session: URLSession = .shared) { self.session = session }

    private func query(_ body: String) async throws -> [OSMElement] {
        if let cached = cache[body], Date().timeIntervalSince(cached.date) < 900 { return cached.elements }
        for endpoint in endpoints {
            try Task.checkCancellation()
            if let retry = retryAfter[endpoint], Date() < retry { continue }
            var components = URLComponents(string: endpoint)!
            components.queryItems = [URLQueryItem(name: "data", value: "[out:json][timeout:25];" + body)]
            components.percentEncodedQuery = components.percentEncodedQuery?.replacingOccurrences(of: "+", with: "%2B")
            var request = URLRequest(url: components.url!)
            request.setValue("Mirage/1.0 (https://github.com/aviterima/Mirage)", forHTTPHeaderField: "User-Agent")
            request.timeoutInterval = 45
            do {
                let (bytes, response) = try await session.bytes(for: request)
                guard (response as? HTTPURLResponse)?.statusCode == 200 else {
                    retryAfter[endpoint] = Date().addingTimeInterval(60)
                    continue
                }
                guard response.expectedContentLength <= 4_000_000 else { throw HikingError("Search a smaller area or a more specific trail name.") }
                var data = Data()
                for try await byte in bytes {
                    if data.count >= 4_000_000 { throw HikingError("Search a more specific trail name.") }
                    data.append(byte)
                }
                let reply = try JSONDecoder().decode(OSMReply.self, from: data)
                guard reply.remark?.isEmpty != false else { continue }
                try Task.checkCancellation()
                if cache.count >= 20, let key = cache.min(by: { $0.value.date < $1.value.date })?.key { cache.removeValue(forKey: key) }
                cache[body] = (Date(), reply.elements)
                return reply.elements
            } catch let e as HikingError { throw e }
            catch {
                try Task.checkCancellation()
                retryAfter[endpoint] = Date().addingTimeInterval(60)
            }
        }
        throw HikingError("Trail data is unavailable. Please try again in a minute.")
    }

    func trails(named text: String, near point: Coordinate) async throws -> [HikingTrail] {
        let name = text.trimmingCharacters(in: .whitespacesAndNewlines)
        guard name.count <= 100 else { throw HikingError("Enter a shorter trail name.") }
        guard point.isValid else { throw HikingError("Choose a valid search area.") }
        // Restrict candidates with the Overpass spatial index before applying
        // the exact search radius locally. Use around at the antimeridian.
        let dy = 50000 / 111320.0
        let dx = dy / max(0.05, cos(point.lat * .pi / 180))
        let area: String
        if abs(point.lng) + dx > 180 || abs(point.lat) + dy > 85 {
            area = "(around:50000,\(point.lat),\(point.lng))"
        } else {
            area = "(\(point.lat - dy),\(point.lng - dx),\(point.lat + dy),\(point.lng + dx))"
        }
        let quoted = try String(decoding: JSONEncoder().encode(NSRegularExpression.escapedPattern(for: name)), as: UTF8.self)
        let filter = name.isEmpty ? "[name]" : "[name~\(quoted),i]"
        let paths = "way\(area)[highway~\"^(path|footway|track|steps)$\"][area!=yes]\(filter)"
        let routes = "relation\(area)[route~\"^(hiking|foot)$\"]\(filter)"
        let access = "[access!~\"^(private|no)$\"][foot!~\"^(private|no)$\"];"
        let selector = "(\(paths)\(access)\(routes)\(access));"
        let elements: [OSMElement]
        if name.isEmpty {
            let nearby = try await query(selector + "out tags center 1000;")
                .filter { ["way", "relation"].contains($0.type) && $0.id > 0 && $0.centerPoint?.isValid == true && !$0.name.isEmpty && $0.allowed }
                .sorted { HikingTrail.distance(point, $0.centerPoint!) < HikingTrail.distance(point, $1.centerPoint!) }
            var ids: [String: [Int64]] = [:]
            var names = Set<String>()
            for e in nearby {
                guard names.contains(e.name) || names.count < 20 else { continue }
                names.insert(e.name)
                ids[e.type, default: []].append(e.id)
                if ids.values.reduce(0, { $0 + $1.count }) >= 80 { break }
            }
            if ids.isEmpty { return [] }
            let selectors = ids.map { "\($0.key)(id:\($0.value.map(String.init).joined(separator: ",")));" }.joined()
            elements = try await query("(\(selectors));out geom 100;")
        } else {
            elements = try await query(selector + "out geom 100;")
            guard elements.count < 100 else { throw HikingError("Too many matches. Enter a more specific trail name.") }
        }
        var results: [HikingTrail] = []
        var covered = Set<Int64>()
        for e in elements where e.type == "relation" && e.allowed && !e.name.isEmpty {
            guard let members = e.members, !members.contains(where: { $0.type == "relation" }) else { continue }
            let ways = members.filter { $0.type == "way" }
            let parts = ways.compactMap { $0.geometry?.map(\.point) }
            guard parts.count == ways.count, let line = HikingTrail.joined(parts),
                  let trail = try? HikingTrail(id: e.key, name: e.name, points: line, section: false) else { continue }
            results.append(trail)
            covered.formUnion(ways.map(\.ref))
        }
        let ways = elements.filter { $0.type == "way" && $0.allowed && !$0.name.isEmpty && !covered.contains($0.id) }
        for (label, group) in Dictionary(grouping: ways, by: \.name) {
            let parts = group.compactMap { $0.geometry?.map(\.point) }
            if parts.count == group.count, let line = HikingTrail.joined(parts),
               let trail = try? HikingTrail(id: group[0].key, name: label, points: line, section: true) {
                results.append(trail)
            } else if name.isEmpty {
                for e in group {
                    if let line = e.geometry?.map(\.point), let trail = try? HikingTrail(id: e.key, name: label, points: line, section: true) {
                        results.append(trail)
                    }
                }
            }
        }
        let sorted = results.filter { $0.points.contains { HikingTrail.distance(point, $0) <= 50000 } }
            .map { ($0, $0.accessDistance(from: point)) }.sorted { $0.1 < $1.1 }
        return sorted.prefix(20).map { $0.0 }
    }

    func parking(for trail: HikingTrail) async throws -> [HikingParking] {
        let anchors = trail.isLoop ? stride(from: 0, to: trail.points.count-1, by: max(1,(trail.points.count-1)/6)).prefix(6).map { trail.points[$0] } : [trail.points[0], trail.points.last!]
        let request = anchors.map { "nwr(around:1200,\($0.lat),\($0.lng))[amenity=parking][access!~\"^(private|no)$\"];" }.joined()
        let options = try await query("(\(request));out center 100;").compactMap { e -> HikingParking? in
            guard let point = e.centerPoint, point.isValid else { return nil }
            return HikingParking(id: e.key, name: e.name.isEmpty ? "Mapped parking" : e.name, point: point)
        }
        return Array(options.sorted { trail.accessDistance(from: $0.point) < trail.accessDistance(from: $1.point) }.prefix(12))
    }
}
