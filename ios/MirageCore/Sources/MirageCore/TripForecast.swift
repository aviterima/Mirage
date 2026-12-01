import Foundation

/// Wall-clock estimates for an itinerary. A missing route or an open-ended stay
/// prevents clock times downstream, even when those legs have known durations.
public struct TripForecast: Equatable, Sendable {
    public enum Constraint: Equatable, Sendable { case routeNeeded, openStay, paused, outdatedTransit }
    public enum Target: Equatable, Sendable { case noTarget, unknown, onTime, late(TimeInterval), pinUnreachable }

    public struct Leg: Equatable, Sendable {
        public let name: String
        public let travel: TimeInterval?, distance: Double?, stay: TimeInterval, manual: Bool, deadline: Date?
        public let pinUnreachable: Bool
        let lastBoarding: Date?
        var atStop = false
        var actualArrival: Date?

        public init(stop: SavedStop) {
            self.init(name: stop.name, travel: nil, distance: nil, stay: Double(stop.dwellMinutes) * 60,
                      manual: stop.stayUntilLeave, deadline: stop.arriveByMillis.map(Self.date),
                      pinUnreachable: false, lastBoarding: nil)
        }

        init(name: String, travel: TimeInterval?, distance: Double?, stay: TimeInterval, manual: Bool,
             deadline: Date?, pinUnreachable: Bool, lastBoarding: Date?) {
            self.name = name; self.travel = travel; self.distance = distance; self.stay = stay
            self.manual = manual; self.deadline = deadline; self.pinUnreachable = pinUnreachable; self.lastBoarding = lastBoarding
        }

        static func date(_ millis: Int64) -> Date { Date(timeIntervalSince1970: Double(millis) / 1000) }

        init(_ leg: ItineraryLeg, motion: ItineraryMotion, from elapsed: Double = 0, stay: Double? = nil,
             useEstimate: Bool = true, offset: Double = 5, checkBoarding: Bool = true, finished: Bool = false) {
            let latest: Date?
            if checkBoarding, case .transit(let transit) = leg.motion,
               let firstRide = transit.sections.firstIndex(where: { $0.vehicle != nil }) {
                let access = transit.sections.prefix(firstRide).reduce(0) { $0 + $1.arrival.timeIntervalSince($1.departure) }
                latest = transit.sections[firstRide].departure.addingTimeInterval(-access)
            } else { latest = nil }
            self.init(name: leg.name, travel: motion.remainingTravel(from: elapsed, useEstimate: useEstimate, offset: offset),
                      distance: elapsed == 0 ? motion.totalDistance : nil, stay: stay ?? leg.dwellSeconds,
                      manual: leg.stayUntilLeave && !finished, deadline: leg.requestedStop?.arriveByMillis.map(Self.date),
                      pinUnreachable: motion.skippedArrival, lastBoarding: latest)
        }
    }

    public struct Row: Equatable, Sendable {
        public let leg: Leg
        public let arrival: Date?, leave: Date?, travel: TimeInterval?, stay: TimeInterval?
        public let constraint: Constraint?
        public let target: Target
        public var atStop: Bool { leg.atStop }
    }
    public let start: Date?
    public let scale: Double
    public let rows: [Row]
    public var finish: Date? { rows.last?.leave }
    public var totalTravel: Double? { rows.allSatisfy { $0.travel != nil } ? rows.compactMap(\.travel).reduce(0,+) : nil }
    public var totalStay: Double? { rows.allSatisfy { $0.stay != nil } ? rows.compactMap(\.stay).reduce(0,+) : nil }

    public init(legs: [Leg], departure: Date?, scale: Double = 1, initialConstraint: Constraint? = nil) {
        let speed = max(1, min(100, scale.isFinite ? scale : 1))
        start = departure
        self.scale = speed
        var anchor = departure
        var blocked = initialConstraint
        rows = legs.map { leg in
            var travel = leg.travel.map { $0 / speed }
            let stay = leg.manual ? nil : leg.stay / speed
            if let last = leg.lastBoarding, let anchor, anchor > last.addingTimeInterval(1) {
                blocked = .outdatedTransit; travel = nil
            }
            if travel == nil, blocked == nil { blocked = .routeNeeded }
            let projected = blocked == nil ? anchor.flatMap { date in travel.map { date.addingTimeInterval($0) } } : nil
            let arrival = leg.atStop ? leg.actualArrival : projected
            let leave = projected.flatMap { date in stay.map { date.addingTimeInterval($0) } }
            let target: Target
            if let deadline = leg.deadline {
                if leg.pinUnreachable { target = .pinUnreachable }
                else if let arrival { target = arrival > deadline ? .late(arrival.timeIntervalSince(deadline)) : .onTime }
                else { target = .unknown }
            } else { target = .noTarget }
            let reason = blocked
            if leg.manual && blocked == nil { blocked = .openStay }
            anchor = leave
            return Row(leg: leg, arrival: arrival, leave: leave, travel: travel, stay: stay, constraint: reason, target: target)
        }
    }

    /// Track the previous indoor door while a planner resolves one route at a time.
    public struct Builder {
        public private(set) var legs: [Leg] = []
        private var previous: ItineraryMotion?
        public init() {}
        @discardableResult public mutating func add(_ leg: ItineraryLeg) throws -> Leg {
            let path = try ItineraryMotion(leg, departingVia: previous?.departureDoor)
            let entry = Leg(leg, motion: path)
            previous = path
            legs.append(entry)
            return entry
        }
    }
}
