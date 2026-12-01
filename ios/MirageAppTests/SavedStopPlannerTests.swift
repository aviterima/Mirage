import XCTest
import MirageCore
@testable import Mirage

@MainActor
final class SavedStopPlannerTests: XCTestCase {
    private let home = SavedScenario(id: "home", name: "Home", kind: .place,
        dest: Coordinate(lat: 33.5, lng: -112.0), destName: "House pin",
        destAddress: "123 Cedar Street", favorite: true, aliases: ["My house"])
    private let office = SavedScenario(id: "office", name: "Office", kind: .place,
        dest: Coordinate(lat: 33.6, lng: -112.1), destAddress: "456 Oak Avenue")

    func testLocalNamesAliasesAddressesAndEmptyFilterDoNotStartOnlineSearch() {
        var requests = 0
        let planner = SavedStopPlanner(searchProvider: { _ in requests += 1; return [] })
        let library = [office, home, SavedScenario(id: "route", name: "Home route", kind: .route, dest: home.dest)]
        XCTAssertEqual(planner.savedMatches(library).map(\.id), ["home", "office"])
        for query in ["H", "my hou", "CEDAR"] {
            planner.query = query
            XCTAssertEqual(planner.savedMatches(library).map(\.id), ["home"])
        }
        planner.query = "not present"
        XCTAssertTrue(planner.savedMatches(library).isEmpty)
        planner.query = ""
        XCTAssertEqual(planner.savedMatches(library).count, 2)
        XCTAssertEqual(requests, 0)
        XCTAssertTrue(planner.stops.isEmpty)
    }

    func testRepeatedPlacesRemainSeparateAndCanBeMovedOrRemoved() {
        let planner = SavedStopPlanner()
        planner.add(home); planner.add(office); planner.add(home)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Office", "Home"])
        XCTAssertEqual(Set(planner.stops.map(\.id)).count, 3)
        let last = planner.stops[2].id
        planner.move(last, by: -1)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Home", "Office"])
        planner.remove(last)
        XCTAssertEqual(planner.stops.map(\.point), [home.dest!, office.dest!])
        XCTAssertEqual(planner.sequenceName, "Home → Office")
        planner.add(SavedScenario(id: "invalid", name: "Invalid", kind: .place, dest: Coordinate(lat: 999, lng: 0)))
        XCTAssertEqual(planner.stops.count, 2)
        planner.clear()
        XCTAssertTrue(planner.stops.isEmpty)
    }

    func testSavedSelectionCancelsLateOnlineResultsWithoutChangingStops() async {
        let started = expectation(description: "Online request started")
        let returned = expectation(description: "Uncancellable request returned")
        var completion: CheckedContinuation<[StopChoice], Never>?
        let planner = SavedStopPlanner(searchProvider: { _ in
            started.fulfill()
            let result = await withCheckedContinuation { completion = $0 }
            returned.fulfill()
            return result
        })
        planner.query = "Home"; planner.searchOtherPlaces()
        await fulfillment(of: [started], timeout: 3)
        planner.add(home)
        completion?.resume(returning: [StopChoice(id: "late", name: "Late result", address: "", point: office.dest!)])
        await fulfillment(of: [returned], timeout: 3)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(planner.stops.map(\.point), [home.dest!])
        XCTAssertTrue(planner.remoteMatches.isEmpty)
        XCTAssertEqual(planner.query, "")
        XCTAssertFalse(planner.searching)
    }

    func testOnlineFailureKeepsSavedChoicesAndRequiresExplicitSelection() async {
        let returned = expectation(description: "Online failure")
        let planner = SavedStopPlanner(searchProvider: { _ in
            returned.fulfill()
            throw NSError(domain: "Fixture", code: 1)
        })
        planner.query = "Home"
        planner.searchOtherPlaces()
        await fulfillment(of: [returned], timeout: 3)
        for _ in 0..<5 { await Task.yield() }
        XCTAssertEqual(planner.savedMatches([home, office]).map(\.id), ["home"])
        XCTAssertTrue(planner.stops.isEmpty)
        XCTAssertNotNil(planner.message)
        XCTAssertFalse(planner.searching)
    }
    func testRoutingUsesProviderGeometryCachesAndInvalidatesAfterEditing() async throws {
        let bend = Coordinate(lat: 33.59, lng: -112.04)
        var requests: [TravelMode] = []
        let planner = SavedStopPlanner(routeProvider: { start, stop in
            requests.append(stop.mode)
            return ArchivedRoute(points: [start, bend, stop.point], distance: 300, seconds: 90)
        })
        planner.add(home); planner.add(office); planner.setDwell(8, at: 1)
        planner.changeMode(.walk)
        let first = try await planner.prepare()
        XCTAssertEqual(first.first?.points, [home.dest!, bend, office.dest!])
        XCTAssertEqual(first.first?.dwellSeconds, 480)
        _ = try await planner.prepare()
        XCTAssertEqual(requests, [.walk])
        planner.reverseStops()
        let reversed = try await planner.prepare()
        XCTAssertEqual(reversed.first?.points, [office.dest!, bend, home.dest!])
        XCTAssertEqual(requests, [.walk, .walk])
    }

    func testFrozenHikeAndNewStopsRoundTripThroughAndroidBackup() async throws {
        let a = home.dest!, b = office.dest!
        let c = Coordinate(lat: 33.65, lng: -112.11)
        let path = ArchivedRoute(points: [a, c, b], distance: 300, seconds: 600)
        let stop = SavedStop(name: "Hike", point: b, dwellMinutes: 15, mode: .walk, avgMph: 3,
            ownRoutingPreferences: true, frozenRoute: path, arrivalActivity: .trailhead, stayUntilLeave: true)
        let planner = SavedStopPlanner(routeProvider: { _,_ in XCTFail("Frozen hiking geometry must be used offline"); throw PlannerIssue.unusableGeometry })
        planner.add(home); planner.addHike([stop])
        let legs = try await planner.prepare()
        XCTAssertEqual(legs[0].points, [a,c,b])
        XCTAssertTrue(legs[0].stayUntilLeave)
        let template = try XCTUnwrap(planner.scenario(named: "Mountain loop"))
        let decoded = try XCTUnwrap(BackupCodec.decode(BackupCodec.encode([template])).first)
        planner.clear(); planner.load(decoded, real: nil)
        XCTAssertEqual(planner.stops[1].stop, stop)
        let reopened = try await planner.prepare()
        XCTAssertEqual(reopened, legs)
    }

    func testFailureNeverBuildsStraightLineOrPartiallyAppliesRoute() async {
        var count = 0
        let planner = SavedStopPlanner(routeProvider: { origin, stop in
            count += 1
            if count == 2 { throw PlannerIssue.noDirections("Walk") }
            return ArchivedRoute(points: [origin, stop.point], distance: 200, seconds: 20)
        })
        planner.add(home); planner.add(office); planner.add(home)
        do { _ = try await planner.prepare(); XCTFail("Unroutable final leg must block playback") } catch {}
        XCTAssertTrue(planner.archives.isEmpty)
        XCTAssertFalse(planner.preparing)
        XCTAssertEqual(planner.stops.count, 3)
    }

    func testEditingDuringRouteRequestCancelsCommit() async {
        let ready = expectation(description: "Started route calculation")
        var finish: CheckedContinuation<ArchivedRoute, Never>?
        let planner = SavedStopPlanner(routeProvider: { _,_ in
            ready.fulfill()
            return await withCheckedContinuation { finish = $0 }
        })
        planner.add(home); planner.add(office)
        let work = Task { try await planner.prepare() }
        await fulfillment(of: [ready], timeout: 3)
        planner.reverseStops()
        finish?.resume(returning: ArchivedRoute(points: [home.dest!, office.dest!], distance: 1, seconds: 2))
        do { _ = try await work.value; XCTFail("The current draft differs from the in-flight request") } catch {}
        XCTAssertTrue(planner.archives.isEmpty)
        XCTAssertEqual(planner.stops[0].point, office.dest)
    }

    func testMissingRealStartRemainsExplicitAndImportedDestinationsStayIntact() {
        let planner = SavedStopPlanner()
        let saved = SavedScenario(id: "work", name: "Commute", kind: .route, startIsReal: true, dest: office.dest, destName: "Office")
        planner.load(saved, real: nil)
        XCTAssertFalse(planner.complete)
        XCTAssertTrue(planner.needsRealStart)
        planner.select(StopChoice(saved: home)!, for: .start)
        XCTAssertTrue(planner.complete)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Office"])
    }

    func testManualReorderAndActiveTemplateRetainSequence() async throws {
        let planner = SavedStopPlanner(routeProvider: { start, stop in
            ArchivedRoute(points: [start,stop.point], distance: 100, seconds: 20)
        })
        planner.add(home); planner.add(office); planner.add(home)
        planner.reorder(from: IndexSet(integer: 2), to: 1)
        XCTAssertEqual(planner.stops.map(\.name), ["Home","Home","Office"])
        let legs = try await planner.prepare()
        let extra = ItineraryLeg(name: "Return", points: [office.dest!, home.dest!], travelSeconds: 20, dwellSeconds: 120)
        let frozen = try XCTUnwrap(planner.scenario(forActive: legs + [extra], named: "Actual trip"))
        XCTAssertEqual(frozen.stops.map(\.name), ["Home","Office","Return"])
        XCTAssertEqual(frozen.stops.last?.dwellMinutes, 2)
        XCTAssertEqual(frozen.stops.last?.frozenRoute?.points, extra.points)
    }
    func testSavedCurrentLocationOriginResolvesAgainWhenLoaded() throws {
        let planner = SavedStopPlanner()
        var origin = StopChoice(name: "Current location", point: home.dest!)
        origin.realOrigin = true
        planner.select(origin, for: .start)
        planner.add(office)
        let item = try XCTUnwrap(planner.scenario(named: "From here"))
        XCTAssertTrue(item.startIsReal)
        XCTAssertNil(item.start)
        let nextReal = Coordinate(lat: 33.75, lng: -112.10)
        planner.load(item, real: nextReal)
        XCTAssertEqual(planner.stops.first?.point, nextReal)
        let fresh = try XCTUnwrap(planner.scenario(named: "Saved again"))
        XCTAssertTrue(fresh.startIsReal)
    }

    func testRestoredDraftReopensOnlyAnUnfinishedPicker() throws {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: url) }
        let planner = SavedStopPlanner()
        planner.enableDraftPersistence(at: url)
        planner.startPicker(.start); planner.query = "Main"; planner.flushDraft()
        let open = SavedStopPlanner(); open.enableDraftPersistence(at: url)
        XCTAssertEqual(open.picking, .start); XCTAssertEqual(open.query, "Main")
        planner.picking = nil; planner.flushDraft()
        let closed = SavedStopPlanner(); closed.enableDraftPersistence(at: url)
        XCTAssertNil(closed.picking); XCTAssertEqual(closed.query, "")
    }
}
