import Foundation

public struct ItineraryLeg: Equatable, Sendable, Codable {
    public let name: String
    public let points: [Coordinate]
    public let travelSeconds: Double
    public var dwellSeconds: Double
    public let stayUntilLeave: Bool

    public let mode: TravelMode?
    public let realism: Realism
    public let segments: [RouteSegment]
    public let arrivalActivity: ArrivalActivity?
    public let entrance: Coordinate?
    public let destination: Coordinate?
    public let motion: TravelMotion?
    public let requestedStop: SavedStop?
    public init(name: String, points: [Coordinate], travelSeconds: Double, dwellSeconds: Double = 0,
                stayUntilLeave: Bool = false, mode: TravelMode? = nil, realism: Realism = .constant,
                segments: [RouteSegment] = [], arrivalActivity: ArrivalActivity? = nil, entrance: Coordinate? = nil,
                destination: Coordinate? = nil, motion: TravelMotion? = nil, requestedStop: SavedStop? = nil) {
        self.name = name
        self.points = points
        self.travelSeconds = travelSeconds
        self.dwellSeconds = dwellSeconds
        self.stayUntilLeave = stayUntilLeave
        self.mode = mode
        self.realism = realism
        self.segments = segments
        self.arrivalActivity = arrivalActivity
        self.entrance = entrance
        self.destination = destination
        self.motion = motion
        self.requestedStop = requestedStop
    }
    public static func arrivalPoint(roadEnd: Coordinate, destination: Coordinate, mode: TravelMode,
                                    activity: ArrivalActivity, entrance: Coordinate?) -> Coordinate {
        let door = entrance ?? roadEnd
        guard mode != .fly, [.building, .office, .table, .conference].contains(activity),
              destination.isValid, door.isValid, RoutePlayback.distance(roadEnd,door) <= 150,
              RoutePlayback.distance(door,destination) <= 150 else { return roadEnd }
        return destination
    }
    public var endPoint: Coordinate? {
        guard let end = points.last, let destination, let mode, let arrivalActivity else { return points.last }
        return Self.arrivalPoint(roadEnd: end, destination: destination, mode: mode, activity: arrivalActivity, entrance: entrance)
    }
}

/// Advances only simulated time while playing. An indefinite stay and the final
/// arrival keep emitting the same coordinate until a user edits, leaves, or stops.
public struct ItineraryPlayback: Sendable {
    public enum Phase: String, Equatable, Sendable, Codable { case traveling, staying, arrived }
    public private(set) var legs: [ItineraryLeg]
    private var paths: [ItineraryMotion]
    public private(set) var index = 0
    private var elapsed = 0.0
    public private(set) var paused = false
    public private(set) var held = false
    public private(set) var phase: Phase = .traveling
    public private(set) var scale: Double = 1
    public private(set) var usesDriveEstimate = true
    public private(set) var driveOffsetMph = 5.0
    private var previousTime: Double
    private var undo: EditSnapshot?

    private struct EditSnapshot: Sendable {
        let legs: [ItineraryLeg]
        let paths: [ItineraryMotion]
        // An append is reversible until the added leg starts. For a replacement
        // require an unmoved position; never rewind a moving phone on Undo.
        let replacementPoint: Coordinate?
        let lastUndoableIndex: Int
    }

    public init(legs: [ItineraryLeg], at time: Double) throws {
        guard time.isFinite, time >= 0 else { throw PlaybackError.invalidTime }
        paths = try Self.validate(legs)
        self.legs = legs
        previousTime = time
    }

    public struct Cursor: Codable, Equatable, Sendable {
        let index: Int, elapsed: Double, scale: Double
        let phase: Phase
        let paused: Bool, held: Bool
        let usesDriveEstimate: Bool?, driveOffsetMph: Double?
    }

    public var cursor: Cursor {
        Cursor(index: index, elapsed: elapsed, scale: scale, phase: phase, paused: paused, held: held,
               usesDriveEstimate: usesDriveEstimate, driveOffsetMph: driveOffsetMph)
    }

    public init(legs: [ItineraryLeg], restoring cursor: Cursor, at time: Double) throws {
        try self.init(legs: legs, at: time)
        guard legs.indices.contains(cursor.index), cursor.elapsed.isFinite, cursor.elapsed >= 0,
              cursor.elapsed <= 1e15, (1...100).contains(cursor.scale) else { throw PlaybackError.invalidTime }
        let travel = paths[cursor.index].seconds
        switch cursor.phase {
        case .traveling: guard cursor.elapsed <= travel else { throw PlaybackError.invalidTime }
        case .staying: guard cursor.elapsed >= travel else { throw PlaybackError.invalidTime }
        case .arrived: guard cursor.index == legs.count - 1, cursor.elapsed >= travel else { throw PlaybackError.invalidTime }
        }
        index = cursor.index
        elapsed = cursor.elapsed
        phase = cursor.phase
        scale = cursor.scale
        paused = cursor.paused
        held = cursor.held
        usesDriveEstimate = cursor.usesDriveEstimate ?? true
        driveOffsetMph = cursor.driveOffsetMph ?? 5
        guard (-10...15).contains(driveOffsetMph) else { throw PlaybackError.invalidDuration }
    }

    private static func validate(_ legs: [ItineraryLeg], preserving prefix: [ItineraryMotion] = []) throws -> [ItineraryMotion] {
        guard (1...1000).contains(legs.count) else { throw PlaybackError.invalidRoute }
        var count = 0
        var previous: ItineraryMotion?
        return try legs.enumerated().map { index, leg in
            count += leg.points.count + leg.segments.reduce(0) { $0 + $1.points.count }
            guard count <= 300_000 else { throw PlaybackError.invalidRoute }
            guard leg.dwellSeconds <= 366 * 86_400, leg.travelSeconds <= 366 * 86_400 else {
                throw PlaybackError.invalidDuration
            }
            if index < prefix.count {
                previous = prefix[index]
                return prefix[index]
            }
            if let previous, previous.endpoint != leg.points.first { throw PlaybackError.invalidRoute }
            let path = try ItineraryMotion(leg, departingVia: previous?.departureDoor)
            previous = path
            return path
        }
    }

    /// Reattach the monotonic clock without representing time spent outside the process as travel.
    public mutating func restartClock(at time: Double) throws {
        guard time.isFinite, time >= 0 else { throw PlaybackError.invalidTime }
        previousTime = time
    }

    public var coordinate: Coordinate {
        let path = paths[index]
        if phase != .traveling, legs[index].arrivalActivity == .outdoor {
            let finiteStay = phase == .staying && !legs[index].stayUntilLeave ? legs[index].dwellSeconds : nil
            let baseline = path.seconds + (phase == .arrived && !legs[index].stayUntilLeave ? legs[index].dwellSeconds : 0)
            return path.outdoorPosition(at: max(0, elapsed - baseline), stay: finiteStay)
        }
        return path.coordinate(at: elapsed)
    }
    public var displayPoints: [Coordinate] { paths.flatMap(\.points) }
    public var walkingToDoor: Bool { phase == .traveling && paths[index].walkingAt(elapsed) }
    public var arrivalPinTooFar: Bool { phase != .traveling && paths[index].skippedArrival }
    public var travelSample: TravelSample? { phase == .traveling ? paths[index].sample(at: elapsed) : nil }
    public var legProgress: Double { min(1, elapsed / paths[index].seconds) }
    public var remainingStay: Double { max(0, paths[index].seconds + legs[index].dwellSeconds - elapsed) }
    public var canUndo: Bool {
        guard let undo, index <= undo.lastUndoableIndex else { return false }
        return undo.replacementPoint.map { $0 == coordinate } ?? true
    }

    public mutating func advance(to time: Double) throws {
        guard time.isFinite, time >= previousTime else { throw PlaybackError.invalidTime }
        var budget = (time - previousTime) * scale
        guard budget.isFinite else { throw PlaybackError.invalidTime }
        previousTime = time
        guard !paused, !held, budget > 0 else { return }
        while budget > 0 {
            if phase == .arrived {
                // The indoor/parked anchor stays exact. Outdoor holds can make short excursions.
                elapsed = min(1e15, elapsed + budget)
                break
            }
            let leg = legs[index]
            if phase == .traveling {
                let interval = paths[index].paceInterval(at: elapsed, useEstimate: usesDriveEstimate, offsetMph: driveOffsetMph)
                let toBoundary = max(0, interval.end - elapsed) / interval.rate
                if budget < toBoundary {
                    elapsed += budget * interval.rate
                    break
                }
                elapsed = interval.end
                budget = max(0, budget - toBoundary)
                if elapsed < paths[index].seconds { continue }
                phase = .staying
            }
            if leg.stayUntilLeave { elapsed = min(1e15, elapsed + budget); break }
            let stay = min(budget, remainingStay)
            elapsed += stay
            budget -= stay
            if remainingStay > 0 { break }
            next()
        }
        if !canUndo { undo = nil }
    }

    private mutating func next() {
        if index + 1 < legs.count { index += 1; elapsed = 0; phase = .traveling }
        else { phase = .arrived }
    }

    public mutating func togglePause(at time: Double) throws {
        try advance(to: time)
        if held { held = false; paused = false }
        else { paused.toggle() }
    }
    public mutating func hold(at time: Double) throws { try advance(to: time); held = true; paused = false }
    public mutating func skipTravel(at time: Double) throws {
        try advance(to: time)
        guard phase == .traveling else { throw PlaybackError.invalidTransition }
        elapsed = paths[index].seconds
        phase = .staying
        if !legs[index].stayUntilLeave && legs[index].dwellSeconds == 0 { next() }
    }
    public mutating func leave(at time: Double) throws {
        try advance(to: time)
        guard phase == .staying else { throw PlaybackError.invalidTransition }
        next()
    }
    public mutating func setDriveTiming(useEstimate: Bool, offsetMph: Double, at time: Double) throws {
        guard (-10...15).contains(offsetMph) else { throw PlaybackError.invalidDuration }
        try advance(to: time)
        usesDriveEstimate = useEstimate
        driveOffsetMph = offsetMph
    }
    public mutating func setScale(_ value: Double, at time: Double) throws {
        guard value.isFinite, (1...100).contains(value) else { throw PlaybackError.invalidDuration }
        try advance(to: time)
        scale = value
    }

    public mutating func append(_ extra: [ItineraryLeg], at time: Double) throws {
        guard let end = legs.last?.endPoint, extra.first?.points.first == end else { throw PlaybackError.invalidRoute }
        let joined = legs + extra
        let updated = try Self.validate(joined, preserving: paths)
        try advance(to: time)
        undo = EditSnapshot(legs: legs, paths: paths, replacementPoint: nil, lastUndoableIndex: legs.count - 1)
        legs = joined; paths = updated
        if phase == .arrived { next() }
    }

    /// Preserve the entire traveled prefix, including the currently active leg.
    /// A route prepared across a leg boundary may no longer have the correct origin.
    public mutating func updateUpcoming(_ future: [ItineraryLeg], after expectedIndex: Int, at time: Double) throws {
        try advance(to: time)
        guard index == expectedIndex else { throw PlaybackError.invalidTransition }
        let count = index + 1
        let updatedLegs = Array(legs.prefix(count)) + future
        let updatedPaths = try Self.validate(updatedLegs, preserving: Array(paths.prefix(count)))
        undo = EditSnapshot(legs: legs, paths: paths, replacementPoint: nil, lastUndoableIndex: index)
        legs = updatedLegs
        paths = updatedPaths
        if phase == .arrived && !future.isEmpty { next() }
    }

    public var secondsUntilNextDeparture: Double? {
        guard !paused, !held else { return nil }
        if phase == .arrived { return 0 }
        guard !legs[index].stayUntilLeave else { return nil }
        if phase == .staying { return remainingStay / scale }
        return paths[index].remainingTravel(from: elapsed, useEstimate: usesDriveEstimate, offset: driveOffsetMph)
            .map { ($0 + legs[index].dwellSeconds) / scale }
    }

    public func forecast(now: Date, scheduled: Date? = nil, actualArrival: Date? = nil) -> TripForecast {
        let forecasts = legs.indices.dropFirst(index).map { i in
            let current = i == index
            let atStop = current && phase != .traveling
            let elapsedTravel = current ? min(elapsed, paths[i].seconds) : 0
            let stay = current && phase == .arrived ? 0 : atStop ? remainingStay : legs[i].dwellSeconds
            var leg = TripForecast.Leg(legs[i], motion: paths[i], from: elapsedTravel, stay: stay,
                                       useEstimate: usesDriveEstimate, offset: driveOffsetMph,
                                       checkBoarding: false, finished: current && phase == .arrived)
            if atStop { leg.atStop = true; leg.actualArrival = actualArrival }
            return leg
        }
        return TripForecast(legs: forecasts, departure: max(now,scheduled ?? now), scale: scale,
                            initialConstraint: paused || held ? .paused : nil)
    }

    public mutating func adjustStay(by seconds: Double, at time: Double) throws {
        try advance(to: time)
        let current = legs[index]
        guard phase == .staying, !current.stayUntilLeave, seconds.isFinite else { throw PlaybackError.invalidTransition }
        let consumed = elapsed - paths[index].seconds
        let duration = max(consumed, current.dwellSeconds + seconds)
        guard duration.isFinite, duration <= 366 * 86_400 else { throw PlaybackError.invalidDuration }
        undo = EditSnapshot(legs: legs, paths: paths, replacementPoint: nil, lastUndoableIndex: index)
        legs[index].dwellSeconds = duration
        if remainingStay == 0 { next() }
    }

    private var replacedCursor: (index: Int, elapsed: Double, phase: Phase)?
    public mutating func replace(_ newLegs: [ItineraryLeg], at time: Double) throws {
        let updated = try Self.validate(newLegs)
        try advance(to: time)
        let anchor = coordinate
        let first = newLegs[0].points[0]
        // Map providers may quantize coordinates slightly. Never accept a stale route
        // that would move the observer several streets back to an earlier location.
        guard abs(first.lat - anchor.lat) < 0.00001, abs(first.lng - anchor.lng) < 0.00001 else { throw PlaybackError.invalidRoute }
        undo = EditSnapshot(legs: legs, paths: paths, replacementPoint: first, lastUndoableIndex: 0)
        replacedCursor = (index, elapsed, phase)
        legs = newLegs; paths = updated; index = 0; elapsed = 0; phase = .traveling
    }
    public mutating func undoEdit(at time: Double) throws {
        try advance(to: time)
        guard let snapshot = undo, canUndo else { throw PlaybackError.invalidTransition }
        legs = snapshot.legs; paths = snapshot.paths
        if snapshot.replacementPoint != nil, let cursor = replacedCursor {
            index = cursor.index; elapsed = cursor.elapsed; phase = cursor.phase
        } else if phase == .arrived && index + 1 < legs.count {
            next()
        }
        undo = nil; replacedCursor = nil
    }
}
