import XCTest
@testable import SpeakCore

/// Two made-up voices with different resonances. Thresholds were set on real speech;
/// these tests pin the rules, above all the ones that protect the owner's words.
final class VoiceLockTests: XCTestCase {
    enum Who { case owner, guest }

    func voice(_ who: Who, _ seconds: Double, gain: Float = 0.2) -> [Float] {
        var seed: UInt64 = 7
        let formants: [Double] = who == .owner ? [500, 1500, 2500] : [900, 2900, 5200]
        let f0 = who == .owner ? 115.0 : 210.0
        return (0..<Int(seconds * 16000)).map { n in
            seed = seed &* 6364136223846793005 &+ 1442695040888963407
            let t = Double(n) / 16000
            let wobble = 1 + 0.12 * sin(2 * .pi * 3 * t)      // vowels move
            var x = Double(seed >> 40) / Double(1 << 24) * 0.002
            var h = f0
            while h < 7000 {
                let a = formants.reduce(0.0) { $0 + exp(-pow((h - $1 * wobble) / 250, 2)) } + 0.01
                x += a * sin(2 * .pi * h * t) / 6
                h += f0
            }
            return Float(x) * gain
        }
    }
    let gap = [Float](repeating: 0, count: 16000 / 2)

    func map(_ x: [Float]) -> VoiceMap { let m = VoiceMap(sampleRate: 16000); m.push(x); return m }
    func owner() -> VoiceProfile { var p = VoiceProfile(); p.learn(map(voice(.owner, 14) + gap)); XCTAssertTrue(p.isMature, "\(p.seconds) s"); return p }
    func words(_ names: [String], from: Double, to: Double) -> [VoiceLock.TimedWord] {
        let step = (to - from) / Double(names.count)
        return names.enumerated().map { .init(" " + $1, from + step * Double($0), from + step * Double($0 + 1)) }
    }

    func testRemovesAnotherVoiceEvenWhenJustAsLoud() {
        let m = map(voice(.owner, 3) + gap + voice(.guest, 3) + gap)
        let mine = words(["send", "the", "report"], from: 0, to: 3), theirs = words(["what", "a", "game"], from: 3.5, to: 6.5)
        let v = VoiceLock.judge(mine + theirs, map: m, profile: owner())
        XCTAssertEqual(v.kept, mine, v.note)
        XCTAssertEqual(v.dropped, theirs, v.note)
    }

    func testNeverRemovesOwnerForBeingQuiet() {
        let m = map(voice(.owner, 3) + gap + voice(.owner, 3, gain: 0.03) + gap)   // 16 dB down
        let all = words(["normal", "then", "very", "quiet"], from: 0, to: 6.5)
        XCTAssertEqual(VoiceLock.judge(all, map: m, profile: owner()).kept, all)
    }

    func testKeepsEverythingUntilVoiceIsLearned() {
        let m = map(voice(.owner, 3) + gap + voice(.guest, 3) + gap)
        let all = words(["a", "b", "c", "d"], from: 0, to: 6.5)
        XCTAssertEqual(VoiceLock.judge(all, map: m, profile: nil).kept, all)
        var young = VoiceProfile(); young.learn(map(voice(.owner, 5) + gap))
        XCTAssertFalse(young.isMature)
        XCTAssertEqual(VoiceLock.judge(all, map: m, profile: young).kept, all)
    }

    func testKeepsEverythingWhenOwnerIsNotFound() {
        let all = words(["new", "microphone", "perhaps"], from: 0, to: 4)
        XCTAssertEqual(VoiceLock.judge(all, map: map(voice(.guest, 4) + gap), profile: owner()).kept, all)
    }

    func testMatureProfileDoesNotLearnAnotherVoice() {
        var p = owner(); let before = p
        p.learn(map(voice(.guest, 6) + gap))
        XCTAssertEqual(p, before)
    }
}
