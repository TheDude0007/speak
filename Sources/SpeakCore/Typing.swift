import Foundation

/// How text gets into the focused app, and which way works in which app.
public enum InsertRoute: String, Codable, Sendable, CaseIterable {
    case accessibility   // set the field's selected text directly (native apps)
    case typing          // synthetic Unicode key events: no clipboard
    case paste           // transient clipboard + ⌘V, clipboard restored
}

public enum TypingPlan {
    /// Synthetic key events carry at most 20 UTF-16 units each. Splits on grapheme
    /// boundaries so emoji and accented letters are never cut in half.
    public static func chunks(_ text: String, maxUnits: Int = 20) -> [String] {
        var out: [String] = []
        var cur = ""
        var curUnits = 0
        for ch in text {
            let u = String(ch).utf16.count
            if curUnits + u > maxUnits, !cur.isEmpty { out.append(cur); cur = ""; curUnits = 0 }
            cur.append(ch); curUnits += u
        }
        if !cur.isEmpty { out.append(cur) }
        return out
    }

    /// Typing can't carry line breaks safely (Return sends a chat message or runs a
    /// terminal command), and very long text is faster pasted.
    public static func canType(_ text: String) -> Bool {
        !text.contains(where: \.isNewline) && text.utf16.count <= 4000
    }

    /// Routes to try, best first. `learned`: what has been seen to fail in this app.
    public static func routes(text: String, axEligible: Bool, failed: Set<InsertRoute>, typingEnabled: Bool) -> [InsertRoute] {
        var r: [InsertRoute] = []
        if axEligible, !failed.contains(.accessibility) { r.append(.accessibility) }
        if typingEnabled, canType(text), !failed.contains(.typing) { r.append(.typing) }
        r.append(.paste)
        return r
    }
}

/// What Speak has seen work per app: a route that verifiably didn't land is skipped
/// there next time; one that verifiably landed clears the mark.
public struct RouteMemory: Codable, Equatable, Sendable {
    public var failed: [String: Set<InsertRoute>] = [:]
    public init() {}

    public func failures(for bundleID: String?) -> Set<InsertRoute> { bundleID.flatMap { failed[$0] } ?? [] }

    public mutating func record(_ route: InsertRoute, landed: Bool, bundleID: String?) {
        guard let id = bundleID, route != .paste else { return }
        if landed { failed[id]?.remove(route); if failed[id]?.isEmpty == true { failed[id] = nil } }
        else { failed[id, default: []].insert(route) }
    }
}

/// Did the text land? Compares the field before and after inserting.
public enum LandingCheck {
    public enum Result: Equatable, Sendable { case landed, missed, unknown }

    /// `before`/`after`: character counts (nil: unreadable). `tail`: text just before the
    /// caret afterwards (nil: unreadable). `replacedLength`: selection length that was replaced.
    public static func judge(text: String, before: Int?, after: Int?, replacedLength: Int, tail: String?) -> Result {
        let len = text.utf16.count
        if let tail, !tail.isEmpty {
            let want = String(text.suffix(min(text.count, 12)))
            if tail.hasSuffix(want) { return .landed }
        }
        guard let before, let after else { return .unknown }
        if after - before == len - replacedLength, len != replacedLength { return .landed }
        if after == before, len != replacedLength { return .missed }
        return .unknown   // the app reformatted it (auto-complete, rich text): can't tell
    }
}
