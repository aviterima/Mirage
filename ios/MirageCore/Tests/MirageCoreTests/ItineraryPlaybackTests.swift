import XCTest
@testable import MirageCore

final class ItineraryPlaybackTests: XCTestCase {
    let a = Coordinate(lat: 34, lng: -111), b = Coordinate(lat: 35, lng: -111), c = Coordinate(lat: 36, lng: -111)
    private func leg(_ a: Coordinate, _ b: Coordinate, stay: Double = 0, manual: Bool = false) -> ItineraryLeg {
        ItineraryLeg(name: "Stop", points: [a,b], travelSeconds: 10, dwellSeconds: stay, stayUntilLeave: manual)
    }
    func testTravelStayAndEndHold() throws {
        var trip = try ItineraryPlayback(legs: [leg(a,b,stay: 5), leg(b,c)], at: 10)
        try trip.advance(to: 22)
        XCTAssertEqual(trip.phase, .staying); XCTAssertEqual(trip.coordinate, b); XCTAssertEqual(trip.remainingStay, 3)
        try trip.advance(to: 26)
        XCTAssertEqual(trip.index, 1); XCTAssertEqual(trip.coordinate.lat, 35.1, accuracy: 0.00001)
        try trip.advance(to: 200)
        XCTAssertEqual(trip.phase, .arrived); XCTAssertEqual(trip.coordinate, c)
    }
    func testWaitUntilLeaveAndScaleChange() throws {
        var trip = try ItineraryPlayback(legs: [leg(a,b,manual: true), leg(b,c)], at: 0)
        try trip.advance(to: 500)
        XCTAssertEqual(trip.coordinate,b); XCTAssertEqual(trip.phase,.staying)
        try trip.leave(at: 501); try trip.setScale(5, at: 501); try trip.advance(to: 502)
        XCTAssertEqual(trip.legProgress, 0.5, accuracy: 1e-6)
        try trip.hold(at: 502)
        try trip.advance(to: 1000)
        XCTAssertEqual(trip.legProgress, 0.5, accuracy: 1e-6)
        try trip.togglePause(at: 1000)
        try trip.advance(to: 1002)
        XCTAssertEqual(trip.coordinate, c)
    }
    func testStopEditsPreserveCoordinateAndTime() throws {
        var trip = try ItineraryPlayback(legs: [leg(a,b,stay: 10)], at: 0)
        try trip.append([leg(b,c)], at: 2); try trip.advance(to: 4)
        try trip.undoEdit(at: 4); XCTAssertEqual(trip.legProgress, 0.4, accuracy: 1e-9)
        try trip.advance(to: 11); try trip.adjustStay(by: 60, at: 11)
        XCTAssertEqual(trip.remainingStay, 69)
        try trip.togglePause(at: 12)
        let here = trip.coordinate
        try trip.replace([leg(here,c)], at: 13); try trip.advance(to: 14)
        XCTAssertTrue(trip.paused); XCTAssertTrue(trip.canUndo)
        try trip.undoEdit(at: 15)
        XCTAssertEqual(trip.coordinate, b); XCTAssertEqual(trip.remainingStay, 68)
    }
    func testTimedRoadStepsRespectTravelBudgetAndRealisticWalkHalts() throws {
        let segments = [RouteSegment(points:[a,b], distance: 1_000, seconds: 30),
                        RouteSegment(points:[b,c], distance: 1_000, seconds: 70, maneuver: "turn-left")]
        let road = ItineraryLeg(name: "Office", points: [a,b,c], travelSeconds: 100,
                                mode: .drive, realism: .realistic, segments: segments)
        var drive = try ItineraryPlayback(legs: [road], at: 0)
        try drive.advance(to: 30)
        XCTAssertEqual(drive.coordinate.lat, b.lat, accuracy: 0.000001)
        try drive.advance(to: 100)
        XCTAssertEqual(drive.coordinate, c)
        let busy = ItineraryLeg(name: "Busy", points: [a,b,c], travelSeconds: 100,
                                mode: .drive, realism: .busy, segments: segments)
        var traffic = try ItineraryPlayback(legs: [busy], at: 0)
        try traffic.advance(to: 32)
        let stopped = traffic.coordinate
        try traffic.advance(to: 40)
        XCTAssertEqual(stopped, traffic.coordinate)
        try traffic.advance(to: 50)
        XCTAssertGreaterThan(traffic.coordinate.lat, stopped.lat)
        let walk = ItineraryLeg(name: "Walk", points: [a,b], travelSeconds: 400, mode: .walk, realism: .busy)
        var moving = try ItineraryPlayback(legs: [walk], at: 0)
        try moving.advance(to: 197)
        let atStop = moving.coordinate
        try moving.advance(to: 199)
        XCTAssertEqual(moving.coordinate, atStop)
        try moving.advance(to: 202)
        XCTAssertGreaterThan(moving.coordinate.lat, atStop.lat)
    }

    func testManualDriveOffsetIsLiveAndDoesNotAccelerateAnUpcomingStayOrWalk() throws {
        let start = Coordinate(lat: 35, lng: -110), end = Coordinate(lat: 35.001, lng: -110)
        let distance = RoutePlayback.distance(start, end)
        let referenceSeconds = distance / (25 * 0.44704)
        let drive = ItineraryLeg(name: "Road", points: [start,end], travelSeconds: referenceSeconds,
                                 dwellSeconds: 12, mode: .drive)
        let walk = ItineraryLeg(name: "Walk", points: [end,c], travelSeconds: 100, mode: .walk)
        var trip = try ItineraryPlayback(legs: [drive,walk], at: 0)
        try trip.advance(to: 2)
        let previous = trip.coordinate
        try trip.setDriveTiming(useEstimate: false, offsetMph: 15, at: 2)
        XCTAssertEqual(trip.coordinate, previous)
        // A 25 mph routing estimate maps to a 30 mph estimated road class.
        let finish = 2 + (referenceSeconds-2) * 25/45
        try trip.advance(to: finish+1)
        XCTAssertEqual(trip.phase, .staying)
        XCTAssertEqual(trip.remainingStay, 11, accuracy: 0.00001)
        try trip.advance(to: finish+22)
        XCTAssertEqual(trip.index, 1)
        XCTAssertEqual(trip.legProgress, 0.1, accuracy: 0.00001)
        let restored = try ItineraryPlayback(legs: [drive,walk], restoring: trip.cursor, at: 0)
        XCTAssertFalse(restored.usesDriveEstimate)
        XCTAssertEqual(restored.driveOffsetMph,15)
    }

    func testIndoorArrivalUsesDoorForEntryAndFollowingDeparture() throws {
        let road = Coordinate(lat: 35, lng: -111)
        let door = Coordinate(lat: 35.0002, lng: -111)
        let desk = Coordinate(lat: 35.0004, lng: -111)
        let incoming = ItineraryLeg(name: "Office", points: [a,road], travelSeconds: 10, dwellSeconds: 10,
                                    mode: .drive, arrivalActivity: .office, entrance: door, destination: desk)
        let outgoing = ItineraryLeg(name: "Home", points: [desk,door,c], travelSeconds: 30)
        var trip = try ItineraryPlayback(legs: [incoming,outgoing], at: 0)
        XCTAssertEqual(incoming.endPoint, desk)
        try trip.advance(to: 20)
        XCTAssertTrue(trip.walkingToDoor)
        XCTAssertGreaterThan(trip.coordinate.lat, road.lat)
        XCTAssertLessThan(trip.coordinate.lat, door.lat)
        try trip.advance(to: 50)
        XCTAssertEqual(trip.phase, .staying)
        XCTAssertEqual(trip.coordinate, desk)
        try trip.advance(to: 60)
        XCTAssertEqual(trip.index, 1)
        XCTAssertTrue(trip.walkingToDoor)
        XCTAssertLessThan(trip.coordinate.lat, desk.lat)
        XCTAssertGreaterThan(trip.coordinate.lat, door.lat)
        try trip.advance(to: 110)
        XCTAssertEqual(trip.coordinate, c)
    }

    func testDistantIndoorPinHoldsAtRealRouteEndpointAndDisconnectIsRejected() throws {
        let leg = ItineraryLeg(name: "Building", points: [a,b], travelSeconds: 10, mode: .walk,
                               arrivalActivity: .building, destination: c)
        var trip = try ItineraryPlayback(legs: [leg], at: 0)
        try trip.advance(to: 20)
        XCTAssertTrue(trip.arrivalPinTooFar)
        XCTAssertEqual(trip.coordinate, b)
        XCTAssertThrowsError(try trip.append([self.leg(c,a)], at: 21))
    }

    func testSkipHonorsStayAndOutdoorExcursionIsBounded() throws {
        let stop = ItineraryLeg(name: "Park", points: [a,b], travelSeconds: 120, dwellSeconds: 120,
                                mode: .walk, arrivalActivity: .outdoor)
        var trip = try ItineraryPlayback(legs: [stop, leg(b,c)], at: 0)
        try trip.skipTravel(at: 1)
        XCTAssertEqual(trip.phase, .staying)
        try trip.advance(to: 101)
        let meters = RoutePlayback.distance(trip.coordinate, b)
        XCTAssertGreaterThan(meters, 3); XCTAssertLessThanOrEqual(meters, 12.001)
        try trip.advance(to: 121)
        XCTAssertEqual(trip.index, 1)
        XCTAssertEqual(trip.coordinate, b)
    }

    func testUpcomingEditsPreserveActiveCursorAndDiscardUndoWhenAnEditedLegStarts() throws {
        let original = [leg(a,b,stay: 3), leg(b,c), leg(c,a)]
        var trip = try ItineraryPlayback(legs: original, at: 0)
        try trip.advance(to: 4)
        XCTAssertEqual(trip.secondsUntilNextDeparture ?? -1, 9, accuracy: 0.0001)
        try trip.togglePause(at: 4)
        XCTAssertNil(trip.secondsUntilNextDeparture)
        let position = trip.coordinate
        try trip.updateUpcoming([leg(b,a)], after: 0, at: 100)
        XCTAssertEqual(trip.coordinate, position)
        XCTAssertTrue(trip.paused)
        XCTAssertTrue(trip.canUndo)
        try trip.undoEdit(at: 100)
        XCTAssertEqual(trip.legs, original)
        try trip.updateUpcoming([], after: 0, at: 100)
        XCTAssertEqual(trip.legs.count, 1)
        try trip.togglePause(at: 100)
        try trip.advance(to: 109)
        XCTAssertEqual(trip.phase, .arrived)
        try trip.undoEdit(at: 110)
        XCTAssertEqual(trip.index, 1)
        XCTAssertEqual(trip.coordinate, b)
        try trip.updateUpcoming([leg(c,b)], after: 1, at: 110)
        try trip.advance(to: 121)
        XCTAssertEqual(trip.index, 2)
        XCTAssertFalse(trip.canUndo)
        XCTAssertThrowsError(try trip.updateUpcoming([leg(c,a)], after: 1, at: 122))
    }

    func testRejectBadLiveRoute() throws {
        var trip = try ItineraryPlayback(legs: [leg(a,b)], at: 0)
        XCTAssertThrowsError(try trip.append([leg(c,a)], at: 1))
        XCTAssertThrowsError(try trip.replace([leg(c,a)], at: 2))
        XCTAssertThrowsError(try trip.advance(to: -1))
        XCTAssertThrowsError(try trip.setScale(.nan, at: 2))
        XCTAssertEqual(trip.legs.count, 1)
    }
}
