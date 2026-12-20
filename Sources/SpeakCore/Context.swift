import Foundation

/// How dictated text is shaped for the app it lands in.
public enum WritingStyle: String, Codable, Sendable, CaseIterable {
    case standard   // full sentences and punctuation (mail, docs, notes)
    case casual     // chat apps: lowercase starts, no closing period
    case code       // editors and terminals: identifiers from the screen are matched

    public static let defaultsByBundle: [String: WritingStyle] = [
        "com.apple.MobileSMS": .casual, "com.tinyspeck.slackmacgap": .casual, "com.hnc.Discord": .casual,
        "net.whatsapp.WhatsApp": .casual, "ru.keepcoder.Telegram": .casual, "org.whispersystems.signal-desktop": .casual,
        "com.facebook.archon": .casual, "com.microsoft.teams2": .casual,
        "com.apple.Terminal": .code, "com.googlecode.iterm2": .code, "com.mitchellh.ghostty": .code,
        "dev.warp.Warp-Stable": .code, "net.kovidgoyal.kitty": .code, "org.alacritty": .code,
        "com.microsoft.VSCode": .code, "com.todesktop.230313mzl4w4u92": .code, "com.apple.dt.Xcode": .code,
        "dev.zed.Zed": .code, "com.sublimetext.4": .code, "com.exafunction.windsurf": .code,
        "com.jetbrains.intellij": .code, "com.jetbrains.pycharm": .code, "com.jetbrains.WebStorm": .code,
    ]

    public static func resolve(bundleID: String?, overrides: [String: WritingStyle]) -> WritingStyle {
        guard let id = bundleID else { return .standard }
        return overrides[id] ?? defaultsByBundle[id] ?? .standard
    }

    public func apply(_ text: String) -> String {
        switch self {
        case .standard, .code: return text
        case .casual: return Self.casualize(text)
        }
    }

    static let chatWords: Set<String> = [
        "sounds", "cool", "nice", "lol", "hey", "hi", "hello", "haha", "omg", "perfect", "awesome", "agreed", "totally",
        "definitely", "honestly", "btw", "love", "happy", "sorry", "omw", "thx", "ty", "np", "yep", "yup", "nope", "nah",
        "can't", "don't", "won't", "didn't", "isn't", "it's", "that's", "let's", "we're", "you're", "they're", "i'm",
        "lmk", "wanna", "gonna", "gotta", "hmm", "ah", "wow", "damn", "great", "good", "morning", "night", "same",
    ]

    /// Lowercase everyday sentence starts ("Sounds good" -> "sounds good"; names keep
    /// their capital) and drop a single closing period. Questions keep their "?".
    static func casualize(_ text: String) -> String {
        var out = ""
        var atStart = true
        var word = ""
        func flushWord() {
            guard !word.isEmpty else { return }
            if atStart {
                let lower = word.lowercased()
                let isI = word == "I" || word.hasPrefix("I'") || word.hasPrefix("I’")
                if !isI, PauseRepair.common.contains(lower) || chatWords.contains(lower), word.dropFirst().allSatisfy({ !$0.isUppercase }) {
                    word = lower
                }
                atStart = false
            }
            out += word
            word = ""
        }
        for ch in text {
            if ch.isLetter || ch == "'" || ch == "’" { word.append(ch); continue }
            flushWord()
            out.append(ch)
            if ".!?\n".contains(ch) { atStart = true }
        }
        flushWord()
        if out.hasSuffix("."), !out.hasSuffix(".."), out.filter({ $0 == "." }).count >= 1 {
            out.removeLast()
        }
        return out
    }
}

/// On-screen awareness without screenshots: mines the text already in the focused
/// field / window (read through Accessibility) for names, jargon and code
/// identifiers, which then bias recognition. Nothing leaves the Mac.
public enum ContextHarvester {
    static let tokenRegex = try! NSRegularExpression(pattern: "[@#]?[A-Za-z][A-Za-z0-9_'’.\\-]*[A-Za-z0-9]")

    public static func isIdentifier(_ t: String) -> Bool {
        if t.contains("_") { return true }
        let chars = Array(t)
        for i in 1..<max(1, chars.count) where chars[i].isUppercase && chars[i - 1].isLowercase { return true }
        return false
    }

    /// Distinctive terms, most frequent first.
    public static func terms(from text: String, limit: Int = 60) -> [String] {
        guard !text.isEmpty else { return [] }
        let ns = text as NSString
        var counts: [String: Int] = [:]
        var order: [String] = []
        var prevEndsSentence = true
        tokenRegex.enumerateMatches(in: text, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            var t = ns.substring(with: m.range)
            while let l = t.last, ".-'’".contains(l) { t.removeLast() }
            let afterIdx = m.range.location + m.range.length
            let sentenceStart = prevEndsSentence
            // Did this token end a sentence?
            let tail = afterIdx < ns.length ? ns.substring(with: NSRange(location: afterIdx, length: 1)) : "."
            prevEndsSentence = ".!?\n".contains(tail) || ns.substring(with: m.range).hasSuffix(".")
            guard t.count >= 2, t.count <= 32 else { return }
            let lower = t.lowercased()
            let distinctive: Bool
            if t.hasPrefix("@") || t.hasPrefix("#") { distinctive = t.count > 2 }
            else if isIdentifier(t) { distinctive = true }
            else if t.contains(where: \.isNumber) && t.contains(where: \.isLetter) { distinctive = true }
            else if t.count <= 6, t.count >= 2, t.allSatisfy({ $0.isUppercase || $0.isNumber }) { distinctive = true }
            else if let f = t.first, f.isUppercase { distinctive = !sentenceStart && !PauseRepair.common.contains(lower) && !Self.stop.contains(lower) }
            else { distinctive = false }
            guard distinctive else { return }
            if counts[t] == nil { order.append(t) }
            counts[t, default: 0] += 1
        }
        let rank = Dictionary(uniqueKeysWithValues: order.enumerated().map { ($1, $0) })
        return order.sorted { (counts[$0]!, -rank[$0]!) > (counts[$1]!, -rank[$1]!) }.prefix(limit).map { $0 }
    }

    static let stop: Set<String> = ["i", "i'm", "i've", "i'll", "i'd", "ok", "okay", "the", "a", "an", "mr", "mrs", "ms", "dr"]
}

/// In code-aware apps, spoken "get user name" becomes `getUserName` when that
/// identifier is on screen (camelCase, PascalCase and snake_case).
public enum IdentifierMatcher {
    public static func parts(_ id: String) -> [String] {
        var out: [String] = []
        var cur = ""
        let chars = Array(id)
        for (i, c) in chars.enumerated() {
            if c == "_" || c == "-" { if !cur.isEmpty { out.append(cur) }; cur = ""; continue }
            if i > 0, c.isUppercase, chars[i - 1].isLowercase || chars[i - 1].isNumber { out.append(cur); cur = "" }
            else if i > 0, c.isNumber != chars[i - 1].isNumber, !cur.isEmpty { out.append(cur); cur = "" }
            cur.append(c)
        }
        if !cur.isEmpty { out.append(cur) }
        return out.map { $0.lowercased() }
    }

    public static func apply(_ text: String, identifiers: [String]) -> String {
        var out = text
        // Only identifiers whose every part was said: keeps thousands of project names cheap.
        let said = text.lowercased().filter { $0.isLetter || $0.isNumber }   // "username" holds "user" and "name"
        var seen = Set<String>()
        let candidates = identifiers.filter { ContextHarvester.isIdentifier($0) && $0.count >= 5 && seen.insert($0).inserted }
            .map { ($0, parts($0)) }
            .filter { $0.1.count >= 2 && $0.1.count <= 5 && $0.1.allSatisfy { said.contains($0) } }
            .sorted { $0.1.count > $1.1.count }
        for (id, p) in candidates {
            let pattern = "(?i)(?<![\\p{L}\\p{N}_])" + p.map(NSRegularExpression.escapedPattern(for:)).joined(separator: "[\\s_-]*") + "(?![\\p{L}\\p{N}_])"
            out = out.replacingRegex(pattern, with: NSRegularExpression.escapedTemplate(for: id))
        }
        return out
    }
}

/// Learns from the user's corrections. After Speak types something, the user
/// may fix a misheard word in place; comparing what we typed with what the field
/// now holds reveals the right spelling, which is added to the vocabulary.
public enum EditLearner {
    public struct Correction: Equatable, Sendable {
        public let from: String
        public let to: String
    }

    static func words(_ s: String) -> [String] {
        s.split(whereSeparator: { $0.isWhitespace }).map {
            String($0).trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"“”()[]{}"))
        }.filter { !$0.isEmpty }
    }

    /// `inserted`: what Speak typed. `current`: the field text around that spot now
    /// (may include extra words on either side).
    public static func corrections(inserted: String, current: String) -> [Correction] {
        let a = words(inserted), b = words(current)
        guard a.count >= 1, b.count >= 1, a.count <= 400, b.count <= 600 else { return [] }
        // LCS table on exact words.
        let n = a.count, m = b.count
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = a[i] == b[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        let common = dp[0][0]
        // Mostly unchanged, otherwise this was a rewrite, not a fix.
        guard Double(common) / Double(n) >= 0.6 || (n <= 3 && common >= n - 1) else { return [] }
        var out: [Correction] = []
        var i = 0, j = 0
        var gapA: [String] = [], gapB: [String] = []
        var anchoredLeft = false
        func closeGap(anchoredRight: Bool) {
            defer { gapA = []; gapB = [] }
            guard !gapA.isEmpty, !gapB.isEmpty else { return }
            // Inside the inserted text on both sides, or a single-word swap at an edge.
            guard (anchoredLeft && anchoredRight) || (gapB.count == 1 && gapA.count <= 2) else { return }
            guard (1...3).contains(gapB.count), gapA.count <= 4 else { return }
            let to = gapB.joined(separator: " "), from = gapA.joined(separator: " ")
            guard to.count >= 2, to.count <= 40, to.contains(where: \.isLetter) else { return }
            if gapB.count == 1, gapA.count == 1, PauseRepair.common.contains(to.lowercased()) { return }
            // A phrase ("Jay Sun", "New York") is learned only if it holds a name or an uncommon word.
            if gapB.count > 1, !gapB.contains(where: { w in
                (w.first?.isUppercase == true && w != "I") || !PauseRepair.common.contains(w.lowercased())
            }) { return }
            if from.lowercased() == to.lowercased() && to == to.lowercased() { return }
            out.append(Correction(from: from, to: to))
        }
        while i < n && j < m {
            if a[i] == b[j], dp[i][j] == dp[i + 1][j + 1] + 1 {
                closeGap(anchoredRight: true)
                anchoredLeft = true
                i += 1; j += 1
            } else if dp[i + 1][j] >= dp[i][j + 1] {
                gapA.append(a[i]); i += 1
            } else {
                if anchoredLeft || !gapA.isEmpty { gapB.append(b[j]) }   // skip leading context words
                j += 1
            }
        }
        while i < n { gapA.append(a[i]); i += 1 }
        if !gapA.isEmpty, gapB.isEmpty, j < m { gapB.append(b[j]) }   // last word fixed, followed by context
        closeGap(anchoredRight: false)
        return out.count <= 3 ? out : []
    }
}

/// Splicing a speculative grammar result into the final transcript.
public enum Splice {
    static func key(_ w: Substring) -> String {
        w.lowercased().trimmingCharacters(in: CharacterSet.alphanumerics.inverted)
    }

    /// If `full` begins with the words of `prefix` (case/punctuation-insensitive),
    /// returns the remaining words of `full` (original spelling); else nil.
    public static func tail(of full: String, after prefix: String) -> String? {
        let p = prefix.split(whereSeparator: \.isWhitespace).map(key).filter { !$0.isEmpty }
        let f = full.split(whereSeparator: \.isWhitespace)
        guard !p.isEmpty else { return nil }
        var fi = 0, pi = 0
        while pi < p.count {
            guard fi < f.count else { return nil }
            let k = key(f[fi])
            if k.isEmpty { fi += 1; continue }
            guard k == p[pi] else { return nil }
            fi += 1; pi += 1
        }
        return f[fi...].joined(separator: " ")
    }

    /// Splits text into everything before its last sentence, and the last sentence.
    public static func splitLastSentence(_ s: String) -> (head: String, last: String) {
        let chars = Array(s)
        var idx = chars.count - 1
        // ignore a terminator at the very end
        while idx >= 0, ".!?".contains(chars[idx]) || chars[idx].isWhitespace { idx -= 1 }
        while idx >= 0 {
            if ".!?".contains(chars[idx]), idx + 1 < chars.count, chars[idx + 1].isWhitespace {
                let head = String(chars[...idx]).trimmingCharacters(in: .whitespaces)
                let last = String(chars[(idx + 1)...]).trimmingCharacters(in: .whitespaces)
                return (head, last)
            }
            idx -= 1
        }
        return ("", s.trimmingCharacters(in: .whitespaces))
    }

    /// Drop the last `n` (unstable) words of live text.
    public static func dropLastWords(_ s: String, _ n: Int) -> String {
        let w = s.split(whereSeparator: \.isWhitespace)
        return w.count > n ? w.dropLast(n).joined(separator: " ") : ""
    }

    public static func wordCount(_ s: String) -> Int { s.split(whereSeparator: \.isWhitespace).count }
}
