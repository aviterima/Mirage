import Foundation
import XCTest
import ZIPFoundation
@testable import MirageCore

final class RegionalTransitTests: XCTestCase {
    let a = Coordinate(lat: 33.4, lng: -112.0)
    let d = Coordinate(lat: 33.43, lng: -112.0)
    private func date(_ value: String) -> Date { ISO8601DateFormatter().date(from: value)! }

    private func data(_ overrides: [String:String] = [:]) throws -> Data {
        var tables: [String: String] = [
            "agency": "agency_name,agency_timezone\r\n\"City, Transit\",America/Phoenix",
            "routes": "route_id,route_short_name,route_type\n1,City bus,3\n2,Light rail,0",
            "stops": "stop_id,stop_name,stop_lat,stop_lon\na,A,  33.4,-112\nb,B,  33.41,-112\nc,C,  33.42,-112\nd,D,  33.43,-112",
            "calendar": "service_id,monday,tuesday,wednesday,thursday,friday,saturday,sunday,start_date,end_date\ns,0,0,0,0,0,0,0,20260101,20261231",
            "calendar_dates": "service_id,date,exception_type\ns,20261201,1",
            "shapes": "shape_id,shape_pt_sequence,shape_pt_lat,shape_pt_lon,shape_dist_traveled\nr,4,33.43,-112,3\nr,1,33.4,-112,0\nr,3,33.42,-112,2\nr,2,33.41,-112,1",
            "trips": "route_id,service_id,trip_id,shape_id\n1,s,t1,r\n2,s,t2,r\n1,s,late,r",
            "stop_times": "trip_id,stop_sequence,stop_id,arrival_time,departure_time,shape_dist_traveled\nt1,1,a,24:05:00,24:05:00,0\nt1,2,b,24:08:00,24:09:00,1\nt1,3,c,24:12:00,24:12:00,2\nt2,3,d,24:18:00,24:18:00,3\nt2,2,c,24:15:00,24:15:00,2\nlate,1,a,24:20:00,24:20:00,0\nlate,2,d,24:26:00,24:26:00,3",
            "transfers": "from_stop_id,to_stop_id,transfer_type,min_transfer_time\nc,c,2,120"]
        tables.merge(overrides) { _, new in new }
        let archive = try Archive(data: Data(), accessMode: .create)
        for (key, csv) in tables {
            let bytes = Data(csv.utf8)
            try archive.addEntry(with: key + ".txt", type: .file, uncompressedSize: Int64(bytes.count), compressionMethod: .deflate) { offset, size in
                bytes.subdata(in: Int(offset)..<min(Int(offset) + size, bytes.count))
            }
        }
        return try XCTUnwrap(archive.data)
    }

    func testFixedTimesDayExceptionAndDwellWithTransfer() throws {
        let feed = try RegionalTimetable(zip: data())
        XCTAssertEqual(feed.agencyName, "City, Transit")
        XCTAssertEqual(feed.timezone.identifier, "America/Phoenix")
        let trip = try feed.journey(from: a, to: d, departure: date("2026-12-02T07:01:00Z"))
        XCTAssertEqual(trip.sections.map(\.vehicle), [.bus,.bus,.tram])
        XCTAssertEqual(trip.sections.first?.departure, date("2026-12-02T07:05:00Z"))
        XCTAssertEqual(trip.sections.last?.arrival, date("2026-12-02T07:18:00Z"))
        XCTAssertEqual(trip.sample(at: 450).speedMetersPerSecond, 0)
        XCTAssertThrowsError(try feed.journey(from: a, to: d, departure: date("2026-12-03T07:01:00Z")))
    }

    func testArriveByChoosesLatestFeasibleDepartureAndHonorsMode() throws {
        let feed = try RegionalTimetable(zip: data())
        let start = date("2026-12-02T07:01:00Z")
        let late = try feed.journey(from: a, to: d, departure: start, arriveBy: date("2026-12-02T07:30:00Z"))
        XCTAssertEqual(late.sections.count, 1)
        XCTAssertEqual(late.sections.first?.departure, date("2026-12-02T07:20:00Z"))
        let early = try feed.journey(from: a, to: d, departure: start, arriveBy: date("2026-12-02T07:19:00Z"))
        XCTAssertEqual(early.sections.last?.arrival, date("2026-12-02T07:18:00Z"))
        XCTAssertThrowsError(try feed.journey(from: a, to: d, departure: start, arriveBy: date("2026-12-02T07:19:00Z"), preference: "BUS"))
    }

    func testForbiddenTransferFrequencyAndDistantEndpoint() throws {
        let start = date("2026-12-02T07:01:00Z")
        let feed = try RegionalTimetable(zip: data(["transfers":"from_stop_id,to_stop_id,transfer_type\nc,c,3"]))
        XCTAssertEqual(try feed.journey(from: a, to: d, departure: start).sections.first?.departure, date("2026-12-02T07:20:00Z"))
        let freq = try RegionalTimetable(zip: data(["frequencies": "trip_id,start_time,end_time,headway_secs\nlate,06:00:00,22:00:00,600"]))
        XCTAssertThrowsError(try freq.journey(from: a, to: d, departure: start, preference: "BUS"))
        XCTAssertThrowsError(try freq.journey(from: Coordinate(lat: 34,lng: -112), to: d, departure: start)) { error in
            XCTAssertTrue(error.localizedDescription.contains("Nearest stop"))
        }
    }

    func testDSTUsesNoonMinusTwelveAndIgnoresMalformedArchive() throws {
        let feed = try RegionalTimetable(zip: data(["agency": "agency_name,agency_timezone\nExample,America/New_York",
            "calendar_dates": "service_id,date,exception_type\ns,20260308,1",
            "stop_times": "trip_id,stop_sequence,stop_id,arrival_time,departure_time\nt1,1,a,04:00:00,04:00:00\nt1,2,d,04:20:00,04:20:00"]))
        let trip = try feed.journey(from: a, to: d, departure: date("2026-03-08T07:55:00Z"))
        XCTAssertEqual(trip.sections[0].departure, date("2026-03-08T08:00:00Z"))
        XCTAssertThrowsError(try RegionalTimetable(zip: Data("Not a ZIP".utf8)))
    }

    func testExactFrequencyRepeatsAtPublishedTimes() throws {
        let feed = try RegionalTimetable(zip: data(["frequencies": "trip_id,start_time,end_time,headway_secs,exact_times\nlate,24:20:00,24:59:00,600,1"]))
        let trip = try feed.journey(from: a, to: d, departure: date("2026-12-02T07:32:00Z"), preference: "BUS")
        XCTAssertEqual(trip.sections.first?.departure, date("2026-12-02T07:40:00Z"))
        XCTAssertEqual(trip.sections.last?.arrival, date("2026-12-02T07:46:00Z"))
    }

    func testOfflineStopPickerRetainsPlatformsAndPrioritizesNearbyExactNames() throws {
        let feed = try RegionalTimetable(zip: data(["stops": "stop_id,stop_name,stop_lat,stop_lon\na,Café,33.4,-112\nb,Café North,33.41,-112\nc,Café,33.42,-112\nd,River,33.43,-112"]))
        let places = feed.matchingStops("cafe", near: d)
        XCTAssertEqual(places.map(\.name), ["Café","Café","Café North"])
        XCTAssertEqual(places.first?.point.lat, 33.42)
        XCTAssertEqual(feed.matchingStops("", near: d, limit: 1).first?.name, "River")
        XCTAssertTrue(feed.matchingStops("", near: nil).isEmpty)
    }
}
