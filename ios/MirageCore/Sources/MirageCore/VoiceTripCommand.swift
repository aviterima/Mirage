import Foundation

public struct VoiceJourneyStop: Equatable, Sendable {
    public let name: String
    public let mode: TravelMode
    public var minutes: Int?
}

/// Addresses are literal user input. The planner resolves them only after review.
public enum TripVoiceCommand: Equatable, Sendable {
    case addPlace(String), addSaved(String), removeStop(Int), moveStop(from: Int, to: Int)
    case reverse, stay(minutes: Int), extend(minutes: Int), pause, resume, stop, status
    case leave, scale(Int), undo, help, saveAs(String), journey([VoiceJourneyStop])

    public var review: String {
        switch self {
        case .leave: return "Leave this stop"
        case .scale(let factor): return "Set playback to \(factor)×"
        case .undo: return "Undo last itinerary edit"
        case .help: return "Show possible instructions"
        case .saveAs(let name): return "Save a copy of this plan as “\(name)”"
        case .journey(let stops):
            let legs = stops.map { stop in
                let dwell = stop.minutes.map { ", stay \($0) min" } ?? ""
                return "\(stop.mode.rawValue.capitalized) to \(stop.name)\(dwell)"
            }
            return "Append to trip: " + legs.joined(separator: " → ")
        case .addPlace(let name): return "Search places for “\(name)”"
        case .addSaved(let name): return "Add saved place “\(name)”"
        case .removeStop(let number): return "Remove stop \(number)"
        case .moveStop(let from, let to): return "Move stop \(from) to position \(to)"
        case .reverse: return "Reverse stops"
        case .stay(let minutes): return "Set stay to \(minutes) min"
        case .extend(let minutes): return "Extend stay by \(minutes) min"
        case .pause: return "Pause playback"
        case .resume: return "Resume playback"
        case .stop: return "Stop playback"
        case .status: return "Check trip status"
        }
    }

    public static func parse(_ transcript: String) -> Self? {
        var text = transcript.split(whereSeparator: { $0.isWhitespace }).joined(separator: " ")
            .trimmingCharacters(in: CharacterSet(charactersIn: ".!?"))
        for prefix in ["hello mirage ", "please "] where text.lowercased().hasPrefix(prefix) {
            text = String(text.dropFirst(prefix.count))
        }
        guard !text.isEmpty, text.count <= 240 else { return nil }
        switch text.lowercased() {
        case "pause here", "hold here", "pause", "pause trip", "pause playback", "pause simulation": return .pause
        case "continue", "continue driving", "resume", "resume trip", "resume playback", "continue trip": return .resume
        case "end simulation", "return to my real location", "return to real location", "stop", "stop trip", "stop playback", "stop simulation": return .stop
        case "what happens next", "what is next", "what's next", "what’s next", "what are you doing",
             "tell me what happens next", "status", "trip status", "where am i": return .status
        case "reverse", "reverse stops", "reverse route", "swap start and destination": return .reverse
        case "leave now", "skip ahead", "end this stay": return .leave
        case "undo", "undo last change": return .undo
        case "help", "what can i say": return .help
        default: break
        }
        func captures(_ pattern: String) -> [String]? {
            guard let expression = try? NSRegularExpression(pattern: "^(?:" + pattern + ")$", options: .caseInsensitive),
                  let match = expression.firstMatch(in: text, range: NSRange(text.startIndex..., in: text)) else { return nil }
            return (1..<match.numberOfRanges).compactMap { Range(match.range(at: $0), in: text).map { String(text[$0]) } }
        }
        func count(_ token: String, limit: Int) -> Int? {
            let value: Int?
            if token.allSatisfy({ $0.isASCII && $0.isNumber }) {
                value = Int(token)
            } else {
                // Match an entire spelled-out number; NumberFormatter.number(from:)
                // also accepts partial inputs, which could change the wrong stop.
                let formatter = NumberFormatter()
                formatter.locale = Locale(identifier: "en_US")
                formatter.numberStyle = .spellOut
                let words = token.lowercased().replacingOccurrences(of: "-", with: " ")
                guard let candidate = formatter.number(from: token)?.intValue, (1...limit).contains(candidate),
                      let spelled = formatter.string(from: NSNumber(value: candidate)),
                      spelled.replacingOccurrences(of: "-", with: " ") == words else { return nil }
                value = candidate
            }
            return value.flatMap { (1...limit).contains($0) ? $0 : nil }
        }
        if let v = captures("(?:fast[- ]forward|speed up)(?: to)? (.+?)(?: times|x)?"), let n = count(v[0], limit: 100) { return .scale(n) }
        if let v = captures("(?:stay(?: for)?|set stay to) (.+?) hours?"), let n = count(v[0], limit: 24) { return .stay(minutes: 60 * n) }
        if let v = captures("move stop (.+?) to (?:stop |position )?(.+)"),
           let a = count(v[0], limit: 100), let b = count(v[1], limit: 100), a != b { return .moveStop(from: a, to: b) }
        if let v = captures("(?:remove|delete) stop (.+)"), let n = count(v[0], limit: 100) { return .removeStop(n) }
        if let v = captures("(?:stay(?: for)?|set stay to) (.+?) (?:minutes?|mins?)"), let n = count(v[0], limit: 1440) { return .stay(minutes: n) }
        if let v = captures("extend(?: (?:the )?stay)?(?: by)? (.+?) (?:minutes?|mins?)"), let n = count(v[0], limit: 1440) { return .extend(minutes: n) }
        if let v = captures("add saved(?: place)? (.+)"), v[0].count <= 160 { return .addSaved(v[0]) }
        if let v = captures("(?:add place|search for|search|add stop) (.+)"), v[0].count <= 160 { return .addPlace(v[0]) }
        if let v = captures("save(?: (?:itinerary|trip|route|plan))? as (.+)"), v[0].utf16.count <= 160 { return .saveAs(v[0]) }

        // Split the bounded Android journey grammar only after matching commands
        // whose argument may itself be a literal place name.
        let sequence = text.replacingOccurrences(of: #"^(?:after this[, ]+|next )"#, with: "",
                                                 options: [.regularExpression, .caseInsensitive])
        let pieces = sequence.replacingOccurrences(of: #"\s+(?:and )?then\s+|\s*;\s*"#, with: "\n",
                                                   options: [.regularExpression, .caseInsensitive]).components(separatedBy: "\n")
        let verbs: [(String, TravelMode)] = [("drive to ", .drive), ("go to ", .drive), ("take me to ", .drive),
            ("walk to ", .walk), ("cycle to ", .bike), ("bike to ", .bike), ("fly to ", .fly), ("take transit to ", .transit)]
        var stops: [VoiceJourneyStop] = []
        for piece in pieces {
            if piece.lowercased().hasPrefix("stay ") {
                guard pieces.count > 1, let last = stops.last, last.minutes == nil,
                      case .stay(let minutes) = parse(piece) else { return nil }
                stops[stops.count - 1].minutes = minutes
            } else {
                guard let (verb, mode) = verbs.first(where: { piece.lowercased().hasPrefix($0.0) }) else { return nil }
                let name = String(piece.dropFirst(verb.count))
                guard !name.isEmpty, name.utf16.count <= 160 else { return nil }
                stops.append(VoiceJourneyStop(name: name, mode: mode))
            }
        }
        return stops.isEmpty ? nil : .journey(stops)
    }
}
