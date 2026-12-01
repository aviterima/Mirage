import XCTest
import MirageCore
@testable import Mirage

@MainActor
final class PlannerContinuationTests: XCTestCase {
    let anchor = Coordinate(lat: 33.1, lng: -112)
    let savedStart = Coordinate(lat: 33.2, lng: -112)
    let middle = Coordinate(lat: 33.3, lng: -112)
    let last = Coordinate(lat: 33.4, lng: -112)

    func testFullSavedBlockConnectsWithoutReplacingSavedGeometryOrDefaults() async throws {
        let exact = ArchivedRoute(points: [savedStart, middle], distance: 12_000, seconds: 400)
        let second = ArchivedRoute(points: [middle, last], distance: 11_500, seconds: 500)
        let trip = SavedScenario(id: "r", name: "Morning", kind: .itinerary, start: savedStart, startName: "Depot",
            realism: .busy, transitPref: "train", stops: [
                SavedStop(name: "Museum", point: middle, dwellMinutes: 20, frozenRoute: exact),
                SavedStop(name: "Cafe", point: last, mode: .walk, frozenRoute: second, stayUntilLeave: true)])
        let source = try XCTUnwrap(ContinuationSource(saved: trip, activeMode: .drive))
        let block = try source.block(from: anchor, first: 0, single: false, connect: true)
        XCTAssertEqual(block.map(\.name), ["Depot", "Museum", "Cafe"])
        XCTAssertEqual(block[0].dwellMinutes, 0)
        XCTAssertEqual(block[0].stop.arrivalActivity, .outdoor)
        XCTAssertEqual(block[1].stop.frozenRoute, exact)
        XCTAssertEqual(block[1].stop.routingRealism, .busy)
        XCTAssertEqual(block[2].stop.routingTransitPref, "train")
        XCTAssertTrue(block[2].stop.stayUntilLeave)
        let partial = try source.block(from: anchor, first: 1, single: true, connect: true)
        XCTAssertEqual(partial.map(\.name), ["Cafe"])
        XCTAssertNil(partial.first?.stop.frozenRoute)
        XCTAssertEqual(trip.stops[1].frozenRoute, second)
        let atStart = try source.block(from: savedStart, first: 0, single: false, connect: true)
        XCTAssertEqual(atStart.count, 2)
        XCTAssertEqual(atStart.first?.stop.frozenRoute, exact)
        let omitStart = try source.block(from: anchor, first: 0, single: false, connect: false)
        XCTAssertNil(omitStart.first?.stop.frozenRoute)
        XCTAssertEqual(omitStart.last?.stop.frozenRoute, second)
    }

    func testCurrentLocationSavedStartAdaptsToInsertionPoint() async throws {
        let exact = ArchivedRoute(points: [savedStart, middle], distance: 12_000, seconds: 400)
        let template = SavedScenario(id: "r", name: "Office", startIsReal: true, start: savedStart, dest: middle,
            travelMode: .bike, speeds: [.bike: 10], stops: [SavedStop(name: "Meeting", point: middle, arriveByMillis: 1_900_000_000_000)], frozenRoute: exact)
        let source = try XCTUnwrap(ContinuationSource(saved: template, activeMode: .drive))
        XCTAssertTrue(source.adaptedStart)
        let rows = try source.block(from: anchor, first: 0, single: false, connect: true)
        XCTAssertEqual(rows.count, 1)
        XCTAssertEqual(rows[0].stop.mode, .bike)
        XCTAssertEqual(rows[0].stop.avgMph, 10)
        XCTAssertEqual(rows[0].stop.arriveByMillis, 1_900_000_000_000)
        XCTAssertNil(rows[0].stop.frozenRoute)
        XCTAssertEqual(template.frozenRoute, exact)
    }

    func testSavedLibraryEndpointsAndDisconnectedDraftComposition() async throws {
        let planner = SavedStopPlanner()
        let home = SavedScenario(id: "home", name: "Home", kind: .place, dest: anchor)
        let office = SavedScenario(id: "office", name: "Office", kind: .place, dest: last)
        try planner.useEndpoint(office, asStart: false)
        XCTAssertTrue(planner.needsRealStart)
        XCTAssertFalse(planner.complete)
        try planner.useEndpoint(home, asStart: true)
        XCTAssertTrue(planner.complete)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Office"])
        let exact = ArchivedRoute(points: [savedStart, middle], distance: 400, seconds: 150)
        let route = SavedScenario(id: "route", name: "Commute", start: savedStart, startName: "Depot",
            dest: middle, destName: "Meeting", frozenRoute: exact)
        let block = try XCTUnwrap(ContinuationSource(saved: route, activeMode: .drive))
        XCTAssertEqual(planner.kind, .route)
        try planner.compose(block, connect: true, real: nil)
        XCTAssertEqual(planner.kind, .itinerary)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Office", "Depot", "Meeting"])
        XCTAssertEqual(planner.stops.last?.stop.frozenRoute, exact)
        try planner.compose(block, connect: false, real: nil)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Office", "Depot", "Meeting", "Meeting"])
        XCTAssertNil(planner.stops.last?.stop.frozenRoute)
        XCTAssertEqual(Set(planner.stops.map(\.id)).count, planner.stops.count)

        let emptyPlan = SavedStopPlanner()
        try emptyPlan.compose(block, connect: true, real: nil)
        XCTAssertEqual(emptyPlan.stops.map(\.name), ["Depot", "Meeting"])
        XCTAssertTrue(emptyPlan.complete)
        let dynamic = try XCTUnwrap(ContinuationSource(saved: SavedScenario(id: "route2", name: "From current",
            startIsReal: true, dest: last), activeMode: .drive))
        let unresolved = SavedStopPlanner()
        try unresolved.compose(dynamic, connect: true, real: nil)
        XCTAssertTrue(unresolved.needsRealStart)
        XCTAssertEqual(unresolved.stops.map(\.point), [last])
    }

    func testReconnectionReroutesOnlyAffectedFutureLegAndRetainsTheNext() async throws {
        let old = ItineraryLeg(name: "Museum", points: [anchor, middle], travelSeconds: 275,
            dwellSeconds: 400, mode: .drive, destination: middle)
        let following = ItineraryLeg(name: "Trail", points: [middle, last], travelSeconds: 492,
            dwellSeconds: 600, stayUntilLeave: true, mode: .walk, destination: last)
        var requests: [Coordinate] = []
        let planner = SavedStopPlanner(routeProvider: { origin, target in
            requests.append(origin)
            return ArchivedRoute(points: [origin, target.point], distance: 500, seconds: 30)
        })
        let stop = StopChoice(SavedStop(name: "Errand", point: savedStart, dwellMinutes: 0))
        let result = try await buildContinuation(planner: planner, from: anchor, additions: [stop],
            remaining: [old, following], departure: Date(), scale: 1)
        XCTAssertEqual(requests, [anchor, savedStart])
        XCTAssertEqual(result.map(\.name), ["Errand", "Museum", "Trail"])
        XCTAssertEqual(result[1].points, [savedStart, middle])
        XCTAssertEqual(result[2], following)
        XCTAssertEqual(old.points, [anchor, middle])
    }

    func testTransitAfterIndefiniteStayRefusesSpeculativeDeparture() async throws {
        var calls = 0
        let planner = SavedStopPlanner(routeProvider: { origin, stop in
            calls += 1
            return ArchivedRoute(points: [origin, stop.point], distance: 10, seconds: 100)
        })
        let stay = StopChoice(SavedStop(name: "Wait", point: savedStart, dwellMinutes: 0, stayUntilLeave: true))
        let train = StopChoice(SavedStop(name: "Train", point: last, mode: .transit))
        do {
            _ = try await buildContinuation(planner: planner, from: anchor, additions: [stay, train],
                remaining: [], departure: Date(), scale: 1)
            XCTFail("A transit preview needs a known departure")
        } catch is ContinuationBuildError {
            XCTAssertEqual(calls, 1)
        }
    }
}
