import Foundation
import MirageCore

enum LibraryPlanAction: Equatable { case open, useStart, useDestination, compose }

struct LibraryPlanSelection: Equatable {
    let item: SavedScenario
    let action: LibraryPlanAction
    let id = UUID()
}

enum ContinuationPlacement: String, CaseIterable, Identifiable {
    case now = "From here", afterCurrent = "After current stop", end = "End of trip"
    var id: Self { self }
}

struct ContinuationSource {
    let title: String
    var savedID: String?
    var rows: [StopChoice]
    var fixedOrigin: Coordinate?
    var originName = "Saved start"
    var adaptedStart = false

    init(choice: StopChoice) { title = choice.name; rows = [choice] }

    init?(hike: [SavedStop]) {
        guard !hike.isEmpty, hike.allSatisfy({ $0.point.isValid }) else { return nil }
        title = "Hike"; rows = hike.map(StopChoice.init)
    }

    init?(saved item: SavedScenario, activeMode: TravelMode) {
        title = item.name; savedID = item.id
        if item.kind == .itinerary {
            rows = item.stops.map { original in
                var stop = original
                stop.routingRealism = stop.routingRealism ?? item.realism
                if !stop.ownRoutingPreferences { stop.routingTransitPref = item.transitPref }
                stop.ownRoutingPreferences = true
                return StopChoice(stop)
            }
        } else {
            guard let point = item.dest else { return nil }
            let mode = item.kind == .place ? activeMode : item.travelMode
            let stop = SavedStop(name: item.kind == .place || item.destName.isEmpty ? item.name : item.destName,
                point: point, dwellMinutes: item.defaultStayMinutes, mode: mode,
                avgMph: item.speeds[mode] ?? mode.plannerSpeed,
                address: item.destAddress, placeId: item.destPlaceId, routingRealism: item.realism,
                routingTransitPref: item.transitPref, ownRoutingPreferences: true, frozenRoute: item.frozenRoute,
                arriveByMillis: item.kind == .route ? item.stops.first(where: { $0.point == point })?.arriveByMillis : nil,
                arrivalActivity: item.arrivalActivity, entrance: item.entrance, stayUntilLeave: item.stayUntilLeave)
            rows = [StopChoice(stop)]
        }
        guard !rows.isEmpty, rows.allSatisfy({ $0.point.isValid && ($0.stop.entrance?.isValid ?? true) }) else { return nil }
        if item.kind != .place {
            adaptedStart = item.startIsReal
            fixedOrigin = adaptedStart ? nil : item.start ?? rows.first?.stop.frozenRoute?.points.first
            if !item.startName.isEmpty { originName = item.startName }
        }
    }

    func block(from origin: Coordinate, first index: Int, single: Bool, connect: Bool) throws -> [StopChoice] {
        guard rows.indices.contains(index) else { throw PlannerIssue.incomplete }
        var result = single ? [rows[index]] : Array(rows[index...])
        let join = index == 0 ? fixedOrigin : nil
        if connect, let join, origin.plannerMeters(to: join) > 5 {
            guard join.isValid else { throw PlannerIssue.unusableGeometry }
            let first = result[0].stop
            let connector = SavedStop(name: originName, point: join, dwellMinutes: 0,
                mode: first.mode, avgMph: first.avgMph, routingRealism: first.routingRealism,
                routingTransitPref: first.routingTransitPref, ownRoutingPreferences: true, arrivalActivity: .outdoor)
            result.insert(StopChoice(connector), at: 0)
        } else if !connect || index != 0 || adaptedStart {
            result[0].stop.frozenRoute = nil
        }
        return result
    }
}

struct ContinuationBuildError: LocalizedError {
    let reason: String
    var errorDescription: String? { reason }
    init(_ reason: String) { self.reason = reason }
}

/// Prepare the requested block and reconnect retained stops, preserving an unchanged non-timetable leg.
@MainActor
func buildContinuation(planner: SavedStopPlanner, from anchor: Coordinate, additions: [StopChoice],
                       remaining: [ItineraryLeg], departure: Date?, scale: Double) async throws -> [ItineraryLeg] {
    guard !additions.isEmpty, additions.count + remaining.count <= 100 else {
        throw ContinuationBuildError("A continuation needs at least one stop and supports up to 100 stops.")
    }
    var legs: [ItineraryLeg] = [], origin = anchor, when = departure
    func routed(_ item: StopChoice) async throws -> ItineraryLeg {
        guard item.stop.mode != .transit || when != nil else {
            throw ContinuationBuildError("The transit departure time is unknown. Resume playback or finish the indefinite stay before adding transit here.")
        }
        guard let value = try await planner.liveLegs(from: origin, stops: [item], departure: when ?? Date()).first,
              value.points.first == origin else { throw PlannerIssue.unusableGeometry }
        return value
    }
    func add(_ leg: ItineraryLeg) throws {
        guard let end = leg.endPoint else { throw PlannerIssue.unusableGeometry }
        origin = end; legs.append(leg)
        when = leg.stayUntilLeave ? nil : when?.addingTimeInterval((leg.travelSeconds + leg.dwellSeconds) / max(scale, 1))
    }
    for item in additions {
        try Task.checkCancellation()
        try add(try await routed(item))
    }
    for previous in remaining {
        try Task.checkCancellation()
        if previous.points.first == origin, previous.mode != .transit { try add(previous); continue }
        guard var item = planner.editableStop(for: previous) else { throw PlannerIssue.unusableGeometry }
        item.stop.frozenRoute = nil
        try add(try await routed(item))
    }
    return legs
}
