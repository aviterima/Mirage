import Foundation

public struct TravelSample: Equatable, Sendable {
    public let coordinate: Coordinate
    public let speedMetersPerSecond: Double
    public let altitudeMeters: Double
    public let label: String
}

public enum TravelMotion: Equatable, Sendable {
    case flight(FlightProfile)
    case transit(TransitJourney)

    public var seconds: Double {
        switch self {
        case .flight(let profile): return profile.seconds
        case .transit(let journey): return journey.seconds
        }
    }

    public func sample(at elapsed: Double) -> TravelSample {
        switch self {
        case .flight(let profile): return profile.sample(at: elapsed)
        case .transit(let journey): return journey.sample(at: elapsed)
        }
    }
}

/// Android's generic jet profile follows the great circle. The two-minute taxi
/// segments and 15-minute climb/descent shrink for short flights.
public struct FlightProfile: Equatable, Sendable {
    private struct Phase: Equatable, Sendable {
        let label: String
        let seconds: Double
        let initialSpeed: Double
        let finalSpeed: Double
        let fromAltitude: Double
        let toAltitude: Double
        var meters: Double { (initialSpeed + finalSpeed) * seconds / 2 }

        init(_ label: String, _ seconds: Double, _ initialSpeed: Double, _ finalSpeed: Double,
             _ fromAltitude: Double, _ toAltitude: Double) {
            self.label = label
            self.seconds = seconds
            self.initialSpeed = initialSpeed
            self.finalSpeed = finalSpeed
            self.fromAltitude = fromAltitude
            self.toAltitude = toAltitude
        }
    }

    public let from: Coordinate
    public let to: Coordinate
    public let meters: Double
    public let seconds: Double
    private let phases: [Phase]
    private let path: RoutePlayback

    public static func == (lhs: Self, rhs: Self) -> Bool { lhs.from == rhs.from && lhs.to == rhs.to }

    public init(from: Coordinate, to: Coordinate) throws {
        path = try RoutePlayback(points: [from, to], duration: 1)
        self.from = from
        self.to = to
        meters = path.distanceMeters
        if meters < 1 {
            phases = []
            seconds = 0
            return
        }
        let taxi = min(120, meters / 280)
        let out = Phase("Taxi out", taxi, 0, 7, 0, 0)
        let back = Phase("Taxi in", taxi, 7, 0, 0, 0)
        let available = meters - out.meters - back.meters
        func air(_ scale: Double) -> [Phase] {
            let takeoff = 7 + 73 * scale
            let cruise = 7 + 238 * scale
            let altitude = 10668 * scale * scale
            return [Phase("Takeoff", 35 * scale, 7, takeoff, 0, 0),
                    Phase("Climb", 900 * scale, takeoff, cruise, 0, altitude),
                    Phase("Descent", 900 * scale, cruise, takeoff, altitude, 0),
                    Phase("Landing", 35 * scale, takeoff, 7, 0, 0)]
        }
        func length(_ phases: [Phase]) -> Double { phases.reduce(0) { $0 + $1.meters } }
        var profile = air(1)
        if length(profile) > available {
            var low = 0.0
            var high = 1.0
            for _ in 0..<60 {
                let mid = (low + high) / 2
                if length(air(mid)) > available { high = mid } else { low = mid }
            }
            profile = air((low + high) / 2)
        }
        let cruiseDistance = max(0, available - length(profile))
        if cruiseDistance > 1e-6 {
            let speed = profile[1].finalSpeed
            let altitude = profile[1].toAltitude
            profile.insert(Phase("Cruise", cruiseDistance / speed, speed, speed, altitude, altitude), at: 2)
        }
        phases = [out] + profile + [back]
        seconds = phases.reduce(0) { $0 + $1.seconds }
    }

    public func sample(at elapsed: Double) -> TravelSample {
        var time = max(0, elapsed)
        var traveled = 0.0
        for phase in phases {
            if time < phase.seconds {
                let fraction = time / phase.seconds
                let speed = phase.initialSpeed + (phase.finalSpeed - phase.initialSpeed) * fraction
                let distance = traveled + time * (phase.initialSpeed + speed) / 2
                return TravelSample(coordinate: path.coordinate(at: distance / meters), speedMetersPerSecond: speed,
                                    altitudeMeters: phase.fromAltitude + (phase.toAltitude - phase.fromAltitude) * fraction,
                                    label: phase.label)
            }
            time -= phase.seconds
            traveled += phase.meters
        }
        return TravelSample(coordinate: to, speedMetersPerSecond: 0, altitudeMeters: 0, label: "Arrived")
    }

    public func archive() -> ArchivedRoute {
        let points = (0...64).map { path.coordinate(at: Double($0) / 64) }
        var result = ArchivedRoute(points: points, distance: meters, seconds: seconds)
        result.motion = .flight(self)
        return result
    }
}
