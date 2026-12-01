import MirageCore
import XCTest
@testable import Mirage

@MainActor
final class VoicePlannerActionsTests: XCTestCase {
    let home = SavedScenario(id: "home", name: "Home", kind: .place, dest: Coordinate(lat: 40, lng: -74), aliases: ["House"])
    let work = SavedScenario(id: "work", name: "Work", kind: .place, dest: Coordinate(lat: 41, lng: -73))

    func testJourneyResolvesEveryStopBeforeChangingDraft() async throws {
        let model = ProofModel()
        model.saved = [home, work]
        let planner = SavedStopPlanner()
        planner.add(home)
        let unavailable = try XCTUnwrap(TripVoiceCommand.parse("walk to House then bike to Missing"))
        _ = await handlePlannerVoice(unavailable, planner: planner, model: model)
        XCTAssertEqual(planner.stops.map(\.name), ["Home"])
        let available = try XCTUnwrap(TripVoiceCommand.parse("walk to House then stay for five minutes then bike to Work"))
        _ = await handlePlannerVoice(available, planner: planner, model: model)
        XCTAssertEqual(planner.stops.map(\.name), ["Home", "Home", "Work"])
        XCTAssertEqual(planner.stops[1].stop.mode, .walk)
        XCTAssertEqual(planner.stops[1].stop.dwellMinutes, 5)
        XCTAssertEqual(planner.stops[2].stop.mode, .bike)
    }

    func testAmbiguousSavedNameOpensSelection() async {
        let model = ProofModel()
        var other = work
        other.aliases = ["House"]
        model.saved = [home, other]
        let planner = SavedStopPlanner()
        _ = await handlePlannerVoice(.addSaved("House"), planner: planner, model: model)
        XCTAssertEqual(planner.picking, .start)
        XCTAssertEqual(planner.query, "House")
        XCTAssertTrue(planner.stops.isEmpty)
    }
}
