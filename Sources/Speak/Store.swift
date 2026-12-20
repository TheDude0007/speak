import Foundation
import SpeakCore

/// Settings in UserDefaults; dictionary as a JSON file you can edit, history and voice
/// profiles encrypted (see Vault), all in ~/Library/Application Support/Speak.
/// Dictated audio is never written to disk.
final class Store {
    static let shared = Store()

    let dir: URL = {
        let d = ProcessInfo.processInfo.environment["SPEAK_DATA_DIR"].map { URL(fileURLWithPath: $0, isDirectory: true) }   // tests
            ?? FileManager.default.urls(for: .applicationSupportDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("Speak", isDirectory: true)
        try? FileManager.default.createDirectory(at: d, withIntermediateDirectories: true)
        return d
    }()

    var dictionaryURL: URL { dir.appendingPathComponent("dictionary.json") }
    var historyURL: URL { dir.appendingPathComponent("history.sealed") }
    private var plainHistoryURL: URL { dir.appendingPathComponent("history.json") }   // before 3.0
    private var voiceURL: URL { dir.appendingPathComponent("voice.sealed") }

    // MARK: settings
    private let d = UserDefaults.standard
    var hotkey: HotkeyKey {
        get { HotkeyKey(rawValue: d.string(forKey: "hotkey") ?? "") ?? .fn }
        set { d.set(newValue.rawValue, forKey: "hotkey") }
    }
    func bool(_ key: String, default def: Bool) -> Bool { d.object(forKey: key) == nil ? def : d.bool(forKey: key) }
    var removeFillers: Bool { get { bool("removeFillers", default: true) } set { d.set(newValue, forKey: "removeFillers") } }
    var smartSpacing: Bool { get { bool("smartSpacing", default: true) } set { d.set(newValue, forKey: "smartSpacing") } }
    var sounds: Bool { get { bool("sounds", default: true) } set { d.set(newValue, forKey: "sounds") } }
    var liveText: Bool { get { bool("liveText", default: true) } set { d.set(newValue, forKey: "liveText") } }
    var keepHistory: Bool { get { bool("keepHistory", default: true) } set { d.set(newValue, forKey: "keepHistory") } }
    var smartGrammar: Bool { get { bool("smartGrammar", default: true) } set { d.set(newValue, forKey: "smartGrammar") } }
    var aiPolish: Bool { get { bool("aiPolish", default: false) } set { d.set(newValue, forKey: "aiPolish") } }
    var instantStart: Bool { get { bool("instantStart", default: false) } set { d.set(newValue, forKey: "instantStart") } }
    // Speak 2
    var editMode: Bool { bool("editMode", default: true) }
    var voiceCommands: Bool { bool("voiceCommands", default: true) }
    var backtrack: Bool { bool("backtrack", default: true) }
    var contextAware: Bool { bool("contextAware", default: true) }
    var autoLearn: Bool { bool("autoLearn", default: true) }
    var appStyles: Bool { bool("appStyles", default: true) }
    var whisperMode: Bool { bool("whisperMode", default: false) }
    var speculative: Bool { bool("speculative", default: true) }
    /// Off by default: no period at the end of a dictation (sentence breaks inside it stay).
    var finalPeriod: Bool { bool("finalPeriod", default: false) }

    /// Speak 3: only your voice gets typed. Does nothing until it has learned your voice.
    var voiceLock: Bool { bool("voiceLock", default: true) }
    var typeWithoutClipboard: Bool { bool("typeWithoutClipboard", default: true) }
    var typeWhereStarted: Bool { bool("typeWhereStarted", default: true) }
    var garbageGuard: Bool { bool("garbageGuard", default: true) }

    // MARK: stats (words dictated, speaking time)
    func recordStats(words: Int, seconds: Double) {
        d.set(d.integer(forKey: "statWords") + words, forKey: "statWords")
        d.set(d.double(forKey: "statSeconds") + seconds, forKey: "statSeconds")
        d.set(d.integer(forKey: "statSessions") + 1, forKey: "statSessions")
    }
    var statsLine: String? {
        let w = d.integer(forKey: "statWords"), sec = d.double(forKey: "statSeconds")
        guard w > 0, sec > 1 else { return nil }
        let wpm = Double(w) / (sec / 60)
        let savedMin = max(0, Double(w) / 40 - sec / 60)   // vs. typing at 40 wpm
        let f = NumberFormatter(); f.numberStyle = .decimal
        return "\(f.string(from: w as NSNumber) ?? "\(w)") words · \(Int(wpm)) wpm · \(Int(savedMin)) min saved"
    }

    // MARK: dictionary
    struct Dictionary: Codable {
        var vocabulary: [String]
        var replacements: [String: String]
        /// Whole-utterance voice shortcuts: say the trigger alone, get the text verbatim.
        var snippets: [String: String] = [:]
        /// Per-app writing style overrides: bundle id -> standard | casual | code.
        var styles: [String: WritingStyle] = [:]
        /// Standing preferences for Edit Mode and Claude polish ("British spelling", ...).
        var instructions: String = ""
        /// Words Speak learned from your corrections (edit or delete freely).
        var learned: [String] = []
        /// Words Speak must never learn (removed from "learned" in the menu land here).
        var neverLearn: [String] = []

        init(vocabulary: [String], replacements: [String: String], snippets: [String: String] = [:],
             styles: [String: WritingStyle] = [:], instructions: String = "", learned: [String] = []) {
            self.vocabulary = vocabulary; self.replacements = replacements; self.snippets = snippets
            self.styles = styles; self.instructions = instructions; self.learned = learned
        }
        init(from dec: Decoder) throws {
            let c = try dec.container(keyedBy: CodingKeys.self)
            vocabulary = try c.decodeIfPresent([String].self, forKey: .vocabulary) ?? []
            replacements = try c.decodeIfPresent([String: String].self, forKey: .replacements) ?? [:]
            snippets = try c.decodeIfPresent([String: String].self, forKey: .snippets) ?? [:]
            styles = (try? c.decodeIfPresent([String: WritingStyle].self, forKey: .styles)) ?? [:]
            instructions = try c.decodeIfPresent(String.self, forKey: .instructions) ?? ""
            learned = try c.decodeIfPresent([String].self, forKey: .learned) ?? []
            neverLearn = try c.decodeIfPresent([String].self, forKey: .neverLearn) ?? []
        }
        var biasing: [String] { Array(NSOrderedSet(array: vocabulary + learned).array as! [String]) }
    }

    func save(_ dict: Dictionary) {
        let enc = JSONEncoder(); enc.outputFormatting = [.prettyPrinted, .sortedKeys]
        try? enc.encode(dict).write(to: dictionaryURL, options: .atomic)
        dictCache = nil
    }

    /// Adds words learned from a correction; returns the ones that were new.
    func learn(_ words: [String]) -> [String] {
        var dict = dictionary()
        let known = Set((dict.vocabulary + dict.learned + dict.neverLearn).map { $0.lowercased() })
        let new = words.filter { !known.contains($0.lowercased()) }
        guard !new.isEmpty else { return [] }
        dict.learned.append(contentsOf: new)
        if dict.learned.count > 300 { dict.learned.removeFirst(dict.learned.count - 300) }
        save(dict)
        return new
    }
    /// Takes a learned word back and makes sure it's never learned again.
    func unlearn(_ word: String) {
        var dict = dictionary()
        dict.learned.removeAll { $0 == word }
        if !dict.neverLearn.contains(where: { $0.lowercased() == word.lowercased() }) { dict.neverLearn.append(word) }
        save(dict)
    }
    private var dictCache: (Date, Dictionary)?

    func dictionary() -> Dictionary {
        let fm = FileManager.default
        if !fm.fileExists(atPath: dictionaryURL.path) {
            save(Dictionary(
                vocabulary: ["Speak"],
                replacements: ["smiley face": "🙂"],
                snippets: ["my signature": "Best,\nYour Name"],
                styles: ["com.apple.mail": .standard]))
        }
        let mtime = (try? fm.attributesOfItem(atPath: dictionaryURL.path)[.modificationDate] as? Date) ?? .distantPast
        if let (t, cached) = dictCache, t == mtime { return cached }
        let parsed = (try? Data(contentsOf: dictionaryURL)).flatMap { try? JSONDecoder().decode(Dictionary.self, from: $0) }
            ?? Dictionary(vocabulary: [], replacements: [:])
        // Upgrade a 1.x file so the new sections are visible to edit.
        if let data = try? Data(contentsOf: dictionaryURL), !(String(data: data, encoding: .utf8) ?? "").contains("\"snippets\""),
           (try? JSONDecoder().decode(Dictionary.self, from: data)) != nil {
            var up = parsed
            up.snippets = ["my signature": "Best,\nYour Name"]
            save(up)
            return up
        }
        dictCache = (mtime, parsed)
        return parsed
    }

    func cleanerOptions() -> TextCleaner.Options {
        var o = TextCleaner.Options()
        o.removeFillers = removeFillers
        o.replacements = dictionary().replacements
        return o
    }

    // MARK: history
    struct Entry: Codable {
        let date: Date
        let text: String
        let raw: String
        let latencyMs: Int
        let app: String?
        /// What was heard before Voice Lock removed another voice (nil: nothing removed).
        var heard: String? = nil
    }
    private(set) lazy var history: [Entry] = {
        var all = Vault.read(historyURL).flatMap { try? JSONDecoder().decode([Entry].self, from: $0) } ?? []
        // Before 3.0 history was plain text. Encrypt it, check it reads back, then destroy the original.
        if let data = try? Data(contentsOf: plainHistoryURL), let old = try? JSONDecoder().decode([Entry].self, from: data) {
            all = Array((all + old).sorted { $0.date > $1.date }.prefix(200))
            if let enc = try? JSONEncoder().encode(all), Vault.write(enc, to: historyURL), Vault.read(historyURL) == enc {
                Vault.shred(plainHistoryURL)
                Log.write("history: \(old.count) entries encrypted, plain-text file removed")
            }
        }
        return all
    }()

    func add(_ e: Entry) {
        guard keepHistory else { return }
        history.insert(e, at: 0)
        if history.count > 200 { history.removeLast(history.count - 200) }
        let snapshot = history
        let url = historyURL
        Self.disk.async {
            if let data = try? JSONEncoder().encode(snapshot) { Vault.write(data, to: url) }
        }
    }

    func clearHistory() {
        history.removeAll()
        let urls = [historyURL, plainHistoryURL]
        Self.disk.async { urls.forEach(Vault.shred) }
    }
    /// One at a time, in order: a save can't land after the "clear" that followed it.
    private static let disk = DispatchQueue(label: "speak.store", qos: .utility)

    // MARK: your voice (one profile per microphone; each mic colors a voice differently)
    private lazy var voices: [String: VoiceProfile] = {
        Vault.read(voiceURL).flatMap { try? JSONDecoder().decode([String: VoiceProfile].self, from: $0) } ?? [:]
    }()
    func voice(mic: String) -> VoiceProfile? { voices[mic] }

    func learnVoice(_ map: VoiceMap, mic: String) {
        var p = voices[mic] ?? VoiceProfile()
        let before = p
        p.learn(map)
        guard p != before else { return }
        voices[mic] = p
        let url = voiceURL, snapshot = voices
        Self.disk.async { if let d = try? JSONEncoder().encode(snapshot) { Vault.write(d, to: url) } }
    }
    func forgetVoice() {
        voices = [:]
        let url = voiceURL
        Self.disk.async { Vault.shred(url) }
    }
    func flush() { Self.disk.sync {} }
}
