import Foundation

public struct HikingError: LocalizedError {
    public let errorDescription: String?
    public init(_ text: String) { errorDescription = text }
}

public struct HikingTrail: Identifiable, Equatable, Sendable {
    public static let metersPerMile = 1609.344
    public let id: String
    public let name: String
    public let points: [Coordinate]
    public let section: Bool
    public let meters: Double
    public var isLoop: Bool { points.first == points.last }
    public var maximumMiles: Double { meters / Self.metersPerMile * (isLoop ? 1 : 2) }

    public init(id: String, name: String, points: [Coordinate], section: Bool) throws {
        guard (2...20000).contains(points.count), points.allSatisfy({ $0.isValid && abs($0.lat) <= 85 }) else {
            throw HikingError("Trail coordinates are missing or invalid.")
        }
        var normalized = points
        if points.count > 2 && Self.distance(points[0], points[points.count - 1]) < 1 {
            normalized[normalized.count - 1] = points[0]
        }
        let meters = Self.length(normalized)
        guard (10...160000).contains(meters) else { throw HikingError("Mapped trail length is outside supported limits.") }
        self.id = id
        self.name = name
        self.points = normalized
        self.section = section
        self.meters = meters
    }

    public static func distance(_ a: Coordinate, _ b: Coordinate) -> Double {
        let radians = Double.pi / 180
        let h = pow(sin((b.lat - a.lat) * radians / 2), 2)
            + cos(a.lat * radians) * cos(b.lat * radians) * pow(sin((b.lng - a.lng) * radians / 2), 2)
        return 12742000 * asin(sqrt(max(0, min(1, h))))
    }

    public static func length(_ points: [Coordinate]) -> Double {
        zip(points, points.dropFirst()).reduce(0.0) { $0 + distance($1.0, $1.1) }
    }

    public func accessDistance(from point: Coordinate) -> Double {
        if isLoop { return points.map { Self.distance(point, $0) }.min() ?? .infinity }
        return min(Self.distance(point, points[0]), Self.distance(point, points[points.count - 1]))
    }

    public func hike(from parking: Coordinate, miles: Double) throws -> ArchivedRoute {
        guard miles.isFinite, miles >= 0.01, miles <= maximumMiles + 0.01 / Self.metersPerMile else {
            throw HikingError("Choose between 0.01 mile and the maximum mapped hike distance.")
        }
        var path = points
        if isLoop {
            let ring = points.dropLast()
            let closest = ring.indices.min { Self.distance(parking, ring[$0]) < Self.distance(parking, ring[$1]) }!
            path = Array(ring[closest...]) + Array(ring[..<closest]) + [ring[closest]]
        } else if Self.distance(parking, path.last!) < Self.distance(parking, path[0]) {
            path.reverse()
        }
        if !isLoop || abs(miles * Self.metersPerMile - meters) > 0.01 {
            var remaining = miles * Self.metersPerMile / 2
            var outbound = [path[0]]
            for (a, b) in zip(path, path.dropFirst()) {
                let span = Self.distance(a, b)
                if span < 0.001 { continue }
                if remaining <= span {
                    let r = Double.pi / 180
                    let angle = span / 6371000
                    let t = remaining / span
                    let w = sin((1-t)*angle)/sin(angle), v = sin(t*angle)/sin(angle)
                    let x = w*cos(a.lat*r)*cos(a.lng*r) + v*cos(b.lat*r)*cos(b.lng*r)
                    let y = w*cos(a.lat*r)*sin(a.lng*r) + v*cos(b.lat*r)*sin(b.lng*r)
                    let z = w*sin(a.lat*r) + v*sin(b.lat*r)
                    outbound.append(Coordinate(lat: atan2(z, hypot(x,y))/r, lng: atan2(y,x)/r))
                    break
                }
                outbound.append(b)
                remaining -= span
            }
            path = outbound + outbound.dropLast().reversed()
        }
        let distance = Self.length(path)
        return ArchivedRoute(points: path, distance: distance, seconds: distance / (2.5 * 0.44704))
    }

    /// Reject disconnected or branching parts; a line between separate sections invents a trail.
    public static func joined(_ parts: [[Coordinate]]) -> [Coordinate]? {
        guard !parts.isEmpty, parts.count <= 1000, parts.allSatisfy({ $0.count >= 2 }),
              parts.reduce(0, { $0 + $1.count }) <= 20000 else { return nil }
        if parts.count == 1 { return parts[0] }
        let ends = parts.flatMap { [$0[0], $0[$0.count-1]] }
        let degrees = ends.map { end in ends.filter { distance(end, $0) < 1 }.count }
        guard degrees.allSatisfy({ $0 <= 2 }) else { return nil }
        let startEnd = degrees.firstIndex(of: 1) ?? 0
        var left = parts
        let start = left.remove(at: startEnd / 2)
        var result = startEnd.isMultiple(of: 2) ? start : Array(start.reversed())
        while !left.isEmpty {
            let tail = result.last!
            guard let index = left.firstIndex(where: { distance($0[0], tail) < 1 || distance($0.last!, tail) < 1 }) else { return nil }
            let part = left.remove(at: index)
            if distance(tail, part[0]) < 1 { result.append(contentsOf: part.dropFirst()) }
            else { result.append(contentsOf: part.reversed().dropFirst()) }
        }
        return result
    }
}

public struct HikingParking: Identifiable, Equatable, Sendable {
    public let id: String
    public let name: String
    public let point: Coordinate
    public init(id: String, name: String, point: Coordinate) { self.id = id; self.name = name; self.point = point }
}
