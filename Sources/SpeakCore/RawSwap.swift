import Foundation

/// Raw Swap: one shortcut flips your last dictation, in place, between the cleaned-up
/// text and exactly what was heard (including anything Voice Lock left out), and back.
/// You can always see what cleanup did, and undo it, without retyping or opening history.
public struct RawSwap: Equatable, Sendable {
    public let cleaned: String
    public let heard: String
    public private(set) var showingHeard = false

    /// nil when there is nothing to swap (the two are the same).
    public init?(cleaned: String, heard: String) {
        let h = heard.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !h.isEmpty, Self.norm(h) != Self.norm(cleaned) else { return nil }
        self.cleaned = cleaned
        // Keep the spacing the cleaned text was given to sit after what came before it.
        let lead = String(cleaned.prefix { $0.isWhitespace })
        self.heard = lead + h
    }

    public var current: String { showingHeard ? heard : cleaned }

    /// Flips, returning the text that should replace `current`.
    public mutating func flip() -> String {
        showingHeard.toggle()
        return current
    }

    static func norm(_ s: String) -> String { s.trimmingCharacters(in: .whitespacesAndNewlines) }
}
