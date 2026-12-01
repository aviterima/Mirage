import Darwin
import Foundation
import SwiftUI
import MirageCore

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

/// A DNS-SD browse scoped to the Remote Pairing service type. Resolved remote
/// records never cause a TCP connection. Selection intersects them with the
/// interfaces present on this iPhone at the end of the browse.
final class PhoneServiceDiscovery: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private var resolving: [NetService] = []
    private var records: [String: [PhoneServiceEndpoint]] = [:]
    private var expiration: DispatchWorkItem?
    private var finished: ((Result<[PhoneServiceEndpoint], Error>) -> Void)?

    enum Failure: LocalizedError {
        case denied
        var errorDescription: String? { "Bonjour discovery failed. Check Mirage’s Local Network access in Settings." }
    }

    @MainActor static func resolve() async throws -> [PhoneServiceEndpoint] {
        let lookup = PhoneServiceDiscovery()
        defer { lookup.cancel() }
        let endpoints: [PhoneServiceEndpoint] = try await withCheckedThrowingContinuation { continuation in
            lookup.start { continuation.resume(with: $0) }
        }
        try Task.checkCancellation()
        return endpoints
    }

    func start(completion: @escaping (Result<[PhoneServiceEndpoint], Error>) -> Void) {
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
        records.removeAll()
    }

    private func finishSearch() {
        guard let callback = finished else { return }
        let result = Result {
            try PhoneServiceEndpoint.select(advertised: records.values.flatMap { $0 }, interfaces: Self.interfaces())
        }
        cancel()
        callback(result)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        guard let callback = finished else { return }
        cancel()
        callback(.failure(Failure.denied))
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard finished != nil, resolving.count < 64 else { return }
        resolving.append(service)
        service.delegate = self
        service.resolve(withTimeout: 4)
    }

    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        records.removeValue(forKey: service.name)
        for old in resolving where old.name == service.name {
            old.delegate = nil
            old.stop()
        }
        resolving.removeAll { $0.name == service.name }
    }

    func netServiceDidResolveAddress(_ service: NetService) {
        guard finished != nil, resolving.contains(where: { $0 === service }),
              let port = UInt16(exactly: service.port), port > 0 else { return }
        records[service.name] = (service.addresses ?? []).compactMap { bytes in
            bytes.withUnsafeBytes { buffer -> PhoneServiceEndpoint? in
                guard let raw = buffer.baseAddress,
                      let address = Self.parse(raw, count: buffer.count) else { return nil }
                return PhoneServiceEndpoint(address: address, port: port)
            }
        }
    }

    private static func interfaces() -> Set<PhoneServiceAddress> {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { return [] }
        defer { freeifaddrs(first) }
        var result: Set<PhoneServiceAddress> = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            let item = entry.pointee
            cursor = item.ifa_next
            guard item.ifa_flags & UInt32(IFF_UP) != 0,
                  item.ifa_flags & UInt32(IFF_LOOPBACK) == 0,
                  let raw = item.ifa_addr,
                  let address = parse(UnsafeRawPointer(raw), count: Int(raw.pointee.sa_len),
                                      interface: if_nametoindex(item.ifa_name)) else { continue }
            result.insert(address)
        }
        return result
    }

    private static func parse(_ raw: UnsafeRawPointer, count: Int, interface: UInt32 = 0) -> PhoneServiceAddress? {
        guard count >= MemoryLayout<sockaddr>.size else { return nil }
        let header = raw.loadUnaligned(as: sockaddr.self)
        guard Int(header.sa_len) <= count else { return nil }
        switch Int32(header.sa_family) {
        case AF_INET where Int(header.sa_len) >= MemoryLayout<sockaddr_in>.size:
            var ip = raw.loadUnaligned(as: sockaddr_in.self).sin_addr
            return withUnsafeBytes(of: &ip) { PhoneServiceAddress(bytes: Array($0)) }
        case AF_INET6 where Int(header.sa_len) >= MemoryLayout<sockaddr_in6>.size:
            var socket = raw.loadUnaligned(as: sockaddr_in6.self)
            var bytes = withUnsafeBytes(of: &socket.sin6_addr) { Array($0) }
            var scope = socket.sin6_scope_id
            if bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80 {
                // Darwin may embed the interface index in the second 16-bit word.
                let embedded = UInt32(bytes[2]) << 8 | UInt32(bytes[3])
                let zones = Set([scope, interface, embedded].filter { $0 != 0 })
                guard zones.count <= 1 else { return nil }
                scope = zones.first ?? 0
                bytes[2] = 0
                bytes[3] = 0
            }
            return PhoneServiceAddress(bytes: bytes, scope: scope)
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
                case .success(let endpoints):
                    guard let port = endpoints.first?.port else { return }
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
