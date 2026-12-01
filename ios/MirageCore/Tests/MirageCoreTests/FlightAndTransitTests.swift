import XCTest
@testable import MirageCore

final class FlightAndTransitTests: XCTestCase {
    func testTaxiTimeClimbAndDescentFollowAndroidTiming() throws {
        let start = Coordinate(lat: 0, lng: 0)
        for lng in [10.0, 60] {
            let destination = Coordinate(lat: 0, lng: lng)
            let flight = try FlightProfile(from: start, to: destination)
            let taxi = stride(from: 0.0, through: 155, by: 5).map(flight.sample)
            XCTAssertEqual(taxi.count, 32)
            XCTAssertTrue(taxi.allSatisfy { $0.altitudeMeters == 0 && $0.speedMetersPerSecond <= 80 })
            XCTAssertGreaterThan(flight.sample(at: 160).altitudeMeters, 0)
            XCTAssertEqual(flight.sample(at: 1055).altitudeMeters, 10668, accuracy: 0.01)
            XCTAssertEqual(flight.sample(at: flight.seconds).coordinate, destination)
            XCTAssertEqual(flight.sample(at: flight.seconds).speedMetersPerSecond, 0)
        }
    }

    func testShortFlightContinuityAndIdenticalEndpoints() throws {
        let start = Coordinate(lat: 1, lng: 179.8)
        let destination = Coordinate(lat: 1, lng: -179.7)
        let model = try FlightProfile(from: start, to: destination)
        var prior = model.sample(at: 0)
        var peak = 0.0
        for t in stride(from: 0.5, to: model.seconds, by: 0.5) {
            let next = model.sample(at: t)
            let displacement = HikingTrail.distance(prior.coordinate, next.coordinate)
            XCTAssertEqual(displacement, (next.speedMetersPerSecond + prior.speedMetersPerSecond) / 4, accuracy: 0.6)
            XCTAssertLessThan(next.speedMetersPerSecond, 245)
            peak = max(peak, next.altitudeMeters)
            prior = next
        }
        XCTAssertTrue((1...5000).contains(peak))
        let stationary = try FlightProfile(from: start, to: start)
        XCTAssertEqual(stationary.seconds, 0)
        XCTAssertEqual(stationary.sample(at: 0).coordinate, start)
        XCTAssertEqual(model.archive().motion?.seconds, model.seconds)
    }

    private var departure: Date { Date(timeIntervalSince1970: 1_700_000_000) }
    private let home = Coordinate(lat: 33.450, lng: -112.070)
    private let stopA = Coordinate(lat: 33.451, lng: -112.070)
    private let middle = Coordinate(lat: 33.460, lng: -112.070)
    private let stopB = Coordinate(lat: 33.470, lng: -112.070)
    private func time(_ n: Int) -> String {
        ISO8601DateFormatter().string(from: departure.addingTimeInterval(Double(n)))
    }

    private func legGeometry(_ points: [Coordinate]) -> [String: Any] {
        var bytes = [UInt8]()
        func append(_ delta: Int) {
            var value = delta < 0 ? ~(delta << 1) : delta << 1
            while value >= 32 {
                bytes.append(UInt8(63 + ((value & 31) | 32)))
                value >>= 5
            }
            bytes.append(UInt8(63 + value))
        }
        var lastLat = 0, lastLon = 0
        for p in points {
            let lat = Int((p.lat * 1e6).rounded()), lon = Int((p.lng * 1e6).rounded())
            append(lat - lastLat)
            append(lon - lastLon)
            lastLat = lat
            lastLon = lon
        }
        return ["precision": 6, "length": points.count, "points": String(decoding: bytes, as: UTF8.self)]
    }

    private func reply(cancelled: Bool = false, includeRide: Bool = true) throws -> Data {
        func place(_ name: String, _ point: Coordinate) -> [String: Any] { ["name": name, "lat": point.lat, "lon": point.lng] }
        let walk: [String: Any] = ["mode": "WALK", "from": place("Home", home), "to": place("Central", stopA),
                                   "startTime": time(0), "endTime": time(90), "legGeometry": legGeometry([home, stopA])]
        var intermediate = place("Library", middle)
        intermediate["arrival"] = time(230)
        intermediate["departure"] = time(255)
        let ride: [String: Any] = ["mode": "SUBWAY", "displayName": "Blue", "from": place("Central", stopA), "to": place("Airport", stopB),
                                   "startTime": time(120), "endTime": time(400), "cancelled": cancelled, "intermediateStops": [intermediate],
                                   "legGeometry": legGeometry([stopA, stopB])]
        return try JSONSerialization.data(withJSONObject: ["itineraries": [["legs": includeRide ? [walk, ride] : [walk]]]])
    }

    func testTransitUsesActualStopsAndWalkWaitRidePhases() throws {
        let model = try TransitResponse.parse(reply(), departure: departure, from: home, to: stopB)
        XCTAssertEqual(model.seconds, 400)
        XCTAssertEqual(model.sections.count, 3)
        XCTAssertEqual(model.sample(at: 100).speedMetersPerSecond, 0)
        XCTAssertEqual(model.sample(at: 100).coordinate, stopA)
        XCTAssertTrue(model.sample(at: 100).label.contains("Central"))
        XCTAssertTrue(model.sample(at: 145).label.contains("Blue"))
        XCTAssertEqual(model.sample(at: 242).coordinate.lat, middle.lat, accuracy: 0.000001)
        XCTAssertTrue(model.sample(at: 242).label.contains("Library"))
        XCTAssertEqual(model.sample(at: 242).speedMetersPerSecond, 0)
        XCTAssertEqual(model.sample(at: 400).coordinate, stopB)
        var prior = home
        for t in stride(from: 0.0, through: 400, by: 0.2) {
            let sample = model.sample(at: t)
            XCTAssertLessThanOrEqual(sample.speedMetersPerSecond, 28)
            XCTAssertLessThan(HikingTrail.distance(prior, sample.coordinate), 8)
            prior = sample.coordinate
        }
        let archived = try JSONDecoder().decode(ArchivedRoute.self, from: JSONEncoder().encode(model.archive()))
        XCTAssertNil(archived.motion)
    }

    func testExpiredCancelledOrWalkingOnlyPlansAreRejected() throws {
        XCTAssertThrowsError(try TransitResponse.parse(reply(cancelled: true), departure: departure, from: home, to: stopB))
        XCTAssertThrowsError(try TransitResponse.parse(reply(includeRide: false), departure: departure, from: home, to: stopB))
        XCTAssertThrowsError(try TransitResponse.parse(reply(), departure: departure.addingTimeInterval(3600), from: home, to: stopB))
    }
}
