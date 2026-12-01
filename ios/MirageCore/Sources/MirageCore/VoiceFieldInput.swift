import Foundation

func voiceWholeNumber(_ token: String, in range: ClosedRange<Int>) -> Int? {
    if !token.isEmpty, token.allSatisfy({ $0.isNumber && $0.isASCII }), let value = Int(token) {
        return range.contains(value) ? value : nil
    }
    let formatter = NumberFormatter()
    formatter.locale = Locale(identifier: "en_US")
    formatter.numberStyle = .spellOut
    let normalized = token.lowercased().replacingOccurrences(of: "-", with: " ")
    let hyphenated = normalized.replacingOccurrences(
        of: #"\b(twenty|thirty|forty|fifty|sixty|seventy|eighty|ninety) (one|two|three|four|five|six|seven|eight|nine)\b"#,
        with: "$1-$2", options: .regularExpression)
    guard let value = formatter.number(from: hyphenated)?.intValue, range.contains(value),
          let canonical = formatter.string(from: NSNumber(value: value)),
          canonical.replacingOccurrences(of: "-", with: " ") == normalized else { return nil }
    return value
}

/// A partial transcription is the recognizer's replacement for its previous
/// hypothesis. The caller passes the field value as it was when capture began.
public enum VoiceFieldInput: Sendable {
    case text, alias, quantity

    public func value(initial: String, hypothesis: String) -> String? {
        let words = hypothesis.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !words.isEmpty else { return nil }
        if self != .quantity {
            let prefix = initial.trimmingCharacters(in: .whitespacesAndNewlines)
            return prefix.isEmpty ? words : prefix + (self == .alias ? "\n" : " ") + words
        }
        let clean = words.lowercased().replacingOccurrences(of: #"\s+(?:miles per hour|mph|miles?|minutes?|seconds?)[.!]?$"#,
                                                           with: "", options: .regularExpression)
        if clean.range(of: #"^[0-9]{1,6}(\.[0-9]{1,4})?$"#, options: .regularExpression) != nil { return clean }
        let components = clean.components(separatedBy: " point ")
        guard let number = voiceWholeNumber(components[0], in: 0...999999) else { return nil }
        if components.count == 1 { return String(number) }
        let names = ["zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine"]
        guard components.count == 2 else { return nil }
        let tokens = components[1].split(separator: " ")
        let digits = tokens.compactMap { token -> String? in
            if let digit = names.firstIndex(of: String(token)) { return String(digit) }
            return token.allSatisfy { $0.isNumber && $0.isASCII } ? String(token) : nil
        }
        let fraction = digits.joined()
        guard digits.count == tokens.count, (1...4).contains(fraction.count) else { return nil }
        return String(number) + "." + fraction
    }
}
