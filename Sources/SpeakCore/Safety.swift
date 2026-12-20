import Foundation

/// Card and social security numbers never reach history: they are typed where you
/// said them, and history keeps only the last four digits.
public enum Sensitive {
    static let cardRegex = try! NSRegularExpression(pattern: "(?<![0-9])(?:[0-9][ -]?){12,18}[0-9](?![0-9])")
    static let ssnRegex = try! NSRegularExpression(pattern: "(?<![0-9])[0-9]{3}[ -][0-9]{2}[ -][0-9]{4}(?![0-9])")

    static func luhn(_ digits: [Int]) -> Bool {
        var sum = 0
        for (i, d) in digits.reversed().enumerated() {
            if i % 2 == 1 { let x = d * 2; sum += x > 9 ? x - 9 : x } else { sum += d }
        }
        return sum % 10 == 0
    }

    /// The text with card and SSN numbers masked (•••• 4242); unchanged when there are none.
    public static func maskForHistory(_ text: String) -> String {
        var out = text
        for (regex, isCard) in [(cardRegex, true), (ssnRegex, false)] {
            let ns = out as NSString
            let matches = regex.matches(in: out, range: NSRange(location: 0, length: ns.length)).reversed()
            for m in matches {
                let s = ns.substring(with: m.range)
                let digits = s.compactMap(\.wholeNumberValue)
                if isCard, !(13...19).contains(digits.count) || !luhn(digits) { continue }
                let last4 = digits.suffix(4).map(String.init).joined()
                out = (out as NSString).replacingCharacters(in: m.range, with: "•••• " + last4)
            }
        }
        return out
    }

    public static func containsSensitive(_ text: String) -> Bool { maskForHistory(text) != text }
}

/// Garbage guard: should a transcript be shown instead of typed? Three on-device
/// signals: how sure the recognizer was, how much Voice Lock removed as another
/// voice, and how little is left.
public enum GarbageGuard {
    public struct Verdict: Equatable, Sendable {
        public let hold: Bool
        public let reason: String
    }

    /// `confidence`: mean recognizer confidence of the kept words, 0...1 (nil: unknown).
    /// `kept` / `dropped`: word counts after and removed by Voice Lock.
    public static func judge(confidence: Double?, kept: Int, dropped: Int) -> Verdict {
        guard kept > 0 else { return .init(hold: false, reason: "nothing to type") }
        let total = kept + dropped
        // Mostly someone else, and only a few words of yours survived: probably not meant for typing.
        if dropped >= 4, Double(dropped) / Double(total) >= 0.7, kept <= 3 {
            return .init(hold: true, reason: "mostly another voice")
        }
        if let c = confidence {
            if c < 0.30, kept >= 2 { return .init(hold: true, reason: "sounded unclear") }
            if c < 0.45, dropped >= 2, Double(dropped) / Double(total) >= 0.4 {
                return .init(hold: true, reason: "unclear and mixed with another voice")
            }
        }
        return .init(hold: false, reason: "ok")
    }
}

/// A hands-free dictation you forgot about: no new words for a while.
public struct IdleWatch: Sendable {
    public var warnAfter: TimeInterval
    public var stopAfter: TimeInterval
    public private(set) var lastWords: TimeInterval
    public private(set) var warned = false

    public init(start: TimeInterval, warnAfter: TimeInterval = 120, stopAfter: TimeInterval = 150) {
        lastWords = start
        self.warnAfter = warnAfter
        self.stopAfter = stopAfter
    }

    public enum Action: Equatable, Sendable { case none, warn, stop }

    public mutating func heardWords(at t: TimeInterval) { lastWords = t; warned = false }

    public mutating func tick(at t: TimeInterval) -> Action {
        let idle = t - lastWords
        if idle >= stopAfter { return .stop }
        if idle >= warnAfter, !warned { warned = true; return .warn }
        return .none
    }
}
