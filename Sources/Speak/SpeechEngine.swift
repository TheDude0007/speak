import AVFoundation
import Accelerate
#if canImport(SpeakCore)
import SpeakCore
#endif
import Speech

/// On-device transcription via macOS 26 SpeechAnalyzer.
/// The model is loaded once and retained for the life of the process, so every
/// dictation after launch starts warm. No audio ever leaves the machine.
final class SpeechEngine {
    enum State { case idle, preparing(String), ready, failed(String) }

    private(set) var state: State = .idle
    private(set) var locale: Locale = .current
    private(set) var analyzerFormat: AVAudioFormat?
    private var useSpeechTranscriber = true
    private var warmAnalyzer: SpeechAnalyzer?

    var onStateChange: ((State) -> Void)?

    private func set(_ s: State) {
        state = s
        Log.write("engine: \(s)")
        DispatchQueue.main.async { self.onStateChange?(s) }
    }

    var isReady: Bool { if case .ready = state { return true } else { return false } }

    /// Test hook: SPEAK_ENGINE=dictation | speech-plain | speech-volatile | speech-fast (default)
    static let variant = ProcessInfo.processInfo.environment["SPEAK_ENGINE"] ?? "speech-fast"

    private func makeModule() -> any SpeechModule {
        if useSpeechTranscriber {
            let reporting: Set<SpeechTranscriber.ReportingOption>
            switch Self.variant {
            case "speech-plain": reporting = []
            case "speech-volatile": reporting = [.volatileResults]
            default: reporting = [.volatileResults, .fastResults]
            }
            return SpeechTranscriber(locale: locale,
                                     transcriptionOptions: [],
                                     reportingOptions: reporting,
                                     attributeOptions: [.audioTimeRange, .transcriptionConfidence])
        }
        return DictationTranscriber(locale: locale,
                                    contentHints: [],
                                    transcriptionOptions: [.punctuation],
                                    reportingOptions: [.volatileResults, .frequentFinalization],
                                    attributeOptions: [.audioTimeRange, .transcriptionConfidence])
    }

    static let options = SpeechAnalyzer.Options(priority: .userInitiated, modelRetention: .processLifetime)

    /// `aiPunctuation`: an AI pass (Apple Intelligence or Claude) will punctuate afterwards.
    /// Then the dictation-tuned engine is used: it never ends sentences at thinking pauses.
    /// Without AI, SpeechTranscriber's own punctuation + PauseRepair is the better result.
    private(set) var aiPunctuation = false
    func prepare(preferred: Locale = .current, aiPunctuation: Bool = false) async {
        set(.preparing("Checking speech model…"))
        self.aiPunctuation = aiPunctuation
        let forced = ProcessInfo.processInfo.environment["SPEAK_ENGINE"]
        useSpeechTranscriber = SpeechTranscriber.isAvailable && (forced.map { $0 != "dictation" } ?? !aiPunctuation)
        let resolved: Locale?
        if useSpeechTranscriber {
            resolved = await SpeechTranscriber.supportedLocale(equivalentTo: preferred)
        } else {
            resolved = await DictationTranscriber.supportedLocale(equivalentTo: preferred)
        }
        guard let resolved else {
            set(.failed("Language \(preferred.identifier) is not supported on-device."))
            return
        }
        locale = resolved
        let module = makeModule()
        do {
            if let request = try await AssetInventory.assetInstallationRequest(supporting: [module]) {
                set(.preparing("Downloading speech model (one time)…"))
                try await request.downloadAndInstall()
            }
            analyzerFormat = await SpeechAnalyzer.bestAvailableAudioFormat(compatibleWith: [module])
            // Warm-up: load the model now so the first key press has no cold start.
            let analyzer = SpeechAnalyzer(modules: [module], options: Self.options)
            try await analyzer.prepareToAnalyze(in: analyzerFormat)
            warmAnalyzer = analyzer
            set(.ready)
        } catch {
            set(.failed(error.localizedDescription))
        }
    }

    func makeSession(vocabulary: [String], context: (@Sendable () async -> [String])? = nil, voiceLock: Bool = false, profile: VoiceProfile? = nil) -> DictationSession? {
        guard isReady, let analyzerFormat else { return nil }
        let module = makeModule()
        return DictationSession(module: module, format: analyzerFormat, vocabulary: vocabulary, context: context, voiceLock: voiceLock, profile: profile)
    }

    var engineName: String { useSpeechTranscriber ? "SpeechTranscriber" : "DictationTranscriber" }
}

/// One press-to-release dictation. Audio may be fed before the analyzer finishes
/// starting; the stream buffers it, so no leading syllables are lost.
final class DictationSession {
    let format: AVAudioFormat
    private let analyzer: SpeechAnalyzer
    private let continuation: AsyncStream<AnalyzerInput>.Continuation
    private var runTask: Task<Void, Never>!
    private var resultsTask: Task<Void, Never>!

    private let lock = NSLock()
    private var finalized = ""
    private var volatile = ""

    /// Called on an arbitrary thread with the full live transcript (final + volatile).
    var onPartial: ((String) -> Void)?

    /// Words used to bias recognition this time (for the log / tests).
    private(set) var biasTerms: [String] = []

    /// Voice Lock: final words with their audio times, and the voice map of the same audio.
    private var timed: [VoiceLock.TimedWord] = []
    private var timedComplete = true
    let voiceMap: VoiceMap?
    private let mapQueue = DispatchQueue(label: "speak.voicemap", qos: .userInitiated)
    /// What Voice Lock removed from the last dictation (empty: nothing).
    private(set) var voiceLockDropped: [String] = []
    private(set) var voiceLockNote = "off"
    /// Exactly what was recognized, before Voice Lock removed anything.
    private(set) var unfiltered = ""
    /// Recognizer confidence over the final words, weighted by length (nil: not reported).
    private var confSum = 0.0, confChars = 0
    var confidence: Double? { lock.withLock { confChars > 0 ? confSum / Double(confChars) : nil } }
    private let profile: VoiceProfile?

    init(module: any SpeechModule, format: AVAudioFormat, vocabulary: [String], context: (@Sendable () async -> [String])? = nil, voiceLock: Bool = false, profile: VoiceProfile? = nil) {
        self.format = format
        self.profile = profile
        voiceMap = voiceLock ? VoiceMap(sampleRate: format.sampleRate) : nil
        let (stream, cont) = AsyncStream<AnalyzerInput>.makeStream(bufferingPolicy: .unbounded)
        continuation = cont
        analyzer = SpeechAnalyzer(modules: [module], options: SpeechEngine.options)

        let results: AsyncThrowingStream<(AttributedString, Bool), Error> = Self.results(of: module)
        resultsTask = Task { [weak self] in
            do {
                for try await (text, isFinal) in results {
                    self?.ingest(text, isFinal: isFinal)
                }
            } catch {}
        }

        let analyzer = self.analyzer
        runTask = Task { [weak self] in
            // Audio keeps queueing in `stream` meanwhile, so nothing is lost while
            // on-screen context is gathered (a few ms; AX timeouts cap it at 150 ms).
            var terms = vocabulary
            if let context {
                let seen = Set(terms.map { $0.lowercased() })
                terms += await context().filter { !seen.contains($0.lowercased()) }
            }
            terms = Array(terms.prefix(100))
            self?.biasTerms = terms
            if !terms.isEmpty {
                let ctx = AnalysisContext()
                ctx.contextualStrings[.general] = terms
                try? await analyzer.setContext(ctx)
            }
            try? await analyzer.start(inputSequence: stream)
        }
    }

    private static func results(of module: any SpeechModule) -> AsyncThrowingStream<(AttributedString, Bool), Error> {
        AsyncThrowingStream { cont in
            let task = Task {
                do {
                    if let t = module as? SpeechTranscriber {
                        for try await r in t.results { cont.yield((r.text, r.isFinal)) }
                    } else if let t = module as? DictationTranscriber {
                        for try await r in t.results {
                            if ProcessInfo.processInfo.environment["SPEAK_DEBUG"] != nil {
                                FileHandle.standardError.write("  [\(r.isFinal ? "F" : "v") \(String(format: "%.2f", r.range.start.seconds))+\(String(format: "%.2f", r.range.duration.seconds))] \(String(r.text.characters))\n".data(using: .utf8)!)
                            }
                            cont.yield((r.text, r.isFinal))
                        }
                    }
                    cont.finish()
                } catch { cont.finish(throwing: error) }
            }
            cont.onTermination = { _ in task.cancel() }
        }
    }

    private func ingest(_ attributed: AttributedString, isFinal: Bool) {
        let text = String(attributed.characters)
        lock.lock()
        if isFinal {
            for run in attributed.runs {
                guard let c = run.transcriptionConfidence else { continue }
                let n = attributed[run.range].characters.filter { $0.isLetter || $0.isNumber }.count
                confSum += c * Double(n); confChars += n
            }
        }
        if isFinal, voiceMap != nil {
            var any = false
            for run in attributed.runs {
                let piece = String(attributed[run.range].characters)
                guard let r = run.audioTimeRange else { timedComplete = false; continue }
                timed.append(.init(piece, r.start.seconds, r.end.seconds)); any = true
            }
            if !any, !text.trimmingCharacters(in: .whitespaces).isEmpty { timedComplete = false }
        }
        if isFinal {
            finalized = Self.join(finalized, text)
            volatile = ""
        } else {
            volatile = text
        }
        let live = Self.join(finalized, volatile)
        lock.unlock()
        onPartial?(live)
    }

    static func join(_ a: String, _ b: String) -> String {
        if a.isEmpty { return b.trimmingCharacters(in: .whitespaces) }
        if b.isEmpty { return a }
        if a.last!.isWhitespace || b.first!.isWhitespace { return a + b }
        return a + " " + b
    }

    func feed(_ buffer: AVAudioPCMBuffer) {
        continuation.yield(AnalyzerInput(buffer: buffer))
        if let map = voiceMap, let mono = Self.mono(buffer) { mapQueue.async { map.push(mono) } }
    }

    static func mono(_ b: AVAudioPCMBuffer) -> [Float]? {
        let n = Int(b.frameLength)
        if let f = b.floatChannelData { return Array(UnsafeBufferPointer(start: f[0], count: n)) }
        if let i = b.int16ChannelData {
            var out = [Float](repeating: 0, count: n)
            vDSP.convertElements(of: UnsafeBufferPointer(start: i[0], count: n), to: &out)
            return vDSP.divide(out, 32768)
        }
        return nil
    }

    /// End of speech: flush the model and return the final transcript.
    func finish() async -> String {
        // People let go of the key as the last word ends. 300 ms of silence lets the
        // model commit that word instead of dropping it (costs ~2 ms to process).
        if let pad = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: AVAudioFrameCount(format.sampleRate * 0.3)) {
            pad.frameLength = pad.frameCapacity   // zero-filled
            continuation.yield(AnalyzerInput(buffer: pad))
        }
        continuation.finish()
        await runTask.value
        try? await analyzer.finalizeAndFinishThroughEndOfInput()
        await resultsTask.value
        let all = lock.withLock { Self.join(finalized, volatile) }
        unfiltered = all
        guard let map = voiceMap else { return all }
        mapQueue.sync {}   // every buffer analyzed
        let (words, complete, leftover) = lock.withLock { (timed, timedComplete, volatile) }
        guard complete, leftover.isEmpty, !words.isEmpty else { voiceLockNote = "no word timings: kept all"; return all }
        let verdict = VoiceLock.judge(words, map: map, profile: profile)
        voiceLockNote = verdict.note
        guard !verdict.dropped.isEmpty else { return all }
        voiceLockDropped = verdict.dropped.map(\.text)
        return VoiceLock.join(verdict.kept)
    }

    func cancel() {
        continuation.finish()
        let analyzer = self.analyzer
        let rt = resultsTask
        Task {
            await analyzer.cancelAndFinishNow()
            rt?.cancel()
        }
    }
}
