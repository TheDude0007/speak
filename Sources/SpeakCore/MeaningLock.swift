import Foundation

/// Meaning Lock: automatic cleanup may fix your punctuation, never your meaning.
///
/// A language model that changes one word in fifty usually fixes a slip, but if that
/// word is "not", an amount, a day or a name, the sentence now says something else and
/// you may not notice. This compares the facts in both texts, in order: negations,
/// numbers (with currency, percent, am/pm), days and months, and names. The same fact
/// written another way ("twenty five dollars" / "$25", "can't" / "cannot") is equal.
public enum MeaningLock {
    /// One normalized word. `fact` marks the ones that must survive.
    struct Token: Equatable {
        var key: String
        var fact = false
        static func == (a: Token, b: Token) -> Bool { a.key == b.key }
    }

    static let negations: Set<String> = ["not", "no", "never", "none", "nothing", "nobody", "nowhere", "neither", "nor", "without"]
    /// "don't" typed without its apostrophe.
    static let bareNegatives: Set<String> = [
        "dont", "doesnt", "didnt", "cant", "wont", "isnt", "arent", "wasnt", "werent", "shouldnt", "couldnt",
        "wouldnt", "havent", "hasnt", "hadnt", "mustnt", "aint",
    ]
    static let amounts: Set<String> = ["half", "quarter", "dozen", "twice", "double", "triple"]
    static let units: [String: String] = [
        "$": "dollar", "dollar": "dollar", "dollars": "dollar", "%": "percent", "percent": "percent",
        "€": "euro", "euro": "euro", "euros": "euro", "£": "pound", "pound": "pound", "pounds": "pound",
    ]
    static let ones: [String: Int] = [
        "zero": 0, "one": 1, "two": 2, "three": 3, "four": 4, "five": 5, "six": 6, "seven": 7, "eight": 8, "nine": 9,
        "ten": 10, "eleven": 11, "twelve": 12, "thirteen": 13, "fourteen": 14, "fifteen": 15, "sixteen": 16,
        "seventeen": 17, "eighteen": 18, "nineteen": 19,
    ]
    static let tens: [String: Int] = ["twenty": 20, "thirty": 30, "forty": 40, "fifty": 50, "sixty": 60, "seventy": 70, "eighty": 80, "ninety": 90]
    static let scales: [String: Int] = ["hundred": 100, "thousand": 1000, "k": 1000, "million": 1_000_000, "billion": 1_000_000_000]
    static let ordinals: [String: Int] = [
        "first": 1, "second": 2, "third": 3, "fourth": 4, "fifth": 5, "sixth": 6, "seventh": 7, "eighth": 8, "ninth": 9,
        "tenth": 10, "eleventh": 11, "twelfth": 12, "thirteenth": 13, "fourteenth": 14, "fifteenth": 15, "sixteenth": 16,
        "seventeenth": 17, "eighteenth": 18, "nineteenth": 19, "twentieth": 20, "thirtieth": 30,
    ]
    static let dates = Backtrack.weekdays.union(Backtrack.months.subtracting(["may", "march"]))

    // MARK: checking

    /// Facts that differ between the two texts; empty means the meaning is intact.
    /// `names` is your vocabulary: those words are protected however they are written.
    public static func changes(original: String, corrected: String, names: [String] = []) -> [String] {
        let known = Set(names.flatMap { pieces($0).map(\.text) }.filter { $0.count > 1 && !PauseRepair.common.contains($0) })
        let o = tokens(original, names: known), c = tokens(corrected, names: known)
        var (missing, added) = diff(o, c)
        // "Sams" / "Sam's" is the same person.
        for m in missing.indices.reversed() where missing[m].key.hasSuffix("s") || added.contains(where: { $0.key.hasSuffix("s") }) {
            let stem = { (t: Token) in t.key.hasSuffix("s") ? String(t.key.dropLast()) : t.key }
            if missing[m].key.first?.isLetter == true, let a = added.firstIndex(where: { stem($0) == stem(missing[m]) }) {
                missing.remove(at: m); added.remove(at: a)
            }
        }
        return missing.filter(\.fact).map { "-" + $0.key } + added.filter(\.fact).map { "+" + $0.key }
    }

    /// The corrected text if it kept every fact. Otherwise the correction's punctuation
    /// with the speaker's own words put back, or nil if that isn't possible.
    public static func protect(original: String, corrected: String, names: [String] = []) -> (text: String, changes: [String])? {
        let found = changes(original: original, corrected: corrected, names: names)
        if found.isEmpty { return (corrected, []) }
        let back = restoreWords(original: original, corrected: corrected)
        return changes(original: original, corrected: back, names: names).isEmpty ? (back, found) : nil
    }

    /// The speaker's exact words in the correction's punctuation, when the correction is
    /// recognizably the same text (not an answer, a summary or a rewrite); else nil.
    public static func punctuationOnly(original: String, corrected: String) -> String? {
        let o = GrammarGuard.tokens(original), c = GrammarGuard.tokens(corrected)
        guard !o.isEmpty, Double(matches(o, c).count) >= 0.75 * Double(max(o.count, c.count)) else { return nil }
        let back = restoreWords(original: original, corrected: corrected)
        return GrammarGuard.tokens(back) == o ? back : nil
    }

    /// Every word as spoken, in the corrected text's punctuation and capitals.
    static func restoreWords(original: String, corrected: String) -> String {
        let o = original.split(whereSeparator: \.isWhitespace).map(String.init)
        let c = corrected.split(whereSeparator: \.isWhitespace).map(String.init)
        var out: [String] = []
        var i = 0, j = 0
        func hunk(_ oEnd: Int, _ cEnd: Int) {
            var mine = Array(o[i..<oEnd]); let theirs = Array(c[j..<cEnd])
            i = oEnd; j = cEnd
            if mine.isEmpty {   // an invented word: only its sentence mark stays
                if let p = theirs.last?.last, ".!?".contains(p), let last = out.last, last.last?.isPunctuation != true { out[out.count - 1] = last + String(p) }
                return
            }
            if theirs.isEmpty, i == o.count, let last = out.last {   // dropped from the very end: the closing mark moves over
                let body = last.trimmingTrailing(",.;:!?")
                mine[mine.count - 1] = mine.last!.trimmingTrailing(",.;:!?") + last.dropFirst(body.count)
                out[out.count - 1] = body
            }
            if let w = theirs.last {
                let end = w.reversed().prefix { ",.;:!?".contains($0) }.reversed()
                mine[mine.count - 1] = mine.last!.trimmingTrailing(",.;:!?") + String(end)
            }
            if let f = theirs.first?.first, f.isUppercase, let g = mine[0].first { mine[0] = g.uppercased() + mine[0].dropFirst() }
            out += mine
        }
        for (a, b) in matches(o.map(wordKey), c.map(wordKey)) {
            if i < a || j < b { hunk(a, b) }
            out.append(c[b]); i = a + 1; j = b + 1
        }
        if i < o.count || j < c.count { hunk(o.count, c.count) }
        return out.joined(separator: " ")
    }

    static func wordKey(_ w: String) -> String {
        let k = w.lowercased().replacingOccurrences(of: "’", with: "'").trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"“”()'"))
        return k.isEmpty ? w : k
    }

    // MARK: alignment

    /// Index pairs of a longest common subsequence.
    static func matches<T: Equatable>(_ o: [T], _ c: [T]) -> [(Int, Int)] {
        let n = o.count, m = c.count
        // Most of a correction is identical; only the middle needs the table.
        var head = 0
        while head < n, head < m, o[head] == c[head] { head += 1 }
        var tail = 0
        while tail < n - head, tail < m - head, o[n - 1 - tail] == c[m - 1 - tail] { tail += 1 }
        let a = n - head - tail, b = m - head - tail, w = b + 1
        var dp = [Int32](repeating: 0, count: (a + 1) * w)
        for i in stride(from: a - 1, through: 0, by: -1) {
            for j in stride(from: b - 1, through: 0, by: -1) {
                dp[i * w + j] = o[head + i] == c[head + j] ? dp[(i + 1) * w + j + 1] + 1 : max(dp[(i + 1) * w + j], dp[i * w + j + 1])
            }
        }
        var out = (0..<head).map { ($0, $0) }
        var i = 0, j = 0
        while i < a, j < b {
            if o[head + i] == c[head + j] { out.append((head + i, head + j)); i += 1; j += 1 }
            else if dp[(i + 1) * w + j] >= dp[i * w + j + 1] { i += 1 } else { j += 1 }
        }
        return out + (0..<tail).map { (n - tail + $0, m - tail + $0) }
    }

    static func diff(_ o: [Token], _ c: [Token]) -> (missing: [Token], added: [Token]) {
        let pairs = matches(o, c), a = Set(pairs.map(\.0)), b = Set(pairs.map(\.1))
        return (o.indices.filter { !a.contains($0) }.map { o[$0] }, c.indices.filter { !b.contains($0) }.map { c[$0] })
    }

    // MARK: reading a text

    struct Piece { var text: String; var isName = false; var glued = false }

    /// Lowercased words, numbers and unit signs, split where letters meet digits ("GW1", "3pm", "$20").
    static func pieces(_ s: String) -> [Piece] {
        var out: [Piece] = []
        var sentenceStart = true
        for raw in s.split(whereSeparator: { $0.isWhitespace || "-–—/".contains($0) }) {
            let w = raw.replacingOccurrences(of: "’", with: "'")
            let letters = w.drop { !$0.isLetter && !$0.isNumber }
            let capital = letters.first?.isUppercase == true
            var parts: [String] = [], cur = "", curDigit = false
            let chars = Array(w)
            for (k, ch) in chars.enumerated() {
                let next = k + 1 < chars.count ? chars[k + 1] : " "
                if ch.isNumber {
                    if !curDigit, !cur.isEmpty { parts.append(cur); cur = "" }
                    cur.append(ch); curDigit = true
                } else if curDigit, ch == ".", next.isNumber { cur.append(ch)
                } else if curDigit, ch == ",", next.isNumber { continue
                } else if ch.isLetter || (ch == "'" && !cur.isEmpty && !curDigit && next.isLetter) {
                    if curDigit { parts.append(cur); cur = ""; curDigit = false }
                    cur.append(ch)
                } else if ch == ".", !curDigit, next.isLetter, !cur.isEmpty { continue   // p.m. -> pm
                } else {
                    if !cur.isEmpty { parts.append(cur); cur = ""; curDigit = false }
                    if "$€£%".contains(ch) { parts.append(String(ch)) }
                }
            }
            if !cur.isEmpty { parts.append(cur) }
            let low = parts.map { $0.lowercased() }
            for (k, p) in low.enumerated() {
                let plain = p.hasSuffix("'s") ? String(p.dropLast(2)) : p
                let name = capital && !sentenceStart && p.first?.isLetter == true && plain.count > 1
                    && !plain.contains("'") && !PauseRepair.common.contains(plain)
                out.append(Piece(text: p, isName: name, glued: k > 0))
            }
            if let end = w.last(where: { !"\"”')".contains($0) }) { sentenceStart = ".!?:".contains(end) }
        }
        return out
    }

    static func tokens(_ s: String, names: Set<String> = []) -> [Token] {
        let p = pieces(s)
        var out: [Token] = []
        var i = 0, currency: String?
        func add(_ k: String, _ fact: Bool) {
            if negations.contains(k), out.last?.key == k { return }   // "no, no" = "no"
            out.append(Token(key: k, fact: fact))
        }
        while i < p.count {
            let w = p[i].text
            if let (value, next) = number(p, at: i) {
                add("#" + value, true); i = next
                if let c = currency { add(c, true); currency = nil }
                if i < p.count, ["am", "pm"].contains(p[i].text) { add("#" + p[i].text, true); i += 1 }
                continue
            }
            i += 1
            if "$€£".contains(w), i < p.count, p[i].text.first?.isNumber == true { currency = units[w]; continue }
            if let u = units[w] { add(u, true); continue }
            if w == "cannot" { add("can", false); add("not", true); continue }
            if w.hasSuffix("n't") || bareNegatives.contains(w) {
                let stem = w.hasSuffix("n't") ? String(w.dropLast(3)) : String(w.dropLast(2))
                add(["ca": "can", "wo": "will"][stem] ?? stem, false); add("not", true); continue
            }
            if negations.contains(w) || amounts.contains(w) || dates.contains(w) { add(w, true); continue }
            let plain = w.hasSuffix("'s") ? String(w.dropLast(2)) : w
            if dates.contains(plain) { add(plain, true); continue }
            add(plain, p[i - 1].isName || names.contains(plain))
        }
        return out
    }

    /// The number starting at `i`, spoken or written, in one canonical form, and where it ends.
    static func number(_ p: [Piece], at i: Int) -> (String, Int)? {
        let w = p[i].text
        var j = i + 1
        func word(_ k: Int) -> String? { k < p.count ? p[k].text : nil }
        if w.first?.isNumber == true {
            if let s = word(j), p[j].glued, ["st", "nd", "rd", "th"].contains(s) { return (w + "th", j + 1) }
            // "5 million", "20k"
            if let s = word(j), let m = scales[s], s != "k" || p[j].glued, let v = Double(w) {
                return (plain(v * Double(m)), j + 1)
            }
            return (w, j)
        }
        if let o = ordinals[w] { return ("\(o)th", j) }
        guard ones[w] != nil || tens[w] != nil || (scales[w] != nil && w != "k") else { return nil }
        // Spoken: groups below 100, then scales.
        func small(_ k: Int) -> (Int, Int, Bool)? {
            guard let s = word(k) else { return nil }
            if let t = tens[s] {
                if let n = word(k + 1), let u = ones[n], (1...9).contains(u) { return (t + u, k + 2, false) }
                if let n = word(k + 1), let u = ordinals[n], u < 10 { return (t + u, k + 2, true) }
                return (t, k + 1, false)
            }
            return ones[s].map { ($0, k + 1, false) }
        }
        var total = 0, group = 0, any = false
        j = i
        while true {
            var k = j
            if any, word(k) == "and", small(k + 1) != nil, let prev = word(k - 1), scales[prev] != nil { k += 1 }
            let afterScale = any && scales[word(j - 1) ?? ""] != nil
            if !any || afterScale, let (v, next, ordinal) = small(k) {
                group += v; j = next; any = true
                if ordinal { return ("\(total + group)th", j) }
                continue
            }
            guard let s = word(j), s != "k", let m = scales[s] else { break }
            if m == 100 { group = max(group, 1) * 100 } else { total += max(group, 1) * m; group = 0 }
            j += 1; any = true
        }
        let value = total + group
        // "one point five"
        if word(j) == "point", let d = word(j + 1), ones[d].map({ $0 < 10 }) == true {
            var digits = "", k = j + 1
            while let d = word(k), let v = ones[d], v < 10 { digits += "\(v)"; k += 1 }
            return ("\(value).\(digits)", k)
        }
        // Years: "twenty twenty six", "nineteen ninety nine"
        if j - i == 1, (10...20).contains(value), let (v, next, ordinal) = small(j), v >= 10, !ordinal { return ("\(value)\(v)", next) }
        return ("\(value)", j)
    }

    static func plain(_ v: Double) -> String { v == v.rounded() && v < 1e15 ? String(Int(v)) : String(v) }
}

private extension String {
    func trimmingTrailing(_ set: String) -> String {
        var t = self
        while let l = t.last, set.contains(l) { t.removeLast() }
        return t
    }
}
