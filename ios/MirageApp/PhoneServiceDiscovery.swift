import Darwin
import Foundation
import SwiftUI

extension ProofModel {
    func receiveUSBSetup(showResultIfAbsent: Bool = false) {
        // Keep the credentials for a live or unresolved session until its owner clears it.
        guard canEditDeviceSetup, !recoveryNeeded || !pairingImported else {
            if showResultIfAbsent { status = "Finish recovery of the previous output before changing device setup." }
            return
        }
        do {
            let imported = try PrivateFiles.consumeTransferredPairing()
            guard imported != .absent else {
                if showResultIfAbsent {
                    status = pairingImported ? "This iPhone already has a private pairing file." :
                        "No USB setup file has arrived. Run Prepare This iPhone on the Mac with this iPhone connected."
                }
                return
            }
            pairingImported = true
            setupChanged()
            switch imported {
            case .imported:
                setupNotice = "This iPhone’s setup file was received and stored privately."
            case .importedWithSharedCopy:
                setupNotice = "Setup was imported. Remove MirageSetup.mobiledevicepairing from Mirage’s shared Files folder."
            case .absent: break
            }
            status = setupNotice
        } catch let error as RemotePairingFileError {
            setupNotice = error.localizedDescription
            status = setupNotice
        } catch {
            setupNotice = "The transferred setup file could not be read. Unlock the iPhone and open Mirage again."
            status = setupNotice
        }
    }
}

/// A single user-requested DNS-SD browse. Only a port advertised on an address
/// assigned to this iPhone can be returned. The tunnel host is never discovered.
private final class PhoneServiceDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var localServices: [String: UInt16] = [:]
    private var expiration: DispatchWorkItem?
    private var finished: ((Result<UInt16, DiscoveryFailure>) -> Void)?

    enum DiscoveryFailure: LocalizedError {
        case denied, missing, ambiguous
        var errorDescription: String? {
            switch self {
            case .denied: return "Bonjour discovery failed. Check Mirage’s Local Network access in Settings, or enter the service port manually."
            case .missing: return "This iPhone did not advertise a Remote Pairing service. Check Wi-Fi and device setup, then try again or enter the service port."
            case .ambiguous: return "This iPhone advertised more than one Remote Pairing port. Use the port from device setup."
            }
        }
    }

    func start(completion: @escaping (Result<UInt16, DiscoveryFailure>) -> Void) {
        cancel()
        finished = completion
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        let timer = DispatchWorkItem { [weak self] in self?.finishSearch() }
        expiration = timer
        DispatchQueue.main.asyncAfter(deadline: .now() + 7, execute: timer)
    }

    func cancel() {
        finished = nil
        expiration?.cancel()
        expiration = nil
        browser.delegate = nil
        browser.stop()
        for service in resolving {
            service.delegate = nil
            service.stop()
        }
        resolving.removeAll()
        localServices.removeAll()
    }

    private func finishSearch() {
        guard let callback = finished else { return }
        let result: Result<UInt16, DiscoveryFailure>
        let ports = Set(localServices.values)
        if let port = ports.first {
            result = ports.count == 1 ? .success(port) : .failure(.ambiguous)
        } else {
            result = .failure(.missing)
        }
        cancel()
        callback(result)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard let callback = finished else { return }
        cancel()
        callback(.failure(.denied))
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        // Resolving a DNS-SD record is a local name-service operation. No
        // connections are made to the advertised devices.
        guard finished != nil, resolving.count < 64 else { return }
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 4)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        localServices.removeValue(forKey: service.name)
        for old in resolving where old.name == service.name {
            old.delegate = nil
            old.stop()
        }
        resolving.removeAll { $0.name == service.name }
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard finished != nil, resolving.contains(where: { $0 === service }), let port = UInt16(exactly: service.port), port > 0 else { return }
        let own = Self.ownInterfaceAddresses()
        let local = (service.addresses ?? []).contains { data in
            data.withUnsafeBytes { buffer in
                guard buffer.count >= MemoryLayout<sockaddr>.size,
                      let address = buffer.baseAddress?.assumingMemoryBound(to: sockaddr.self),
                      let key = Self.addressKey(address, available: buffer.count) else { return false }
                return own.contains(key)
            }
        }
        if local { localServices[service.name] = port }
        else { localServices.removeValue(forKey: service.name) }
    }

    private static func ownInterfaceAddresses() -> Set<Data> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result: Set<Data> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let record = entry.pointee
            cursor = record.ifa_next
            guard record.ifa_flags & UInt32(IFF_UP) != 0,
                  record.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let address = record.ifa_addr,
                  let key = addressKey(address, available: Int(address.pointee.sa_len)) else { continue }
            result.insert(key)
        }
        return result
    }

    private static func addressKey(_ address: UnsafePointer<sockaddr>, available: Int) -> Data? {
        switch Int32(address.pointee.sa_family) {
        case AF_INET where available >= MemoryLayout<sockaddr_in>.size:
            var ip = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in.self).sin_addr
            return withUnsafeBytes(of: &ip) { Data($0) }
        case AF_INET6 where available >= MemoryLayout<sockaddr_in6>.size:
            var ip = UnsafeRawPointer(address).loadUnaligned(as: sockaddr_in6.self).sin6_addr
            return withUnsafeBytes(of: &ip) { Data($0) }
        default: return nil
        }
    }
}

struct PhoneServiceDiscoveryButton: View {
    @ObservedObject var model: ProofModel
    @State private var search: PhoneServiceDiscovery?

    var body: some View {
        Button(search == nil ? "Find this iPhone’s service port" : "Looking for this iPhone…") {
            let lookup = PhoneServiceDiscovery()
            search = lookup
            lookup.start { result in
                search = nil
                guard model.canEditDeviceSetup else { return }
                switch result {
                case .success(let port):
                    model.port = String(port)
                    model.setupChanged()
                    model.setupNotice = "Found this iPhone’s Remote Pairing port (\(port))."
                case .failure(let error):
                    model.setupNotice = error.localizedDescription
                }
            }
        }
        .disabled(search != nil || !model.canEditDeviceSetup)
        .onDisappear {
            search?.cancel()
            search = nil
        }
    }
}
