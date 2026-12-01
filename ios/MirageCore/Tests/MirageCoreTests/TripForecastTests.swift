import Foundation
import XCTest
@testable import MirageCore

final class TripForecastTests: XCTestCase {
    private let a = Coordinate(lat: 32.7, lng: -117), b = Coordinate(lat: 32.71, lng: -117)
    private let start = Date(timeIntervalSince1970: 1_000)

    private func leg(_ name: String, _ from: Coordinate, _ to: Coordinate, seconds: Double = 60, stay: Double = 0,
                     manual: Bool = false, deadline: Int64? = nil) -> ItineraryLeg {
        let stop = SavedStop(name: name, point: to, arriveByMillis: deadline)
        return ItineraryLeg(name: name, points: [from,to], travelSeconds: seconds, dwellSeconds: stay,
                            stayUntilLeave: manual, requestedStop: stop)
    }

    func testSequentialArrivalsHoldsExactDeadlinesAndFinish() throws {
        var builder = TripForecast.Builder()
        try builder.add(leg("First",a,b,stay: 120,deadline: 1_060_000))
        try builder.add(leg("Second",b,a,deadline: 1_200_000))
        let time = TripForecast(legs: builder.legs, departure: start)
        XCTAssertEqual(time.rows.map(\.target), [.onTime, .late(40)])
        XCTAssertEqual(time.rows[0].leave, start.addingTimeInterval(180))
        XCTAssertEqual(time.rows[1].arrival, start.addingTimeInterval(240))
        XCTAssertEqual(time.finish, time.rows[1].arrival)
        XCTAssertEqual(time.totalTravel, 120)
        XCTAssertEqual(time.totalStay, 120)
    }

    func testOpenEndedStaysOnlyBlockDownstreamClockTimes() throws {
        var builder = TripForecast.Builder()
        try builder.add(leg("First",a,b,manual: true))
        try builder.add(leg("Second",b,a,deadline: 1_500_000))
        let timeline = TripForecast(legs: builder.legs, departure: start)
        XCTAssertNotNil(timeline.rows[0].arrival)
        XCTAssertNil(timeline.rows[0].leave)
        XCTAssertNil(timeline.rows[1].arrival)
        XCTAssertEqual(timeline.rows[1].target,.unknown)
        XCTAssertEqual(timeline.rows[1].constraint,.openStay)
        XCTAssertEqual(timeline.rows[1].travel, 60)
        XCTAssertNil(timeline.finish); XCTAssertNil(timeline.totalStay)
        let missing = TripForecast(legs: [.init(stop: SavedStop(name: "Pending", point: b))], departure: start)
        XCTAssertNil(missing.totalTravel)
        XCTAssertEqual(missing.rows.first?.constraint,.routeNeeded)
    }

    func testUnreachablePinAndStaleTimetableNeverReportOnTime() throws {
        let far = Coordinate(lat: 40, lng: -120)
        var builder = TripForecast.Builder()
        let request = SavedStop(name: "Venue", point: far, arriveByMillis: 5_000_000)
        try builder.add(ItineraryLeg(name: request.name, points: [a,b], travelSeconds: 10, mode: .walk,
                                     arrivalActivity: .office, destination: far, requestedStop: request))
        let transit = try TransitJourney(startsAt: start, sections: [TransitSection(points: [b,a],
            departure: start.addingTimeInterval(5), arrival: start.addingTimeInterval(60), label:"Bus", vehicle:.bus, originName:"Bus stop")])
        try builder.add(ItineraryLeg(name:"Bus",points:[b,a],travelSeconds:60,mode:.transit,motion:.transit(transit)))
        let schedule = TripForecast(legs: builder.legs, departure: start)
        XCTAssertEqual(schedule.rows[0].target, .pinUnreachable)
        XCTAssertEqual(schedule.rows[1].constraint, .outdatedTransit)
        XCTAssertNil(schedule.rows[1].arrival)
    }

    func testPreparedAndLiveStartAgreeThenManualRoadSpeedChangesLateMargin() throws {
        let request = SavedStop(name: "Appointment", point: b, arriveByMillis: 1_080_000)
        let road = ItineraryLeg(name: request.name, points: [a,b], travelSeconds: 100,
                                mode: .drive, requestedStop: request)
        var builder = TripForecast.Builder()
        try builder.add(road)
        let planned = TripForecast(legs: builder.legs, departure: start)
        var live = try ItineraryPlayback(legs: [road], at: 0)
        let active = live.forecast(now: start.addingTimeInterval(-30), scheduled: start)
        XCTAssertEqual(active.rows[0].arrival, planned.rows[0].arrival)
        XCTAssertEqual(active.rows[0].target, .late(20))
        try live.setDriveTiming(useEstimate: false, offsetMph: 15, at: 0)
        let adjusted = live.forecast(now: start)
        XCTAssertEqual(adjusted.rows[0].target, .onTime)
        let travel = try XCTUnwrap(adjusted.rows[0].travel)
        try live.advance(to: travel + 0.001)
        XCTAssertEqual(live.phase, .arrived)
        XCTAssertEqual(live.coordinate, b)
    }

    func testLiveForecastUsesRemainingClockSpeedPauseAndObservedArrival() throws {
        let first = leg("Home",a,b,seconds:100,stay:600,deadline:1_010_000)
        var playback = try ItineraryPlayback(legs:[first], at:0)
        try playback.advance(to:20); try playback.setScale(2, at:20)
        let forecast = playback.forecast(now:start)
        XCTAssertEqual(forecast.rows[0].travel,40)
        XCTAssertEqual(forecast.rows[0].stay,300)
        XCTAssertEqual(forecast.finish,start.addingTimeInterval(340))
        try playback.togglePause(at:20)
        XCTAssertEqual(playback.forecast(now:start).rows[0].constraint,.paused)
        XCTAssertNil(playback.forecast(now:start).finish)
        try playback.togglePause(at:20)
        try playback.advance(to:65)
        let arrived = start.addingTimeInterval(25)
        let staying = playback.forecast(now:start.addingTimeInterval(30),actualArrival:arrived)
        XCTAssertEqual(staying.rows[0].target,.late(15))
        XCTAssertEqual(staying.rows[0].arrival,arrived)
        XCTAssertTrue(staying.rows[0].atStop)
        XCTAssertEqual(staying.rows[0].stay,295)
    }
}
