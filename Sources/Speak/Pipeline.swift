import Foundation
import SpeakCore

/// Everything between "the recognizer heard X" and "type Y", for one dictation.
///
/// Speculative grammar: while you are still talking, the stable part of the live
/// transcript (all but the last two words) is sent through the on-device grammar
/// model in the background. At key-up only the last sentence plus the words said
/// since then need a pass, so the wait after you stop talking stays flat no matter
/// how long you dictated. A speculation is only used if its input is an exact word
/// prefix of the final transcript; otherwise the full text is corrected as before.
@MainActor
final class Pipeline {
    struct Config {
        var cleaner = TextCleaner.Options()
        var snippets: [String: String] = [:]
        var style: WritingStyle = .standard
        var identifiers: [String] = []
        var files: [String] = []      // the code project's files, relative paths
        var agent: String?            // a coding agent (Claude Code, Codex…) is the target
        var names: [String] = []     // your vocabulary: no cleanup step may alter these
        var voiceCommands = true
        var backtrack = true
        var grammar = false          // on-device Apple Intelligence pass
        var engineNeedsPeriod = false // dictation engine leaves the last sentence open
        var finalPeriod = false       // end each dictation with a period (off: never)
        var claude = false
        var appName: String?
    }

    struct Output {
        var text: String
        var pressReturn = false
        var verbatim = false
        var grammarMs = 0
        var speculatedWords = 0
        var source = "local"
        var learned: [String] = []    // spelled out ("Garchar, spelled G A R…"): teach these
    }

    var config: Config
    private var speculationOff = false
    func disableSpeculation() { speculationOff = true; cancel() }
    private var specs: [(input: String, output: String)] = []
    private var inflight: (input: String, task: Task<String?, Never>)?
    private var lastSpecWords = 0
    private(set) var speculationRuns = 0

    init(_ config: Config) { self.config = config }

    private func deterministic(_ raw: String) -> String {
        var s = TextCleaner(options: config.cleaner).clean(raw)
        if config.backtrack { s = Backtrack.apply(s) }
        return s
    }

    /// Live transcript update (main thread). Cheap when nothing new to do.
    /// Each pass is itself incremental (last sentence + new words), so passes stay
    /// short and keep pace with speech.
    func live(_ text: String) {
        guard config.grammar, !config.claude, !speculationOff, inflight == nil else { return }
        let stable = Splice.dropLastWords(text, 2)
        let input = deterministic(stable)
        let wc = Splice.wordCount(input)
        guard wc >= 8, wc - lastSpecWords >= 4, !input.contains("\n") else { return }
        lastSpecWords = wc
        speculationRuns += 1
        let task = Task<String?, Never> { [weak self] in await self?.splice(input)?.text }
        inflight = (input, task)
        Task { [weak self] in
            let out = await task.value
            guard let self else { return }
            // Later passes build on this one, so a single invented word would spoil them all.
            if let out, self.faithful(out, to: input) { self.specs.append((input, out)) }
            if self.inflight?.input == input { self.inflight = nil }
        }
    }

    func cancel() { inflight?.task.cancel(); inflight = nil }

    func finish(raw: String) async -> Output {
        if let snip = VoiceCommands.snippet(for: raw, in: config.snippets) {
            return Output(text: snip, verbatim: true, source: "snippet")
        }
        var text = TextCleaner(options: config.cleaner).clean(raw)
        var pressReturn = false
        if config.voiceCommands {
            let s = VoiceCommands.extractSend(text)
            text = s.text; pressReturn = s.pressReturn
        }
        if config.backtrack { text = Backtrack.apply(text) }
        let spelled = SpellTeach.apply(text)
        text = spelled.text
        if !spelled.learned.isEmpty { config.names += spelled.learned }
        var out = Output(text: text, pressReturn: pressReturn)
        out.learned = spelled.learned
        guard !text.isEmpty else { cancel(); return out }

        let t0 = Date()
        var polished = false
        if config.claude {
            if let p = try? await Polisher.polish(text, appName: config.appName) {
                let changed = MeaningLock.changes(original: text, corrected: p, names: config.names)
                if changed.isEmpty || MeaningLock.changes(original: text, corrected: Self.withoutListNumbers(p), names: config.names).isEmpty {
                    text = p; polished = true; out.source = "claude"
                } else { Log.write("meaning lock: polish changed \(changed.count) fact(s); using the on-device result") }
            }
        }
        if !polished, config.grammar {
            if let r = await grammar(text) { text = r.text; out.speculatedWords = r.reused; out.source = "on-device AI" }
        }
        out.grammarMs = Int(Date().timeIntervalSince(t0) * 1000)
        cancel()
        if config.finalPeriod {
            if !polished, config.engineNeedsPeriod, let last = text.last, !".!?…:;\"”)".contains(last) { text += "." }
        } else {
            text = FinalPunctuation.dropFinalPeriod(text)
        }
        text = config.style.apply(text)
        if config.style == .code {
            if config.agent != nil { text = CodingAgent.plain(text) }
            if !config.identifiers.isEmpty { text = IdentifierMatcher.apply(text, identifiers: config.identifiers) }
            if !config.files.isEmpty { text = FileTagger.apply(text, files: config.files, tag: config.agent != nil) }
        }
        out.text = text
        return out
    }

    /// "1. Milk" on its own line is formatting, not a number you said.
    private static func withoutListNumbers(_ s: String) -> String {
        s.replacingOccurrences(of: "(?m)^\\s*\\d+[.)]\\s+", with: "", options: .regularExpression)
    }

    private func grammar(_ text: String) async -> (text: String, reused: Int)? {
        guard !text.contains("\n") else { return await SmartGrammar.shared.correct(text, names: config.names).map { ($0, 0) } }
        // A pass that is about to finish is worth waiting for only if nothing else is usable.
        if specs.isEmpty, let f = inflight, Splice.tail(of: text, after: f.input) != nil { _ = await f.task.value }
        guard let r = await splice(text) else { return nil }
        // The stitched result must still be the speaker's words, in order.
        if r.reused > 0, !faithful(r.text, to: text) {
            Log.write("live grammar: stitched result drifted; full pass instead")
            return await SmartGrammar.shared.correct(text, names: config.names).map { ($0, 0) }
        }
        return r
    }

    private func faithful(_ out: String, to text: String) -> Bool {
        GrammarGuard.sameWords(original: text, corrected: out) && MeaningLock.changes(original: text, corrected: out, names: config.names).isEmpty
    }

    /// Correct `text`, reusing the longest finished speculation whose input is a word-prefix of it.
    private func splice(_ text: String) async -> (text: String, reused: Int)? {
        var best: (input: String, output: String, tail: String)?
        for s in specs { if let t = Splice.tail(of: text, after: s.input), best == nil || s.input.count > best!.input.count { best = (s.input, s.output, t) } }
        guard let best else { return await SmartGrammar.shared.correct(text, names: config.names).map { ($0, 0) } }
        let reused = Splice.wordCount(best.input)
        if best.tail.isEmpty { return (best.output, reused) }
        var (head, last) = Splice.splitLastSentence(best.output)
        // The speculative pass closed a sentence the speaker hadn't finished.
        while last.hasSuffix(".") { last.removeLast() }
        if let mark = last.last, "?!".contains(mark), best.input.last != mark { last.removeLast() }
        let merged = last.isEmpty ? best.tail : last + " " + best.tail
        let fixed = await SmartGrammar.shared.correct(merged, strict: true, names: config.names) ?? merged
        return (head.isEmpty ? fixed : head + " " + fixed, reused - Splice.wordCount(last))
    }
}
