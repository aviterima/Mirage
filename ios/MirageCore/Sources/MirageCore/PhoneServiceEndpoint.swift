import Foundation

/// A numeric address from either a DNS-SD record or the current interface list.
public struct PhoneServiceAddress: Hashable, Sendable {
    public let bytes: [UInt8]
    public let scope: UInt32

    public init?(bytes: [UInt8], scope: UInt32 = 0) {
        guard bytes.count == 4 || bytes.count == 16, bytes.contains(where: { $0 != 0 }) else { return nil }
        if bytes.count == 4 {
            guard bytes[0] > 0, bytes[0] != 127, bytes[0] < 224, scope == 0 else { return nil }
        } else {
            guard bytes[0] != 255, bytes != Array(repeating: 0, count: 15) + [1],
                  Array(bytes.prefix(12)) != Array(repeating: 0, count: 10) + [255, 255] else { return nil }
        }
        self.bytes = bytes
        self.scope = Self.linkLocal(bytes) ? scope : 0
    }

    public var isLinkLocalIPv6: Bool { Self.linkLocal(bytes) }

    fileprivate enum Family: CaseIterable, Hashable { case ipv4, ipv6, scopedIPv6 }
    fileprivate var family: Family {
        if bytes.count == 4 { return .ipv4 }
        return isLinkLocalIPv6 ? .scopedIPv6 : .ipv6
    }

    private static func linkLocal(_ bytes: [UInt8]) -> Bool {
        bytes.count == 16 && bytes[0] == 0xfe && bytes[1] & 0xc0 == 0x80
    }

    public var numericHost: String {
        if bytes.count == 4 { return bytes.map { String($0) }.joined(separator: ".") }
        return stride(from: 0, to: 16, by: 2).map {
            String((UInt16(bytes[$0]) << 8) | UInt16(bytes[$0 + 1]), radix: 16)
        }.joined(separator: ":")
    }
}

public struct PhoneServiceEndpoint: Hashable, Sendable {
    public let address: PhoneServiceAddress
    public let port: UInt16
    public init(address: PhoneServiceAddress, port: UInt16) {
        self.address = address
        self.port = port
    }

    public enum DiscoveryError: Error, LocalizedError {
        case missing, ambiguous
        public var errorDescription: String? {
            switch self {
            case .missing: return "No Remote Pairing service matched this iPhone’s active network addresses. Check Wi-Fi, Developer Mode and pairing."
            case .ambiguous: return "This iPhone advertised multiple Remote Pairing ports. Retry discovery or choose your configured tunnel."
            }
        }
    }

    /// Never substitute a nearby device or a guessed port. If an advertisement
    /// omits its link-local zone, exactly one local interface must match it.
    public static func select(advertised: [Self], interfaces: Set<PhoneServiceAddress>) throws -> [Self] {
        var local: Set<Self> = []
        for endpoint in advertised where endpoint.port > 0 {
            let address = endpoint.address
            let matches = interfaces.filter {
                $0.bytes == address.bytes && (!$0.isLinkLocalIPv6 || ($0.scope != 0 && (address.scope == 0 || $0.scope == address.scope)))
            }
            if matches.count == 1, let bound = matches.first {
                local.insert(Self(address: bound, port: endpoint.port))
            }
        }
        guard !local.isEmpty else { throw DiscoveryError.missing }
        guard Set(local.map(\.port)).count == 1 else { throw DiscoveryError.ambiguous }
        let byFamily = Dictionary(grouping: local, by: \.address.family)
        let groups = PhoneServiceAddress.Family.allCases.map { family in
            (byFamily[family] ?? []).sorted {
                let lhs = $0.address, rhs = $1.address
                if lhs.bytes != rhs.bytes { return lhs.bytes.lexicographicallyPrecedes(rhs.bytes) }
                return lhs.scope < rhs.scope
            }
        }
        // Give each family a first attempt before trying its remaining addresses.
        var candidates: [Self] = []
        for index in 0..<(groups.map(\.count).max() ?? 0) {
            for group in groups where index < group.count {
                candidates.append(group[index])
            }
        }
        return candidates
    }
}
