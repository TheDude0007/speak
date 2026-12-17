import Foundation

/// Step-by-step trace for troubleshooting: ~/Library/Logs/Speak.log (kept small).
/// Records gesture/engine/insert events and dictated text only; never other keystrokes.
/// Writes are asynchronous on a utility queue with one open file handle, so logging
/// never costs the main thread a syscall.
enum Log {
    #if os(macOS)
    static let url = FileManager.default.homeDirectoryForCurrentUser.appendingPathComponent("Library/Logs/Speak.log")
    #else
    static let url = FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0].appendingPathComponent("Speak.log")
    #endif
    private static let q = DispatchQueue(label: "speak.log", qos: .utility)
    private static let fmt: DateFormatter = { let f = DateFormatter(); f.dateFormat = "HH:mm:ss.SSS"; return f }()
    nonisolated(unsafe) private static var handle: FileHandle?
    nonisolated(unsafe) private static var written = 0

    /// What you dictate never goes in the log, only its size. SPEAK_LOG_TEXT=1 shows it for debugging.
    static func redact(_ s: String) -> String {
        ProcessInfo.processInfo.environment["SPEAK_LOG_TEXT"] != nil ? s.debugDescription : "(\(s.count) chars)"
    }

    /// Versions before 3.0 logged transcripts. Delete that log once.
    static func scrubOldTranscripts() {
        guard !UserDefaults.standard.bool(forKey: "logScrubbed") else { return }
        q.sync {
            try? handle?.close(); handle = nil; written = 0
            try? FileManager.default.removeItem(at: url)
        }
        UserDefaults.standard.set(true, forKey: "logScrubbed")
    }

    static func write(_ msg: String) {
        let now = Date()
        q.async {
            let line = "\(fmt.string(from: now)) \(msg)\n"
            if handle == nil || written > 2_000_000 {
                try? handle?.close()
                let size = (try? FileManager.default.attributesOfItem(atPath: url.path)[.size] as? Int) ?? 0
                if size > 2_000_000 || written > 2_000_000 { try? FileManager.default.removeItem(at: url) }
                if !FileManager.default.fileExists(atPath: url.path) { FileManager.default.createFile(atPath: url.path, contents: nil, attributes: [.posixPermissions: 0o600]) }
                handle = try? FileHandle(forWritingTo: url)
                _ = try? handle?.seekToEnd()
                written = size > 2_000_000 ? 0 : size
            }
            let d = Data(line.utf8)
            try? handle?.write(contentsOf: d)
            written += d.count
        }
    }

    /// Block until pending lines are on disk (headless modes exit right after).
    static func flush() { q.sync {} }
}
