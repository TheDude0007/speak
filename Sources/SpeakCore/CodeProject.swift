import Foundation

/// The code project you're working in, read from disk on this Mac: its identifiers
/// (so "get user name" types `getUserName` even when it isn't on screen) and its
/// file names (so "index dot ts" types `index.ts`, or `@src/index.ts` for a coding agent).
public struct CodeProject: Sendable {
    public let root: URL
    public let files: [String]                 // relative paths
    public let identifiers: [String]           // compound identifiers, most used first

    public static let sourceExtensions: Set<String> = [
        "swift", "m", "mm", "h", "c", "cc", "cpp", "hpp", "rs", "go", "py", "rb", "js", "jsx", "ts", "tsx", "mjs", "cjs",
        "java", "kt", "kts", "scala", "cs", "php", "lua", "dart", "ex", "exs", "erl", "hs", "ml", "zig", "sh", "zsh",
        "sql", "vue", "svelte", "html", "css", "scss", "json", "yaml", "yml", "toml", "md", "gradle", "proto",
    ]
    static let skipDirs: Set<String> = [
        ".git", "node_modules", ".build", "build", "dist", "out", "target", "Pods", "DerivedData", ".next", ".venv",
        "venv", "__pycache__", ".gradle", ".idea", ".swiftpm", "vendor", "coverage", ".cache", ".turbo", "Carthage",
    ]

    /// The nearest folder above `path` that looks like a project root.
    public static func root(containing path: URL) -> URL? {
        guard let r = findRoot(containing: path) else { return nil }
        return isTooBroad(r) ? nil : r
    }

    /// Never index your home folder, a whole drive, or the folders macOS guards with a
    /// permission prompt (Documents, Desktop, Downloads…): only a real project.
    public static func isTooBroad(_ u: URL) -> Bool {
        let p = u.standardizedFileURL.path
        let home = NSHomeDirectory()
        if p == "/" || p == home || home.hasPrefix(p + "/") || p.hasPrefix("/Volumes/") && p.split(separator: "/").count <= 2 { return true }
        let guarded = ["Documents", "Desktop", "Downloads", "Library", "Pictures", "Movies", "Music", "Public"]
        return guarded.contains { p == home + "/" + $0 || p.hasPrefix(home + "/" + $0 + "/") }
    }

    static func findRoot(containing path: URL) -> URL? {
        var dir = path.hasDirectoryPath ? path : path.deletingLastPathComponent()
        let fm = FileManager.default
        let markers = [".git", "Package.swift", "package.json", "Cargo.toml", "go.mod", "pyproject.toml", ".xcodeproj"]
        var fallback: URL?
        for _ in 0..<12 {
            let names = (try? fm.contentsOfDirectory(atPath: dir.path)) ?? []
            if names.contains(".git") { return dir }
            if fallback == nil, names.contains(where: { n in markers.contains(n) || n.hasSuffix(".xcodeproj") }) { fallback = dir }
            let up = dir.deletingLastPathComponent()
            if up.path == dir.path || up.path == "/" || up.path == NSHomeDirectory() { break }
            dir = up
        }
        return fallback
    }

    /// Walks the project (bounded: 4000 files, 25 MB of source read) and indexes it.
    public static func scan(root: URL, maxFiles: Int = 4000, maxBytes: Int = 25_000_000) -> CodeProject {
        if isTooBroad(root) { return CodeProject(root: root, files: [], identifiers: []) }
        let fm = FileManager.default
        var files: [String] = []
        var counts: [String: Int] = [:]
        var bytes = 0
        let base = root.standardizedFileURL.path
        if let e = fm.enumerator(at: root, includingPropertiesForKeys: [.isDirectoryKey, .fileSizeKey], options: [.skipsPackageDescendants]) {
            for case let url as URL in e {
                let name = url.lastPathComponent
                let vals = try? url.resourceValues(forKeys: [.isDirectoryKey, .fileSizeKey])
                if vals?.isDirectory == true {
                    if skipDirs.contains(name) || (name.hasPrefix(".") && name != ".github") { e.skipDescendants() }
                    continue
                }
                guard files.count < maxFiles else { break }
                var rel = url.standardizedFileURL.path
                if rel.hasPrefix(base + "/") { rel.removeFirst(base.count + 1) }
                files.append(rel)
                let ext = url.pathExtension.lowercased()
                guard sourceExtensions.contains(ext), ext != "json", ext != "md",
                      let size = vals?.fileSize, size < 600_000, bytes + size <= maxBytes,
                      let text = try? String(contentsOf: url, encoding: .utf8) else { continue }
                bytes += size
                for (id, n) in identifiers(in: text) { counts[id, default: 0] += n }
            }
        }
        let ranked = counts.sorted { $0.value != $1.value ? $0.value > $1.value : $0.key < $1.key }.map(\.key)
        return CodeProject(root: root, files: files, identifiers: Array(ranked.prefix(2000)))
    }

    public init(root: URL, files: [String], identifiers: [String]) {
        self.root = root; self.files = files; self.identifiers = identifiers
    }

    static let idRegex = try! NSRegularExpression(pattern: "(?<![A-Za-z0-9_$])[A-Za-z_$][A-Za-z0-9_$]{3,48}")

    /// Compound identifiers (camelCase, PascalCase with two parts, snake_case) and their counts.
    public static func identifiers(in source: String) -> [String: Int] {
        var out: [String: Int] = [:]
        let ns = source as NSString
        idRegex.enumerateMatches(in: source, range: NSRange(location: 0, length: ns.length)) { m, _, _ in
            guard let m else { return }
            let t = ns.substring(with: m.range)
            guard ContextHarvester.isIdentifier(t), !t.hasPrefix("_"), !t.hasPrefix("$") else { return }
            let parts = IdentifierMatcher.parts(t)
            guard parts.count >= 2, parts.count <= 5, parts.allSatisfy({ $0.count >= 2 || $0.allSatisfy(\.isNumber) }) else { return }
            out[t, default: 0] += 1
        }
        return out
    }

    /// File names without extension, as the recognizer should hear them ("Inserter").
    public func fileStems(limit: Int = 20) -> [String] {
        var seen = Set<String>()
        return files.compactMap { f -> String? in
            let ext = (f as NSString).pathExtension.lowercased()
            guard Self.sourceExtensions.contains(ext), ext != "json", ext != "md" else { return nil }
            let stem = ((f as NSString).lastPathComponent as NSString).deletingPathExtension
            return stem.count >= 4 && seen.insert(stem.lowercased()).inserted ? stem : nil
        }.prefix(limit).map { $0 }
    }

    /// Words to give the recognizer: the most used identifiers, as words, plus file stems.
    public func recognizerTerms(limit: Int = 60) -> [String] {
        var seen = Set<String>()
        var out: [String] = []
        for id in identifiers where out.count < limit {
            if seen.insert(id.lowercased()).inserted { out.append(id) }
        }
        return out
    }
}

/// Spoken file names: "index dot ts" -> `index.ts`; with `tag` (coding agents),
/// "check index dot ts" or "look at inserter" -> `@Sources/Speak/Inserter.swift`.
public enum FileTagger {
    static func norm(_ s: String) -> String { s.lowercased().filter { $0.isLetter || $0.isNumber } }

    struct Index {
        var byName: [String: String] = [:]     // "inserter.swift" (normalized stem + "." + ext) -> path
        var byStem: [String: [String]] = [:]   // "inserter" -> paths
        init(_ files: [String]) {
            for f in files.sorted(by: { ($0.split(separator: "/").count, $0) < ($1.split(separator: "/").count, $1) }) {
                let name = (f as NSString).lastPathComponent
                let ext = (name as NSString).pathExtension.lowercased()
                let stem = norm((name as NSString).deletingPathExtension)
                guard !stem.isEmpty else { continue }
                let key = stem + "." + ext
                if byName[key] == nil { byName[key] = f }
                byStem[stem, default: []].append(f)
            }
        }

        /// The one file with this extension whose name is a letter or two off (names of 6+ letters).
        func near(stem: String, ext: String) -> String? {
            guard stem.count >= 6 else { return nil }
            let limit = stem.count >= 10 ? 2 : 1
            let hits = byName.filter { key, _ in
                key.hasSuffix("." + ext) && abs(key.count - ext.count - 1 - stem.count) <= limit
                    && SpellTeach.distance(String(key.dropLast(ext.count + 1)), stem) <= limit
            }
            return hits.count == 1 ? hits.first!.value : nil
        }
    }

    static let dotted = try! NSRegularExpression(pattern: "(?i)(?:\\b(at|tag|tagged)\\s+)?\\b((?:[A-Za-z0-9_-]+\\s+){0,3}[A-Za-z0-9_-]+)\\s+dot\\s+([A-Za-z0-9]{1,6})\\b")
    static let literal = try! NSRegularExpression(pattern: "(?<![@/\\w])(?:\\b(at|tag|tagged)\\s+)?\\b([A-Za-z0-9_-]+)\\.([A-Za-z0-9]{1,6})\\b(?!\\.\\w)")
    static let triggered = try! NSRegularExpression(pattern: "(?i)\\b(at|tag|tagged)\\s+((?:[A-Za-z0-9_-]+\\s+){0,2}[A-Za-z0-9_-]+)")

    public static func apply(_ text: String, files: [String], tag: Bool) -> String {
        guard !files.isEmpty else { return text }
        let idx = Index(files)
        var out = text
        // 1. "<words> dot <ext>": take the longest run of trailing words that names a file.
        out = replace(out, dotted) { groups in
            let trigger = groups[0], stemWords = (groups[1] ?? "").split(separator: " ").map(String.init), ext = (groups[2] ?? "").lowercased()
            for k in stride(from: stemWords.count, through: 1, by: -1) {
                let stem = norm(stemWords.suffix(k).joined())
                if let path = idx.byName[stem + "." + ext] {
                    let lead = stemWords.dropLast(k).joined(separator: " ")
                    let name = tag ? "@" + path : (path as NSString).lastPathComponent
                    let keepTrigger = !tag && trigger != nil ? trigger! + " " : ""
                    return keepTrigger + (lead.isEmpty ? "" : lead + " ") + name
                }
            }
            return nil
        }
        // 2. A file name the recognizer already wrote ("index.ts", or a near miss like
        //    "inserted.swift" for Inserter.swift: same extension, one or two letters off).
        out = replace(out, literal) { groups in
            let trigger = groups[0], stem = norm(groups[1] ?? ""), ext = (groups[2] ?? "").lowercased()
            guard let path = idx.byName[stem + "." + ext] ?? idx.near(stem: stem, ext: ext) else { return nil }
            let name = tag ? "@" + path : (path as NSString).lastPathComponent
            return (!tag && trigger != nil ? trigger! + " " : "") + name
        }
        guard tag else { return out }
        // 3. "at/tag <name>" without an extension: only a unique file stem counts.
        out = replace(out, triggered) { groups in
            let words = (groups[1] ?? "").split(separator: " ").map(String.init)
            for k in stride(from: words.count, through: 1, by: -1) {
                let stem = norm(words.prefix(k).joined())
                guard stem.count >= 3, let paths = idx.byStem[stem], paths.count == 1 else { continue }
                let rest = words.dropFirst(k).joined(separator: " ")
                return "@" + paths[0] + (rest.isEmpty ? "" : " " + rest)
            }
            return nil
        }
        return out
    }

    /// Regex replace with a closure over capture groups (nil keeps the match).
    static func replace(_ s: String, _ re: NSRegularExpression, _ f: ([String?]) -> String?) -> String {
        let ns = s as NSString
        var out = ""
        var last = 0
        for m in re.matches(in: s, range: NSRange(location: 0, length: ns.length)) {
            let groups: [String?] = (1..<m.numberOfRanges).map { i in
                let r = m.range(at: i); return r.location == NSNotFound ? nil : ns.substring(with: r)
            }
            guard let rep = f(groups) else { continue }
            out += ns.substring(with: NSRange(location: last, length: m.range.location - last)) + rep
            last = m.range.location + m.range.length
        }
        return out + ns.substring(from: last)
    }
}

/// Coding agents that run in a terminal: Claude Code, Codex, Gemini CLI and others.
public enum CodingAgent {
    public static let names: [String: String] = [
        "claude": "Claude Code", "codex": "Codex", "gemini": "Gemini CLI", "aider": "Aider", "cline": "Cline",
        "cursor-agent": "Cursor Agent", "opencode": "opencode", "qwen": "Qwen Code", "amp": "Amp", "goose": "Goose",
        "copilot": "Copilot CLI", "crush": "Crush",
    ]

    /// The agent a process is, from its argv (node-based CLIs run as `node …/bin/gemini`).
    public static func agent(argv: [String]) -> String? {
        for a in argv.prefix(3) {
            let base = (a as NSString).lastPathComponent.lowercased()
            if let n = names[base] { return n }
            let lower = a.lowercased()
            for (marker, n) in [("/@anthropic-ai/claude-code/", "Claude Code"), ("/gemini-cli/", "Gemini CLI"),
                                ("/@openai/codex/", "Codex"), ("/@qwen-code/", "Qwen Code"), ("/opencode-ai/", "opencode")]
            where lower.contains(marker) { return n }
        }
        return nil
    }

    /// Plain text for an agent prompt: no list numbering or bullets the agent would read
    /// as markdown, line breaks kept as spaces unless the dictation had paragraphs.
    public static func plain(_ text: String) -> String {
        let lines = text.components(separatedBy: "\n")
        guard lines.count > 1 else { return text }
        let cleaned = lines.map { line -> String in
            var l = line.trimmingCharacters(in: .whitespaces)
            if let r = l.range(of: "^(?:[0-9]{1,2}[.)]|[-•*])\\s+", options: .regularExpression) { l.removeSubrange(r) }
            return l
        }.filter { !$0.isEmpty }
        return cleaned.map { l in
            l.last.map { ".!?:;,".contains($0) } == true ? l : l + "."
        }.joined(separator: " ")
    }
}
