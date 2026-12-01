import Foundation
import XCTest
import MirageCore
@testable import Mirage

private final class HikingFixtureProtocol: URLProtocol {
    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        let url = request.url!
        let query = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first?.value ?? ""
        let elements: [[String: Any]]
        let a = ["lat": 33.0, "lon": -111.0], b = ["lat": 33.01, "lon": -111.0]
        if query.contains("amenity=parking") {
            elements = [["type": "node", "id": 20, "lat": 33.0001, "lon": -111.0, "tags": ["name": "East access"]]]
        } else if query.contains("tags center") {
            elements = [["type": "relation", "id": 1, "center": a, "tags": ["name": "Ridge"]]]
        } else {
            elements = [
                ["type": "relation", "id": 1, "tags": ["name": "Ridge"], "members": [
                    ["type": "way", "ref": 2, "geometry": [a, b]]]],
                ["type": "way", "id": 2, "tags": ["name": "Ridge"], "geometry": [a, b]],
                ["type": "way", "id": 3, "tags": ["name": "Restricted", "foot": "no"], "geometry": [a, b]]]
        }
        let response = HTTPURLResponse(url: url, statusCode: 200, httpVersion: nil, headerFields: nil)!
        client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
        client?.urlProtocol(self, didLoad: try! JSONSerialization.data(withJSONObject: ["elements": elements]))
        client?.urlProtocolDidFinishLoading(self)
    }
    override func stopLoading() {}
}

final class HikingSourceTests: XCTestCase {
    func testNamedAndNearbySearchReturnContinuousAllowedTrailAndAssociatedParking() async throws {
        let config = URLSessionConfiguration.ephemeral
        config.protocolClasses = [HikingFixtureProtocol.self]
        let session = URLSession(configuration: config)
        defer { session.invalidateAndCancel() }
        let source = HikingSource(session: session)
        let center = Coordinate(lat: 33, lng: -111)
        for name in ["Ridge", ""] {
            let trails = try await source.trails(named: name, near: center)
            XCTAssertEqual(trails.map(\.id), ["relation/1"])
            let trail = try XCTUnwrap(trails.first)
            XCTAssertFalse(trail.section)
            XCTAssertGreaterThan(trail.meters, 1000)
            let parking = try await source.parking(for: trail)
            XCTAssertEqual(parking.map(\.name), ["East access"])
        }
    }

    func testTransitEndpointNormalizesOnlySecureServiceURLs() throws {
        XCTAssertEqual(try TransitDirections.endpoint("https://example.org/api").path, "/api/v6/plan")
        XCTAssertEqual(try TransitDirections.endpoint("https://example.org/svc/api/v6/plan").path, "/svc/api/v6/plan")
        for value in ["http://example.org", "https://name:pass@example.org", "https://example.org/?key=secret", "file:///tmp/plan"] {
            XCTAssertThrowsError(try TransitDirections.endpoint(value))
        }
    }
}
