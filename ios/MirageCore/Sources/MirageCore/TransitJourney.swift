import Foundation

public enum TransitVehicle: String, Sendable {
    case bus, subway, train, rail, tram, ferry, other

    fileprivate var limits: (acceleration: Double, speed: Double) {
        switch self {
        case .bus: return (1, 18)
        case .subway: return (1.1, 28)
        case .train: return (0.7, 45)
        case .rail: return (0.7, 40)
        case .tram: return (1, 16)
        case .ferry: return (0.25, 9)
        case .other: return (0.8, 20)
        }
    }
}

public struct TransitSection: Equatable, Sendable {
    public let points: [Coordinate]
    public let departure: Date
    public let arrival: Date
    public let label: String
    public let vehicle: TransitVehicle?
    public let originName: String

    public init(points: [Coordinate], departure: Date, arrival: Date, label: String, vehicle: TransitVehicle?,
                originName: String) {
        self.points = points
        self.departure = departure
        self.arrival = arrival
        self.label = label
        self.vehicle = vehicle
        self.originName = originName
    }
}

/// The clock includes initial wait, transfers, and actual scheduled intermediate
/// station halts. A ride section represents one hop between known stop times.
public struct TransitJourney: Equatable, Sendable {
    public let startsAt: Date
    public let sections: [TransitSection]
    private let paths: [RoutePlayback]
    public let seconds: Double
    public var meters: Double { paths.reduce(0) { $0 + $1.distanceMeters } }

    public init(startsAt: Date, sections: [TransitSection]) throws {
        guard let last = sections.last, sections.count <= 1000, sections.contains(where: { $0.vehicle != nil }) else {
            throw PlaybackError.invalidRoute
        }
        var previous = startsAt
        var totalPoints = 0
        var routes: [RoutePlayback] = []
        for section in sections {
            let duration = section.arrival.timeIntervalSince(section.departure)
            totalPoints += section.points.count
            guard totalPoints <= 100_000, section.departure >= previous, duration.isFinite, duration > 0 else {
                throw PlaybackError.invalidDuration
            }
            routes.append(try RoutePlayback(points: section.points, duration: duration))
            previous = section.arrival
        }
        self.startsAt = startsAt
        self.sections = sections
        seconds = last.arrival.timeIntervalSince(startsAt)
        guard seconds.isFinite, (0...7 * 86400).contains(seconds) else { throw PlaybackError.invalidDuration }
        paths = routes
    }

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.startsAt == rhs.startsAt && lhs.sections == rhs.sections }

    public func sample(at elapsed: Double) -> TravelSample {
        let time = startsAt.addingTimeInterval(min(seconds, max(0, elapsed)))
        var lower = 0
        var upper = sections.count
        while lower < upper {
            let middle = (lower + upper) / 2
            if sections[middle].arrival <= time { lower = middle + 1 } else { upper = middle }
        }
        if lower == sections.count {
            return TravelSample(coordinate: sections.last!.points.last!, speedMetersPerSecond: 0, altitudeMeters: 0, label: "Arrived")
        }
        let section = sections[lower]
        let t = time.timeIntervalSince(section.departure)
        if t < 0 {
            return TravelSample(coordinate: section.points[0], speedMetersPerSecond: 0, altitudeMeters: 0,
                                label: "Waiting at \(section.originName) · \(section.departure.formatted(date: .omitted, time: .shortened))")
        }
        let path = paths[lower]
        let duration = section.arrival.timeIntervalSince(section.departure)
        let distance = path.distanceMeters
        guard let vehicle = section.vehicle, distance > 0 else {
            return TravelSample(coordinate: path.coordinate(at: t / duration), speedMetersPerSecond: distance / duration,
                                altitudeMeters: 0, label: section.label)
        }
        // Symmetric acceleration/braking fitted to the actual timetable. High-speed
        // rail may exceed the generic Android vehicle cap. In that case preserve
        // the operator's arrival time and use the scheduled average speed.
        let limit = vehicle.limits
        let discriminant = duration * duration - 4 * distance / limit.acceleration
        let peak = discriminant >= 0 ? 2 * distance / (duration + sqrt(discriminant)) : .infinity
        guard peak.isFinite, peak <= limit.speed else {
            return TravelSample(coordinate: path.coordinate(at: t / duration), speedMetersPerSecond: distance / duration,
                                altitudeMeters: 0, label: section.label)
        }
        let ramp = peak / limit.acceleration
        let traveled: Double
        let speed: Double
        if t < ramp {
            speed = limit.acceleration * t
            traveled = speed * t / 2
        } else if t > duration - ramp {
            let remaining = duration - t
            speed = limit.acceleration * remaining
            traveled = distance - speed * remaining / 2
        } else {
            speed = peak
            traveled = peak * (t - ramp / 2)
        }
        return TravelSample(coordinate: path.coordinate(at: traveled / distance), speedMetersPerSecond: speed,
                            altitudeMeters: 0, label: section.label)
    }

    public func archive() -> ArchivedRoute {
        var pts: [Coordinate] = []
        for section in sections {
            let from = section.points.first == pts.last ? 1 : 0
            pts.append(contentsOf: section.points.dropFirst(from))
        }
        var result = ArchivedRoute(points: pts, distance: meters, seconds: seconds, fetched: Int64(startsAt.timeIntervalSince1970 * 1000))
        result.motion = .transit(self)
        return result
    }
}
