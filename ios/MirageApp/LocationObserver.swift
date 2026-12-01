import CoreLocation
import Combine
import MirageCore

@MainActor
final class LocationObserver: NSObject, ObservableObject, CLLocationManagerDelegate {
    @Published var status = "Location permission not requested"
    @Published var latest: CLLocation?
    @Published var lastReal: CLLocation?
    @Published var sampleInterval: TimeInterval?
    var onObservation: ((LocationObservation) -> Void)?
    var onRecordingUnavailable: (() -> Void)?
    var onOutputUnavailable: (() -> Void)?

    private let manager: CLLocationManager
    private let recoveryWindow: Duration
    private var recordingReal = false
    private var observingOutput = false
    private var singleRequest = false
    private var observingRecovery = false
    private var recoveryTimeout: Task<Void, Never>?
    private var continuous: Bool { observingOutput || recordingReal || observingRecovery }

    init(manager: CLLocationManager = CLLocationManager(), recoveryWindow: Duration = .seconds(45)) {
        self.manager = manager
        self.recoveryWindow = recoveryWindow
        super.init()
        manager.delegate = self
        manager.desiredAccuracy = kCLLocationAccuracyBest
    }

    var canContinueOutput: Bool {
        observingOutput && (manager.authorizationStatus == .authorizedAlways || manager.authorizationStatus == .authorizedWhenInUse)
    }

    func beginOutputObservation() {
        observingOutput = true
        configureDelivery()
    }

    func finishOutputObservation(awaitingEvidence: Bool) {
        observingOutput = false
        observingRecovery = awaitingEvidence
        recoveryTimeout?.cancel()
        recoveryTimeout = nil
        if awaitingEvidence {
            recoveryTimeout = Task { [weak self, recoveryWindow] in
                do { try await Task.sleep(for: recoveryWindow) } catch { return }
                guard let self, self.observingRecovery else { return }
                self.finishRecoveryObservation()
                self.status = "Still waiting for a fresh iPhone location. Tap Observe iPhone location to check again."
            }
        }
        configureDelivery()
    }

    func finishRecoveryObservation() {
        guard observingRecovery else { return }
        recoveryTimeout?.cancel()
        recoveryTimeout = nil
        observingRecovery = false
        configureDelivery()
    }

    func request() {
        singleRequest = !continuous
        configureDelivery()
    }

    func startRealRecording() {
        recordingReal = true
        configureDelivery()
    }

    func endRealRecording() {
        guard recordingReal else { return }
        recordingReal = false
        configureDelivery()
    }

    private func configureDelivery() {
        let active = continuous
        manager.allowsBackgroundLocationUpdates = active
        manager.showsBackgroundLocationIndicator = active
        manager.pausesLocationUpdatesAutomatically = !active
        guard active || singleRequest else { manager.stopUpdatingLocation(); return }
        switch manager.authorizationStatus {
        case .notDetermined: manager.requestWhenInUseAuthorization()
        case .authorizedAlways, .authorizedWhenInUse:
            status = "Waiting for a fresh location"
            if active { singleRequest = false; manager.startUpdatingLocation() }
            else { manager.requestLocation() }
        case .denied, .restricted:
            status = "Allow location access in iPhone Settings to record or verify locations"
            handleLostPermission()
        @unknown default: status = "Location permission unavailable"
        }
    }

    func locationManagerDidChangeAuthorization(_ manager: CLLocationManager) {
        if manager.authorizationStatus == .denied || manager.authorizationStatus == .restricted {
            status = "Location access was denied or removed"
            handleLostPermission()
        } else if manager.authorizationStatus != .notDetermined && (continuous || singleRequest) {
            configureDelivery()
        }
    }

    private func handleLostPermission() {
        let notifyRecording = recordingReal, notifyOutput = observingOutput
        recordingReal = false
        observingOutput = false
        observingRecovery = false
        singleRequest = false
        recoveryTimeout?.cancel()
        recoveryTimeout = nil
        manager.allowsBackgroundLocationUpdates = false
        manager.showsBackgroundLocationIndicator = false
        manager.stopUpdatingLocation()
        if notifyRecording { onRecordingUnavailable?() }
        if notifyOutput { onOutputUnavailable?() }
    }

    func locationManager(_ manager: CLLocationManager, didUpdateLocations locations: [CLLocation]) {
        singleRequest = false
        let now = Date()
        for fix in locations.sorted(by: { $0.timestamp < $1.timestamp }) {
            let point = Coordinate(lat: fix.coordinate.latitude, lng: fix.coordinate.longitude)
            let age = now.timeIntervalSince(fix.timestamp)
            guard point.isValid, fix.horizontalAccuracy.isFinite, fix.horizontalAccuracy >= 0,
                  (0...10).contains(age) else { continue }
            let source = fix.sourceInformation
            let observation = LocationObservation(coordinate: point, timestamp: fix.timestamp,
                isSimulatedBySoftware: source?.isSimulatedBySoftware, horizontalAccuracy: fix.horizontalAccuracy,
                isProducedByAccessory: source?.isProducedByAccessory)
            if latest == nil || fix.timestamp >= latest!.timestamp {
                if let latest, fix.timestamp > latest.timestamp { sampleInterval = fix.timestamp.timeIntervalSince(latest.timestamp) }
                latest = fix
                if observation.isPhoneLocation { lastReal = fix }
                if observation.isSimulatedBySoftware == true { status = "Observed software-simulated location" }
                else if observation.isProducedByAccessory == true { status = "Observed location from an external accessory" }
                else if observation.isPhoneLocation { status = "Observed iPhone location" }
                else { status = "Observed location with unknown source" }
            }
            onObservation?(observation)
        }
    }

    func locationManager(_ manager: CLLocationManager, didFailWithError error: Error) {
        singleRequest = false
        status = "Location observation unavailable. Check permission and GPS reception."
        if (error as? CLError)?.code == .denied { handleLostPermission() }
    }
}
