import XCTest
@testable import MirageCore

final class VoiceTripCommandTests: XCTestCase {
    func testExactIntentAndLiteralTargets() {
        XCTAssertEqual(TripVoiceCommand.parse(" Add  saved place Café d’Or. "), .addSaved("Café d’Or"))
        XCTAssertEqual(TripVoiceCommand.parse("search for 123 Main St"), .addPlace("123 Main St"))
        XCTAssertEqual(TripVoiceCommand.parse("Pause trip."), .pause)
        XCTAssertEqual(TripVoiceCommand.parse("where am I?"), .status)
        XCTAssertEqual(TripVoiceCommand.parse("reverse stops"), .reverse)
    }

    func testSpokenAndNumericPositionsAndDurations() {
        XCTAssertEqual(TripVoiceCommand.parse("move stop two to position four"), .moveStop(from: 2, to: 4))
        XCTAssertEqual(TripVoiceCommand.parse("remove stop 4"), .removeStop(4))
        XCTAssertEqual(TripVoiceCommand.parse("stay for twenty-five minutes"), .stay(minutes: 25))
        XCTAssertEqual(TripVoiceCommand.parse("extend stay by 1 minute"), .extend(minutes: 1))
    }

    func testUnsupportedInstructionsDoNotMutate() {
        for text in ["don't stop", "pause and remove stop two", "remove stop zero", "remove stop 2a",
                     "move stop 1 to 1", "extend by 1441 minutes", "remove stop five hundred", "add saved",
                     "stay for two and some minutes", ""] {
            XCTAssertNil(TripVoiceCommand.parse(text), text)
        }
    }

    func testCompoundJourneyWithPerLegTravelAndStay() {
        XCTAssertEqual(TripVoiceCommand.parse("walk to Café then stay for twenty minutes and then take transit to Office"),
                       .journey([VoiceJourneyStop(name: "Café", mode: .walk, minutes: 20),
                                 VoiceJourneyStop(name: "Office", mode: .transit, minutes: nil)]))
        XCTAssertEqual(TripVoiceCommand.parse("Next bike to 37.4,-122.5"),
                       .journey([VoiceJourneyStop(name: "37.4,-122.5", mode: .bike, minutes: nil)]))
        XCTAssertEqual(TripVoiceCommand.parse("save trip as Friday morning"), .saveAs("Friday morning"))
        for invalid in ["walk to Work then stay for zero minutes", "walk to Work then delete Home",
                        "fly to Airport; stay forever", "stay at home", "walk to Home;"] {
            XCTAssertNil(TripVoiceCommand.parse(invalid), invalid)
        }
    }
}
