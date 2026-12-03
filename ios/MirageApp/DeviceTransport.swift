import Foundation
import MirageCore

#if MIRAGE_DEVICE_BRIDGE
import MirageDeviceBridge
#endif

/// A Remote Pairing developer-service transport. The ordinary simulator target builds
/// without the native library and rejects every device operation explicitly.
final class DeviceTransport: LocationOutput, @unchecked Sendable {
    let capabilities = LocationOutputCapabilities(
        name: "iPhone Remote Pairing developer services (experimental)", mode: .device
    )

    static var isAvailable: Bool {
        #if MIRAGE_DEVICE_BRIDGE
        true
        #else
        false
        #endif
    }

    private let pairingRecordURL: URL
    private struct Endpoint: Sendable {
        let host: String
        let port: UInt16
        let localScope: UInt32?
    }
    private let tunnel: Endpoint?
    private let queue = DispatchQueue(label: "com.mirage.device-requests", qos: .userInitiated)

    #if MIRAGE_DEVICE_BRIDGE
    // Accessed only on queue. The Rust worker, not this queue, owns all idevice
    // handles and guarantees their OS-thread affinity.
    private var nativeHandle: OpaquePointer?
    #endif

    init(pairingRecordURL: URL, host: String, port: UInt16) {
        self.pairingRecordURL = pairingRecordURL
        self.tunnel = Endpoint(host: host, port: port, localScope: nil)
    }

    init(directPairingRecordURL: URL) {
        self.pairingRecordURL = directPairingRecordURL
        self.tunnel = nil
    }

    func connect() async throws {
        #if MIRAGE_DEVICE_BRIDGE
        if let tunnel {
            try await establish(tunnel)
            return
        }
        do {
            let candidates = try await PhoneServiceDiscovery.resolve()
            try await Self.connectDirect(to: candidates) { candidate in
                let endpoint = Endpoint(host: candidate.address.numericHost, port: candidate.port, localScope: candidate.address.scope)
                try await self.establish(endpoint)
            }
        } catch is CancellationError {
            throw CancellationError()
        } catch {
            throw LocationConnectionUnavailable(error.localizedDescription)
        }
        #else
        throw DeviceTransportError.notBuilt
        #endif
    }

    static func connectDirect(to candidates: [PhoneServiceEndpoint],
                              using attempt: (PhoneServiceEndpoint) async throws -> Void) async throws {
        guard !candidates.isEmpty else { throw PhoneServiceEndpoint.DiscoveryError.missing }
        // The selector orders one address from each family first. Limit the number
        // of serial native attempts when an interface has many temporary addresses.
        let addresses = candidates.prefix(6)
        var timeouts = 0
        for candidate in addresses {
            try Task.checkCancellation()
            do {
                try await attempt(candidate)
                return
            } catch DeviceTransportError.timedOut {
                timeouts += 1
            } catch DeviceTransportError.connectionFailed {
                continue
            }
        }
        try Task.checkCancellation()
        let reason: String
        switch timeouts {
        case 0: reason = "The developer service connection failed."
        case addresses.count: reason = "The developer service connection timed out."
        default: reason = "Some connection attempts timed out and the others failed."
        }
        throw LocationConnectionUnavailable("Mirage found this iPhone on the local network. \(reason) Local addresses tried: \(addresses.count) of \(candidates.count). Standalone output is unavailable.")
    }

    #if MIRAGE_DEVICE_BRIDGE
    private func establish(_ endpoint: Endpoint) async throws {
        try await perform {
            guard self.pairingRecordURL.isFileURL, endpoint.port > 0 else {
                throw DeviceTransportError.invalidSetup
            }
            if self.nativeHandle == nil { self.nativeHandle = mirage_device_create() }
            guard let handle = self.nativeHandle else { throw DeviceTransportError.workerUnavailable }
            let file: FileHandle
            do { file = try FileHandle(forReadingFrom: self.pairingRecordURL) }
            catch { throw DeviceTransportError.pairingUnavailable }
            defer { try? file.close() }
            var pairing: Data
            do { pairing = try file.read(upToCount: 1_048_577) ?? Data() }
            catch { throw DeviceTransportError.pairingUnavailable }
            defer { pairing.resetBytes(in: pairing.startIndex..<pairing.endIndex) }
            guard !pairing.isEmpty, pairing.count <= 1_048_576 else {
                throw DeviceTransportError.invalidPairing
            }
            try PrivateFiles.validateRemotePairing(pairing)
            let status = endpoint.host.withCString { hostPointer in
                pairing.withUnsafeBytes { bytes -> Int32 in
                    let pointer = bytes.bindMemory(to: UInt8.self).baseAddress
                    if let scope = endpoint.localScope {
                        return mirage_device_connect_local(handle, hostPointer, endpoint.port, scope, pointer, bytes.count)
                    }
                    return mirage_device_connect(handle, hostPointer, endpoint.port, pointer, bytes.count)
                }
            }
            try DeviceTransportError.check(status)
        }
    }
    #endif

    func send(_ coordinate: Coordinate) async throws {
        try await perform {
            #if MIRAGE_DEVICE_BRIDGE
            guard let handle = self.nativeHandle else { throw DeviceTransportError.notConnected }
            try DeviceTransportError.check(mirage_device_set(handle, coordinate.lat, coordinate.lng))
            #else
            throw DeviceTransportError.notBuilt
            #endif
        }
    }

    func clear() async throws {
        #if MIRAGE_DEVICE_BRIDGE
        do { try await clearNative() }
        catch DeviceTransportError.notConnected where tunnel == nil {
            // The previous direct socket dropped. Rediscover this iPhone and
            // authenticate again before issuing clear, without sending a position.
            try await connect()
            try await clearNative()
        }
        #else
        throw DeviceTransportError.notBuilt
        #endif
    }

    #if MIRAGE_DEVICE_BRIDGE
    private func clearNative() async throws {
        try await perform {
            guard let handle = self.nativeHandle else { throw DeviceTransportError.notConnected }
            try DeviceTransportError.check(mirage_device_clear(handle))
        }
    }
    #endif

    private func perform(_ operation: @escaping @Sendable () throws -> Void) async throws {
        // Cancellation does not abandon a command already submitted to a device.
        // LocationSession owns stale-result handling and must still await clear.
        try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, Error>) in
            queue.async {
                do { try operation(); continuation.resume() }
                catch { continuation.resume(throwing: error) }
            }
        }
    }

    deinit {
        #if MIRAGE_DEVICE_BRIDGE
        if let nativeHandle {
            // No caller remains when deinit runs. Keep shutdown off the UI thread.
            let owned = NativeHandleForShutdown(nativeHandle)
            queue.async { mirage_device_destroy(owned.raw) }
        }
        #endif
    }
}

#if MIRAGE_DEVICE_BRIDGE
private final class NativeHandleForShutdown: @unchecked Sendable {
    let raw: OpaquePointer
    init(_ raw: OpaquePointer) { self.raw = raw }
}
#endif

enum DeviceTransportError: LocalizedError {
    case notBuilt, invalidSetup, pairingUnavailable, invalidPairing, notConnected
    case connectionFailed, writeFailed, clearFailed, timedOut, alreadyConnected, workerUnavailable
    case pairingRejected, developerServiceUnavailable

    var errorDescription: String? {
        switch self {
        case .notBuilt:
            "This build does not include device output. Build the pinned device bridge and the Device configuration on a Mac."
        case .invalidSetup:
            "Device setup is invalid. Use the Remote Pairing service's numeric tunnel IP address and port, and a local Remote Pairing file."
        case .pairingUnavailable:
            "The Remote Pairing file could not be read. Unlock the phone and import its Remote Pairing file again."
        case .invalidPairing:
            "The Remote Pairing file is invalid or exceeds 1 MiB. Import the file prepared for this iPhone; classic lockdown records are unsupported."
        case .notConnected:
            "Developer services are disconnected. Connect before sending a location; recovery may still be needed."
        case .connectionFailed:
            "Remote Pairing could not connect. Check the Remote Pairing endpoint and loopback tunnel, then verify Developer Mode and the prepared cryptex developer image."
        case .writeFailed:
            "Mirage could not confirm a reply to the location command. Use Stop to recover."
        case .clearFailed:
            "Mirage could not confirm a reply to Stop. Reconnect, tap Stop again, then check the iPhone location."
        case .timedOut:
            "Developer services timed out. Output may remain simulated; restore the tunnel and retry Stop."
        case .alreadyConnected:
            "This transport is already connected. Stop before replacing the device connection."
        case .workerUnavailable:
            "The native device worker is unavailable. Restart the app and use Stop to attempt recovery."
        case .pairingRejected:
            "Remote Pairing verification was rejected. Import the Remote Pairing file trusted by this iPhone. Mirage verifies existing pairing and does not start PIN pairing."
        case .developerServiceUnavailable:
            "The Remote Pairing tunnel connected, but the location developer service is unavailable. Prepare the matching cryptex developer image and check Developer Mode before retrying."
        }
    }

    static func check(_ status: Int32) throws {
        switch status {
        case 0: return
        case 1: throw invalidSetup
        case 2: throw invalidPairing
        case 3: throw notConnected
        case 4: throw connectionFailed
        case 5: throw writeFailed
        case 6: throw clearFailed
        case 7: throw timedOut
        case 8: throw alreadyConnected
        case 10: throw pairingRejected
        case 11: throw developerServiceUnavailable
        default: throw workerUnavailable
        }
    }
}
