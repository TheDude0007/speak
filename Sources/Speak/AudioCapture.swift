import AVFoundation
import Accelerate

/// Microphone -> analyzer format, straight from the AVAudioEngine render thread.
/// (Aqua does this in a Web Audio worklet with array spread/slice copies per
/// 128-sample block, then Opus-encodes in WASM and ships it to a server. Here it is
/// one hardware-rate tap, one vDSP RMS, one AVAudioConverter call, zero network.)
///
/// Two modes:
/// * on-demand (default): the mic opens on key-down and closes on release.
/// * instant start: the mic stays open and the last ~0.5 s is kept in memory, so
///   speech that began a split second *before* the key press is captured too.
///   Nothing is stored or sent while idle; the macOS mic indicator stays on.
final class AudioCapture {
    private let engine = AVAudioEngine()
    private var converter: AVAudioConverter?
    private(set) var running = false
    private var target: AVAudioFormat?

    private let lock = NSLock()
    private var consumer: ((AVAudioPCMBuffer) -> Void)?
    private var preroll: [AVAudioPCMBuffer] = []
    private var prerollFrames: AVAudioFrameCount = 0
    var prerollSeconds: Double = 0.5
    var keepPreroll = false

    var onLevel: ((Float) -> Void)?   // 0...1, called on render thread

    /// Whisper mode: slow automatic gain (up to +18 dB) so quiet, close-mic speech
    /// reaches the recognizer at normal level. Gain only rises above the noise floor.
    var whisperBoost = false
    private var gain: Float = 1
    /// Loudest RMS seen since the last `resetPeak()`, for "didn't hear anything" detection.
    private(set) var peakRMS: Float = 0
    func resetPeak() { peakRMS = 0 }
    private var configObserver: NSObjectProtocol?

    init() {
        // Mic unplugged / AirPods connected / default input changed: AVAudioEngine stops.
        // Rebuild the tap on the new device and keep feeding the same session.
        configObserver = NotificationCenter.default.addObserver(forName: .AVAudioEngineConfigurationChange, object: engine, queue: .main) { [weak self] _ in
            guard let self, let target = self.target else { return }
            let wasRunning = self.running
            Log.write("audio: device/config changed (running=\(wasRunning)), rebuilding input")
            self.engine.stop()
            self.running = false
            self.teardown()
            if wasRunning { try? self.start(target: target) } else { try? self.preload(target: target) }
        }
    }

    private var tapInstalled = false

    /// Build the input tap, converter and audio graph ahead of time (no mic I/O, so
    /// no mic indicator). A key press then only has to call `engine.start()`:
    /// measured 28 ms instead of ~130 ms on a MacBook Pro.
    func preload(target: AVAudioFormat) throws {
        if tapInstalled, self.target == target { return }
        if tapInstalled { teardown() }
        self.target = target
        let input = engine.inputNode
        let inFormat = input.outputFormat(forBus: 0)
        guard inFormat.sampleRate > 0, inFormat.channelCount > 0 else {
            throw NSError(domain: "Speak", code: 1, userInfo: [NSLocalizedDescriptionKey: "No microphone input available."])
        }
        converter = inFormat != target ? AVAudioConverter(from: inFormat, to: target) : nil
        Log.write("audio: input \(inFormat) -> \(target), converter=\(converter != nil)")
        let ratio = target.sampleRate / inFormat.sampleRate

        // ~20 ms at 48 kHz: low latency without excess wakeups.
        input.installTap(onBus: 0, bufferSize: 1024, format: inFormat) { [weak self] buffer, _ in
            guard let self else { return }
            let live = self.lock.withLock { self.consumer != nil }
            if let ch = buffer.floatChannelData?[0] {
                let n = vDSP_Length(buffer.frameLength)
                var rms: Float = 0
                vDSP_rmsqv(ch, 1, &rms, n)
                if self.whisperBoost {
                    // target ≈ -24 dBFS; ignore the noise floor (< -60 dBFS); ~0.2 s attack
                    let want: Float = rms > 0.001 ? min(max(0.063 / rms, 1), 8) : 1
                    self.gain += (want - self.gain) * (want < self.gain ? 0.5 : 0.1)
                    if self.gain > 1.01 {
                        var g = self.gain, lo: Float = -1, hi: Float = 1
                        for c in 0..<Int(buffer.format.channelCount) {
                            if let p = buffer.floatChannelData?[c] { vDSP_vsmul(p, 1, &g, p, 1, n); vDSP_vclip(p, 1, &lo, &hi, p, 1, n) }
                        }
                        rms *= self.gain
                    }
                }
                if live {
                    self.peakRMS = max(self.peakRMS, rms)
                    if let onLevel = self.onLevel {
                        let db = 20 * log10(max(rms, 1e-7))   // -50..-5 dBFS -> 0..1
                        onLevel(min(max((db + 50) / 45, 0), 1))
                    }
                }
            }
            var outBuf = buffer
            if let converter = self.converter {
                let capacity = AVAudioFrameCount((Double(buffer.frameLength) * ratio).rounded(.up)) + 32
                guard let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: capacity) else { return }
                var fed = false
                var err: NSError?
                converter.convert(to: out, error: &err) { _, status in
                    if fed { status.pointee = .noDataNow; return nil }
                    fed = true
                    status.pointee = .haveData
                    return buffer
                }
                guard err == nil, out.frameLength > 0 else { return }
                outBuf = out
            }
            self.route(outBuf)
        }
        tapInstalled = true
        engine.prepare()
    }

    func start(target: AVAudioFormat) throws {
        if running, self.target == target { return }
        if running { stop() }
        try preload(target: target)
        do { try engine.start() } catch {
            teardown()
            throw error
        }
        running = true
    }

    private func teardown() {
        if tapInstalled { engine.inputNode.removeTap(onBus: 0) }
        tapInstalled = false
        converter = nil
    }

    private func route(_ buf: AVAudioPCMBuffer) {
        lock.lock()
        if let consumer {
            lock.unlock()
            consumer(buf)
            return
        }
        if keepPreroll, let target {
            preroll.append(buf)
            prerollFrames += buf.frameLength
            let maxFrames = AVAudioFrameCount(target.sampleRate * prerollSeconds)
            while prerollFrames > maxFrames, let first = preroll.first {
                prerollFrames -= first.frameLength
                preroll.removeFirst()
            }
        }
        lock.unlock()
    }

    /// Start delivering audio to `consumer`, beginning with any buffered pre-roll.
    func attach(_ consumer: @escaping (AVAudioPCMBuffer) -> Void) {
        lock.lock()
        let backlog = preroll
        preroll.removeAll(); prerollFrames = 0
        // Deliver backlog before going live; the render thread blocks on `lock` meanwhile, so order is preserved.
        for b in backlog { consumer(b) }
        self.consumer = consumer
        lock.unlock()
    }

    func detach() {
        lock.withLock {
            consumer = nil
            preroll.removeAll(); prerollFrames = 0
        }
    }

    func stop() {
        detach()
        guard running else { return }
        engine.stop()
        converter?.reset()
        running = false
        // Re-arm for the next press, off the critical path.
        DispatchQueue.main.async { [weak self] in
            guard let self, !self.running, self.tapInstalled else { return }
            self.engine.prepare()
        }
    }
}
