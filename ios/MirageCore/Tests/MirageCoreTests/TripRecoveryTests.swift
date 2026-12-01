import Foundation
import XCTest
@testable import MirageCore

final class TripRecoveryTests: XCTestCase {
    func testRecoveryRestoresExactPhaseGeometryAndUserControls() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = Coordinate(lat: 34, lng: -118), b = Coordinate(lat: 35, lng: -119)
        let first = Date(timeIntervalSince1970: 2000)
        let transit = try TransitJourney(startsAt: first,
            sections: [TransitSection(points: [a,b], departure: first.addingTimeInterval(100),
                        arrival: first.addingTimeInterval(600), label: "Bus 20", vehicle: .bus, originName: "Park")])
        let flight = try FlightProfile(from: b, to: a)
        let legs = [ItineraryLeg(name: "Work", points: [a,b], travelSeconds: transit.seconds, mode: .transit,
                                 motion: .transit(transit)),
                    ItineraryLeg(name: "Return", points: [b,a], travelSeconds: flight.seconds, mode: .fly,
                                 motion: .flight(flight))]
        let store = TripRecoveryStore(directory: dir)
        let plan = TripRecoveryStore.Plan(revision: UUID(), name: "Day", usesDevice: true, legs: legs, departure: nil)
        var trip = try ItineraryPlayback(legs: legs, at: 20)
        store.save(plan, cursor: trip.cursor)
        try trip.advance(to: 25); try trip.setScale(3, at: 25); try trip.advance(to: 65); try trip.hold(at: 65)
        store.saveCursor(revision: plan.revision, name: plan.name, trip.cursor)
        let recovered = try await store.read()
        var restarted = try ItineraryPlayback(legs: recovered.0.legs, restoring: recovered.1, at: 1000)
        XCTAssertEqual(recovered.0.legs, legs)
        XCTAssertEqual(restarted.coordinate, trip.coordinate)
        XCTAssertEqual(restarted.travelSample, trip.travelSample)
        XCTAssertTrue(restarted.held)
        XCTAssertEqual(restarted.scale, 3)
        try restarted.advance(to: 1_500)
        XCTAssertEqual(restarted.coordinate, trip.coordinate)
        try restarted.togglePause(at: 1_500)
        try restarted.advance(to: 1_501)
        XCTAssertNotEqual(restarted.coordinate, trip.coordinate)
        XCTAssertEqual(store.pendingName, "Day")
        store.clear()
        XCTAssertNil(store.pendingName)
    }

    func testMismatchedEditAndCursorCannotResumeWrongTrip() async throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: dir) }
        let a = Coordinate(lat: 34, lng: -118), b = Coordinate(lat: 35, lng: -119)
        let legs = [ItineraryLeg(name: "Test", points: [a,b], travelSeconds: 300)]
        let trip = try ItineraryPlayback(legs: legs, at: 0)
        let store = TripRecoveryStore(directory: dir)
        store.save(.init(revision: UUID(), name: "Latest", usesDevice: false, legs: legs, departure: nil), cursor: trip.cursor)
        store.saveCursor(revision: UUID(), name: "Old", trip.cursor)
        do { _ = try await store.read(); XCTFail("Read a cursor for another journey") }
        catch { XCTAssertEqual(error as? PlaybackError, .invalidTransition) }
    }

    func testSignalCoordinatesStayWithinConfiguredRadiusAtDateline() {
        let point = Coordinate(lat: 5, lng: 179.99999)
        XCTAssertEqual(PlaybackSignal.good.jittered(point, at: 77), point)
        for (quality, meters) in [(PlaybackSignal.urban,4.0),(.poor,12.0),(.indoor,20.0)] {
            for time in 0..<50 {
                let fix = quality.jittered(point, at: Double(time))
                XCTAssertTrue(fix.isValid)
                XCTAssertLessThanOrEqual(RoutePlayback.distance(point, fix), meters+0.001)
            }
        }
    }
}
