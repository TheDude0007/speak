import Foundation
import Accelerate

/// Voice Lock: only the person dictating gets typed.
///
/// Background speech (a coworker, a call on speaker, the TV) ends up in your text
/// because the recognizer hears it too. Voice Lock does not touch the audio the
/// recognizer gets, so your own words are recognized exactly as before. Alongside
/// it, `VoiceMap` keeps a small per-frame picture of the audio (loudness + 12
/// cepstral coefficients, 20 ms frames). At key-up, each word is compared with what
/// Speak has learned about your voice, and only words that clearly aren't you go.
///
/// Loudness is never a reason to remove a word. Recordings of a real person showed
/// why: people trail off 15 dB below their own voice, while a nearby speaker can be
/// just as loud as they are. Until it has learned your voice, or if it can't find
/// you in a dictation, it keeps everything: dropping a word you said is worse than
/// letting a stray one through. A voice very similar to yours is kept, too.
public final class VoiceMap: @unchecked Sendable {
    public struct Frame: Sendable {
        public var db: Float
        public var cep: [Float]
    }

    public let sampleRate: Double
    let frameLen: Int
    static let fftSize = 512
    static let bands = 26
    static let coeffs = 12

    private var pending: [Float] = []
    public private(set) var frames: [Frame] = []
    private let lock = NSLock()
    private let dft: vDSP.DiscreteFourierTransform<Float>?
    private let window: [Float]
    private let melBank: [[Float]]     // bands x (fft/2)
    private let dct: [[Float]]         // coeffs x bands

    public init(sampleRate: Double) {
        self.sampleRate = sampleRate
        frameLen = max(64, Int(sampleRate * 0.02))
        dft = try? vDSP.DiscreteFourierTransform(previous: nil, count: Self.fftSize, direction: .forward,
                                                 transformType: .complexComplex, ofType: Float.self)
        window = vDSP.window(ofType: Float.self, usingSequence: .hanningDenormalized, count: frameLen, isHalfWindow: false)
        melBank = Self.mel(bands: Self.bands, fft: Self.fftSize, rate: sampleRate)
        dct = (1...Self.coeffs).map { k in
            (0..<Self.bands).map { n in cos(Float.pi * Float(k) * (Float(n) + 0.5) / Float(Self.bands)) }
        }
    }

    public var duration: Double { Double(lock.withLock { frames.count }) * 0.02 }

    /// Mono float samples (any chunk size), in recognizer order.
    public func push(_ samples: [Float]) {
        lock.lock(); defer { lock.unlock() }
        pending += samples
        var i = 0
        while pending.count - i >= frameLen {
            frames.append(analyze(Array(pending[i..<(i + frameLen)])))
            i += frameLen
        }
        if i > 0 { pending.removeFirst(i) }
    }

    private func analyze(_ x: [Float]) -> Frame {
        var rms: Float = 0
        vDSP_rmsqv(x, 1, &rms, vDSP_Length(x.count))
        let db = 20 * log10(max(rms, 1e-7))
        guard db > -62, let dft else { return Frame(db: db, cep: []) }
        var re = [Float](repeating: 0, count: Self.fftSize), im = re
        let w = vDSP.multiply(x, window)
        for k in 0..<min(w.count, Self.fftSize) { re[k] = w[k] }
        var oRe = re, oIm = im
        dft.transform(inputReal: re, inputImaginary: im, outputReal: &oRe, outputImaginary: &oIm)
        im.removeAll()
        let half = Self.fftSize / 2
        var power = [Float](repeating: 0, count: half)
        for k in 0..<half { power[k] = oRe[k] * oRe[k] + oIm[k] * oIm[k] }
        let logMel = melBank.map { f -> Float in log(max(vDSP.dot(f, power), 1e-10)) }
        let cep = dct.map { vDSP.dot($0, logMel) }
        return Frame(db: db, cep: cep)
    }

    static func mel(bands: Int, fft: Int, rate: Double) -> [[Float]] {
        func hz2mel(_ f: Double) -> Double { 2595 * log10(1 + f / 700) }
        func mel2hz(_ m: Double) -> Double { 700 * (pow(10, m / 2595) - 1) }
        let lo = hz2mel(100), hi = hz2mel(min(7000, rate / 2 - 100))
        let pts = (0...(bands + 1)).map { mel2hz(lo + (hi - lo) * Double($0) / Double(bands + 1)) }
        let bin = { (f: Double) in f * Double(fft) / rate }
        return (0..<bands).map { b in
            let l = bin(pts[b]), c = bin(pts[b + 1]), r = bin(pts[b + 2])
            return (0..<(fft / 2)).map { k in
                let x = Double(k)
                if x <= l || x >= r { return 0 }
                return Float(x < c ? (x - l) / (c - l) : (r - x) / (r - c))
            }
        }
    }

    /// Voiced frame numbers, grouped into stretches split at gaps longer than 140 ms.
    public func stretches() -> [[Int]] { Self.stretches(lock.withLock { frames }) }

    static func stretches(_ fr: [Frame]) -> [[Int]] {
        guard fr.count > 10 else { return [] }
        let sorted = fr.map(\.db).sorted()
        // Above the background, but never close to the speech itself: when someone talks
        // without pausing, the quietest tenth *is* speech.
        let loud = sorted[min(sorted.count - 1, sorted.count * 9 / 10)]
        let threshold = max(min(sorted[sorted.count / 10] + 9, loud - 20), -52)
        var out: [[Int]] = [], run: [Int] = []
        for (i, f) in fr.enumerated() where f.db > threshold && !f.cep.isEmpty {
            if let last = run.last, i - last > 8 { out.append(run); run = [] }
            run.append(i)
        }
        out.append(run)
        return out.filter { $0.count >= 12 }   // shorter than 0.24 s is a click, not speech
    }

    func snapshot() -> [Frame] { lock.withLock { frames } }
}

public enum VoiceLock {
    public struct TimedWord: Sendable, Equatable {
        public var text: String
        public var start: Double
        public var end: Double
        public init(_ text: String, _ start: Double, _ end: Double) { self.text = text; self.start = start; self.end = end }
    }

    public struct Verdict: Sendable {
        public var kept: [TimedWord]
        public var dropped: [TimedWord] = []
        public var note: String
    }

    /// Voiced frames per comparison (1.5 s). Shorter windows measure which sounds
    /// were said more than who said them.
    static let window = 75
    /// Distance from your profile at which a word is someone else's. Measured through
    /// a real mic: the owner's own speech, quiet and trailing off, peaked at 0.63;
    /// another voice never went under 0.83.
    public static let notYou: Float = 0.74
    /// Where one voice hands over to another mid-breath, the window holds both, so the
    /// score crosses the middle. Words past the middle, in the same unbroken stretch as
    /// words that clearly aren't you, go with them instead of leaving fragments.
    static let handover: Float = 0.65
    /// Distance under which a window is confidently you.
    public static let you: Float = 0.5

    public static func judge(_ words: [TimedWord], map: VoiceMap, profile: VoiceProfile?) -> Verdict {
        guard let profile, profile.isMature else { return Verdict(kept: words, note: "still learning your voice: kept all") }
        let frames = map.snapshot(), runs = VoiceMap.stretches(frames)
        let all = runs.flatMap { $0 }
        guard all.count >= 30 else { return Verdict(kept: words, note: "too little speech to tell: kept all") }
        // You have to be in there somewhere. If not, you may be on a new mic or have a cold.
        let heardYou = stride(from: 0, to: max(1, all.count - window + 1), by: 10).contains {
            profile.distance(frames, all[$0..<min(all.count, $0 + window)]) < you
        }
        guard heardYou else { return Verdict(kept: words, note: "couldn't find your voice: kept all") }
        var scored: [(d: Float, stretch: Int?)] = [], trace: [String] = []
        for w in words {
            let mid = Int((w.start + w.end) / 2 / 0.02)
            // Stay inside the stretch the word belongs to when it is long enough, so a
            // pause between two people isn't blurred; otherwise use the speech around it.
            let own = runs.firstIndex { $0[0] - 5 <= mid && mid <= $0[$0.count - 1] + 5 }
            let pool = own.map { runs[$0].count >= window ? runs[$0] : all } ?? all
            let at = pool.firstIndex { $0 >= mid } ?? pool.count
            let lo = max(0, min(at - window / 2, pool.count - window))
            let d = profile.distance(frames, pool[lo..<min(pool.count, lo + window)])
            trace.append(String(format: "%@ %.2f", w.text.trimmingCharacters(in: .whitespaces), d))
            scored.append((d, own))
        }
        var out = scored.map { $0.d >= notYou }
        func spread(_ order: [Int], from step: Int) {
            for i in order where !out[i] && scored[i].d >= handover {
                let j = i + step
                if out.indices.contains(j), out[j], let s = scored[i].stretch, s == scored[j].stretch { out[i] = true }
            }
        }
        spread(Array(words.indices), from: -1)
        spread(words.indices.reversed(), from: 1)
        let kept = words.indices.filter { !out[$0] }.map { words[$0] }
        let dropped = words.indices.filter { out[$0] }.map { words[$0] }
        let detail = " [" + trace.joined(separator: ", ") + "]"
        // Never strip a whole dictation.
        if !kept.contains(where: { $0.text.contains(where: \.isLetter) }) { return Verdict(kept: words, note: "nothing left: kept all" + detail) }
        return Verdict(kept: kept, dropped: dropped, note: (dropped.isEmpty ? "only you" : "another voice") + detail)
    }

    /// Joins recognizer runs back into text and tidies the seams a removal leaves
    /// ("Friday morning. And remind" stays; ". ." / leading punctuation go).
    public static func join(_ words: [TimedWord]) -> String {
        var s = ""
        for w in words {
            let t = w.text
            if s.isEmpty { s = t.trimmingCharacters(in: .whitespaces); continue }
            if t.first.map({ $0.isWhitespace || ",.;:!?)".contains($0) }) == true || s.last?.isWhitespace == true { s += t }
            else { s += " " + t }
        }
        s = s.replacingOccurrences(of: "\\s+", with: " ", options: .regularExpression)
        s = s.replacingOccurrences(of: "\\s+([,.;:!?])", with: "$1", options: .regularExpression)
        s = s.replacingOccurrences(of: "([.!?])[.,;:]+", with: "$1", options: .regularExpression)
        return s.trimmingCharacters(in: CharacterSet.whitespaces.union(CharacterSet(charactersIn: ",;:")))
    }
}

/// What Speak knows about your voice on one microphone: the average and spread of 12
/// cepstral coefficients. 24 numbers and a duration; no audio, and not enough to
/// rebuild or imitate a voice.
public struct VoiceProfile: Codable, Sendable, Equatable {
    public private(set) var mean = [Float](repeating: 0, count: VoiceMap.coeffs)
    public private(set) var meanSq = [Float](repeating: 0, count: VoiceMap.coeffs)
    public private(set) var seconds: Double = 0

    public init() {}

    /// Enough of your speech to be trusted.
    public var isMature: Bool { seconds >= 12 }

    func distance(_ frames: [VoiceMap.Frame], _ idx: ArraySlice<Int>) -> Float {
        guard !idx.isEmpty else { return 0 }
        var mu = [Float](repeating: 0, count: mean.count)
        for i in idx { mu = vDSP.add(mu, frames[i].cep) }
        var sum: Float = 0
        for k in 0..<mean.count {
            sum += abs(mu[k] / Float(idx.count) - mean[k]) / max(sqrt(max(meanSq[k] - mean[k] * mean[k], 0)), 1)
        }
        return sum / Float(mean.count)
    }

    /// Folds in the speech of a dictation. Once mature, only windows that already
    /// sound like you count, and it adapts slowly (a cold or a new room, not a guest).
    public mutating func learn(_ map: VoiceMap) {
        let frames = map.snapshot(), all = VoiceMap.stretches(frames).flatMap { $0 }
        let trusted = isMature, before = self
        for lo in stride(from: 0, to: all.count, by: VoiceLock.window) {
            let idx = all[lo..<min(all.count, lo + VoiceLock.window)]
            if trusted, idx.count < VoiceLock.window || before.distance(frames, idx) >= VoiceLock.you { continue }
            for i in idx {
                let total = min(seconds, 300) + 0.02   // capped, so it never stops adapting
                let a = Float(0.02 / total)
                for k in 0..<mean.count {
                    let c = frames[i].cep[k]
                    mean[k] += (c - mean[k]) * a
                    meanSq[k] += (c * c - meanSq[k]) * a
                }
                seconds += 0.02
            }
        }
    }
}
