import XCTest
@testable import MirageCore

final class LibraryUndoTests: XCTestCase {
    private let home = SavedScenario(id: "h", name: "Home", kind: .place, dest: Coordinate(lat: 33.5, lng: -112))
    private let office = SavedScenario(id: "o", name: "Office", kind: .place, dest: Coordinate(lat: 33.6, lng: -112))

    func testConfirmedDeletionCanBeUndoneAfterReopeningAndOnlyOnce() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("plans")
        let store = ScenarioStore(fileURL: url)
        try await store.save([home, office])
        _ = try await store.revise(at: 0, expected: home, replacement: nil)
        let reopened = ScenarioStore(fileURL: url)
        let available = try await reopened.canUndo()
        XCTAssertTrue(available)
        let restored = try await reopened.undo(expected: [office])
        XCTAssertEqual(restored, [home, office])
        let used = try await reopened.canUndo()
        XCTAssertFalse(used)
    }

    func testRecentUsePreservesPreviousUserEditAndStaleUndoCannotReplaceNewerLibrary() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("plans")
        let store = ScenarioStore(fileURL: url)
        try await store.save([home, office])
        var starred = home
        starred.favorite = true
        _ = try await store.revise(at: 0, expected: home, replacement: starred)
        var recent = starred; recent.lastUsedAt = 500
        let latest = try await store.revise(at: 0, expected: starred, replacement: recent)
        do { _ = try await store.undo(expected: [starred, office]); XCTFail("Stale view must not win") }
        catch let error as BackupError { guard case .invalid = error else { return XCTFail("Unexpected error") } }
        let restored = try await store.undo(expected: latest)
        XCTAssertEqual(restored, [home, office])
        _ = try await store.revise(at: 1, expected: office, replacement: nil)
        try BackupCodec.encode([office]).write(to: url, options: .atomic)
        let canUndo = try await store.canUndo()
        XCTAssertFalse(canUndo)
        do { _ = try await store.undo(expected: [office]); XCTFail("An external write invalidates the checkpoint") }
        catch let error as BackupError { guard case .invalid = error else { return XCTFail("Unexpected error") } }
        let unchanged = try await store.load()
        XCTAssertEqual(unchanged, [office])
    }

    func testFailedLibraryWritePreservesLastCommittedUndoAndRetry() async throws {
        let folder = FileManager.default.temporaryDirectory.appendingPathComponent(UUID().uuidString)
        defer { try? FileManager.default.removeItem(at: folder) }
        let url = folder.appendingPathComponent("plans")
        let original = ScenarioStore(fileURL: url)
        try await original.save([home])
        _ = try await original.append(office)
        let failing = ScenarioStore(fileURL: url, atomicWriter: { data, dest in
            if dest == url { throw CocoaError(.fileWriteNoPermission) }
            try data.write(to: dest, options: .atomic)
        })
        do { _ = try await failing.revise(at: 0, expected: home, replacement: nil); XCTFail("Injected error") }
        catch { XCTAssertEqual((error as NSError).code, CocoaError.fileWriteNoPermission.rawValue) }
        let reopened = ScenarioStore(fileURL: url)
        let restored = try await reopened.undo(expected: [home, office])
        XCTAssertEqual(restored, [home])
        _ = try await reopened.append(office)
        let current = try await reopened.revise(at: 0, expected: home, replacement: nil)
        XCTAssertEqual(current, [office])
        let retry = try await reopened.undo(expected: current)
        XCTAssertEqual(retry, [home, office])
    }
}
