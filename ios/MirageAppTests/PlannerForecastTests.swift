import XCTest
import MirageCore
@testable import Mirage

@MainActor
final class PlannerForecastTests: XCTestCase {
    let start = Coordinate(lat: 32.7, lng: -117), a = Coordinate(lat: 32.71, lng: -117), b = Coordinate(lat: 32.72, lng: -117)

    func testScheduledDepartureAndDeadlinesSurviveSingleRouteBackup() async throws {
        let planner = SavedStopPlanner(routeProvider: { start, stop in
            ArchivedRoute(points: [start,stop.point], distance: 500, seconds: 120)
        })
        let departure = Date(timeIntervalSince1970: ceil(Date().timeIntervalSince1970) + 86_400)
        let deadline = Int64(departure.addingTimeInterval(60).timeIntervalSince1970) * 1000
        planner.departure = departure
        planner.append(StopChoice(name:"Origin",point:start))
        planner.append(StopChoice(SavedStop(name:"Appointment",point:a,dwellMinutes:3,arriveByMillis:deadline)))
        XCTAssertNil(planner.forecast().finish)
        _ = try await planner.prepare()
        let row = try XCTUnwrap(planner.forecast().rows.first)
        XCTAssertEqual(row.arrival,departure.addingTimeInterval(120))
        XCTAssertEqual(row.leave,departure.addingTimeInterval(300))
        XCTAssertEqual(row.target,.late(60))
        let saved = try XCTUnwrap(planner.scenario(named: "Tomorrow"))
        let fromBackup = try XCTUnwrap(BackupCodec.decode(BackupCodec.encode([saved])).first)
        let next = SavedStopPlanner()
        next.load(fromBackup,real:nil)
        XCTAssertEqual(next.stops.last?.stop.arriveByMillis,deadline)
    }

    func testManualStayPreservesPartialForecastWithoutAskingForAnUndefinedTimetable() async throws {
        var requests: [String] = []
        let planner = SavedStopPlanner(routeProvider: { start, stop in
            requests.append(stop.name)
            return ArchivedRoute(points:[start,stop.point],distance:500,seconds:90)
        })
        planner.append(StopChoice(name:"Start",point:start))
        planner.append(StopChoice(SavedStop(name:"Meeting",point:a,stayUntilLeave:true)))
        planner.append(StopChoice(SavedStop(name:"Train",point:b,mode:.transit)))
        do { _ = try await planner.prepare(); XCTFail("A transit leg needs a departure time") }
        catch PlannerIssue.unknownTransitDeparture { }
        XCTAssertEqual(requests,["Meeting"])
        let rows = planner.forecast().rows
        XCTAssertNotNil(rows[0].arrival)
        XCTAssertEqual(rows[1].constraint,.openStay)
        XCTAssertNil(rows[1].arrival)
        XCTAssertTrue(planner.archives.isEmpty)
    }
}
