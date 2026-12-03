import Foundation
import XCTest
@testable import MirageCore

final class PhoneServiceEndpointTests: XCTestCase {
    private let v4 = PhoneServiceAddress(bytes: [192, 0, 2, 1])!
    private let v6 = [UInt8]([0xfe, 0x80] + Array(repeating: 0, count: 13) + [1])

    func testNearbyAnnouncementsCannotSupplyDestinationOrPort() throws {
        let neighbor = PhoneServiceAddress(bytes: [192, 0, 2, 2])!
        let local = PhoneServiceEndpoint(address: v4, port: 54000)
        let other = PhoneServiceEndpoint(address: neighbor, port: 12345)
        XCTAssertEqual(try PhoneServiceEndpoint.select(advertised: [other, local], interfaces: [v4]), [local])
        XCTAssertThrowsError(try PhoneServiceEndpoint.select(advertised: [other], interfaces: [v4]))
        XCTAssertThrowsError(try PhoneServiceEndpoint.select(advertised: [local], interfaces: []))
    }

    func testConflictingLocalPortsAreRejected() {
        XCTAssertThrowsError(try PhoneServiceEndpoint.select(advertised: [
            .init(address: v4, port: 100), .init(address: v4, port: 200)
        ], interfaces: [v4]))
    }

    func testScopeMustBeLocalAndUnambiguous() throws {
        let announced = PhoneServiceAddress(bytes: v6)!
        let wifi = PhoneServiceAddress(bytes: v6, scope: 4)!
        let other = PhoneServiceAddress(bytes: v6, scope: 9)!
        let endpoint = PhoneServiceEndpoint(address: announced, port: 12345)
        XCTAssertEqual(try PhoneServiceEndpoint.select(advertised: [endpoint], interfaces: [wifi])[0].address.scope, 4)
        XCTAssertThrowsError(try PhoneServiceEndpoint.select(advertised: [endpoint], interfaces: [wifi, other]))
        XCTAssertThrowsError(try PhoneServiceEndpoint.select(advertised: [.init(address: other, port: 12345)], interfaces: [wifi]))
        XCTAssertEqual(try PhoneServiceEndpoint.select(advertised: [.init(address: wifi, port: 12345)], interfaces: [wifi, other])[0].address, wifi)
    }

    func testDeterministicFamilySelectionAndAddressValidation() throws {
        let global = PhoneServiceAddress(bytes: [0x20, 1] + Array(repeating: 0, count: 13) + [5])!
        let endpoints = [global, v4].map { PhoneServiceEndpoint(address: $0, port: 55555) }
        let selected = try PhoneServiceEndpoint.select(advertised: endpoints, interfaces: [v4, global])
        XCTAssertEqual(selected.map(\.address), [v4, global])
        XCTAssertEqual(selected[0].address.numericHost, "192.0.2.1")
        XCTAssertNil(PhoneServiceAddress(bytes: [224, 0, 1, 1]))
        XCTAssertNil(PhoneServiceAddress(bytes: [127, 0, 0, 1]))
        XCTAssertNil(PhoneServiceAddress(bytes: Array(repeating: 0, count: 16)))
        XCTAssertNil(PhoneServiceAddress(bytes: Array(repeating: 0, count: 10) + [255,255,192,0,2,1]))
    }

    func testSameFamilyFallbacksAreRetainedOnceAndMustBelongToPhone() throws {
        let second = PhoneServiceAddress(bytes: [192, 0, 2, 7])!
        let neighbor = PhoneServiceAddress(bytes: [192, 0, 2, 8])!
        let advertisements = [second, neighbor, v4, second, v4].map {
            PhoneServiceEndpoint(address: $0, port: 54000)
        }
        let selected = try PhoneServiceEndpoint.select(advertised: advertisements, interfaces: [second, v4])
        XCTAssertEqual(selected.map(\.address), [v4, second])
    }

    func testFallbacksRotateAcrossFamiliesAndPreserveLinkLocalZones() throws {
        let secondIPv4 = PhoneServiceAddress(bytes: [192, 0, 2, 2])!
        let thirdIPv4 = PhoneServiceAddress(bytes: [192, 0, 2, 3])!
        let global = PhoneServiceAddress(bytes: [0x20, 1] + Array(repeating: 0, count: 13) + [1])!
        let firstZone = PhoneServiceAddress(bytes: v6, scope: 4)!
        let secondZone = PhoneServiceAddress(bytes: v6, scope: 9)!
        let addresses = [thirdIPv4, secondZone, global, secondIPv4, firstZone, v4]
        let advertisements = addresses.map { PhoneServiceEndpoint(address: $0, port: 54000) }
        let selected = try PhoneServiceEndpoint.select(advertised: advertisements, interfaces: Set(addresses))
        XCTAssertEqual(selected.map(\.address), [v4, global, firstZone, secondIPv4, secondZone, thirdIPv4])
    }

    func testFreshDiscoveryFailureDoesNotInventARecoveryButOldEffectIsKept() async {
        struct Unavailable: LocationOutput {
            let capabilities = LocationOutputCapabilities(name: "Fixture", mode: .device)
            func connect() async throws { throw LocationConnectionUnavailable("No local advertisement") }
            func send(_ coordinate: Coordinate) async throws { XCTFail() }
            func clear() async throws { XCTFail() }
        }
        let clean = await LocationOutputSession(output: Unavailable()).connect()
        XCTAssertEqual(clean.state, .disconnected)
        XCTAssertFalse(clean.recoveryNeeded)
        let old = await LocationOutputSession(output: Unavailable(), recoveryNeeded: true).connect()
        XCTAssertEqual(old.state, .recoveryNeeded)
        XCTAssertTrue(old.recoveryNeeded)
    }
}
