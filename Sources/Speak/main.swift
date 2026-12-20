import AppKit
@preconcurrency import AVFoundation
import Speech
import ServiceManagement
import SpeakCore
import Carbon

@MainActor
final class AppController: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = Store.shared
    private let engine = SpeechEngine()
    private let audio = AudioCapture()
    private let tap = HotkeyTap()
    private let hud = HUD()
    private var machine = HotkeyMachine()
    private var session: DictationSession?
    private var tapTimer: DispatchWorkItem?
    private var statusItem: NSStatusItem!
    private var engineStatus = "Starting…" { didSet { welcome.model.engineStatus = "Speech engine: " + engineStatus } }
    private let welcome = WelcomeWindow()
    private var lastLatencyMs: Int?

    // MARK: lifecycle

    func applicationDidFinishLaunching(_ note: Notification) {
        Log.scrubOldTranscripts()
        _ = store.history   // encrypts a pre-3.0 history file right away
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)
        setIcon(recording: false)
        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu

        engine.onStateChange = { [weak self] s in
            guard let self else { return }
            switch s {
            case .idle: self.engineStatus = "Idle"
            case .preparing(let m): self.engineStatus = m
            case .ready: self.engineStatus = "Ready — on-device (\(self.engine.locale.identifier))"; self.armInstantStart()
            case .failed(let m): self.engineStatus = "Speech error: \(m)"; self.hud.flash(m, seconds: 5)
            }
        }

        Polisher.customInstructions = { Store.shared.dictionary().instructions }
        AVCaptureDevice.requestAccess(for: .audio) { _ in }
        SFSpeechRecognizer.requestAuthorization { _ in }
        reloadEngine()

        wireHotkey()
        welcome.model.hotkeyTitle = store.hotkey.title
        welcome.model.fixGlobe = { [weak self] in self?.fixGlobeKey() }
        let firstRun = !UserDefaults.standard.bool(forKey: "onboarded")
        if firstRun || !welcome.model.allRequiredGranted {
            UserDefaults.standard.set(true, forKey: "onboarded")
            welcome.show()   // explains each permission instead of a pile of system prompts
        }
        if !Inserter.isTrusted { pollForTrust() }
        hud.model.showText = store.liveText
        Inserter.typingEnabled = store.typeWithoutClipboard
        Inserter.onMissed = { [weak self] text in self?.hold(text, "Couldn't type that here") }
        // ⌃⌘V: paste the last dictation again (same default as Aqua).
        if let hk = GlobalHotKey(keyCode: 9, modifiers: UInt32(cmdKey | controlKey), handler: { [weak self] in self?.pasteLastNow() }) {
            hotkeys.append(hk)
        }
        // ⌃⌘Z: Raw Swap, between the cleaned-up text and exactly what was heard.
        if let hk = GlobalHotKey(keyCode: 6, modifiers: UInt32(cmdKey | controlKey), handler: { [weak self] in self?.rawSwap() }) {
            hotkeys.append(hk)
        }
    }
    private var hotkeys: [GlobalHotKey] = []

    private func pollForTrust() {
        // Event taps can't be created until Accessibility is granted; retry quietly.
        DispatchQueue.main.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self else { return }
            if Inserter.isTrusted { self.wireHotkey() } else { self.pollForTrust() }
        }
    }

    private func wireHotkey() {
        tap.key = store.hotkey
        tap.onDown = { [weak self] in self?.dispatch { $0.keyDown(at: CACurrentMediaTime()) } }
        tap.onUp = { [weak self] in self?.dispatch { $0.keyUp(at: CACurrentMediaTime()) } }
        tap.onOtherKey = { [weak self] in self?.dispatch { $0.otherKeyDown() } }
        tap.onEscape = { [weak self] in self?.dispatch { $0.escape() } }
        tap.start()
    }

    private func dispatch(_ f: (inout HotkeyMachine) -> [HotkeyMachine.Action]) {
        let actions = f(&machine)
        if !actions.isEmpty { Log.write("gesture -> \(actions) state=\(machine.state)") }
        for action in actions {
            switch action {
            case .start: beginDictation()
            case .commit: commitDictation()
            case .cancel: cancelDictation()
            case .scheduleTapTimeout(let dt):
                tapTimer?.cancel()
                let w = DispatchWorkItem { [weak self] in self?.dispatch { $0.tapTimeout() } }
                tapTimer = w
                DispatchQueue.main.asyncAfter(deadline: .now() + dt, execute: w)
            }
        }
        if machine.state == .handsFree, session != nil, hud.model.mode == .listening {
            hud.model.mode = .handsFree
            startIdleWatch()
        }
    }

    /// Hands-free left on by mistake: after 2 minutes without new words, a warning; 30 s later it stops.
    private func startIdleWatch() {
        idle = IdleWatch(start: CACurrentMediaTime())
        idleTimer?.invalidate()
        idleTimer = Timer.scheduledTimer(withTimeInterval: 5, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session != nil, self.machine.state == .handsFree, var w = self.idle else { self?.stopIdleWatch(); return }
                let a = w.tick(at: CACurrentMediaTime())
                self.idle = w
                switch a {
                case .none: break
                case .warn:
                    Log.write("hands-free: no new words for 2 min, warning")
                    if self.store.sounds { self.play("Tink") }
                    self.hud.model.text = "Still listening? No new words for 2 minutes. Tap fn to finish, or I'll stop in 30 s."
                case .stop:
                    Log.write("hands-free: stopped after no new words")
                    self.machine.reset()
                    self.commitDictation()
                }
            }
        }
    }
    private func stopIdleWatch() { idleTimer?.invalidate(); idleTimer = nil; idle = nil }

    private static func windowTitle(_ el: AXUIElement?) -> String? {
        guard let el else { return nil }
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &win) == .success, let win,
              CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        var t: CFTypeRef?
        AXUIElementCopyAttributeValue(win as! AXUIElement, kAXTitleAttribute as CFString, &t)
        return t as? String
    }

    private static func document(_ el: AXUIElement?) -> URL? {
        guard let el else { return nil }
        var win: CFTypeRef?
        guard AXUIElementCopyAttributeValue(el, kAXWindowAttribute as CFString, &win) == .success, let win,
              CFGetTypeID(win) == AXUIElementGetTypeID() else { return nil }
        var d: CFTypeRef?
        AXUIElementCopyAttributeValue(win as! AXUIElement, kAXDocumentAttribute as CFString, &d)
        guard let s = d as? String, let u = URL(string: s), u.isFileURL else { return nil }
        return u
    }

    /// Focus moved to another app while you talked: go back to the field you started in.
    private func returnToOrigin() async -> Bool {
        guard store.typeWhereStarted, let o = origin, let front = NSWorkspace.shared.frontmostApplication,
              front.processIdentifier != o.pid else { return true }
        guard let app = NSRunningApplication(processIdentifier: o.pid), !app.isTerminated else { return false }
        app.activate()
        if let el = o.el { AXUIElementSetAttributeValue(el, kAXFocusedAttribute as CFString, kCFBooleanTrue) }
        for _ in 0..<25 {
            try? await Task.sleep(nanoseconds: 20_000_000)
            if NSWorkspace.shared.frontmostApplication?.processIdentifier == o.pid {
                guard let el = o.el else { return true }
                if let f = Inserter.focusedElement(), CFEqual(f, el) { return true }
            }
        }
        // The app is in front but its field didn't take focus again: only fine without a known field.
        return NSWorkspace.shared.frontmostApplication?.processIdentifier == o.pid && o.el == nil
    }

    // MARK: dictation

    private var pipeline: Pipeline?
    private var snapTask: Task<Inserter.Snapshot, Never>?
    private var editTarget: String?
    private var keyDownAt: CFTimeInterval = 0
    private var micID = ""
    private var learnWork: [DispatchWorkItem] = []
    private var swap: RawSwap?
    private var voiceWork: DispatchWorkItem?
    /// Words that weren't typed (unclear, no text box, focus lost): ⌃⌘V types them.
    private var held: String?
    private var lastTyped: String?
    /// The field you started talking into, so the words go there even if focus moves.
    private var origin: (el: AXUIElement?, pid: pid_t)?
    private var secureTimer: Timer?
    private var idle: IdleWatch?
    private var idleTimer: Timer?
    private var lastPartial = ""
    private var project: Projects.Found?

    private func hold(_ text: String, _ why: String) {
        held = text
        let preview = text.count > 60 ? String(text.prefix(60)) + "…" : text
        hud.flash("\(why): “\(preview)” · ⌃⌘V types it", seconds: 3.5)
        Log.write("held for ⌃⌘V (\(why)), \(text.count) chars")
    }

    private func beginDictation() {
        guard session == nil else { return }
        keyDownAt = CACurrentMediaTime()
        let focused = Inserter.isTrusted ? Inserter.focusedElement() : nil
        if Inserter.isSecure(focused) {
            machine.reset()
            hud.flash("Password field: Speak doesn't listen here", seconds: 2)
            Log.write("begin: refused, password field")
            return
        }
        let frontApp = NSWorkspace.shared.frontmostApplication
        origin = frontApp.map { (focused, $0.processIdentifier) }
        learnFromLastInsertion()   // you may have fixed the last dictation by hand
        let dict = store.dictionary()
        let wantContext = store.contextAware
        let snap = Task.detached(priority: .userInitiated) { Inserter.snapshot(wantContext: wantContext) }
        snapTask = snap
        editTarget = nil
        // The code project behind an editor or a coding agent's terminal (indexed in the background).
        project = nil
        if wantContext, store.appStyles, WritingStyle.resolve(bundleID: frontApp?.bundleIdentifier, overrides: dict.styles) == .code {
            project = Projects.shared.current(app: frontApp, windowTitle: Self.windowTitle(focused), document: Self.document(focused))
        }
        let projTerms = (project?.project).map { $0.fileStems(limit: 15) + $0.recognizerTerms(limit: 35) } ?? []
        let ctx: (@Sendable () async -> [String])? = wantContext ? { @Sendable () async -> [String] in let v = await snap.value; return ContextHarvester.terms(from: v.context) + projTerms } : nil
        micID = store.voiceLock ? Microphone.currentID : ""
        guard let s = engine.makeSession(vocabulary: dict.biasing, context: ctx, voiceLock: store.voiceLock, profile: store.voice(mic: micID)) else {
            Log.write("begin: engine not ready (\(engineStatus))")
            machine.reset()
            hud.flash(engineStatus)
            return
        }
        let front = NSWorkspace.shared.frontmostApplication
        var cfg = Pipeline.Config()
        cfg.cleaner = store.cleanerOptions()
        cfg.snippets = dict.snippets
        cfg.names = dict.biasing
        cfg.style = store.appStyles ? WritingStyle.resolve(bundleID: front?.bundleIdentifier, overrides: dict.styles) : .standard
        cfg.voiceCommands = store.voiceCommands
        cfg.backtrack = store.backtrack
        cfg.claude = store.aiPolish && Keychain.apiKey != nil
        cfg.grammar = store.smartGrammar && SmartGrammar.shared.isAvailable
        cfg.engineNeedsPeriod = engine.aiPunctuation
    cfg.finalPeriod = ProcessInfo.processInfo.environment["SPEAK_FINAL_PERIOD"] != nil
        cfg.finalPeriod = store.finalPeriod
        cfg.appName = front?.localizedName
        if let pr = project {
            cfg.agent = pr.agent
            cfg.files = pr.project?.files ?? []
            cfg.identifiers = pr.project?.identifiers ?? []
        }
        let p = Pipeline(cfg)
        pipeline = p
        let speculate = store.speculative
        lastPartial = ""
        s.onPartial = { [weak self] text in
            if let self, text != self.lastPartial { self.lastPartial = text; self.idle?.heardWords(at: CACurrentMediaTime()) }
            self?.hud.pushText(text)
            if speculate { DispatchQueue.main.async { self?.pipeline?.live(text) } }
        }
        audio.onLevel = { [weak self] v in self?.hud.pushLevel(v) }
        audio.whisperBoost = store.whisperMode
        do {
            try audio.start(target: s.format)
            audio.resetPeak()
            audio.attach { [weak s] buf in s?.feed(buf) }
        } catch {
            Log.write("begin: mic error \(error)")
            s.cancel()
            machine.reset()
            hud.flash("Mic error: \(error.localizedDescription)")
            return
        }
        session = s
        Log.write("begin: recording (engine=\(engine.engineName), style=\(cfg.style.rawValue)\(cfg.agent.map { ", agent=" + $0 } ?? "")\(cfg.files.isEmpty ? "" : ", project \(cfg.files.count) files"), mic start \(Int((CACurrentMediaTime() - keyDownAt) * 1000)) ms)")
        // If a password field takes focus while you talk, stop at once and throw the audio away.
        secureTimer?.invalidate()
        secureTimer = Timer.scheduledTimer(withTimeInterval: 0.3, repeats: true) { [weak self] _ in
            MainActor.assumeIsolated {
                guard let self, self.session != nil, Inserter.focusIsSecure() else { return }
                Log.write("password field took focus: recording discarded")
                self.machine.reset()
                self.cancelDictation()
                self.hud.flash("Password field: stopped, nothing kept", seconds: 2)
            }
        }
        setIcon(recording: true)
        hud.show(.listening)
        if store.sounds { play("Tink") }
        // Edit Mode: text was selected when you started talking.
        if store.editMode {
            Task { @MainActor [weak self] in
                let v = await snap.value
                guard let self, self.session === s, let sel = v.selection, !v.wholeSingleLineField else { return }
                self.editTarget = sel
                p.cancel()
                self.pipeline?.disableSpeculation()
                if self.hud.model.mode == .listening { self.hud.model.mode = .editing }
                Log.write("begin: edit mode (\(sel.count) chars selected)")
            }
        }
    }

    private func commitDictation() {
        guard let s = session, let p = pipeline else { return }
        session = nil; pipeline = nil
        secureTimer?.invalidate(); secureTimer = nil
        stopIdleWatch()
        let spoke = CACurrentMediaTime() - keyDownAt
        releaseMic()
        setIcon(recording: false)
        let peak = audio.peakRMS
        hud.show(.finishing, text: hud.model.text)
        let t0 = CACurrentMediaTime()
        let snapTask = self.snapTask
        let mic = micID
        let editTarget = self.editTarget
        Task { @MainActor in
            let raw = await s.finish()
            let tRaw = CACurrentMediaTime()
            Log.write("raw: \(Log.redact(raw)) (bias \(s.biasTerms.count) terms)")
            guard !raw.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty else {
                p.cancel()
                if peak < 0.002, spoke > 0.6 {
                    hud.flash("Didn't hear anything — the microphone is silent. Check the input device or mute switch.", seconds: 4)
                } else { hud.hide() }
                return
            }
            if let sel = editTarget {
                await runEdit(selection: sel, instruction: TextCleaner(options: store.cleanerOptions()).clean(raw), t0: t0)
                return
            }
            if p.config.style == .code, let snap = await snapTask?.value {
                p.config.identifiers = ContextHarvester.terms(from: snap.context, limit: 300)
            }
            let out = await p.finish(raw: raw)
            if !out.learned.isEmpty {
                let new = store.learn(out.learned)
                if !new.isEmpty { Log.write("learned \(new.count) spelled word(s)") }
            }
            if out.text.isEmpty {
                if out.pressReturn { Inserter.pressReturn(); Log.write("voice command: Return") }
                hud.hide(); return
            }
            var text = out.text
            // Garbage guard: unclear, or mostly someone else's voice -> show it, don't type it.
            let verdict = GarbageGuard.judge(confidence: s.confidence, kept: Splice.wordCount(raw), dropped: s.voiceLockDropped.count)
            if store.garbageGuard, verdict.hold, !out.verbatim {
                Log.write("garbage guard: not typed (\(verdict.reason), confidence \(s.confidence.map { String(format: "%.2f", $0) } ?? "?"))")
                voiceWork?.cancel(); voiceWork = nil
                hold(text, "Not typed, \(verdict.reason)")
                return
            }
            if !(await returnToOrigin()) {
                hold(text, "The field you started in isn't available")
                return
            }
            if store.smartSpacing, !out.verbatim { text = SmartJoin.adapt(text, after: Inserter.textBeforeCaret()) }
            let method = Inserter.insert(text)
            if method == .refused {
                Log.write("insert: refused, password field")
                hud.flash("Password field: nothing typed", seconds: 2)
                return
            }
            held = nil
            lastTyped = text
            let heard = s.unfiltered.isEmpty ? raw : s.unfiltered
            swap = out.verbatim ? nil : RawSwap(cleaned: text, heard: store.smartSpacing ? SmartJoin.adapt(heard, after: nil) : heard)
            if out.pressReturn {
                DispatchQueue.main.asyncAfter(deadline: .now() + (method == .paste ? 0.12 : 0.03)) { Inserter.pressReturn() }
            }
            let ms = Int((CACurrentMediaTime() - t0) * 1000)
            lastLatencyMs = ms
            Log.write("inserted via \(method.rawValue) [\(out.source), finalize \(Int((tRaw - t0) * 1000)) ms, grammar \(out.grammarMs) ms, reused \(out.speculatedWords) words from \(p.speculationRuns) live passes, total \(ms) ms\(out.pressReturn ? ", +Return" : "")]: \(Log.redact(text))")
            let removed = s.voiceLockDropped
            // Nothing typed while macOS Secure Input is on goes to history; card and ID numbers are masked.
            if !IsSecureEventInputEnabled() {
                store.add(.init(date: Date(), text: Sensitive.maskForHistory(out.text), raw: Sensitive.maskForHistory(raw), latencyMs: ms, app: p.config.appName,
                                heard: removed.isEmpty ? nil : Sensitive.maskForHistory(s.unfiltered)))
            }
            // Learn the voice a little later: if you Raw Swap, something was off, so it doesn't count.
            voiceWork?.cancel(); voiceWork = nil
            if let map = s.voiceMap {
                let w = DispatchWorkItem { [weak self] in self?.store.learnVoice(map, mic: mic) }
                voiceWork = w
                DispatchQueue.main.asyncAfter(deadline: .now() + 20, execute: w)
            }
            store.recordStats(words: Splice.wordCount(out.text), seconds: spoke)
            if removed.isEmpty { hud.hide(after: 0.05) } else {
                Log.write("voice lock: removed \(removed.count) words")
                hud.flash("Voice Lock left out \(removed.count) word\(removed.count == 1 ? "" : "s") from another voice. ⌃⌘Z puts them back.", seconds: 2.5)
            }
            if store.autoLearn { scheduleLearning() }
        }
    }

    private func runEdit(selection: String, instruction: String, t0: CFTimeInterval) async {
        hud.show(.finishing, text: "Editing: \(instruction)")
        var result: String?
        if store.aiPolish, Keychain.apiKey != nil { result = try? await Polisher.edit(selection: selection, instruction: instruction) }
        if result == nil {
            let prefs = store.dictionary().instructions
            result = await SmartGrammar.shared.edit(selection: selection, instruction: instruction, customInstructions: prefs)
        }
        guard let result else {
            hud.flash(SmartGrammar.shared.isAvailable ? "Edit failed — selection left unchanged" : "Edit Mode needs Apple Intelligence or a Claude key", seconds: 3)
            return
        }
        let method = Inserter.insert(result)
        swap = nil
        let ms = Int((CACurrentMediaTime() - t0) * 1000)
        lastLatencyMs = ms
        Log.write("edit via \(method.rawValue) in \(ms) ms: \(Log.redact(instruction)) -> \(Log.redact(result))")
        store.add(.init(date: Date(), text: result, raw: "[edit] " + instruction, latencyMs: ms, app: NSWorkspace.shared.frontmostApplication?.localizedName))
        hud.hide(after: 0.05)
    }

    // MARK: learning from your corrections

    private func scheduleLearning() {
        learnWork.forEach { $0.cancel() }
        learnWork = [8.0, 30.0].map { delay in
            let w = DispatchWorkItem { [weak self] in self?.learnFromLastInsertion() }
            DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: w)
            return w
        }
    }

    private func learnFromLastInsertion() {
        guard store.autoLearn, Inserter.lastInsertion != nil else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            guard let pair = Inserter.currentTextAtLastInsertion() else { return }
            let fixes = EditLearner.corrections(inserted: pair.inserted, current: pair.now)
            guard !fixes.isEmpty else { return }
            DispatchQueue.main.async {
                guard let self else { return }
                let new = self.store.learn(fixes.map(\.to))
                Inserter.lastInsertion = nil
                guard !new.isEmpty else { return }
                Log.write("learned from your edit: \(fixes.count) word(s)")
                if self.session == nil { self.hud.flash("Learned “\(new.joined(separator: "”, “"))”", seconds: 1.6) }
            }
        }
    }

    private func cancelDictation() {
        tapTimer?.cancel()
        secureTimer?.invalidate(); secureTimer = nil
        stopIdleWatch()
        guard let s = session else { return }
        session = nil
        pipeline?.cancel(); pipeline = nil
        releaseMic()
        s.cancel()
        setIcon(recording: false)
        hud.hide()
    }

    private var wantsAIPunctuation: Bool {
        (store.smartGrammar && SmartGrammar.shared.isAvailable) || (store.aiPolish && Keychain.apiKey != nil)
    }

    private func reloadEngine() {
        let ai = wantsAIPunctuation
        if store.smartGrammar { SmartGrammar.shared.prewarm() }
        Task { await engine.prepare(aiPunctuation: ai) }
    }

    // MARK: mic modes

    private func releaseMic() {
        if store.instantStart { audio.detach() } else { audio.stop() }
    }

    /// Instant start: keep the mic open with a 0.5 s rolling pre-roll so the first
    /// syllable is never clipped, even if you start talking as you press the key.
    private func armInstantStart() {
        audio.keepPreroll = store.instantStart
        guard store.instantStart, session == nil, let fmt = engine.analyzerFormat else {
            if !store.instantStart, session == nil {
                audio.stop()
                if let fmt = engine.analyzerFormat { try? audio.preload(target: fmt) }   // fast cold start
            }
            return
        }
        do { try audio.start(target: fmt) } catch { hud.flash("Mic error: \(error.localizedDescription)") }
    }

    // MARK: UI helpers

    private func play(_ name: String) {
        guard let snd = NSSound(named: NSSound.Name(name)) else { return }
        snd.volume = 0.25
        snd.play()
    }

    private func setIcon(recording: Bool) {
        let img = NSImage(systemSymbolName: recording ? "waveform.circle.fill" : "waveform", accessibilityDescription: "Speak")
        img?.isTemplate = true
        statusItem.button?.image = img
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()
        func item(_ title: String, _ sel: Selector?, key: String = "", state: Bool? = nil, obj: Any? = nil) -> NSMenuItem {
            let i = NSMenuItem(title: title, action: sel, keyEquivalent: key)
            i.target = self
            if let state { i.state = state ? .on : .off }
            i.representedObject = obj
            return i
        }
        let header = item("Speak — \(engineStatus)", nil)
        header.isEnabled = false
        menu.addItem(header)
        if !Inserter.isTrusted {
            menu.addItem(item("⚠︎ Grant Accessibility access…", #selector(openAXSettings)))
        }
        if let ms = lastLatencyMs {
            let l = item("Last: \(ms) ms from key-up to text", nil); l.isEnabled = false
            menu.addItem(l)
        }
        if let st = store.statsLine {
            let l = item(st, nil); l.isEnabled = false
            menu.addItem(l)
        }
        menu.addItem(.separator())

        let keyMenu = NSMenu()
        for k in HotkeyKey.allCases {
            keyMenu.addItem(item(k.title, #selector(pickHotkey(_:)), state: k == store.hotkey, obj: k.rawValue))
        }
        let keyItem = item("Dictation key", nil); keyItem.submenu = keyMenu
        menu.addItem(keyItem)
        let hint = item("Hold to talk · double-tap for hands-free · Esc cancels", nil); hint.isEnabled = false
        menu.addItem(hint)
        let hint2 = item("Select text + hold to edit it by voice · say “send it” to send", nil); hint2.isEnabled = false
        menu.addItem(hint2)
        if store.hotkey == .fn {
            menu.addItem(item("Stop 🌐 key opening emoji/dictation", #selector(fixGlobeKey)))
        }
        menu.addItem(.separator())

        let sg = item("Smart grammar & punctuation (on-device AI)", #selector(toggle(_:)), state: store.smartGrammar, obj: "smartGrammar")
        if let why = SmartGrammar.shared.unavailableReason { sg.title += " — \(why)"; sg.isEnabled = false }
        menu.addItem(sg)
        menu.addItem(item("End each dictation with a period", #selector(toggle(_:)), state: store.finalPeriod, obj: "finalPeriod"))
        menu.addItem(item("Remove filler words (um, uh)", #selector(toggle(_:)), state: store.removeFillers, obj: "removeFillers"))
        menu.addItem(item("Smart spacing & capitals", #selector(toggle(_:)), state: store.smartSpacing, obj: "smartSpacing"))
        let vl = item("Voice Lock: type only my voice", #selector(toggle(_:)), state: store.voiceLock, obj: "voiceLock")
        if store.voiceLock {
            let v = store.voice(mic: Microphone.currentID)
            if v?.isMature != true { vl.title += " — learning, \(Int(v?.seconds ?? 0)) of 12 s" }
        }
        menu.addItem(vl)
        menu.addItem(item("Forget my voice", #selector(forgetVoice)))
        menu.addItem(item("Show live transcript", #selector(toggle(_:)), state: store.liveText, obj: "liveText"))
        menu.addItem(item("Sounds", #selector(toggle(_:)), state: store.sounds, obj: "sounds"))
        menu.addItem(item("Keep history", #selector(toggle(_:)), state: store.keepHistory, obj: "keepHistory"))
        menu.addItem(item("Edit dictionary, snippets & styles…", #selector(openDictionary)))
        menu.addItem(.separator())
        let ai = SmartGrammar.shared.isAvailable
        let em = item("Edit Mode: select text, speak the change", #selector(toggle(_:)), state: store.editMode, obj: "editMode")
        if !ai && Keychain.apiKey == nil { em.title += " — needs Apple Intelligence" }
        menu.addItem(em)
        menu.addItem(item("Voice commands (“send it”, “press enter”)", #selector(toggle(_:)), state: store.voiceCommands, obj: "voiceCommands"))
        menu.addItem(item("Self-corrections (“at 2, actually 3”)", #selector(toggle(_:)), state: store.backtrack, obj: "backtrack"))
        menu.addItem(item("On-screen context (names & code on screen)", #selector(toggle(_:)), state: store.contextAware, obj: "contextAware"))
        menu.addItem(item("Learn from my corrections", #selector(toggle(_:)), state: store.autoLearn, obj: "autoLearn"))
        let learnedWords = store.dictionary().learned
        let lm = NSMenu()
        if learnedWords.isEmpty {
            let e = item("Nothing yet. Fix a word after dictating, or say “Garchar, spelled G A R C H A R”", nil); e.isEnabled = false; lm.addItem(e)
        } else {
            let h = item("Click a word to remove it; Speak won't learn it again", nil); h.isEnabled = false; lm.addItem(h)
            for w in learnedWords.reversed().prefix(60) { lm.addItem(item(w, #selector(unlearnWord(_:)), obj: w)) }
        }
        let li = item("Words Speak learned (\(learnedWords.count))", nil); li.submenu = lm
        menu.addItem(li)
        menu.addItem(item("Type without using the clipboard", #selector(toggle(_:)), state: store.typeWithoutClipboard, obj: "typeWithoutClipboard"))
        menu.addItem(item("Type into the app I started in, even if I switch", #selector(toggle(_:)), state: store.typeWhereStarted, obj: "typeWhereStarted"))
        menu.addItem(item("Don't type unclear speech or other voices (show it instead)", #selector(toggle(_:)), state: store.garbageGuard, obj: "garbageGuard"))
        menu.addItem(item("App styles (casual in chat, code-aware in editors)", #selector(toggle(_:)), state: store.appStyles, obj: "appStyles"))
        menu.addItem(item("Whisper mode (boost quiet speech)", #selector(toggle(_:)), state: store.whisperMode, obj: "whisperMode"))
        menu.addItem(item("Live grammar while you talk (faster finish)", #selector(toggle(_:)), state: store.speculative, obj: "speculative"))
        menu.addItem(.separator())
        menu.addItem(item("Instant start (mic stays ready)", #selector(toggle(_:)), state: store.instantStart, obj: "instantStart"))
        menu.addItem(item("AI polish with Claude (sends text, not audio)", #selector(toggle(_:)), state: store.aiPolish, obj: "aiPolish"))
        menu.addItem(item(Keychain.apiKey == nil ? "Set Claude API key…" : "Change Claude API key…", #selector(setAPIKey)))
        menu.addItem(.separator())

        let hist = NSMenu()
        if store.history.isEmpty {
            let e = item("Nothing yet", nil); e.isEnabled = false; hist.addItem(e)
        } else {
            for e in store.history.prefix(15) {
                let t = e.text.replacingOccurrences(of: "\n", with: " ")
                hist.addItem(item(t.count > 60 ? String(t.prefix(60)) + "…" : t, #selector(copyHistory(_:)), obj: e.text))
            }
            hist.addItem(.separator())
            hist.addItem(item("Clear history", #selector(clearHistory)))
        }
        let histItem = item("Recent (click to copy)", nil); histItem.submenu = hist
        menu.addItem(histItem)
        if let heard = store.history.first?.heard {
            menu.addItem(item("Copy last transcript with the words Voice Lock removed", #selector(copyHistory(_:)), obj: heard))
        }
        menu.addItem(item("Paste last transcript   ⌃⌘V", #selector(pasteLast), key: ""))
        if let s = swap {
            menu.addItem(item(s.showingHeard ? "Switch last dictation back to cleaned up   ⌃⌘Z" : "Switch last dictation to exactly what was heard   ⌃⌘Z", #selector(rawSwapFromMenu), key: ""))
        }
        menu.addItem(.separator())
        menu.addItem(item("Setup & permissions…", #selector(showWelcome)))
        menu.addItem(item("Check for updates…", #selector(checkUpdates)))
        menu.addItem(item("Open at login", #selector(toggleLogin), state: SMAppService.mainApp.status == .enabled))
        menu.addItem(item("Quit Speak", #selector(quit), key: "q"))
    }

    @objc private func pickHotkey(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String, let k = HotkeyKey(rawValue: raw) else { return }
        store.hotkey = k
        welcome.model.hotkeyTitle = k.title
        cancelDictation(); machine.reset()
        wireHotkey()
    }

    @objc private func toggle(_ sender: NSMenuItem) {
        guard let key = sender.representedObject as? String else { return }
        let v = !store.bool(key, default: !["aiPolish", "instantStart", "whisperMode", "finalPeriod"].contains(key))
        UserDefaults.standard.set(v, forKey: key)
        if key == "liveText" { hud.model.showText = v }
        if key == "instantStart" { armInstantStart() }
        if key == "typeWithoutClipboard" { Inserter.typingEnabled = v }
        if (key == "smartGrammar" || key == "aiPolish"), session == nil, wantsAIPunctuation != engine.aiPunctuation { reloadEngine() }
        if key == "aiPolish", v, Keychain.apiKey == nil { setAPIKey() }
    }

    @objc private func showWelcome() { welcome.show() }

    @objc private func checkUpdates() {
        Task { @MainActor in
            let r = await Updates.check()
            NSApp.activate(ignoringOtherApps: true)
            let alert = NSAlert()
            let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "?"
            if let r, r.newer {
                alert.messageText = "Speak \(r.latest) is available"
                alert.informativeText = "You have \(current). Download the new version, quit Speak, and replace the app in Applications. Your settings and dictionary are kept."
                alert.addButton(withTitle: "Download")
                alert.addButton(withTitle: "Later")
                if alert.runModal() == .alertFirstButtonReturn { NSWorkspace.shared.open(Updates.downloadPage) }
            } else {
                alert.messageText = r == nil ? "Couldn't check for updates" : "Speak is up to date"
                alert.informativeText = r == nil ? "No connection to GitHub right now." : "You have the latest version (\(current))."
                alert.runModal()
            }
        }
    }

    @objc private func fixGlobeKey() {
        // Same system setting as Keyboard > "Press 🌐 key to: Do Nothing".
        let p = Process()
        p.executableURL = URL(fileURLWithPath: "/usr/bin/defaults")
        p.arguments = ["write", "com.apple.HIToolbox", "AppleFnUsageType", "-int", "0"]
        try? p.run(); p.waitUntilExit()
        hud.flash("🌐 key set to “Do Nothing”. Log out/in if the emoji picker still appears.", seconds: 4)
    }

    @objc private func openAXSettings() {
        Inserter.promptForTrust()
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?Privacy_Accessibility")!)
    }

    @objc private func openDictionary() {
        _ = store.dictionary()
        NSWorkspace.shared.open(store.dictionaryURL)
    }

    @objc private func copyHistory(_ sender: NSMenuItem) {
        guard let t = sender.representedObject as? String else { return }
        NSPasteboard.general.clearContents()
        NSPasteboard.general.setString(t, forType: .string)
    }

    @objc private func pasteLast() {
        // Let the menu close and focus return to the target app first.
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.pasteLastNow() }
    }

    private func pasteLastNow() {
        let fromHistory = store.history.first(where: { !$0.raw.hasPrefix("[edit]") })?.text
        guard let t = held ?? lastTyped ?? fromHistory else { hud.flash("Nothing dictated yet"); return }
        if Inserter.insert(t) == .refused { hud.flash("Password field: nothing typed"); return }
        held = nil
        lastTyped = t
        swap = nil
    }

    @objc private func rawSwapFromMenu() {
        DispatchQueue.main.asyncAfter(deadline: .now() + 0.15) { [weak self] in self?.rawSwap() }
    }

    private func rawSwap() {
        guard session == nil else { return }
        guard var s = swap, Inserter.lastInsertion?.text == s.current else {
            hud.flash(swap == nil ? "Nothing to swap: your last dictation was typed exactly as heard" : "Can't find your last dictation here anymore")
            return
        }
        let new = s.flip()
        guard let method = Inserter.replaceLastInsertion(with: new) else {
            hud.flash("Can't find your last dictation here anymore. Click back into that field and try again.", seconds: 2.6)
            return
        }
        swap = s
        voiceWork?.cancel(); voiceWork = nil
        learnWork.forEach { $0.cancel() }; learnWork = []
        Log.write("raw swap via \(method.rawValue): now \(s.showingHeard ? "as heard" : "cleaned up")")
        hud.flash(s.showingHeard ? "Exactly what was heard · ⌃⌘Z to switch back" : "Cleaned up again · ⌃⌘Z for exactly what was heard", seconds: 1.8)
    }

    @objc private func clearHistory() { store.clearHistory() }
    @objc private func unlearnWord(_ sender: NSMenuItem) {
        guard let w = sender.representedObject as? String else { return }
        store.unlearn(w)
        hud.flash("Removed “\(w)”. Speak won't learn it again.")
    }
    @objc private func forgetVoice() { store.forgetVoice(); hud.flash("Your voice profile was deleted") }

    @objc private func setAPIKey() {
        NSApp.activate(ignoringOtherApps: true)
        let alert = NSAlert()
        alert.messageText = "Claude API key"
        alert.informativeText = "Used only for the optional AI polish. Stored in your macOS Keychain. Leave blank to remove."
        let field = NSSecureTextField(frame: NSRect(x: 0, y: 0, width: 320, height: 24))
        field.placeholderString = "sk-ant-…"
        alert.accessoryView = field
        alert.addButton(withTitle: "Save")
        alert.addButton(withTitle: "Cancel")
        alert.window.initialFirstResponder = field
        guard alert.runModal() == .alertFirstButtonReturn else { return }
        let key = field.stringValue.trimmingCharacters(in: .whitespacesAndNewlines)
        Keychain.apiKey = key.isEmpty ? nil : key
        if key.isEmpty { store.aiPolish = false }
        if session == nil, wantsAIPunctuation != engine.aiPunctuation { reloadEngine() }
        hud.flash(key.isEmpty ? "API key removed" : "API key saved to Keychain")
    }

    @objc private func toggleLogin() {
        do {
            if SMAppService.mainApp.status == .enabled { try SMAppService.mainApp.unregister() }
            else { try SMAppService.mainApp.register() }
        } catch { hud.flash("Login item: \(error.localizedDescription)") }
    }

    @objc private func quit() { NSApp.terminate(nil) }
}

/// The voice map of a 16 kHz recording (tests and --learn-voice).
func voiceMap(ofFile path: String) -> VoiceMap? {
    guard let f = try? AVAudioFile(forReading: URL(fileURLWithPath: path)),
          let b = AVAudioPCMBuffer(pcmFormat: f.processingFormat, frameCapacity: AVAudioFrameCount(f.length)),
          (try? f.read(into: b)) != nil, let ch = b.floatChannelData else { return nil }
    let map = VoiceMap(sampleRate: f.processingFormat.sampleRate)
    map.push(Array(UnsafeBufferPointer(start: ch[0], count: Int(b.frameLength))))
    return map
}

/// SPEAK_VOICE_FROM=a.wav:b.wav learns a voice from files, for testing Voice Lock.
func studyProfile() -> VoiceProfile? {
    guard let list = ProcessInfo.processInfo.environment["SPEAK_VOICE_FROM"] else { return nil }
    var p = VoiceProfile()
    for path in list.split(separator: ":") { if let map = voiceMap(ofFile: String(path)) { p.learn(map) } }
    return p
}

/// Headless self-test / benchmark: `Speak --transcribe file.wav [--realtime] [--no-live]`
/// runs the exact dictation pipeline on a file, fed in 20 ms chunks like the mic,
/// and reports where the time goes after the audio ends.
@MainActor
func runHeadless(_ path: String, realtime: Bool, live: Bool) async {
    let engine = SpeechEngine()
    let t0 = CACurrentMediaTime()
    let ai = SmartGrammar.shared.isAvailable && ProcessInfo.processInfo.environment["SPEAK_NO_AI"] == nil
    await engine.prepare(aiPunctuation: ai)
    if ai { SmartGrammar.shared.prewarm() }
    let tPrep = CACurrentMediaTime()
    let dict = Store.shared.dictionary()
    let contextText = ProcessInfo.processInfo.environment["SPEAK_CONTEXT"] ?? ""
    let lockOn = ProcessInfo.processInfo.environment["SPEAK_VOICE_LOCK"] != nil
    let projTerms = ProcessInfo.processInfo.environment["SPEAK_PROJECT"].map { CodeProject.scan(root: URL(fileURLWithPath: $0)) }.map { $0.recognizerTerms(limit: 40) + $0.fileStems(limit: 20) } ?? []
    guard engine.isReady, let session = engine.makeSession(vocabulary: dict.biasing, context: { ContextHarvester.terms(from: contextText) + projTerms }, voiceLock: lockOn, profile: lockOn ? studyProfile() : nil) else {
        print("engine not ready: \(engine.state)"); exit(1)
    }
    var cfg = Pipeline.Config()
    cfg.cleaner = Store.shared.cleanerOptions()
    cfg.snippets = dict.snippets
    cfg.names = dict.biasing
    cfg.grammar = ai
    cfg.engineNeedsPeriod = engine.aiPunctuation
    if let st = ProcessInfo.processInfo.environment["SPEAK_STYLE"], let w = WritingStyle(rawValue: st) { cfg.style = w }
    cfg.identifiers = ContextHarvester.terms(from: contextText, limit: 300)
    if let root = ProcessInfo.processInfo.environment["SPEAK_PROJECT"] {
        let proj = CodeProject.scan(root: URL(fileURLWithPath: root))
        cfg.identifiers += proj.identifiers
        cfg.files = proj.files
        cfg.agent = ProcessInfo.processInfo.environment["SPEAK_AGENT"]
    }
    let pipeline = Pipeline(cfg)
    session.onPartial = { text in if live { DispatchQueue.main.async { pipeline.live(text) } } }
    do {
        let file = try AVAudioFile(forReading: URL(fileURLWithPath: path))
        let target = session.format
        let conv = AVAudioConverter(from: file.processingFormat, to: target)!
        let chunk = AVAudioFrameCount(file.processingFormat.sampleRate * 0.02)
        while file.framePosition < file.length {
            let inBuf = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: chunk)!
            try file.read(into: inBuf, frameCount: chunk)
            let out = AVAudioPCMBuffer(pcmFormat: target, frameCapacity: AVAudioFrameCount(Double(chunk) * target.sampleRate / file.processingFormat.sampleRate) + 64)!
            var fed = false
            conv.convert(to: out, error: nil) { _, st in
                if fed { st.pointee = .noDataNow; return nil }
                fed = true; st.pointee = .haveData; return inBuf
            }
            session.feed(out)
            if realtime { try? await Task.sleep(nanoseconds: 20_000_000) }
        }
        let tEnd = CACurrentMediaTime()
        let raw = await session.finish()
        let tRaw = CACurrentMediaTime()
        let result = await pipeline.finish(raw: raw)
        let tDone = CACurrentMediaTime()
        print("engine: \(engine.engineName) locale=\(engine.locale.identifier) ai=\(ai) live-grammar=\(live)")
        print("bias terms: \(session.biasTerms.prefix(12))")
        if lockOn { print("VOICE LOCK: \(session.voiceLockNote)\(session.voiceLockDropped.isEmpty ? "" : " | removed: " + session.voiceLockDropped.joined())") }
        print("RAW:    \(raw)")
        print(String(format: "CONFIDENCE: %@ | guard: %@", session.confidence.map { String(format: "%.2f", $0) } ?? "none",
                     GarbageGuard.judge(confidence: session.confidence, kept: Splice.wordCount(raw), dropped: session.voiceLockDropped.count).reason))
        if !result.learned.isEmpty { print("LEARNED: \(result.learned)") }
        print("OUTPUT: \(result.text)\(result.pressReturn ? "  [+Return]" : "")")
        print(String(format: "prepare %d ms | after end of audio: finalize %d ms + pipeline %d ms = %d ms | live passes %d, reused %d of %d words",
                     Int((tPrep - t0) * 1000), Int((tRaw - tEnd) * 1000), Int((tDone - tRaw) * 1000), Int((tDone - tEnd) * 1000),
                     pipeline.speculationRuns, result.speculatedWords, Splice.wordCount(raw)))
        exit(0)
    } catch {
        print("error: \(error)"); exit(1)
    }
}

/// Live-mic self-test (run via `open -a Speak --args --mic-test 6` so the mic grant applies):
/// records through the real AudioCapture path, logs frames + results, saves the audio.
func runMicTest(seconds: Double) async {
    let engine = SpeechEngine()
    let ai = ProcessInfo.processInfo.environment["SPEAK_ENGINE"] == nil ? SmartGrammar.shared.isAvailable : false
    await engine.prepare(aiPunctuation: ai)
    guard let s = engine.makeSession(vocabulary: []) else { Log.write("mic-test: engine not ready"); exit(1) }
    let audio = AudioCapture()
    var frames: AVAudioFrameCount = 0
    var buffers = 0
    let wavURL = Log.url.deletingLastPathComponent().appendingPathComponent("Speak-mictest.wav")
    var file = try? AVAudioFile(forWriting: wavURL, settings: s.format.settings, commonFormat: s.format.commonFormat, interleaved: s.format.isInterleaved)
    s.onPartial = { Log.write("mic-test partial: \(Log.redact($0))") }
    var first: CFTimeInterval = 0
    if CommandLine.arguments.contains("--preload") { try? audio.preload(target: s.format); usleep(300_000) }
    let tOpen = CACurrentMediaTime()
    do { try audio.start(target: s.format) } catch { Log.write("mic-test: mic error \(error)"); exit(1) }
    let tStarted = CACurrentMediaTime()
    audio.attach { buf in
        if first == 0 { first = CACurrentMediaTime() }
        frames += buf.frameLength; buffers += 1
        try? file?.write(from: buf)
        s.feed(buf)
    }
    var levels: [Float] = []
    audio.onLevel = { levels.append($0) }
    Log.write("mic-test: recording \(seconds)s engine=\(engine.engineName) format=\(s.format)")
    try? await Task.sleep(nanoseconds: UInt64(seconds * 1e9))
    audio.stop()
    let raw = await s.finish()
    Log.write("mic-test: raw mic level max=\(levels.max() ?? -1) mean=\(levels.isEmpty ? -1 : levels.reduce(0,+)/Float(levels.count)) (0 = silence)")
    file = nil
    Log.write("mic-test: mic open \(Int((tStarted - tOpen) * 1000)) ms, first audio \(Int((first - tOpen) * 1000)) ms after open call")
    Log.flush()
    Log.write("mic-test: fed \(buffers) buffers, \(frames) frames (\(Double(frames) / s.format.sampleRate)s)")
    Log.write("mic-test RAW: \(Log.redact(raw))")
    Log.flush()
    exit(0)
}

/// `--mic-bench`: cold start vs resume-from-pause latency of the input engine.
if CommandLine.arguments.contains("--mic-bench") {
    let eng = AVAudioEngine()
    let input = eng.inputNode
    let fmt = input.outputFormat(forBus: 0)
    var firstAt: CFTimeInterval = 0
    input.installTap(onBus: 0, bufferSize: 1024, format: fmt) { _, _ in if firstAt == 0 { firstAt = CACurrentMediaTime() } }
    func trial(_ label: String, _ start: () throws -> Void) {
        firstAt = 0
        let t = CACurrentMediaTime()
        try? start()
        let tStart = CACurrentMediaTime()
        while firstAt == 0 && CACurrentMediaTime() - t < 2 { usleep(1000) }
        Log.write("mic-bench \(label): start() \(Int((tStart - t) * 1000)) ms, first audio \(Int((firstAt - t) * 1000)) ms")
    }
    eng.prepare()
    trial("cold") { try eng.start() }
    for i in 1...3 { eng.pause(); usleep(400_000); trial("resume#\(i)") { try eng.start() } }
    eng.stop()
    for i in 1...2 { usleep(400_000); trial("stop/start#\(i)") { try eng.start() }; eng.stop() }
    Log.flush()
    exit(0)
}

if let i = CommandLine.arguments.firstIndex(of: "--mic-test") {
    let secs = Double(CommandLine.arguments.dropFirst(i + 1).first ?? "6") ?? 6
    Task { await runMicTest(seconds: secs) }
    dispatchMain()
}

if CommandLine.arguments.contains("--diag") {
    print("accessibility trusted:", AXIsProcessTrusted())
    print("input monitoring (listen events):", CGPreflightListenEventAccess())
    print("post events:", CGPreflightPostEventAccess())
    print("apple intelligence:", SmartGrammar.shared.unavailableReason ?? "available")
    let t = HotkeyTap(); print("event tap created:", t.start()); t.stop()
    exit(0)
}

/// `--ax-selftest`: with an empty TextEdit document in front, checks the AX paths used by
/// Edit Mode (selection), on-screen context, insertion and learning from a correction.
if CommandLine.arguments.contains("--ax-selftest") {
    func step(_ s: String) { print(s); fflush(stdout) }
    let t0 = CACurrentMediaTime()
    let m = Inserter.insert("Ship the Gemini sound update to Priya on Friday.")
    let tIns = CACurrentMediaTime()
    for _ in 0..<10 { RunLoop.main.run(until: Date().addingTimeInterval(0.05)) }
    step("insert call: \(Int((tIns - t0) * 1000)) ms via \(m.rawValue)")
    step("insert located for learning: \(Inserter.lastInsertion != nil)")
    if CommandLine.arguments.contains("--swap") {
        func field() -> String { guard let el = Inserter.focusedElement() else { return "?" }; var v: CFTypeRef?; AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v); return v as? String ?? "?" }
        var sw = RawSwap(cleaned: "Ship the Gemini sound update to Priya on Friday.", heard: "ship the gemini sound update to priya on friday uh")!
        let m1 = Inserter.replaceLastInsertion(with: sw.flip()); usleep(400_000)
        step("swap to heard via \(m1?.rawValue ?? "refused"): \(field().debugDescription)")
        let m2 = Inserter.replaceLastInsertion(with: sw.flip()); usleep(400_000)
        step("swap back via \(m2?.rawValue ?? "refused"): \(field().debugDescription)")
        exit(0)
    }
    var snap = Inserter.snapshot(wantContext: true)
    step("context terms: \(ContextHarvester.terms(from: snap.context))  (app \(snap.appName ?? "?"))")
    // simulate the user fixing a word by hand
    if let el = Inserter.focusedElement() {
        var v: CFTypeRef?
        AXUIElementCopyAttributeValue(el, kAXValueAttribute as CFString, &v)
        let fixed = (v as? String ?? "").replacingOccurrences(of: "Gemini sound", with: "GEMNIsound")
        AXUIElementSetAttributeValue(el, kAXValueAttribute as CFString, fixed as CFString)
        usleep(200_000)
        if let pair = Inserter.currentTextAtLastInsertion() {
            step("learned: \(EditLearner.corrections(inserted: pair.inserted, current: pair.now))")
        } else { step("learned: could not read back") }
        // select a word -> Edit Mode target
        var r = CFRange(location: 0, length: 4)
        if let rv = AXValueCreate(.cfRange, &r) { AXUIElementSetAttributeValue(el, kAXSelectedTextRangeAttribute as CFString, rv) }
        usleep(100_000)
        let t1 = CACurrentMediaTime()
        snap = Inserter.snapshot(wantContext: false)
        step("selection for Edit Mode: \(snap.selection.debugDescription) (snapshot \(String(format: "%.1f", (CACurrentMediaTime() - t1) * 1000)) ms)")
    }
    exit(0)
}

/// `--edit "selected text" "spoken instruction"`: Edit Mode on-device, timed.
if let i = CommandLine.arguments.firstIndex(of: "--edit"), i + 2 < CommandLine.arguments.count {
    let sel = CommandLine.arguments[i + 1], ins = CommandLine.arguments[i + 2]
    Task {
        let t = CACurrentMediaTime()
        let out = await SmartGrammar.shared.edit(selection: sel, instruction: ins, customInstructions: nil)
        print("[\(Int((CACurrentMediaTime() - t) * 1000)) ms] \(out ?? "(failed)")")
        exit(0)
    }
    dispatchMain()
}

/// `--fix-lines file.txt`: runs the text cleanup on each line, for checking what it changes.
if let i = CommandLine.arguments.firstIndex(of: "--fix-lines"), i + 1 < CommandLine.arguments.count {
    let lines = ((try? String(contentsOfFile: CommandLine.arguments[i + 1], encoding: .utf8)) ?? "").split(separator: "\n").map(String.init)
    Task { @MainActor in
        for line in lines {
            let t0 = CACurrentMediaTime()
            let out = await SmartGrammar.shared.correct(line, names: Store.shared.dictionary().biasing)
            print("IN:  \(line)\nOUT: \(out ?? "(kept as is)")  [\(Int((CACurrentMediaTime() - t0) * 1000)) ms]")
        }
        exit(0)
    }
    dispatchMain()
}

/// `--learn-voice a.wav b.wav`: teaches Voice Lock from 16 kHz recordings made on the current mic.
/// `--storage-check`: reports what is stored, without printing any of it.
if CommandLine.arguments.contains("--learn-voice") || CommandLine.arguments.contains("--storage-check") {
    let mic = Microphone.currentID
    if let i = CommandLine.arguments.firstIndex(of: "--learn-voice") {
        for path in CommandLine.arguments.dropFirst(i + 1) { if let map = voiceMap(ofFile: path) { Store.shared.learnVoice(map, mic: mic) } }
        Store.shared.flush()
    } else { print("history: \(Store.shared.history.count) entries") }
    let v = Store.shared.voice(mic: mic)
    print(String(format: "voice on this mic: %.1f s learned, active=%@", v?.seconds ?? 0, "\(v?.isMature == true)"))
    Log.flush()
    exit(0)
}

if CommandLine.arguments.contains("--cmdv-keycode") {
    print("Cmd+V key code for current layout: \(Inserter.commandVKeyCode())")
    exit(0)
}

if CommandLine.arguments.contains("--project-check") {
    // Which coding agents and projects Speak would see in each running terminal or editor.
    for app in NSWorkspace.shared.runningApplications {
        guard let id = app.bundleIdentifier, Projects.terminals.contains(id) || WritingStyle.defaultsByBundle[id] == .code else { continue }
        let t0 = CFAbsoluteTimeGetCurrent()
        let a = Projects.agent(under: app.processIdentifier, title: nil)
        print("\(app.localizedName ?? id): agent=\(a?.name ?? "none") cwd=\(a?.cwd?.path ?? "-") (\(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms)")
        if let cwd = a?.cwd, let root = CodeProject.root(containing: cwd) {
            let t1 = CFAbsoluteTimeGetCurrent()
            let p = CodeProject.scan(root: root)
            print("  project \(root.path): \(p.files.count) files, \(p.identifiers.count) names, scan \(Int((CFAbsoluteTimeGetCurrent() - t1) * 1000)) ms; top: \(p.identifiers.prefix(8))")
        }
    }
    print("title parse:", Projects.folderName(fromTitle: "Inserter.swift — Speak") ?? "nil", Projects.folderName(fromTitle: "● main.ts - my-app - Cursor") ?? "nil")
    exit(0)
}
if let i = CommandLine.arguments.firstIndex(of: "--transcribe"), i + 1 < CommandLine.arguments.count {
    let path = CommandLine.arguments[i + 1]
    let rt = CommandLine.arguments.contains("--realtime")
    let live = !CommandLine.arguments.contains("--no-live")
    Task { @MainActor in await runHeadless(path, realtime: rt, live: live) }
    dispatchMain()
}

// One Speak at a time: a second copy would type every dictation twice.
if let id = Bundle.main.bundleIdentifier,
   NSRunningApplication.runningApplications(withBundleIdentifier: id).contains(where: { $0.processIdentifier != ProcessInfo.processInfo.processIdentifier }) {
    Log.write("another Speak is already running; exiting")
    Log.flush()
    exit(0)
}

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let controller = AppController()
    app.delegate = controller
    app.setActivationPolicy(.accessory)
    app.run()
}
