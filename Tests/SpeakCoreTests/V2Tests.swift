import XCTest
@testable import SpeakCore

final class V2Tests: XCTestCase {
    func testSendIt() {
        XCTAssertEqual(VoiceCommands.extractSend("Looks good to me. Send it."), .init(text: "Looks good to me.", pressReturn: true))
        XCTAssertEqual(VoiceCommands.extractSend("ship the build press enter"), .init(text: "ship the build", pressReturn: true))
        XCTAssertEqual(VoiceCommands.extractSend("Can you send it to Sam?").pressReturn, false)
        XCTAssertEqual(VoiceCommands.extractSend("Please send it.").pressReturn, false)
        XCTAssertEqual(VoiceCommands.extractSend("Send it.").pressReturn, true)
        XCTAssertEqual(VoiceCommands.extractSend("Send it.").text, "")
        XCTAssertEqual(VoiceCommands.extractSend("Hello there").pressReturn, false)
        XCTAssertEqual(VoiceCommands.extractSend("Let's meet for coffee at three send it"), .init(text: "Let's meet for coffee at three", pressReturn: true))
        XCTAssertEqual(VoiceCommands.extractSend("I'll send it").pressReturn, false)
        XCTAssertEqual(VoiceCommands.extractSend("can you send it").pressReturn, false)
        XCTAssertEqual(VoiceCommands.extractSend("Lowered the bass in the chorus send it").pressReturn, true)
    }

    func testSnippets() {
        let s = ["my email": "me@example.com", "sign off": "Thanks,\nC"]
        XCTAssertEqual(VoiceCommands.snippet(for: "My email.", in: s), "me@example.com")
        XCTAssertEqual(VoiceCommands.snippet(for: "Sign off", in: s), "Thanks,\nC")
        XCTAssertNil(VoiceCommands.snippet(for: "check my email", in: s))
    }

    func testBacktrack() {
        XCTAssertEqual(Backtrack.apply("Let's do coffee at 2, actually 3."), "Let's do coffee at 3.")
        XCTAssertEqual(Backtrack.apply("meet on Tuesday no wait Wednesday"), "meet on Wednesday")
        XCTAssertEqual(Backtrack.apply("call at 2 p.m. I mean 4 p.m. please"), "call at 4 p.m. please")
        XCTAssertEqual(Backtrack.apply("there were three actually four people"), "there were four people")
        XCTAssertEqual(Backtrack.apply("I actually think it works"), "I actually think it works")
        XCTAssertEqual(Backtrack.apply("It costs 5 actually it's fine"), "It costs 5 actually it's fine")
        XCTAssertEqual(Backtrack.apply("Book it for March sorry April"), "Book it for March sorry April") // "march" ambiguous
        XCTAssertEqual(Backtrack.apply("Book it for June sorry July."), "Book it for July.")
        XCTAssertEqual(Backtrack.apply("It's 2. Actually 3"), "It's 3.")
    }

    func testCasualStyle() {
        XCTAssertEqual(WritingStyle.casual.apply("Sounds good, see you there."), "sounds good, see you there")
        XCTAssertEqual(WritingStyle.casual.apply("Are you coming?"), "are you coming?")
        XCTAssertEqual(WritingStyle.casual.apply("Sam is here. I think we can start."), "Sam is here. I think we can start")
        XCTAssertEqual(WritingStyle.standard.apply("Sounds good."), "Sounds good.")
        XCTAssertEqual(WritingStyle.resolve(bundleID: "com.tinyspeck.slackmacgap", overrides: [:]), .casual)
        XCTAssertEqual(WritingStyle.resolve(bundleID: "com.tinyspeck.slackmacgap", overrides: ["com.tinyspeck.slackmacgap": .standard]), .standard)
    }

    func testContextHarvest() {
        let t = "Hi Collin, the GEMNIsound build of GW1 failed in buildPresetIndex. Ask Priya about it. The NASA_DATA var is unset."
        let terms = ContextHarvester.terms(from: t)
        for x in ["Collin", "GEMNIsound", "GW1", "buildPresetIndex", "Priya", "NASA_DATA"] { XCTAssertTrue(terms.contains(x), x) }
        for x in ["Hi", "The", "Ask", "failed"] { XCTAssertFalse(terms.contains(x), x) }
    }

    func testIdentifierMatcher() {
        XCTAssertEqual(IdentifierMatcher.parts("getUserName"), ["get", "user", "name"])
        XCTAssertEqual(IdentifierMatcher.parts("max_retry_count"), ["max", "retry", "count"])
        XCTAssertEqual(IdentifierMatcher.apply("Rename get user name to fetch user", identifiers: ["getUserName", "fetchUser"]),
                       "Rename getUserName to fetchUser")
        XCTAssertEqual(IdentifierMatcher.apply("Bump max retry count.", identifiers: ["max_retry_count"]), "Bump max_retry_count.")
        XCTAssertEqual(IdentifierMatcher.apply("the user name field", identifiers: ["username"]), "the user name field")
        XCTAssertEqual(IdentifierMatcher.apply("rename get username now", identifiers: ["getUserName"]), "rename getUserName now")
    }

    func testEditLearner() {
        XCTAssertEqual(EditLearner.corrections(inserted: "Ship the Gemini sound update on Friday.",
                                               current: "Ship the GEMNIsound update on Friday. Next line"),
                       [.init(from: "Gemini sound", to: "GEMNIsound")])
        XCTAssertEqual(EditLearner.corrections(inserted: "Ask Pria about it.", current: "Hello. Ask Priya about it."),
                       [.init(from: "Pria", to: "Priya")])
        // common-word fix isn't vocabulary
        XCTAssertEqual(EditLearner.corrections(inserted: "Put it over their.", current: "Put it over there."), [])
        // a rewrite is not a correction
        XCTAssertEqual(EditLearner.corrections(inserted: "We should ship it today.", current: "Totally different sentence now here."), [])
        XCTAssertEqual(EditLearner.corrections(inserted: "Same text.", current: "Same text."), [])
        // last word fixed
        XCTAssertEqual(EditLearner.corrections(inserted: "Send it to Jovie", current: "Send it to Jovy"), [.init(from: "Jovie", to: "Jovy")])
    }

    func testSplice() {
        XCTAssertEqual(Splice.tail(of: "speak will insert a period I want to go home", after: "Speak will insert a period."), "I want to go home")
        XCTAssertNil(Splice.tail(of: "speak will insert", after: "speak would"))
        XCTAssertEqual(Splice.tail(of: "a b c", after: "a b c"), "")
        let (h, l) = Splice.splitLastSentence("One two. Three four. Five six")
        XCTAssertEqual(h, "One two. Three four."); XCTAssertEqual(l, "Five six")
        let (h2, l2) = Splice.splitLastSentence("Only one sentence.")
        XCTAssertEqual(h2, ""); XCTAssertEqual(l2, "Only one sentence.")
        XCTAssertEqual(Splice.dropLastWords("a b c d", 2), "a b")
    }

    func testGuardKeepsOrder() {
        XCTAssertFalse(GrammarGuard.accept(original: "Can you rename get username to fetch user profile and bump it",
                                           corrected: "Can you rename fetch user profile to get username and bump it?"))
    }

    func testStrictGuard() {
        XCTAssertFalse(GrammarGuard.sameWords(original: "quick update on the release the", corrected: "Quick update on the release date."))
        XCTAssertTrue(GrammarGuard.sameWords(original: "he don't need it today", corrected: "He doesn't need it today."))
        XCTAssertFalse(GrammarGuard.sameWords(original: "send the stems to the label", corrected: "Send the stems to the label tomorrow."))
        XCTAssertTrue(GrammarGuard.strict(original: "the vocal still needs some work and i think", corrected: "The vocal still needs some work, and I think"))
        XCTAssertFalse(GrammarGuard.strict(original: "the new track and send", corrected: "the new song track and send"))
        XCTAssertFalse(GrammarGuard.strict(original: "needs some work and i think", corrected: "needs some work. It needs some work. And I think"))
        XCTAssertFalse(GrammarGuard.strict(original: "way too short", corrected: "way too late"))
        XCTAssertFalse(GrammarGuard.strict(original: "i think if we stay focused we can get it done", corrected: "Think if we stay focused, we can get it done."))
        XCTAssertTrue(GrammarGuard.strict(original: String(repeating: "word ", count: 24) + "go to the studio record it",
                                          corrected: String(repeating: "word ", count: 24) + "go to the studio and record it."))
    }

    func testDropFinalPeriod() {
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("Sounds good."), "Sounds good")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("Hello."), "Hello")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("I'll be there. See you at three."), "I'll be there. See you at three")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("Are you coming?"), "Are you coming?")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("Wow!"), "Wow!")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("Wait..."), "Wait...")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("He said \"go.\""), "He said \"go\"")
        XCTAssertEqual(FinalPunctuation.dropFinalPeriod("no period"), "no period")
    }
}
