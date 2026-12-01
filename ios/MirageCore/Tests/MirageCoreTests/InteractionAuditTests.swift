import XCTest
@testable import MirageCore

final class InteractionAuditTests: XCTestCase {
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
}
