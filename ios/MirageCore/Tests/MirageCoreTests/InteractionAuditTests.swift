import XCTest
@testable import MirageCore

final class InteractionAuditTests: XCTestCase {
    private let safe = ActivityState(output: .direct, connected: false, playing: false, paused: false,
                                     recoveryRequired: true, interruptedTrip: true, recording: false)
    func testDisabledByDefaultBoundedAndMarkerRoundTrips() throws {
        var audit = InteractionAudit()
        audit.record(.screen, .open)
        XCTAssertTrue(audit.events.isEmpty)
        audit.setEnabled(true)
        for _ in 0..<307 { audit.record(.plan, .edit) }
        let marker = try XCTUnwrap(audit.record(.marker, .mark))
        audit.setEnabled(false)
        audit.record(.plan, .save)
        let restored = try InteractionAudit.restore(from: audit.data())
        XCTAssertEqual(restored.events.count, 300)
        XCTAssertEqual(restored.events.last?.marker, marker)
        XCTAssertFalse(restored.enabled)
        audit.clear()
        XCTAssertTrue(audit.events.isEmpty)
    }

    func testInterleavedOperationsUseSeparateIDsAndClearRequiresObservedRecovery() throws {
        var audit = InteractionAudit()
        XCTAssertNil(audit.begin(.output, control: .clear, state: safe))
        audit.setEnabled(true)
        let clear = audit.begin(.output, control: .clear, state: safe, uptime: 1)
        let save = audit.begin(.saved, control: .saveCopy, state: safe, uptime: 2)
        XCTAssertTrue(audit.outcome(clear, .awaitingObservation, state: safe, uptime: 3))
        XCTAssertTrue(audit.outcome(save, .blocked, reason: .duplicateName, state: safe, uptime: 4))
        XCTAssertTrue(audit.outcome(clear, .succeeded, state: safe, uptime: 5))
        XCTAssertFalse(audit.outcome(clear, .succeeded, state: safe))
        let stored = try InteractionAudit.restore(from: audit.data())
        let events = stored.events
        XCTAssertNotEqual(events[0].operation, events[1].operation)
        XCTAssertEqual(events[0].operation, events[2].operation)
        XCTAssertEqual(events[0].operation, events[4].operation)
        XCTAssertEqual(events[1].operation, events[3].operation)
        XCTAssertEqual(events[3].reason, .duplicateName)
        XCTAssertEqual(events[4].elapsedMs, 4000)
        XCTAssertEqual(events[0].state, safe)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: audit.data()) as? [String: Any])
        let records = try XCTUnwrap(payload["events"] as? [[String: Any]])
        XCTAssertEqual(Set(try XCTUnwrap(records[2]["state"] as? [String:Any]).keys),
            ["output","connected","playing","paused","recoveryRequired","interruptedTrip","recording"])
    }

    func testClearPauseAndRelaunchInvalidateInflightOperations() throws {
        var audit = InteractionAudit()
        audit.setEnabled(true)
        let first = audit.begin(.output, control: .connect, state: safe)
        audit.setEnabled(false); audit.setEnabled(true)
        XCTAssertFalse(audit.outcome(first, .succeeded, state: safe))
        let second = audit.begin(.backup, control: .importBackup, state: safe)
        var relaunched = try InteractionAudit.restore(from: audit.data())
        XCTAssertFalse(relaunched.outcome(second, .succeeded, state: safe))
        audit.clear()
        XCTAssertFalse(audit.outcome(second, .succeeded, state: safe))
        XCTAssertTrue(audit.events.isEmpty)
    }

    func testLegacyHistoryAndFullDetailedReportRemainReadable() throws {
        let legacy = Data(#"{"enabled":true,"events":[{"time":"2026-01-01T00:00:00Z","category":"output","result":"request"}]}"#.utf8)
        var audit = try InteractionAudit.restore(from: legacy)
        XCTAssertTrue(audit.enabled)
        XCTAssertNil(audit.events[0].operation)
        for _ in 0..<200 {
            let op = audit.begin(.output, control: .clear, state: safe)
            audit.outcome(op, .failed, reason: .transport, state: safe)
        }
        let data = try audit.data()
        XCTAssertLessThan(data.count, InteractionAudit.maximumBytes)
        XCTAssertEqual(try InteractionAudit.restore(from: data).events.count, 300)
    }

    func testExportIdentifiesBuildWithNumericVersionFieldsOnly() throws {
        let system = OperatingSystemVersion(majorVersion: 26, minorVersion: 6, patchVersion: 2)
        XCTAssertNil(InteractionAudit.Build(appVersion: "PRIVATE_CUSTOM_LABEL", buildNumber: "3", system: system))
        let build = try XCTUnwrap(InteractionAudit.Build(appVersion: "0.3.0", buildNumber: "3", system: system))
        let data = try InteractionAudit().data(build: build)
        let payload = try XCTUnwrap(JSONSerialization.jsonObject(with: data) as? [String: Any])
        XCTAssertEqual(payload["schemaVersion"] as? Int, 2)
        let fields = try XCTUnwrap(payload["exportedWith"] as? [String: Int])
        XCTAssertEqual(fields, ["appMajor": 0,"appMinor": 3,"appPatch": 0,"buildNumber": 3,"systemMajor": 26,"systemMinor": 6])
    }
}
