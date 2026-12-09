import Foundation

/// Spoken commands that act instead of being typed.
public enum VoiceCommands {
    public struct Send: Equatable, Sendable {
        public var text: String
        public var pressReturn: Bool
    }

    /// Always a command when it ends the dictation.
    static let explicitSend = ["press enter", "hit enter", "press return", "hit return"]
    /// Only a command when said as its own sentence ("…the plan. Send it."), so
    /// "can you send it" stays ordinary text.
    static let sentenceSend = ["send it", "send that", "send message", "send this"]
    static let sentenceContinuers: Set<String> = [
        "you", "i", "we", "they", "he", "she", "please", "to", "will", "would", "could", "can", "should", "must",
        "i'll", "we'll", "you'll", "they'll", "gonna", "and", "then", "or", "me", "not", "never", "can't", "won't",
        "don't", "didn't", "might", "may", "let's", "lets", "pls", "plz", "go", "and", "also", "then", "did", "who",
    ]

    /// Strips a trailing "send it" / "press enter" and reports that Return should be pressed.
    public static func extractSend(_ s: String) -> Send {
        let t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        let explicit = explicitSend.joined(separator: "|")
        if let r = t.range(of: "(?i)[\\s,.;:!?]*\\b(?:\(explicit))[\\s.!?]*$", options: .regularExpression) {
            return Send(text: String(t[..<r.lowerBound]), pressReturn: true)
        }
        let soft = sentenceSend.joined(separator: "|")
        if let r = t.range(of: "(?i)(?:^|[\\s.,!?])(?:\(soft))[\\s.!?]*$", options: .regularExpression) {
            let head = String(t[..<r.lowerBound])
            let matched = t[r]
            let lastWord = head.split(whereSeparator: { $0.isWhitespace }).last.map { $0.lowercased().trimmingCharacters(in: .punctuationCharacters) } ?? ""
            let trimmedHead = head.trimmingCharacters(in: .whitespaces)
            let endsSentence = trimmedHead.isEmpty || matched.first.map { ".!?".contains($0) } == true
                || trimmedHead.last.map { ".!?".contains($0) } == true
            // "can you send it", "I'll send it", "please send it": part of the sentence, not a command.
            if endsSentence || !sentenceContinuers.contains(lastWord) {
                var h = head.trimmingCharacters(in: .whitespaces)
                if let f = matched.first, ".!?".contains(f) { h.append(f) }
                return Send(text: h, pressReturn: true)
            }
        }
        return Send(text: t, pressReturn: false)
    }

    static func normalize(_ s: String) -> String {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.inverted)
            .filter { !$0.isEmpty }
            .joined(separator: " ")
    }

    /// Whole-utterance snippet: saying exactly the trigger inserts the expansion verbatim.
    /// (Inline phrase swaps are `replacements`; snippets never fire mid-sentence.)
    public static func snippet(for spoken: String, in snippets: [String: String]) -> String? {
        let key = normalize(spoken)
        guard !key.isEmpty else { return nil }
        for (trigger, expansion) in snippets where normalize(trigger) == key { return expansion }
        return nil
    }
}

/// Self-corrections: "coffee at 2, actually 3" -> "coffee at 3".
/// Deterministic and deliberately narrow: it only fires when the words on both
/// sides of the cue are the same kind of value (number/time, weekday, month), so
/// ordinary uses of "actually" or "I mean" are never touched.
public enum Backtrack {
    enum Kind { case quantity, weekday, month }

    static let cues: [[String]] = [
        ["no", "wait"], ["no", "sorry"], ["i", "mean"], ["or", "rather"], ["make", "that"],
        ["actually"], ["sorry"], ["no"], ["wait"],
    ]
    static let numberWords: Set<String> = [
        "zero", "one", "two", "three", "four", "five", "six", "seven", "eight", "nine", "ten", "eleven", "twelve",
        "thirteen", "fourteen", "fifteen", "sixteen", "seventeen", "eighteen", "nineteen", "twenty", "thirty",
        "forty", "fifty", "sixty", "seventy", "eighty", "ninety", "hundred", "noon", "midnight",
    ]
    static let weekdays: Set<String> = ["monday", "tuesday", "wednesday", "thursday", "friday", "saturday", "sunday",
                                        "today", "tomorrow", "tonight", "yesterday"]
    static let months: Set<String> = ["january", "february", "march", "april", "may", "june", "july", "august",
                                      "september", "october", "november", "december"]
    static let meridiem: Set<String> = ["am", "pm", "a.m", "p.m", "a.m.", "p.m.", "o'clock"]

    static func bare(_ w: String) -> String {
        w.lowercased().trimmingCharacters(in: CharacterSet(charactersIn: ",.;:!?\"“”()"))
    }

    static func kind(_ w: String) -> Kind? {
        let b = bare(w)
        if b.isEmpty { return nil }
        if numberWords.contains(b) { return .quantity }
        if b.first!.isNumber || b.first == "$" {
            // 3, 3:30, 3pm, $20, 20%, 1st
            if b.range(of: "^\\$?[0-9][0-9:.,]*(am|pm|%|st|nd|rd|th|k)?$", options: .regularExpression) != nil { return .quantity }
        }
        if weekdays.contains(b) { return .weekday }
        if months.contains(b) && b != "may" && b != "march" { return .month }   // "may"/"march" are verbs too
        return nil
    }

    /// Length of the value ending at `end` (inclusive), e.g. ["2", "p.m."] -> 2.
    static func valueEnding(at end: Int, _ w: [String]) -> (start: Int, kind: Kind)? {
        guard end >= 0 else { return nil }
        if meridiem.contains(bare(w[end])), end >= 1, let k = kind(w[end - 1]), k == .quantity { return (end - 1, k) }
        if let k = kind(w[end]) { return (end, k) }
        return nil
    }

    static func valueStarting(at start: Int, _ w: [String]) -> (end: Int, kind: Kind)? {
        guard start < w.count, let k = kind(w[start]) else { return nil }
        if k == .quantity, start + 1 < w.count, meridiem.contains(bare(w[start + 1])) { return (start + 1, k) }
        return (start, k)
    }

    public static func apply(_ text: String) -> String {
        text.components(separatedBy: "\n").map(applyLine).joined(separator: "\n")
    }

    static func applyLine(_ line: String) -> String {
        var w = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        var i = 1
        while i < w.count {
            var matched = false
            for cue in cues where i + cue.count < w.count {
                guard zip(cue, w[i..<(i + cue.count)]).allSatisfy({ $0 == bare($1) }) else { continue }
                guard let before = valueEnding(at: i - 1, w),
                      let after = valueStarting(at: i + cue.count, w),
                      before.kind == after.kind else { continue }
                var replacement = Array(w[(i + cue.count)...after.end])
                // Keep the punctuation that followed the corrected value's position, if the new value has none.
                let trailingBefore = w[i - 1].last.flatMap { ",.;:!?".contains($0) ? $0 : nil }
                if let p = trailingBefore, p != ",", let last = replacement.last, !(last.last.map { ",.;:!?".contains($0) } ?? false) {
                    replacement[replacement.count - 1] = last + String(p)
                }
                // Capitalization follows the original slot.
                if let f = w[before.start].first, f.isUppercase, let rf = replacement[0].first {
                    replacement[0] = rf.uppercased() + replacement[0].dropFirst()
                }
                w.replaceSubrange(before.start...after.end, with: replacement)
                i = before.start + replacement.count
                matched = true
                break
            }
            if !matched { i += 1 }
        }
        return w.joined(separator: " ")
    }
}

public enum FinalPunctuation {
    /// "Sounds good." -> "Sounds good"; keeps "?", "!", "..." / "…", and sentence breaks inside the text.
    /// A period tucked inside a closing quote or bracket goes too: `He said "go."` -> `He said "go"`.
    public static func dropFinalPeriod(_ s: String) -> String {
        var t = s
        while let l = t.last, l.isWhitespace { t.removeLast() }
        var closers = ""
        while let l = t.last, "\"”’')]".contains(l) { closers.insert(l, at: closers.startIndex); t.removeLast() }
        if t.hasSuffix("."), !t.hasSuffix("..") { t.removeLast() }
        return t + closers
    }
}
