import XCTest
@testable import MirageCore

final class HikingTrailTests: XCTestCase {
    let a = Coordinate(lat: 33, lng: -111)
    let b = Coordinate(lat: 33.01, lng: -111)
    let c = Coordinate(lat: 33.01, lng: -111.01)
    func testOpenHikeStartsNearSelectedParkingAndReturns() throws {
        let trail = try HikingTrail(id: "way/1", name: "Ridge", points: [a,b,c], section: true)
        let route = try trail.hike(from: c, miles: 0.5)
        XCTAssertEqual(route.points.first, c)
        XCTAssertEqual(route.points.last, c)
        XCTAssertEqual(route.distance, 0.5 * HikingTrail.metersPerMile, accuracy: 0.1)
        XCTAssertEqual(trail.accessDistance(from: a), 0)
        XCTAssertThrowsError(try trail.hike(from: c, miles: .infinity))
        XCTAssertThrowsError(try trail.hike(from: c, miles: trail.maximumMiles + 1))
    }
    func testLoopStartsAtAccessNearestParking() throws {
        let trail = try HikingTrail(id: "relation/2", name: "Mesa", points: [a,b,c,a], section: false)
        XCTAssertTrue(trail.isLoop)
        let route = try trail.hike(from: b, miles: trail.maximumMiles)
        XCTAssertEqual(route.points, [b,c,a,b])
        XCTAssertEqual(route.distance, trail.meters, accuracy: 0.01)
    }
    func testJoinedWaysRejectBranchesAndGaps() {
        let d = Coordinate(lat: 33.02, lng: -111.01)
        XCTAssertEqual(HikingTrail.joined([[a,b],[c,b]]), [a,b,c])
        XCTAssertNil(HikingTrail.joined([[a,b],[c,d]]))
        XCTAssertNil(HikingTrail.joined([[a,b],[b,c],[d,b]]))
    }
}
