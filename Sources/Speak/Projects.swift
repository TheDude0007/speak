import AppKit
import ApplicationServices
import Darwin
import SpeakCore

/// Finds the code project behind the front app, on this Mac only:
/// * Terminals: a coding agent (Claude Code, Codex, Gemini CLI…) running under the
///   terminal, and the folder it was started in.
/// * Editors: the open document's file (Xcode and native editors), or the folder name
///   in the window title (VS Code, Cursor, Windsurf: "file — folder").
/// Projects are scanned in the background and kept in memory for 10 minutes.
final class Projects: @unchecked Sendable {
    static let shared = Projects()

    struct Found: Sendable {
        let project: CodeProject?
        let agent: String?
    }

    private let lock = NSLock()
    private var cache: [String: (CodeProject, Date)] = [:]
    private var scanning: Set<String> = []
    private var byFolderName: [String: URL] = [:]
    private let queue = DispatchQueue(label: "speak.projects", qos: .utility)

    static let terminals: Set<String> = [
        "com.apple.Terminal", "com.googlecode.iterm2", "com.mitchellh.ghostty", "dev.warp.Warp-Stable",
        "net.kovidgoyal.kitty", "org.alacritty", "com.github.wez.wezterm",
    ]

    /// What's known right now, without waiting. Starts a scan when the project is new.
    func current(app: NSRunningApplication?, windowTitle: String?, document: URL?) -> Found {
        guard let app, let id = app.bundleIdentifier else { return Found(project: nil, agent: nil) }
        var agent: String?
        var root: URL?
        if Self.terminals.contains(id) || id.hasPrefix("com.microsoft.VSCode") || id == "com.todesktop.230313mzl4w4u92" {
            if let a = Self.agent(under: app.processIdentifier, title: windowTitle) {
                // In an editor's built-in terminal the agent counts only when that terminal has focus.
                if Self.terminals.contains(id) || (windowTitle ?? "").isEmpty == false { agent = Self.terminals.contains(id) ? a.name : nil }
                root = a.cwd.flatMap { CodeProject.root(containing: $0) } ?? a.cwd
            }
        }
        if root == nil, let document { root = CodeProject.root(containing: document) }
        if root == nil, let t = windowTitle, let name = Self.folderName(fromTitle: t) { root = folder(named: name) }
        guard let root else { return Found(project: nil, agent: agent) }
        return Found(project: project(at: root), agent: agent)
    }

    func project(at root: URL) -> CodeProject? {
        let key = root.standardizedFileURL.path
        lock.lock(); defer { lock.unlock() }
        if let (p, at) = cache[key], Date().timeIntervalSince(at) < 600 { return p }
        if !scanning.contains(key) {
            scanning.insert(key)
            queue.async { [weak self] in
                let t0 = CFAbsoluteTimeGetCurrent()
                let p = CodeProject.scan(root: root)
                Log.write("project: indexed \(p.files.count) files, \(p.identifiers.count) names in \(Int((CFAbsoluteTimeGetCurrent() - t0) * 1000)) ms")
                guard let self else { return }
                self.lock.lock(); self.cache[key] = (p, Date()); self.scanning.remove(key); self.lock.unlock()
            }
        }
        return cache[key]?.0   // the old index while a fresh one is made
    }

    /// "Inserter.swift — Speak" / "● main.ts - my-app - Cursor" -> "Speak" / "my-app".
    static func folderName(fromTitle t: String) -> String? {
        let parts = t.components(separatedBy: CharacterSet(charactersIn: "—–")).flatMap { $0.components(separatedBy: " - ") }
            .map { $0.trimmingCharacters(in: .whitespaces) }.filter { !$0.isEmpty }
        let skip: Set<String> = ["Visual Studio Code", "Cursor", "Windsurf", "Zed", "Xcode", "Untitled", "Welcome", "Extension Development Host"]
        let cands = parts.dropFirst().filter { !skip.contains($0) && !$0.contains(".") && !$0.hasPrefix("[") }
        return cands.last.map { $0.replacingOccurrences(of: " [SSH", with: "") }
    }

    /// A folder with this name in the usual places for code (no Documents/Desktop: macOS asks first).
    private func folder(named name: String) -> URL? {
        lock.lock()
        if let u = byFolderName[name] { lock.unlock(); return u }
        lock.unlock()
        let home = URL(fileURLWithPath: NSHomeDirectory())
        let bases = ["Developer", "Projects", "projects", "code", "Code", "src", "repos", "git", "dev", "work", "GitHub"].map { home.appendingPathComponent($0) }
        let fm = FileManager.default
        for base in bases where fm.fileExists(atPath: base.path) {
            let direct = base.appendingPathComponent(name)
            if fm.fileExists(atPath: direct.path) { remember(name, direct); return direct }
            for sub in (try? fm.contentsOfDirectory(atPath: base.path)) ?? [] where !sub.hasPrefix(".") {
                let u = base.appendingPathComponent(sub).appendingPathComponent(name)
                if fm.fileExists(atPath: u.appendingPathComponent(".git").path) { remember(name, u); return u }
            }
        }
        return nil
    }
    private func remember(_ name: String, _ u: URL) { lock.lock(); byFolderName[name] = u; lock.unlock() }

    // MARK: processes

    struct AgentProcess { let name: String; let pid: pid_t; let cwd: URL? }

    /// A coding agent among the terminal's descendant processes. With several (many tabs),
    /// the one whose folder or name is in the window title, else the newest.
    static func agent(under root: pid_t, title: String?) -> AgentProcess? {
        let kids = childMap()
        var stack = [root], seen = Set<pid_t>(), found: [AgentProcess] = []
        while let pid = stack.popLast(), seen.insert(pid).inserted, seen.count < 4000 {
            for c in kids[pid] ?? [] {
                if let name = CodingAgent.agent(argv: argv(c)) { found.append(AgentProcess(name: name, pid: c, cwd: cwd(c))) }
                stack.append(c)
            }
        }
        guard !found.isEmpty else { return nil }
        if found.count == 1 { return found[0] }
        let t = (title ?? "").lowercased()
        if let hit = found.first(where: { a in a.cwd.map { t.contains($0.lastPathComponent.lowercased()) } ?? false }) { return hit }
        if let hit = found.first(where: { t.contains($0.name.lowercased().components(separatedBy: " ")[0]) }) { return hit }
        return found.max { $0.pid < $1.pid }
    }

    private static func childMap() -> [pid_t: [pid_t]] {
        // All users: Terminal runs your shell under a root-owned `login` process.
        var mib: [Int32] = [CTL_KERN, KERN_PROC, KERN_PROC_ALL, 0]
        var size = 0
        guard sysctl(&mib, 4, nil, &size, nil, 0) == 0, size > 0 else { return [:] }
        let count = size / MemoryLayout<kinfo_proc>.stride + 16
        var procs = [kinfo_proc](repeating: kinfo_proc(), count: count)
        size = count * MemoryLayout<kinfo_proc>.stride
        guard sysctl(&mib, 4, &procs, &size, nil, 0) == 0 else { return [:] }
        var map: [pid_t: [pid_t]] = [:]
        for p in procs.prefix(size / MemoryLayout<kinfo_proc>.stride) {
            map[p.kp_eproc.e_ppid, default: []].append(p.kp_proc.p_pid)
        }
        return map
    }

    static func argv(_ pid: pid_t) -> [String] {
        var mib: [Int32] = [CTL_KERN, KERN_PROCARGS2, pid]
        var size = 0
        guard sysctl(&mib, 3, nil, &size, nil, 0) == 0, size > 4 else { return [] }
        var buf = [UInt8](repeating: 0, count: size)
        guard sysctl(&mib, 3, &buf, &size, nil, 0) == 0 else { return [] }
        let argc = buf.withUnsafeBytes { $0.load(as: Int32.self) }
        var i = 4
        while i < size, buf[i] != 0 { i += 1 }      // executable path
        while i < size, buf[i] == 0 { i += 1 }
        var out: [String] = []
        while out.count < min(Int(argc), 4), i < size {
            let start = i
            while i < size, buf[i] != 0 { i += 1 }
            out.append(String(decoding: buf[start..<i], as: UTF8.self))
            i += 1
        }
        return out
    }

    static func cwd(_ pid: pid_t) -> URL? {
        var info = proc_vnodepathinfo()
        let n = proc_pidinfo(pid, PROC_PIDVNODEPATHINFO, 0, &info, Int32(MemoryLayout<proc_vnodepathinfo>.size))
        guard n == Int32(MemoryLayout<proc_vnodepathinfo>.size) else { return nil }
        let path = withUnsafeBytes(of: info.pvi_cdir.vip_path) { raw in
            String(decoding: raw.prefix { $0 != 0 }, as: UTF8.self)
        }
        return path.isEmpty ? nil : URL(fileURLWithPath: path, isDirectory: true)
    }
}
