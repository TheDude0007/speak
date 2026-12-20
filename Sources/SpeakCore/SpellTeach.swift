import Foundation

/// Spell to teach: "my name is Garchar, spelled G A R C H A R" types
/// "my name is Garchar" and teaches Speak the word.
public enum SpellTeach {
    public struct Result: Equatable, Sendable {
        public let text: String
        public let learned: [String]
    }

    static let natoWords: [String: Character] = [
        "alpha": "a", "alfa": "a", "bravo": "b", "charlie": "c", "delta": "d", "echo": "e", "foxtrot": "f",
        "golf": "g", "hotel": "h", "india": "i", "juliet": "j", "juliett": "j", "kilo": "k", "lima": "l",
        "mike": "m", "november": "n", "oscar": "o", "papa": "p", "quebec": "q", "romeo": "r", "sierra": "s",
        "tango": "t", "uniform": "u", "victor": "v", "whiskey": "w", "xray": "x", "x-ray": "x", "yankee": "y", "zulu": "z",
    ]
    /// How recognizers write single spoken letters.
    static let letterWords: [String: Character] = [
        "a": "a", "b": "b", "bee": "b", "c": "c", "see": "c", "sea": "c", "d": "d", "dee": "d", "e": "e",
        "f": "f", "ef": "f", "g": "g", "gee": "g", "h": "h", "aitch": "h", "i": "i", "eye": "i", "j": "j", "jay": "j",
        "k": "k", "kay": "k", "l": "l", "el": "l", "m": "m", "em": "m", "n": "n", "en": "n", "o": "o", "oh": "o",
        "p": "p", "pee": "p", "q": "q", "cue": "q", "queue": "q", "r": "r", "are": "r", "ar": "r", "s": "s", "ess": "s",
        "t": "t", "tee": "t", "tea": "t", "u": "u", "you": "u", "v": "v", "vee": "v", "w": "w", "x": "x", "ex": "x",
        "y": "y", "why": "y", "z": "z", "zee": "z", "zed": "z",
    ]
    static let cue = try! NSRegularExpression(pattern: "(?i)[,;:]?\\s*\\b(?:that's |that is |it's |it is )?spelled\\s+")

    static func letter(_ raw: Substring) -> Character? {
        let w = raw.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"“”()"))
        if let c = natoWords[w] { return c }
        if w.count == 1, let c = w.first, c.isLetter || c.isNumber { return c }
        return letterWords[w]
    }

    enum Style { case single, nato, spoken }

    static func style(of t: Substring) -> Style? {
        let w = t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?\"“”()"))
        if w.count == 1, w.first!.isLetter || w.first!.isNumber { return .single }
        if natoWords[w] != nil { return .nato }
        if letterWords[w] != nil { return .spoken }
        return nil
    }

    /// Reads the letters after "spelled". Returns the word and how many tokens were used.
    /// The first letter sets the style (single letters, NATO, or spoken letter names) and
    /// only that style is read, so "G A R you know" stops at "you".
    static func readLetters(_ tokens: [Substring]) -> (word: String, used: Int)? {
        guard let first = tokens.first else { return nil }
        // "G-A-R-C-H-A-R" or "GARCHAR" written as one token by the recognizer.
        let parts = first.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?")).split(separator: "-")
        if parts.count >= 2, parts.allSatisfy({ $0.count == 1 && $0.first!.isLetter }) {
            return (parts.map { $0.lowercased() }.joined(), 1)
        }
        let bare = first.trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
        if bare.count >= 3, bare.allSatisfy({ $0.isUppercase && $0.isLetter }) { return (bare.lowercased(), 1) }

        var word = ""
        var used = 0
        var mode: Style?
        var doubleNext = false
        for t in tokens {
            let lower = t.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ".,;:!?"))
            if lower == "double" { doubleNext = true; used += 1; continue }
            guard let st = style(of: t), let c = letter(t) else { break }
            if let mode, st != mode, !(mode == .spoken && st == .single) { break }
            if mode == nil { mode = st }
            word.append(c)
            if doubleNext { word.append(c); doubleNext = false }
            used += 1
            if t.last.map({ ".!?,".contains($0) }) == true { break }
        }
        if doubleNext { used -= 1 }
        return word.count >= 2 ? (word, used) : nil
    }

    static func letters(_ s: String) -> String { s.lowercased().filter(\.isLetter) }

    static func distance(_ a: String, _ b: String) -> Int {
        let a = Array(a), b = Array(b)
        if a.isEmpty { return b.count }
        if b.isEmpty { return a.count }
        var prev = Array(0...b.count)
        for i in 1...a.count {
            var cur = [i] + [Int](repeating: 0, count: b.count)
            for j in 1...b.count {
                cur[j] = min(prev[j] + 1, cur[j - 1] + 1, prev[j - 1] + (a[i - 1] == b[j - 1] ? 0 : 1))
            }
            prev = cur
        }
        return prev[b.count]
    }

    public static func apply(_ text: String) -> Result {
        let ns = text as NSString
        guard let m = cue.firstMatch(in: text, range: NSRange(location: 0, length: ns.length)) else {
            return .init(text: text, learned: [])
        }
        let before = ns.substring(to: m.range.location)
        let after = ns.substring(from: m.range.location + m.range.length)
        let afterTokens = after.split(separator: " ", omittingEmptySubsequences: true)
        guard let (spelledLower, used) = readLetters(afterTokens) else { return .init(text: text, learned: []) }
        let spelled = spelledLower.prefix(1).uppercased() + spelledLower.dropFirst()
        let rest = afterTokens.dropFirst(used).joined(separator: " ")
        // Ending punctuation after the letters ("…H A R." ) is kept.
        let lastUsed = afterTokens[used - 1]
        let endMark = lastUsed.last.flatMap { ".!?,".contains($0) ? String($0) : nil } ?? ""

        // Replace the 1-3 words before the cue that sound most like the spelled word.
        var words = before.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var best: (k: Int, d: Int)?
        for k in 1...min(3, words.count) {
            let cand = letters(words.suffix(k).joined())
            let d = distance(cand, spelledLower)
            let limit = max(2, spelledLower.count / 2)
            if d <= limit, best == nil || d < best!.d { best = (k, d) }
        }
        var body: String
        if let best {
            let replaced = words.suffix(best.k).joined(separator: " ")
            let lead = replaced.prefix { "\"“(".contains($0) }
            let trail = String(replaced.reversed().prefix { ",;:\"”)".contains($0) }.reversed())
            words.removeLast(best.k)
            words.append(String(lead) + spelled + trail)
            body = words.joined(separator: " ")
        } else {
            body = (words + [spelled]).joined(separator: " ")
        }
        body += endMark
        if !rest.isEmpty { body += " " + rest }
        // A second "spelled" in the same dictation.
        let next = apply(body)
        return .init(text: next.text, learned: [spelled] + next.learned)
    }
}
