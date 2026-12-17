import Foundation

/// Speech recognizers end a "sentence" at every thinking pause:
///   "I want to. Go to the store and. Buy milk."
/// This rule-based pass rejoins fragments that can't really have ended there.
/// It is deliberately conservative (it only merges when the word before the period
/// can't end an English sentence, or the next word can't start one); the on-device
/// language model (SmartGrammar) handles everything subtler.
public enum PauseRepair {
    /// Words that essentially never end a sentence.
    static let dangling: Set<String> = [
        "a", "an", "the", "to", "of", "for", "with", "from", "by", "into", "onto", "and", "or", "nor",
        "but", "because", "than", "my", "your", "our", "their", "its", "very", "really", "every", "each", "whose",
    ]
    /// Words that essentially never start a sentence.
    static let strongContinuation: Set<String> = [
        "of", "to", "than", "into", "onto", "upon", "from", "by", "whom", "whose", "and", "or", "nor",
    ]
    /// Words that often continue a sentence; merged only after a very short fragment.
    static let weakContinuation: Set<String> = [
        "but", "so", "because", "the", "a", "an", "in", "on", "at", "for", "with", "that", "which", "who",
        "where", "when", "while", "if", "as", "like", "about", "then", "until", "unless", "since", "although",
        "though", "whether", "without", "between", "through", "during", "before", "after", "is", "are", "was", "were",
    ]

    /// Everyday words that are safe to lowercase after a merge (names like "Sam" or "Friday" keep their capital).
    static let common: Set<String> = [
        "a", "about", "above", "actually", "add", "after", "again", "against", "all", "already", "also", "always", "am", "an",
        "and", "any", "apply", "applying", "are", "around", "as", "ask", "at", "away", "back", "bad", "basically", "be",
        "because", "been", "before", "being", "below", "best", "better", "between", "big", "both", "bring", "but", "buy", "by",
        "call", "came", "can", "change", "check", "close", "come", "could", "day", "did", "do", "does", "doing", "done",
        "down", "each", "even", "ever", "every", "few", "find", "first", "fix", "for", "from", "get", "getting", "give",
        "go", "goes", "going", "good", "got", "great", "had", "has", "have", "having", "he", "help", "her", "here",
        "him", "his", "how", "i", "if", "in", "insert", "instead", "into", "is", "it", "its", "just", "keep",
        "know", "last", "least", "left", "less", "let", "like", "little", "long", "look", "looking", "lot", "made", "make",
        "making", "many", "may", "maybe", "me", "might", "more", "most", "move", "much", "must", "my", "need", "never",
        "new", "next", "no", "not", "now", "of", "off", "oh", "ok", "okay", "old", "on", "once", "one",
        "only", "open", "or", "other", "our", "out", "over", "own", "part", "people", "place", "please", "probably", "put",
        "quite", "rather", "read", "really", "remove", "right", "run", "said", "same", "say", "saying", "see", "seem", "send",
        "set", "she", "should", "show", "so", "some", "something", "soon", "start", "still", "such", "sure", "take", "taking",
        "tell", "than", "thank", "thanks", "that", "the", "their", "them", "then", "there", "these", "they", "thing", "things",
        "think", "this", "those", "though", "through", "time", "to", "today", "together", "tomorrow", "too", "try", "trying", "turn",
        "two", "under", "until", "up", "us", "use", "used", "using", "very", "want", "was", "way", "we", "well",
        "went", "were", "what", "when", "where", "which", "while", "who", "why", "will", "with", "without", "work", "working",
        "would", "write", "yeah", "year", "yes", "yet", "you", "your",
    ]

    public static func repair(_ text: String) -> String {
        text.components(separatedBy: "\n").map(repairLine).joined(separator: "\n")
    }

    static func bare(_ w: Substring) -> String {
        w.lowercased().trimmingCharacters(in: CharacterSet.letters.inverted)
    }

    static func repairLine(_ line: String) -> String {
        var words = line.split(separator: " ", omittingEmptySubsequences: true).map(String.init)
        guard words.count > 1 else { return line }
        var fragmentStart = 0
        var i = 0
        while i < words.count - 1 {
            let w = words[i]
            if w.hasSuffix(".") && !w.hasSuffix("..") {
                let prev = bare(Substring(w))
                let next = bare(Substring(words[i + 1]))
                let fragmentLen = i - fragmentStart + 1
                let merge = dangling.contains(prev)
                    || strongContinuation.contains(next)
                    || (weakContinuation.contains(next) && fragmentLen <= 3)
                if merge {
                    words[i].removeLast()
                    if strongContinuation.contains(next) || weakContinuation.contains(next) || dangling.contains(next) || common.contains(next),
                       let f = words[i + 1].first, f.isUppercase {
                        words[i + 1] = f.lowercased() + words[i + 1].dropFirst()
                    }
                } else {
                    fragmentStart = i + 1
                }
            } else if w.hasSuffix("!") || w.hasSuffix("?") {
                fragmentStart = i + 1
            } else if w.hasSuffix(","), dangling.contains(bare(Substring(w))) {
                words[i].removeLast()   // "the, studio" -> "the studio"
            }
            i += 1
        }
        return words.joined(separator: " ")
    }
}

/// Accept a language model's rewrite only if it is still the user's own words.
/// Blocks hallucinations, answers, and prompt-injected content ("write a poem…").
public enum GrammarGuard {
    static func tokens(_ s: String) -> [String] {
        s.lowercased()
            .components(separatedBy: CharacterSet.alphanumerics.union(CharacterSet(charactersIn: "'’")).inverted)
            .filter { !$0.isEmpty }
    }

    /// Strip wrappers a model may echo back.
    public static func unwrap(_ s: String) -> String {
        var t = s.trimmingCharacters(in: .whitespacesAndNewlines)
        for tag in ["<dictation>", "</dictation>"] { t = t.replacingOccurrences(of: tag, with: "") }
        t = t.trimmingCharacters(in: .whitespacesAndNewlines)
        if t.count >= 2, let f = t.first, let l = t.last, (f == "\"" && l == "\"") || (f == "“" && l == "”") {
            t = String(t.dropFirst().dropLast())
        }
        return t
    }

    public static func accept(original: String, corrected: String) -> Bool {
        let o = tokens(original), c = tokens(corrected)
        guard !o.isEmpty, !c.isEmpty else { return false }
        let ratio = Double(c.count) / Double(o.count)
        guard ratio >= 0.6, ratio <= 1.3 || c.count <= o.count + 3 else { return false }
        // Words must match *in order*; content-word changes are capped, so the model
        // can fix "goes" -> "go" or "GW one" -> "GW1" but cannot move phrases around.
        let (missing, added) = align(o, c)
        let hit = o.count - missing.count
        guard Double(hit) / Double(c.count) >= 0.8 else { return false }   // no invented content
        let contentChanges = max(missing.filter { !functionWords.contains($0) }.count,
                                 added.filter { !functionWords.contains($0) }.count)
        guard contentChanges <= max(1, o.count / 10) else { return false }
        // No dropped words: every removed word must be replaced, with slack of one per 15.
        return missing.count - added.count <= o.count / 15
    }

    /// Words of `o` not kept, and words of `c` that are new, under an in-order (LCS) alignment.
    static func align(_ o: [String], _ c: [String]) -> (missing: [String], added: [String]) {
        let n = o.count, m = c.count
        var dp = [[Int]](repeating: [Int](repeating: 0, count: m + 1), count: n + 1)
        for i in stride(from: n - 1, through: 0, by: -1) {
            for j in stride(from: m - 1, through: 0, by: -1) {
                dp[i][j] = o[i] == c[j] ? dp[i + 1][j + 1] + 1 : max(dp[i + 1][j], dp[i][j + 1])
            }
        }
        var missing: [String] = [], added: [String] = []
        var i = 0, j = 0
        while i < n && j < m {
            if o[i] == c[j] { i += 1; j += 1 }
            else if dp[i + 1][j] >= dp[i][j + 1] { missing.append(o[i]); i += 1 }
            else { added.append(c[j]); j += 1 }
        }
        missing += o[i...]; added += c[j...]
        return (missing, added)
    }

    /// Words a punctuation/grammar fix may legitimately add or drop.
    static let functionWords: Set<String> = [
        "a", "an", "the", "and", "or", "but", "so", "to", "of", "in", "on", "at", "for", "with", "is", "are", "was",
        "were", "be", "that", "s",
    ]

    /// Like `strict`, but a content word may also change its form ("don't" -> "doesn't",
    /// "need" -> "needs"). Nothing may be invented: a model asked to punctuate the
    /// unfinished "update on the release the" likes to answer "…the release date."
    public static func sameWords(original: String, corrected: String) -> Bool {
        let o = tokens(original), c = tokens(corrected)
        guard !o.isEmpty, !c.isEmpty else { return o.isEmpty && c.isEmpty }
        let (missing, added) = align(o, c)
        var lost = missing.filter { !functionWords.contains($0) }
        let new = added.filter { !functionWords.contains($0) }
        let small = missing.count + added.count - lost.count - new.count
        guard lost.count == new.count, new.count <= max(1, o.count / 10), small <= max(2, o.count / 12) else { return false }
        for w in new {
            guard let i = lost.firstIndex(where: { $0.prefix(2) == w.prefix(2) && abs($0.count - w.count) <= 3 }) else { return false }
            lost.remove(at: i)
        }
        return true
    }

    /// Order-aware and much tighter: for punctuating pieces of a transcript. Every
    /// content word must survive unchanged and in order; only small function words
    /// ("go to the studio [and] record") may be added or dropped, at most one per 12.
    public static func strict(original: String, corrected: String) -> Bool {
        let o = tokens(original), c = tokens(corrected)
        guard !o.isEmpty, !c.isEmpty else { return o.isEmpty && c.isEmpty }
        let (missing, added) = align(o, c)
        let edits = missing + added
        let n = o.count
        guard edits.allSatisfy(functionWords.contains) else { return false }
        return edits.count <= max(1, n / 12)
    }
}
