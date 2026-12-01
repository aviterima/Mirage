import XCTest
@testable import MirageCore

final class PlannerPersistenceTests: XCTestCase {
    func testDraftSurvivesRestartWithOnlyOneStopAndAnUnfinishedNextQuery() throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let file = PlannerDraftFile(url: folder.appendingPathComponent("draft"))
        XCTAssertNil(try file.read())
        let first = SavedStop(name: "Home", point: Coordinate(lat: 33.51, lng: -111.95), dwellMinutes: 18)
        let draft = PlannerDraft(kind: .itinerary, mode: .walk, realism: .busy, name: "",
            query: "Camelback", departure: nil, stops: [first], needsRealOrigin: false, source: nil,
            editingStart: false, editingIndex: nil)
        try file.write(draft)
        XCTAssertEqual(try file.read(), draft)
    }

    func testEditingOneLegacyRowWithDuplicateIDPreservesNeighborsAndRejectsStaleDelete() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let store = ScenarioStore(fileURL: folder.appendingPathComponent("plans"))
        let first = SavedScenario(id: "", name: "First", kind: .place, dest: Coordinate(lat: 1, lng: 2))
        var second = first
        second.name = "Second"
        try await store.save([first, second])
        var favorite = second
        favorite.favorite = true
        let result = try await store.revise(at: 1, expected: second, replacement: favorite)
        XCTAssertEqual(result, [first, favorite])
        do {
            _ = try await store.revise(at: 1, expected: second, replacement: nil)
            XCTFail("A stale screen should never remove an edited item")
        } catch let error as BackupError {
            guard case .invalid = error else { return XCTFail("Unexpected validation error") }
        }
        let remaining = try await store.revise(at: 0, expected: first, replacement: nil)
        XCTAssertEqual(remaining, [favorite])
    }
}
