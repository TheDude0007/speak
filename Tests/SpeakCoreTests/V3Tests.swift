import XCTest
@testable import SpeakCore

final class V3Tests: XCTestCase {
    // MARK: password-safe history

    func testSensitiveMasking() {
        XCTAssertEqual(Sensitive.maskForHistory("my card is 4242 4242 4242 4242 thanks"), "my card is •••• 4242 thanks")
        XCTAssertEqual(Sensitive.maskForHistory("SSN 123-45-6789."), "SSN •••• 6789.")
        // Not a card: fails the Luhn check, or too short.
        XCTAssertEqual(Sensitive.maskForHistory("order 1234 5678 9012 3456"), "order 1234 5678 9012 3456")
        XCTAssertEqual(Sensitive.maskForHistory("call 555 1234"), "call 555 1234")
        XCTAssertFalse(Sensitive.containsSensitive("meet at 3 pm on 12-14"))
    }

    // MARK: garbage guard

    func testGarbageGuard() {
        XCTAssertFalse(GarbageGuard.judge(confidence: 0.9, kept: 20, dropped: 0).hold)
        XCTAssertTrue(GarbageGuard.judge(confidence: 0.8, kept: 2, dropped: 12).hold)      // a video talking
        XCTAssertTrue(GarbageGuard.judge(confidence: 0.2, kept: 6, dropped: 0).hold)       // mumbled noise
        XCTAssertFalse(GarbageGuard.judge(confidence: 0.2, kept: 1, dropped: 0).hold)      // one short word
        XCTAssertFalse(GarbageGuard.judge(confidence: nil, kept: 10, dropped: 3).hold)
        XCTAssertTrue(GarbageGuard.judge(confidence: 0.4, kept: 5, dropped: 5).hold)
    }

    func testIdleWatch() {
        var w = IdleWatch(start: 0, warnAfter: 120, stopAfter: 150)
        XCTAssertEqual(w.tick(at: 60), .none)
        XCTAssertEqual(w.tick(at: 121), .warn)
        XCTAssertEqual(w.tick(at: 125), .none)        // warns once
        w.heardWords(at: 130)
        XCTAssertEqual(w.tick(at: 200), .none)
        XCTAssertEqual(w.tick(at: 251), .warn)
        XCTAssertEqual(w.tick(at: 281), .stop)
    }

    // MARK: spell to teach

    func testSpellTeach() {
        XCTAssertEqual(SpellTeach.apply("My name is Colin Gar char, spelled G A R C H A R."),
                       .init(text: "My name is Colin Garchar.", learned: ["Garchar"]))
        XCTAssertEqual(SpellTeach.apply("Ask Jovie spelled J O V Y about it"),
                       .init(text: "Ask Jovy about it", learned: ["Jovy"]))
        XCTAssertEqual(SpellTeach.apply("Email Priya, that's spelled P R I Y A, today."),
                       .init(text: "Email Priya, today.", learned: ["Priya"]))
        // Recognizer joined the letters.
        XCTAssertEqual(SpellTeach.apply("It's Garchar spelled G-A-R-C-H-A-R").text, "It's Garchar")
        // NATO letters.
        XCTAssertEqual(SpellTeach.apply("the code word is sea spelled sierra echo alpha").text, "the code word is Sea")
        // "double" letters.
        XCTAssertEqual(SpellTeach.apply("Call Anna spelled A double N A").learned, ["Anna"])
        // Stops at ordinary words: "you know" is not two more letters.
        XCTAssertEqual(SpellTeach.apply("Garchar spelled G A R C H A R you know").text, "Garchar you know")
        // No cue, or not letters after it: unchanged.
        XCTAssertEqual(SpellTeach.apply("I misspelled it again").text, "I misspelled it again")
        XCTAssertEqual(SpellTeach.apply("the word is spelled wrong in the doc").learned, [])
    }

    // MARK: typing without the clipboard

    func testTypingChunks() {
        XCTAssertEqual(TypingPlan.chunks("hello world", maxUnits: 5), ["hello", " worl", "d"])
        // Emoji (2 UTF-16 units) and flags are never split.
        let c = TypingPlan.chunks("ab👍🏽cd🇺🇸", maxUnits: 4)
        XCTAssertEqual(c.joined(), "ab👍🏽cd🇺🇸")
        XCTAssertTrue(c.allSatisfy { $0.utf16.count <= 4 || $0.count == 1 })
        XCTAssertTrue(TypingPlan.canType("one line"))
        XCTAssertFalse(TypingPlan.canType("two\nlines"))
    }

    func testRoutesAndMemory() {
        XCTAssertEqual(TypingPlan.routes(text: "hi", axEligible: true, failed: [], typingEnabled: true), [.accessibility, .typing, .paste])
        XCTAssertEqual(TypingPlan.routes(text: "a\nb", axEligible: false, failed: [], typingEnabled: true), [.paste])
        XCTAssertEqual(TypingPlan.routes(text: "hi", axEligible: false, failed: [.typing], typingEnabled: true), [.paste])
        var m = RouteMemory()
        m.record(.typing, landed: false, bundleID: "x.app")
        XCTAssertEqual(m.failures(for: "x.app"), [.typing])
        m.record(.typing, landed: true, bundleID: "x.app")
        XCTAssertEqual(m.failures(for: "x.app"), [])
        m.record(.paste, landed: false, bundleID: "x.app")   // paste is the last resort; never skipped
        XCTAssertEqual(m.failures(for: "x.app"), [])
    }

    func testLandingCheck() {
        XCTAssertEqual(LandingCheck.judge(text: "hello", before: 10, after: 15, replacedLength: 0, tail: nil), .landed)
        XCTAssertEqual(LandingCheck.judge(text: "hello", before: 10, after: 10, replacedLength: 0, tail: nil), .missed)
        XCTAssertEqual(LandingCheck.judge(text: "hello", before: nil, after: nil, replacedLength: 0, tail: nil), .unknown)
        XCTAssertEqual(LandingCheck.judge(text: "hello there", before: 0, after: 3, replacedLength: 0, tail: "x hello there"), .landed)
        XCTAssertEqual(LandingCheck.judge(text: "new", before: 10, after: 8, replacedLength: 5, tail: nil), .landed)
    }

    // MARK: phrase learning

    func testPhraseLearning() {
        XCTAssertEqual(EditLearner.corrections(inserted: "Ask Jason about the show tonight.", current: "Ask Jay Sun about the show tonight."),
                       [.init(from: "Jason", to: "Jay Sun")])
        // Common-word phrases are rewording, not vocabulary.
        XCTAssertEqual(EditLearner.corrections(inserted: "We can meet at noon later today.", current: "We can meet at the same time later today."), [])
    }

    // MARK: code projects

    func testIdentifiersFromSource() {
        let ids = CodeProject.identifiers(in: "let lastInsertion = Inserter.replaceLastInsertion(with: x); var the_count = 0; let ok = URLSession.shared; func a() {}")
        XCTAssertEqual(ids["lastInsertion"], 1)
        XCTAssertEqual(ids["replaceLastInsertion"], 1)
        XCTAssertEqual(ids["the_count"], 1)
        XCTAssertNil(ids["Inserter"])     // one word: nothing to join
        XCTAssertNil(ids["let"])
    }

    func testFileNames() {
        let files = ["src/index.ts", "Sources/Speak/Inserter.swift", "package.json", "src/utils/dateFormat.ts", "README.md"]
        XCTAssertEqual(FileTagger.apply("check index dot ts for errors", files: files, tag: false), "check index.ts for errors")
        XCTAssertEqual(FileTagger.apply("check index dot ts for errors", files: files, tag: true), "check @src/index.ts for errors")
        XCTAssertEqual(FileTagger.apply("open date format dot ts", files: files, tag: true), "open @src/utils/dateFormat.ts")
        XCTAssertEqual(FileTagger.apply("look at inserter and fix it", files: files, tag: true), "look @Sources/Speak/Inserter.swift and fix it")
        XCTAssertEqual(FileTagger.apply("update package.json please", files: files, tag: true), "update @package.json please")
        // Not a file in the project: left alone.
        XCTAssertEqual(FileTagger.apply("look at the logs dot txt", files: files, tag: true), "look at the logs dot txt")
        XCTAssertEqual(FileTagger.apply("meet at noon", files: files, tag: true), "meet at noon")
    }

    func testCodingAgents() {
        XCTAssertEqual(CodingAgent.agent(argv: ["/Users/me/.local/bin/claude"]), "Claude Code")
        XCTAssertEqual(CodingAgent.agent(argv: ["node", "/opt/homebrew/lib/node_modules/@google/gemini-cli/dist/index.js"]), "Gemini CLI")
        XCTAssertEqual(CodingAgent.agent(argv: ["codex"]), "Codex")
        XCTAssertNil(CodingAgent.agent(argv: ["-zsh"]))
        XCTAssertEqual(CodingAgent.plain("Fix these:\n1. the login bug\n2. the crash on start"), "Fix these: the login bug. the crash on start.")
        XCTAssertEqual(CodingAgent.plain("one line"), "one line")
    }

    func testProjectScan() throws {
        let dir = FileManager.default.temporaryDirectory.appendingPathComponent("speak-scan-\(UUID().uuidString)")
        let fm = FileManager.default
        try fm.createDirectory(at: dir.appendingPathComponent(".git"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("src/deep"), withIntermediateDirectories: true)
        try fm.createDirectory(at: dir.appendingPathComponent("node_modules/x"), withIntermediateDirectories: true)
        try "func getUserName() { getUserName(); fetchOrders() }".write(to: dir.appendingPathComponent("src/deep/app.swift"), atomically: true, encoding: .utf8)
        try "let ignoredThing = 1".write(to: dir.appendingPathComponent("node_modules/x/lib.js"), atomically: true, encoding: .utf8)
        defer { try? fm.removeItem(at: dir) }
        XCTAssertEqual(CodeProject.root(containing: dir.appendingPathComponent("src/deep/app.swift"))?.standardizedFileURL.path, dir.standardizedFileURL.path)
        let p = CodeProject.scan(root: dir)
        XCTAssertEqual(p.files, ["src/deep/app.swift"])
        XCTAssertEqual(p.identifiers.first, "getUserName")
        XCTAssertFalse(p.identifiers.contains("ignoredThing"))
    }
}

final class V3SafetyTests: XCTestCase {
    func testNeverIndexHomeOrProtectedFolders() {
        let home = NSHomeDirectory()
        XCTAssertTrue(CodeProject.isTooBroad(URL(fileURLWithPath: home)))
        XCTAssertTrue(CodeProject.isTooBroad(URL(fileURLWithPath: "/")))
        XCTAssertTrue(CodeProject.isTooBroad(URL(fileURLWithPath: home + "/Documents/app")))
        XCTAssertTrue(CodeProject.isTooBroad(URL(fileURLWithPath: "/Users")))
        XCTAssertFalse(CodeProject.isTooBroad(URL(fileURLWithPath: home + "/Developer/Speak")))
        XCTAssertNil(CodeProject.root(containing: URL(fileURLWithPath: home, isDirectory: true)))
        XCTAssertEqual(CodeProject.scan(root: URL(fileURLWithPath: home)).files, [])
    }
}

final class V3SpeedTests: XCTestCase {
    func testProjectSizedIdentifierMatchingIsFast() {
        let words = ["user", "order", "fetch", "cache", "build", "item", "view", "model", "store", "event", "key", "list", "path", "token", "state"]
        var ids: [String] = []
        for a in words { for b in words { for c in ["", "Count", "Id", "Map", "List", "Handler", "Value", "Manager", "Service"] { ids.append(a + b.capitalized + c) } } }
        XCTAssertGreaterThan(ids.count, 2000)
        let text = Array(repeating: "please fetch the user order list and update the cache key when the event handler runs", count: 4).joined(separator: " ")
        let t0 = Date()
        let out = IdentifierMatcher.apply(text, identifiers: ids)
        let ms = Date().timeIntervalSince(t0) * 1000
        print("identifier matching: \(ids.count) names, \(Int(ms)) ms")
        XCTAssertLessThan(ms, 150)
        XCTAssertTrue(out.contains("userOrderList") || out.contains("userOrder"))
    }
}
