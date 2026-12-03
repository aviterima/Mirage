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

    func testPairingAndDeveloperServiceErrorsStopImmediatelyAndPreserveTheirReason() async throws {
        let addresses = try candidates(3)
        let errors: [DeviceTransportError] = [.pairingUnavailable, .invalidPairing, .pairingRejected, .developerServiceUnavailable]
        for terminal in errors {
            var visited: [PhoneServiceEndpoint] = []
            do {
                try await DeviceTransport.connectDirect(to: addresses) { address in
                    visited.append(address)
                    throw terminal
                }
                XCTFail("A pairing or developer service failure must stop the connection attempt.")
            } catch let problem as DeviceTransportError {
                XCTAssertEqual(problem.localizedDescription, terminal.localizedDescription)
            }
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
}
