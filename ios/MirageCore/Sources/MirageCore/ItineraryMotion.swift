import Foundation

/// Distance along a supplied polyline. Device output accepts coordinates only.
struct ItineraryMotion: Sendable {
    let route: RoutePlayback
    let seconds: Double
    let points: [Coordinate]
    private let leg: ItineraryLeg
    private let approach: RoutePlayback?
    private let exit: RoutePlayback?
    private let timing: [PaceStep]
    let skippedArrival: Bool
    var endpoint: Coordinate { points[points.count - 1] }
    var departureDoor: Coordinate? { approach?.points.dropLast().last }

    init(_ leg: ItineraryLeg, departingVia door: Coordinate? = nil) throws {
        self.leg = leg
        var road = leg.points
        guard road.count >= 2, let start = road.first, let end = road.last else { throw PlaybackError.invalidRoute }
        var exitWalk: RoutePlayback?
        if let door, door != start {
            // A provider may already include the connector from the prior indoor pin
            // to its access point. Remove that prefix from the motorized portion.
            if let i = road.dropFirst().prefix(3).firstIndex(of: door) { road = Array(road[i...]) }
            else { road[0] = door }
            let d = RoutePlayback.distance(start, door)
            guard d <= 150 else { throw PlaybackError.invalidRoute }
            exitWalk = try RoutePlayback(points: [start,door], duration: max(0.001, d/1.2))
        }
        if road.count == 1 { road.append(road[0]) }
        route = try RoutePlayback(points: road, duration: leg.travelSeconds, dwellDuration: leg.dwellSeconds)
        var inside: RoutePlayback?
        var inaccessible = false
        if leg.mode != .fly, let activity = leg.arrivalActivity,
           [.building, .table, .office, .conference].contains(activity), let pin = leg.destination {
            let entry = leg.entrance ?? end
            guard pin.isValid, entry.isValid else { throw PlaybackError.invalidRoute }
            let toDoor = RoutePlayback.distance(end, entry), toPin = RoutePlayback.distance(entry, pin)
            inaccessible = toDoor > 150 || toPin > 150
            if !inaccessible, toDoor + toPin > 0 {
                inside = try RoutePlayback(points: [end, entry, pin], duration: (toDoor + toPin) / 1.2)
            }
        }
        skippedArrival = inaccessible
        approach = inside
        exit = exitWalk
        seconds = leg.travelSeconds + (inside?.duration ?? 0) + (exitWalk?.duration ?? 0)
        points = (exitWalk.map { [$0.points[0]] } ?? []) + road + (inside.map { Array($0.points.dropFirst()) } ?? [])
        timing = try PaceStep.schedule(for: leg, distance: route.distanceMeters)
    }

    func coordinate(at elapsed: Double) -> Coordinate {
        if let exit, elapsed < exit.duration { return exit.coordinate(at: elapsed / exit.duration) }
        let onRoad = max(0, elapsed - (exit?.duration ?? 0))
        if let approach, onRoad >= leg.travelSeconds {
            return approach.coordinate(at: (onRoad - leg.travelSeconds) / approach.duration)
        }
        let fraction = max(0, min(1, onRoad / leg.travelSeconds))
        if fraction == 0 || fraction == 1 { return route.coordinate(at: fraction) }
        if let motion = leg.motion { return motion.sample(at: fraction * motion.seconds).coordinate }
        if !timing.isEmpty {
            var low = 0, high = timing.count - 1
            while low < high {
                let middle = (low + high) / 2
                if timing[middle].endTime < onRoad { low = middle + 1 } else { high = middle }
            }
            return route.coordinate(at: timing[low].progress(at: onRoad, total: route.distanceMeters))
        }
        guard leg.realism != .constant, let mode = leg.mode else { return route.coordinate(at: fraction) }
        // Deterministic, smooth speed variation. Walkers have less variance and
        // shorter stops than cyclists and cars. Busy conditions shorten stop spacing.
        let busy = leg.realism == .busy
        let cadence: (cycle: Double, halt: Double, variance: Double)
        switch mode {
        case .walk: cadence = busy ? (200, 3, 0.10) : (500, 2, 0.06)
        case .bike: cadence = busy ? (67, 5, 0.18) : (200, 3, 0.10)
        case .drive: cadence = busy ? (44, 7, 0.22) : (125, 4, 0.12)
        case .transit: cadence = (120, 0, 0.06)
        case .fly: return route.coordinate(at: fraction)
        }
        func moving(_ t: Double) -> Double {
            let cycle = floor(t / cadence.cycle), period = cadence.cycle - cadence.halt
            let local = min(period, t - cycle * cadence.cycle)
            return cycle * period + local - cadence.variance * period / (2 * .pi) * sin(2 * .pi * local / period)
        }
        return route.coordinate(at: moving(onRoad) / moving(leg.travelSeconds))
    }

    /// Short outdoor excursions stay within twelve meters of the selected anchor.
    /// Every finite stay returns to the pin before the following leg starts.
    func outdoorPosition(at seconds: Double, stay: Double?) -> Coordinate {
        guard leg.arrivalActivity == .outdoor, seconds > 30 else { return endpoint }
        let duration = 360.0
        let t = seconds.truncatingRemainder(dividingBy: duration)
        let returnWindow = stay.map { max(0, ($0 - seconds) * 1.2) } ?? 12
        let meters = min(returnWindow, max(0, min(12, (t - 70) * 1.2, (165 - t) * 1.2)))
        guard meters > 0 else { return endpoint }
        // A spherical destination is continuous through the antimeridian and poles.
        let bearing = (floor(seconds / duration).truncatingRemainder(dividingBy: 360) * 137 + endpoint.lng) * .pi / 180
        let delta = meters / 6_371_000, lat = endpoint.lat * .pi / 180, lon = endpoint.lng * .pi / 180
        let targetLat = asin(max(-1, min(1, sin(lat)*cos(delta) + cos(lat)*sin(delta)*cos(bearing))))
        let targetLon = lon + atan2(sin(bearing)*sin(delta)*cos(lat), cos(delta)-sin(lat)*sin(targetLat))
        let wrapped = (targetLon * 180 / .pi + 540).truncatingRemainder(dividingBy: 360) - 180
        return Coordinate(lat: targetLat * 180 / .pi, lng: wrapped)
    }

    func sample(at elapsed: Double) -> TravelSample? {
        guard let motion = leg.motion, !walkingAt(elapsed) else { return nil }
        let fraction = min(1, max(0, elapsed - (exit?.duration ?? 0))/leg.travelSeconds)
        return motion.sample(at: fraction * motion.seconds)
    }

    func walkingAt(_ elapsed: Double) -> Bool {
        (exit != nil && elapsed < (exit?.duration ?? 0)) || (approach != nil && elapsed >= leg.travelSeconds + (exit?.duration ?? 0))
    }
}

/// Normalize provider step durations to the selected route duration and integrate a
/// trapezoidal speed curve. Adjacent steps share speeds; turns and ramps slow down.
private struct PaceStep: Sendable {
    let endTime, startTime, startMeters, meters, v0, v1: Double
    static func schedule(for leg: ItineraryLeg, distance: Double) throws -> [PaceStep] {
        guard !leg.segments.isEmpty, distance > 0, leg.mode == .drive || leg.mode == .transit else { return [] }
        var weighted: [(RouteSegment, Double, Double)] = []
        for item in leg.segments {
            guard item.points.allSatisfy(\.isValid), item.distance.isFinite, item.seconds.isFinite else { throw PlaybackError.invalidRoute }
            let length = zip(item.points, item.points.dropFirst()).reduce(0) { $0 + RoutePlayback.distance($1.0,$1.1) }
            guard length > 0.01 else { continue }
            let weight = item.seconds > 0 ? item.seconds : length / 13.4
            weighted.append((item, length, weight))
        }
        let lengths = weighted.reduce(0) { $0 + $1.1 }, weights = weighted.reduce(0) { $0 + $1.2 }
        guard lengths > 0, weights > 0, weights.isFinite else { return [] }
        let motion = weighted.map { ($0.1 / lengths * distance, $0.2 / weights * leg.travelSeconds) }
        var boundaries = [Double](repeating: 0, count: motion.count + 1)
        for i in motion.indices.dropFirst() {
            let before = motion[i-1], after = motion[i]
            let step = weighted[i].0
            let action = step.maneuver.isEmpty ? step.instruction.lowercased() : step.maneuver.lowercased()
            var speed = min(before.0 / before.1, after.0 / after.1)
            if action.hasPrefix("turn") || action.contains("uturn") || action.contains("u-turn") { speed = min(speed, 12 * 0.44704) }
            if action.hasPrefix("ramp") || action.hasPrefix("take the ramp") { speed = min(speed, 35 * 0.44704) }
            boundaries[i] = speed
        }
        var clock = 0.0, traveled = 0.0
        return motion.enumerated().map { i, step in
            let next = PaceStep(endTime: clock + step.1, startTime: clock, startMeters: traveled,
                                meters: step.0, v0: boundaries[i], v1: boundaries[i+1])
            clock += step.1; traveled += step.0
            return next
        }
    }
    func progress(at time: Double, total: Double) -> Double {
        let duration = endTime - startTime
        guard duration > 0 else { return (startMeters + meters) / total }
        let t = min(duration, max(0, time - startTime)), ramp = min(6, duration * 0.1)
        let cruise = (meters - ramp * (v0 + v1) / 2) / (duration - ramp)
        let d: Double
        if t < ramp { d = v0*t + (cruise-v0)*t*t/(2*ramp) }
        else if t <= duration - ramp { d = (v0+cruise)*ramp/2 + cruise*(t-ramp) }
        else { let s = duration-t; d = meters-v1*s-(cruise-v1)*s*s/(2*ramp) }
        return (startMeters + min(meters, max(0, d))) / total
    }
}
