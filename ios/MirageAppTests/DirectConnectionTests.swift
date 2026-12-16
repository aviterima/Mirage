import XCTest
import MirageCore
@testable import Mirage

final class DirectConnectionTests: XCTestCase {
    private func candidates(_ count: Int) throws -> [PhoneServiceEndpoint] {
        try (0..<count).map { index in
            let address = try XCTUnwrap(PhoneServiceAddress(bytes: [192, 0, 2, UInt8(index + 1)]))
            return PhoneServiceEndpoint(address: address, port: 54000)
        }
    }

    func testSecondLocalAddressSucceedsAndLaterAddressesAreSkipped() async throws {
        let addresses = try candidates(3)
        var visited: [PhoneServiceEndpoint] = []
        try await DeviceTransport.connectDirect(to: addresses) { address in
            visited.append(address)
            if address == addresses[0] { throw DeviceTransportError.connectionFailed }
        }
        XCTAssertEqual(visited, Array(addresses.prefix(2)))
    }

    func testConnectionOutcomesDescribeFailuresWithoutPermissionAdvice() async throws {
        let addresses = try candidates(2)
        let outcomes: [([DeviceTransportError], String)] = [
            ([.timedOut, .timedOut], "connection timed out"),
            ([.connectionFailed, .connectionFailed], "connection failed"),
            ([.connectionFailed, .timedOut], "some connection attempts timed out and the others failed")
        ]
        for (errors, reason) in outcomes {
            var visited: [PhoneServiceEndpoint] = []
            do {
                try await DeviceTransport.connectDirect(to: addresses) { address in
                    visited.append(address)
                    throw errors[address == addresses[0] ? 0 : 1]
                }
                XCTFail("An exhausted address list must report its connection failure.")
            } catch let problem as LocationConnectionUnavailable {
                let text = problem.localizedDescription.lowercased()
                XCTAssertTrue(text.contains(reason), text)
                XCTAssertTrue(text.contains("2 of 2"), text)
                XCTAssertFalse(text.contains("settings"), text)
                XCTAssertFalse(text.contains("permission"), text)
            }
            XCTAssertEqual(visited, addresses)
        }
    }

    func testPairingRejectionStopsImmediatelyAndPreservesTheError() async throws {
        let addresses = try candidates(3)
        var visited: [PhoneServiceEndpoint] = []
        do {
            try await DeviceTransport.connectDirect(to: addresses) { address in
                visited.append(address)
                throw DeviceTransportError.pairingRejected
            }
            XCTFail("Rejected pairing must stop the connection attempt.")
        } catch DeviceTransportError.pairingRejected {
            XCTAssertEqual(visited, [addresses[0]])
        }
    }

    func testSixAddressLimitRetainsTotalEligibleCount() async throws {
        let addresses = try candidates(9)
        var visited: [PhoneServiceEndpoint] = []
        do {
            try await DeviceTransport.connectDirect(to: addresses) { address in
                visited.append(address)
                throw DeviceTransportError.connectionFailed
            }
            XCTFail("No address accepted the connection.")
        } catch let problem as LocationConnectionUnavailable {
            XCTAssertTrue(problem.localizedDescription.contains("6 of 9"), problem.localizedDescription)
            XCTAssertEqual(visited, Array(addresses.prefix(6)))
        }
    }

    func testCancellationDuringAttemptPreventsAnotherAddressOrFailureSummary() async throws {
        let addresses = try candidates(3)
        let probe = Task { () throws -> [PhoneServiceEndpoint] in
            var visited: [PhoneServiceEndpoint] = []
            do {
                try await DeviceTransport.connectDirect(to: addresses) { address in
                    visited.append(address)
                    withUnsafeCurrentTask { $0?.cancel() }
                    throw DeviceTransportError.timedOut
                }
                XCTFail("Cancellation must propagate.")
            } catch is CancellationError {
                return visited
            }
            return visited
        }
        let visited = try await probe.value
        XCTAssertEqual(visited, [addresses[0]])
    }

    private func failedConnectionSummary(_ statuses: [Int32]) async throws -> String {
        let addresses = try candidates(statuses.count)
        var visited: [PhoneServiceEndpoint] = []
        defer { XCTAssertEqual(visited, addresses) }
        do {
            try await DeviceTransport.connectDirect(to: addresses) { candidate in
                let index = try XCTUnwrap(addresses.firstIndex(of: candidate))
                visited.append(candidate)
                try DeviceTransportError.check(statuses[index])
            }
            XCTFail("The injected failures should exhaust all candidates.")
            return ""
        } catch let failure as LocationConnectionUnavailable {
            return failure.localizedDescription.lowercased()
        }
    }

    func testStageSummariesIdentifyTheFailureWithoutExposingTheEndpoint() async throws {
        let cases: [(Int32, String)] = [(131, "connection refused"), (120, "local address"),
                                         (140, "handshake"), (180, "service discovery"), (210, "location channel")]
        for (status, stage) in cases {
            let text = try await failedConnectionSummary([status])
            let detail = text.replacingOccurrences(of: "local addresses tried", with: "")
            XCTAssertTrue(detail.contains(stage), text)
            XCTAssertTrue(text.contains("1 of 1"), text)
            XCTAssertFalse(text.contains("192.0.2"), text)
            XCTAssertFalse(text.contains("54000"), text)
        }
    }

    func testOpeningReportsFixedReasonsWithoutEndpointOrPairingAdvice() async throws {
        let expected = ["failed", "closed before reply", "reset before reply",
                        "could not send request", "access denied", "reply cut short",
                        "unreadable json", "timed out", "unexpected reply format", "other socket error"]
        for (index, reason) in expected.enumerated() {
            let code = Int32(140 + index)
            let text = try await failedConnectionSummary([code])
            XCTAssertTrue(text.contains("initial handshake · \(reason) (\(code))"), text)
            XCTAssertEqual(text.contains("connection timed out"), code == 147)
            XCTAssertFalse(text.contains("pairing"), text)
            XCTAssertFalse(text.contains("192.0.2"), text)
            XCTAssertFalse(text.contains("54000"), text)
        }
        let mixed = try await failedConnectionSummary([141, 148])
        XCTAssertTrue(mixed.contains("closed before reply (141)"), mixed)
        XCTAssertTrue(mixed.contains("unexpected reply format (148)"), mixed)
    }

    func testASeparateFailureSummaryNeverInheritsThePreviousStage() async throws {
        let mixed = try await failedConnectionSummary([131, 7])
        XCTAssertTrue(mixed.contains("some connection attempts timed out and the others failed"), mixed)
        XCTAssertTrue(mixed.contains("connection refused"), mixed)
        XCTAssertTrue(mixed.contains("2 of 2"), mixed)
        let fresh = try await failedConnectionSummary([4])
        XCTAssertTrue(fresh.contains("connection failed"), fresh)
        XCTAssertFalse(fresh.contains("connection refused"), fresh)
        XCTAssertFalse(fresh.contains("timed out"), fresh)
    }

    func testReportsBothFamiliesInOrderWithoutPrivateAddresses() async throws {
        let first = try candidates(1)[0]
        let bytes: [UInt8] = [0x20, 1, 0x0d, 0xb8, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0, 7]
        let v6 = try XCTUnwrap(PhoneServiceAddress(bytes: bytes))
        let second = PhoneServiceEndpoint(address: v6, port: first.port)
        do {
            try await DeviceTransport.connectDirect(to: [first, second]) { candidate in
                try DeviceTransportError.check(candidate == first ? 131 : 170)
            }
            XCTFail("Both addresses failed.")
        } catch let failure as LocationConnectionUnavailable {
            let text = failure.localizedDescription
            XCTAssertTrue(text.contains("IPv4 · Initial connection · connection refused (131)\nIPv6 · Secure session · failed (170)"))
            XCTAssertFalse(text.contains(v6.numericHost))
            XCTAssertFalse(text.contains(first.address.numericHost))
            XCTAssertFalse(text.contains(String(first.port)))
        }
    }

    func testStageFailuresRetryButSuccessAndTerminalErrorsStop() async throws {
        let addresses = try candidates(3)
        for terminal in [Int32(0), 10, 11] {
            var visited: [PhoneServiceEndpoint] = []
            do {
                try await DeviceTransport.connectDirect(to: addresses) { candidate in
                    visited.append(candidate)
                    try DeviceTransportError.check(candidate == addresses[0] ? 140 : terminal)
                }
                XCTAssertEqual(terminal, 0, "Terminal status was swallowed.")
            } catch DeviceTransportError.pairingRejected {
                XCTAssertEqual(terminal, 10)
            } catch DeviceTransportError.developerServiceUnavailable {
                XCTAssertEqual(terminal, 11)
            }
            XCTAssertEqual(visited, Array(addresses.prefix(2)))
        }
    }
}
