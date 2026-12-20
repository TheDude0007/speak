import XCTest
@testable import SpeakCore

final class MeaningLockTests: XCTestCase {
    private func same(_ a: String, _ b: String, names: [String] = [], line: UInt = #line) {
        XCTAssertEqual(MeaningLock.changes(original: a, corrected: b, names: names), [], line: line)
        XCTAssertEqual(MeaningLock.changes(original: b, corrected: a, names: names), [], line: line)
    }
    private func differs(_ a: String, _ b: String, names: [String] = [], line: UInt = #line) {
        XCTAssertFalse(MeaningLock.changes(original: a, corrected: b, names: names).isEmpty, line: line)
    }

    /// Each of these passed the word-count guard that 2.x relied on alone.
    func testClosesTheGapInTheWordGuard() {
        for (a, b) in [
            ("i can't make it to the session tonight so start without me", "I can make it to the session tonight, so start without me."),
            ("we are not going to ship the build before the weekend starts because the installer is still broken", "We are going to ship the build before the weekend starts because the installer is still broken."),
            ("please send them fifteen copies of the record by the end of the week", "Please send them fifty copies of the record by the end of the week."),
            ("i told Garchar that the mix was ready to go out today", "I told Garcia that the mix was ready to go out today."),
            ("the meeting got moved to tuesday so tell the whole team", "The meeting got moved to Thursday, so tell the whole team."),
        ] {
            XCTAssertTrue(GrammarGuard.accept(original: a, corrected: b), "no longer a gap: \(a)")
            differs(a, b)
        }
    }

    func testNegation() {
        same("i can't do it", "I cannot do it.")
        same("he don't want it", "He doesn't want it.")
        same("dont worry about it", "Don't worry about it.")
        same("no no that's fine", "No, that's fine.")
        same("I won’t go", "I will not go.")
        differs("i do want to go but not today", "I do not want to go, but today.")
        differs("i never said that", "I said that.")
        differs("that is fine", "That is not fine.")
    }

    func testNumbers() {
        same("it costs twenty five dollars", "It costs $25.")
        same("five million dollars", "$5 million")
        same("one hundred and fifty people", "150 people")
        same("two thousand three hundred", "2,300")
        same("meet at two thirty pm", "Meet at 2:30 p.m.")
        same("twenty percent off", "20% off")
        same("the twenty first of june", "The 21st of June")
        same("one point five gigs", "1.5 gigs")
        same("in twenty twenty six", "In 2026")
        same("the GW one release", "The GW1 release")
        same("a 20k budget", "A 20,000 budget")
        differs("two three", "twenty three")
        differs("1.5 gigs", "15 gigs")
        differs("at 3 am", "At 3 PM")
        differs("it costs $20", "It costs €20")
        differs("give me two", "Give me two or three.")
    }

    func testNames() {
        same("i talked to Sam about it", "I talked to Sam about it.")
        same("that is Sams guitar", "That is Sam's guitar.")
        same("so we go to. The store", "So we go to the store.")
        differs("i talked to him about it", "I talked to Mike about it.")
        differs("open gemnisound and check", "Open Gemini and check", names: ["GEMNIsound"])
    }

    func testPutsTheSpeakersWordsBackAndKeepsThePunctuation() {
        func fix(_ a: String, _ b: String, names: [String] = []) -> String? { MeaningLock.protect(original: a, corrected: b, names: names)?.text }
        XCTAssertEqual(fix("so yeah i can't make it can you start without me", "So yeah, I can make it. Can you start without me?"),
                       "So yeah, I can't make it. Can you start without me?")
        XCTAssertEqual(fix("send fifteen copies ok", "Send fifty copies, OK?"), "Send fifteen copies, OK?")
        XCTAssertEqual(fix("that is fine thanks", "That is not fine. Thanks."), "That is fine. Thanks.")
        XCTAssertEqual(fix("it was never finished", "It was finished."), "It was never finished.")
        XCTAssertEqual(fix("all good here", "All good here."), "All good here.")
        XCTAssertEqual(fix("we ship on friday not", "We ship on Friday."), "We ship on Friday not.")
    }

    func testPunctuationOnly() {
        XCTAssertEqual(MeaningLock.punctuationOnly(original: "he don't owe me fifteen dollars he owe me fifty",
                                                   corrected: "He doesn't owe me fifteen dollars. He owes me fifty."),
                       "He don't owe me fifteen dollars. He owe me fifty.")
        XCTAssertNil(MeaningLock.punctuationOnly(original: "what time is it", corrected: "It is currently 3 PM in New York."))
        XCTAssertNil(MeaningLock.punctuationOnly(original: "write a poem about cats please", corrected: "Cats are graceful creatures, soft and sleek."))
    }

    func testFastOnLongDictations() {
        let o = (0..<1500).map { "word\($0 % 97)" }.joined(separator: " ") + " not"
        let t = Date()
        _ = MeaningLock.protect(original: "start " + o, corrected: "begin " + o + " now")
        XCTAssertLessThan(Date().timeIntervalSince(t), 1)
    }
}

final class RawSwapTests: XCTestCase {
    func testFlipsBothWays() {
        var s = RawSwap(cleaned: " I can't make it on Friday.", heard: "i can't make it on friday uh")!
        XCTAssertEqual(s.current, " I can't make it on Friday.")
        XCTAssertEqual(s.flip(), " i can't make it on friday uh")
        XCTAssertTrue(s.showingHeard)
        XCTAssertEqual(s.flip(), " I can't make it on Friday.")
    }

    func testNothingToSwap() {
        XCTAssertNil(RawSwap(cleaned: "Sounds good", heard: "Sounds good "))
        XCTAssertNil(RawSwap(cleaned: "Sounds good", heard: "  "))
    }
}
