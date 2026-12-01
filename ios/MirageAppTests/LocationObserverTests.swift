import CoreLocation
import XCTest
@testable import Mirage

final class ObservedManager: CLLocationManager {
    var continuousStarts = 0
    var singleRequests = 0
    var stoppedUpdates = 0
    private var backgroundDelivery = false
    override var authorizationStatus: CLAuthorizationStatus { .authorizedWhenInUse }
    override var allowsBackgroundLocationUpdates: Bool {
        get { backgroundDelivery }
        set { backgroundDelivery = newValue }
    }
    override func startUpdatingLocation() { continuousStarts += 1 }
    override func requestLocation() { singleRequests += 1 }
    override func stopUpdatingLocation() { stoppedUpdates += 1 }
}

@MainActor
final class LocationObserverTests: XCTestCase {
    func testAuthorizationCallbackDoesNotStartLocationAndManualRequestIsSingle() {
        let manager = ObservedManager()
        let observer = LocationObserver(manager: manager)
        observer.locationManagerDidChangeAuthorization(manager)
        XCTAssertEqual(manager.continuousStarts, 0)
        XCTAssertEqual(manager.singleRequests, 0)
        observer.request()
        XCTAssertEqual(manager.singleRequests, 1)
        XCTAssertEqual(manager.continuousStarts, 0)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
    }

    func testClearKeepsExistingLocationDeliveryUntilConfirmed() {
        let manager = ObservedManager()
        let observer = LocationObserver(manager: manager)
        observer.beginOutputObservation()
        observer.finishOutputObservation(awaitingEvidence: true)
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        XCTAssertFalse(observer.canContinueOutput)
        XCTAssertEqual(manager.stoppedUpdates, 0)
        observer.finishRecoveryObservation()
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        XCTAssertEqual(manager.stoppedUpdates, 1)
    }

    func testFailedClearStopsLocationDeliveryAndTimeoutLeavesAnotherRecordingActive() async throws {
        let manager = ObservedManager()
        let observer = LocationObserver(manager: manager, recoveryWindow: .milliseconds(5))
        observer.beginOutputObservation()
        observer.finishOutputObservation(awaitingEvidence: false)
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
        observer.startRealRecording()
        observer.finishOutputObservation(awaitingEvidence: true)
        try await Task.sleep(for: .milliseconds(100))
        XCTAssertTrue(manager.allowsBackgroundLocationUpdates)
        observer.endRealRecording()
        XCTAssertFalse(manager.allowsBackgroundLocationUpdates)
    }
}
