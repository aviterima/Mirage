import Foundation
import Darwin
import AppKit

// This is the only client message. CI compares the whole frame with the unmodified
// opening::start from the pinned iPhone bridge. No PIN/identity/location follows.
let firstMessage = #"{"message":{"plain":{"_0":{"request":{"_0":{"handshake":{"_0":{"hostOptions":{"attemptPairVerify":true},"wireProtocolVersion":19}}}}}}},"originatedBy":"host","sequenceNumber":0}"#
let magic = Array("RPPairing".utf8)
func framed(_ body: [UInt8]) -> [UInt8] {
    precondition(body.count <= 65535)
    return magic + [UInt8(body.count >> 8), UInt8(body.count & 255)] + body
}
let opening = framed(Array(firstMessage.utf8))

enum ResultCode: Int, Error {
    case answered = 100, malformedHeader = 101, protocolError = 102
    case noAddress = 110, noService = 111, ambiguous = 112, browseFailed = 113
    case unavailable = 130, refused = 131, denied = 132, unreachable = 135
    case waiting = 137, closed = 141, reset = 142, writeFailed = 143, accessDenied = 144
    case shortReply = 145, decoding = 146, timeout = 147, unexpected = 148, io = 149

    var explanation: String {
        switch self {
        case .answered: return "The phone answered the Mac's opening request."
        case .malformedHeader: return "The reply had a different header."
        case .protocolError: return "The opening reply contained an error."
        case .noAddress: return "Check the iPhone Wi-Fi IPv4 address and use the same local network."
        case .noService: return "No Remote Pairing service matched that iPhone Wi-Fi address."
        case .ambiguous: return "Multiple matching services were found. No request was sent."
        case .browseFailed: return "Bonjour could not check for the phone's service."
        case .unavailable, .refused, .denied, .unreachable, .waiting: return "The Mac could not open the connection."
        case .closed: return "The connection closed before a reply."
        case .reset: return "The connection reset or aborted before a reply."
        case .writeFailed: return "The opening request could not be written."
        case .accessDenied: return "Access was denied during the request."
        case .shortReply: return "Only part of a reply arrived."
        case .decoding: return "The reply could not be decoded."
        case .timeout: return "The opening exchange timed out."
        case .unexpected: return "The reply had an unexpected format."
        case .io: return "A socket error interrupted the check."
        }
    }
}

// Host-order IPv4 values. Only allow private unicast on an attached interface.
func parseIP(_ text: String) -> UInt32? {
    let octets = text.split(separator: ".", omittingEmptySubsequences: false)
    guard octets.count == 4 else { return nil }
    var value: UInt32 = 0
    for octet in octets {
        guard let byte = UInt8(octet), String(byte) == String(octet) else { return nil }
        value = (value << 8) | UInt32(byte)
    }
    return value
}
struct LAN {
    let ip: UInt32
    let mask: UInt32
    func contains(_ addr: UInt32) -> Bool {
        let privateAddress = addr >> 24 == 10 || addr >> 20 == 0xac1 || addr >> 16 == 0xc0a8
        return privateAddress && mask != 0 && (addr & mask) == (ip & mask) &&
            (addr & ~mask) != 0 && (addr | mask) != UInt32.max
    }
}
func isPhoneCandidate(_ addr: UInt32, on interfaces: [LAN]) -> Bool {
    !interfaces.contains { $0.ip == addr } && interfaces.contains { $0.contains(addr) }
}
func attached() -> [LAN] {
    var first: UnsafeMutablePointer<ifaddrs>?
    guard getifaddrs(&first) == 0, let start = first else { return [] }
    defer { freeifaddrs(start) }
    var found = [LAN]()
    var cursor: UnsafeMutablePointer<ifaddrs>? = start
    while let pointer = cursor {
        let row = pointer.pointee
        cursor = row.ifa_next
        guard let ip = row.ifa_addr, ip.pointee.sa_family == sa_family_t(AF_INET),
              let mask = row.ifa_netmask, let name = row.ifa_name, String(cString: name).hasPrefix("en"),
              row.ifa_flags & UInt32(IFF_UP) != 0, row.ifa_flags & UInt32(IFF_POINTOPOINT) == 0 else { continue }
        let local = UnsafeRawPointer(ip).loadUnaligned(as: sockaddr_in.self)
        let netmask = UnsafeRawPointer(mask).loadUnaligned(as: sockaddr_in.self)
        found.append(LAN(ip: UInt32(bigEndian: local.sin_addr.s_addr),
                         mask: UInt32(bigEndian: netmask.sin_addr.s_addr)))
    }
    return found
}

func selectPort(_ matches: [Int], overflow: Bool) throws -> UInt16 {
    guard !overflow, matches.count <= 1 else { throw ResultCode.ambiguous }
    guard let first = matches.first, let port = UInt16(exactly: first), port > 0 else { throw ResultCode.noService }
    return port
}

// Bonjour is scoped to one type. Resolve announcements, never connect to any
// other address, never guess a port, and never retain names or raw replies.
final class Lookup: NSObject, NetServiceBrowserDelegate, NetServiceDelegate {
    private let browser = NetServiceBrowser()
    private let address: UInt32
    private var entries: [String: NetService] = [:]
    private var matches: [String: Int] = [:]
    private var failed = false
    private var overflow = false
    init(_ addr: UInt32) { address = addr; super.init() }
    func run() throws -> UInt16 {
        browser.delegate = self
        browser.searchForServices(ofType: "_remotepairing._tcp.", inDomain: "local.")
        defer {
            browser.delegate = nil
            browser.stop()
            for item in entries.values { item.delegate = nil; item.stop() }
        }
        let end = ProcessInfo.processInfo.systemUptime + 8
        while !failed && ProcessInfo.processInfo.systemUptime < end {
            RunLoop.current.run(until: Date(timeIntervalSinceNow: 0.1))
        }
        if failed { throw ResultCode.browseFailed }
        return try selectPort(Array(matches.values), overflow: overflow)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didNotSearch errorDict: [String: NSNumber]) {
        failed = true
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didFind service: NetService, moreComing: Bool) {
        guard entries[service.name] == nil else { return }
        guard entries.count < 32 else { overflow = true; return }
        entries[service.name] = service
        service.delegate = self
        service.resolve(withTimeout: 4)
    }
    func netServiceBrowser(_ browser: NetServiceBrowser, didRemove service: NetService, moreComing: Bool) {
        entries[service.name]?.delegate = nil
        entries.removeValue(forKey: service.name)?.stop()
        matches.removeValue(forKey: service.name)
    }
    func netServiceDidResolveAddress(_ service: NetService) {
        guard entries[service.name] === service else { return }
        matches.removeValue(forKey: service.name)
        for data in service.addresses ?? [] where data.count >= MemoryLayout<sockaddr_in>.size {
            let a = data.withUnsafeBytes { $0.loadUnaligned(as: sockaddr_in.self) }
            if a.sin_family == sa_family_t(AF_INET), UInt32(bigEndian: a.sin_addr.s_addr) == address,
               Int(UInt16(bigEndian: a.sin_port)) == service.port {
                matches[service.name] = service.port
            }
        }
    }
}

func now() -> Double { ProcessInfo.processInfo.systemUptime }
func waitFor(_ fd: Int32, _ event: Int16, _ until: Double, _ timeout: ResultCode) throws {
    var item = pollfd(fd: fd, events: event, revents: 0)
    while true {
        let ms = Int32(((until - now()) * 1000).rounded(.up))
        guard ms > 0 else { throw timeout }
        let count = Darwin.poll(&item, 1, ms)
        if count > 0 { return }
        if count == 0 { throw timeout }
        if errno != EINTR { throw ResultCode.io }
    }
}
func prepare(_ fd: Int32) throws {
    let flags = fcntl(fd, F_GETFL)
    var yes: Int32 = 1
    guard flags >= 0, fcntl(fd, F_SETFL, flags | O_NONBLOCK) == 0,
          setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &yes, socklen_t(MemoryLayout.size(ofValue: yes))) == 0
    else { throw ResultCode.unavailable }
}
func socketFailure(_ number: Int32, started: Bool, writing: Bool = false) -> ResultCode {
    if number == EACCES || number == EPERM { return .accessDenied }
    if number == ETIMEDOUT { return .timeout }
    if started { return .shortReply }
    if number == ECONNRESET || number == ECONNABORTED { return .reset }
    return writing ? .writeFailed : .io
}
func writeAll(_ fd: Int32, _ bytes: [UInt8], _ until: Double) throws {
    try bytes.withUnsafeBytes { raw in
        var offset = 0
        while offset < bytes.count {
            try waitFor(fd, Int16(POLLOUT), until, .timeout)
            let n = Darwin.send(fd, raw.baseAddress!.advanced(by: offset), bytes.count-offset, 0)
            if n > 0 { offset += n; continue }
            if n == 0 { throw ResultCode.writeFailed }
            let code = errno
            if code != EAGAIN && code != EINTR { throw socketFailure(code, started: false, writing: true) }
        }
    }
}
func readExact(_ fd: Int32, count: Int, started: Bool, until: Double) throws -> [UInt8] {
    var bytes = [UInt8](repeating: 0, count: count)
    try bytes.withUnsafeMutableBytes { (raw: UnsafeMutableRawBufferPointer) in
        var offset = 0
        while offset < count {
            try waitFor(fd, Int16(POLLIN), until, .timeout)
            let n = Darwin.recv(fd, raw.baseAddress!.advanced(by: offset), count-offset, 0)
            if n > 0 { offset += n; continue }
            let partial = started || offset > 0
            if n == 0 { throw partial ? ResultCode.shortReply : ResultCode.closed }
            let code = errno
            if code != EAGAIN && code != EINTR { throw socketFailure(code, started: partial) }
        }
    }
    return bytes
}
typealias Object = [String: Any]
func element(_ value: Any?, _ keys: String...) -> Any? {
    keys.reduce(value) { ($0 as? Object)?[$1] }
}
func exchange(_ fd: Int32, _ until: Double) throws -> ResultCode {
    try writeAll(fd, opening, until)
    let header = try readExact(fd, count: 11, started: false, until: until)
    guard Array(header.prefix(9)) == magic else { return .malformedHeader }
    let count = Int(header[9]) * 256 + Int(header[10])
    let body = try readExact(fd, count: count, started: true, until: until)
    guard let payload = try? JSONSerialization.jsonObject(with: Data(body), options: [.fragmentsAllowed])
    else { return .decoding }
    let envelope = element(payload, "message", "plain", "_0") ?? payload
    if element(envelope, "response", "_1", "error") != nil ||
        element(envelope, "response", "_1", "handshake", "_0", "error") != nil {
        return .protocolError
    }
    guard element(envelope, "response", "_1", "handshake", "_0") is Object else { return .unexpected }
    return .answered
}
func compare(_ target: UInt32, port: UInt16) throws -> ResultCode {
    guard isPhoneCandidate(target, on: attached()) else { throw ResultCode.noAddress }
    let fd = Darwin.socket(AF_INET, SOCK_STREAM, 0)
    guard fd >= 0 else { throw ResultCode.unavailable }
    defer { Darwin.close(fd) }
    try prepare(fd)
    var dest = sockaddr_in()
    dest.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
    dest.sin_family = sa_family_t(AF_INET)
    dest.sin_addr.s_addr = target.bigEndian
    dest.sin_port = port.bigEndian
    let until = now()+10
    let rc = withUnsafePointer(to: &dest) { ptr in
        ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
            Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
        }
    }
    if rc < 0 {
        var error = errno
        if error == EINPROGRESS {
            try waitFor(fd, Int16(POLLOUT), until, .waiting)
            var len = socklen_t(MemoryLayout<Int32>.size)
            guard getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &len) == 0 else { throw ResultCode.unavailable }
        }
        switch error {
        case 0: break
        case ECONNREFUSED: throw ResultCode.refused
        case EACCES, EPERM: throw ResultCode.denied
        case ENETUNREACH, EHOSTUNREACH: throw ResultCode.unreachable
        case ETIMEDOUT: throw ResultCode.waiting
        default: throw ResultCode.unavailable
        }
    }
    return try exchange(fd, until)
}

func isWirelessPhone(_ json: Data) -> Bool {
    guard let root = try? JSONSerialization.jsonObject(with: json),
          let conn = element(root, "result", "connectionProperties") as? Object,
          conn["pairingState"] as? String == "paired",
          let transport = conn["transportType"] as? String,
          ["localNetwork", "wireless", "network"].contains(transport)
    else { return false }
    return true
}

@MainActor func requestAddress() -> UInt32? {
    let application = NSApplication.shared
    application.setActivationPolicy(.accessory)
    application.activate(ignoringOtherApps: true)
    let dialog = NSAlert()
    dialog.messageText = "Check this iPhone’s Wi-Fi connection"
    dialog.informativeText = "On the iPhone, open Settings → Wi-Fi. Tap ⓘ beside the connected network.\n\nUnder IPv4 Address, find the row labeled IP Address. Enter that number here.\n\nThe check runs locally. This check doesn’t change your phone or location."
    let field = NSTextField(frame: NSRect(x: 0, y: 0, width: 340, height: 26))
    field.placeholderString = "iPhone IP Address"
    dialog.accessoryView = field
    dialog.addButton(withTitle: "Check")
    dialog.addButton(withTitle: "Cancel")
    dialog.window.initialFirstResponder = field
    while dialog.runModal() == .alertFirstButtonReturn {
        let text = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        if let value = parseIP(text), isPhoneCandidate(value, on: attached()) { return value }
        dialog.messageText = "Check the address and Wi-Fi"
        dialog.informativeText = "Use the IP Address shown under IPv4 Address on this iPhone. The Mac and iPhone must be on the same private Wi-Fi network. No request has been sent."
        field.selectText(nil)
    }
    return nil
}
@MainActor func live(_ path: String) {
    guard let details = try? Data(contentsOf: URL(fileURLWithPath: path)), isWirelessPhone(details) else {
        print("MAC 1010 — Xcode did not confirm a paired Wi-Fi connection. Unplug USB and check Wi-Fi.")
        return
    }
    guard let target = requestAddress() else { print("Check cancelled."); return }
    print("Matching the phone’s advertised service. This takes about 8 seconds.")
    let outcome: ResultCode
    do {
        let port = try Lookup(target).run()
        outcome = try compare(target, port: port)
    } catch let code as ResultCode { outcome = code }
    catch { outcome = .io }
    print("MAC \(outcome.rawValue) — \(outcome.explanation)")
    print("Only share the MAC number. You can close this window.")
}
#if SELF_TEST
func check(_ condition: Bool, _ label: String) {
    if !condition { fatalError("Test failed: \(label)") }
    print("PASS \(label)")
}
func fixture(_ reply: [UInt8], _ expected: ResultCode, _ label: String, hold: Bool = false) throws {
    var sockets: [Int32] = [-1,-1]
    guard socketpair(AF_UNIX, SOCK_STREAM, 0, &sockets) == 0 else { throw ResultCode.io }
    let a = sockets[0], b = sockets[1]
    defer { Darwin.close(a); Darwin.close(b) }
    try prepare(a)
    try prepare(b)
    try writeAll(b, reply, now()+1)
    if !hold { _ = Darwin.shutdown(b, SHUT_WR) }
    let status: ResultCode
    do { status = try exchange(a, now() + (hold ? 0.10 : 1.0)) }
    catch let code as ResultCode { status = code }
    let sent = try readExact(b, count: opening.count, started: false, until: now()+1)
    var one: UInt8 = 0
    let noMore = Darwin.recv(b, &one, 1, 0) == -1 && errno == EAGAIN
    check(status == expected && sent == opening && noMore, label)
}
func test(_ path: String) throws {
    let canonical = try String(contentsOfFile: path, encoding: .utf8).trimmingCharacters(in: .newlines)
    check(opening.count == 188 && firstMessage == canonical, "exact pinned frame")
    check(parseIP("192.168.1.2") == 0xc0a80102, "IP byte order")
    for bad in ["123", "192.168.1.256", "192.168.1.002", "192.168.1.2:7", "localhost", "", "10.0.0.-1"] {
        check(parseIP(bad) == nil, "invalid input excluded")
    }
    let local = [LAN(ip: 0xc0a80101, mask: 0xffffff00)]
    for bad: UInt32 in [0xc0a80100, 0xc0a801ff, 0xc0a80101, 0xc0a80201, 0x7f000001, 0x08080808] {
        check(!isPhoneCandidate(bad, on: local), "non-phone address excluded")
    }
    check(isPhoneCandidate(0xc0a80102, on: local), "same LAN")
    let port = try selectPort([12345], overflow: false)
    check(port == 12345, "single service")
    for ports in [[0],[-1],[65536],[],[1,2],[1,1]] {
        check((try? selectPort(ports, overflow: false)) == nil, "refuse invalid or ambiguous service")
    }
    check((try? selectPort([1], overflow: true)) == nil, "bounded discovery")
    for mode in ["localNetwork", "wireless", "network", "wired", ""] {
        let json = try JSONSerialization.data(withJSONObject: ["result":["connectionProperties":["pairingState":"paired","transportType":mode]]])
        check(isWirelessPhone(json) == (mode != "" && mode != "wired"), "transport selection")
    }
    check(!isWirelessPhone(Data("{}".utf8)), "missing device information")
    let good = #"{"message":{"plain":{"_0":{"response":{"_1":{"handshake":{"_0":{}}}}}}}}"#
    let failure = #"{"response":{"_1":{"error":{"detail":"do not print"}}}}"#
    try fixture(framed(Array(good.utf8)), .answered, "opening reply and no follow-up")
    try fixture(framed(Array(failure.utf8)), .protocolError, "error hidden")
    try fixture([], .closed, "empty reply")
    try fixture([0x52], .shortReply, "partial header")
    try fixture(Array(framed([1,2]).dropLast()), .shortReply, "partial payload")
    try fixture(framed([1]), .decoding, "non-JSON")
    try fixture(framed([123,125]), .unexpected, "missing handshake")
    try fixture(Array(repeating: 0, count: 11), .malformedHeader, "unexpected header")
    try fixture([], .timeout, "bounded read", hold: true)
    check(socketFailure(ECONNRESET, started: false) == .reset, "reset before reply")
    check(socketFailure(ECONNABORTED, started: false) == .reset, "abort before reply")
    check(socketFailure(ECONNRESET, started: true) == .shortReply, "reset during reply")
}
try test(CommandLine.arguments[1])
#else
// Top-level execution starts on the main thread. Keep the modal prompt and
// Bonjour delegate on that thread even under the Swift 5 language mode.
if CommandLine.arguments.count == 2 {
    MainActor.assumeIsolated { live(CommandLine.arguments[1]) }
}
#endif
