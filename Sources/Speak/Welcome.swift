import AppKit
import SwiftUI
@preconcurrency import AVFoundation
import Speech

/// First-run setup: live permission checklist, the one system setting that fights
/// the fn key, and a practice box. Shown on first launch and whenever a required
/// permission is missing; reopen from the menu ("Setup & permissions…").
@MainActor
final class WelcomeModel: ObservableObject {
    @Published var mic = false
    @Published var micDenied = false
    @Published var accessibility = false
    @Published var speech = false
    @Published var engineStatus = ""
    @Published var practice = ""
    var hotkeyTitle = "fn / 🌐"
    var fixGlobe: () -> Void = {}

    var ready: Bool { mic && accessibility }

    func refresh() {
        let m = AVCaptureDevice.authorizationStatus(for: .audio)
        mic = m == .authorized
        micDenied = m == .denied || m == .restricted
        accessibility = AXIsProcessTrusted()
        speech = SFSpeechRecognizer.authorizationStatus() == .authorized
    }

    var allRequiredGranted: Bool {
        AVCaptureDevice.authorizationStatus(for: .audio) == .authorized && AXIsProcessTrusted()
    }
}

struct WelcomeView: View {
    @ObservedObject var model: WelcomeModel
    let timer = Timer.publish(every: 1, on: .main, in: .common).autoconnect()

    var body: some View {
        VStack(alignment: .leading, spacing: 16) {
            HStack(spacing: 12) {
                Image(systemName: "waveform.circle.fill").font(.system(size: 40)).foregroundStyle(.tint)
                VStack(alignment: .leading, spacing: 2) {
                    Text("Welcome to Speak").font(.title2.bold())
                    Text("Hold a key, talk, let go. Your voice never leaves this Mac.").foregroundStyle(.secondary)
                }
            }
            GroupBox {
                VStack(alignment: .leading, spacing: 10) {
                    row(ok: model.mic, title: "Microphone", detail: model.micDenied ? "Turned off — switch Speak on in Settings" : "So Speak can hear you") {
                        if model.micDenied { open("Privacy_Microphone") } else { AVCaptureDevice.requestAccess(for: .audio) { _ in } }
                    }
                    row(ok: model.accessibility, title: "Accessibility", detail: "So Speak can type into other apps and see your hotkey") {
                        AXIsProcessTrustedWithOptions(["AXTrustedCheckOptionPrompt": true] as CFDictionary)
                        open("Privacy_Accessibility")
                    }
                    row(ok: model.speech, title: "Speech Recognition", detail: "On-device transcription", optional: true) {
                        SFSpeechRecognizer.requestAuthorization { _ in }
                    }
                    HStack {
                        Image(systemName: "info.circle").foregroundStyle(.secondary).frame(width: 20)
                        Text(model.engineStatus).font(.callout).foregroundStyle(.secondary)
                    }
                }.padding(6)
            }
            if model.hotkeyTitle.hasPrefix("fn") {
                HStack {
                    Text("If pressing fn opens the emoji picker or Apple dictation:").font(.callout)
                    Spacer()
                    Button("Fix fn key") { model.fixGlobe() }
                }
            }
            VStack(alignment: .leading, spacing: 6) {
                Text(model.ready ? "Try it: click the box, hold \(model.hotkeyTitle) and say something." : "Grant the permissions above, then try it here.")
                    .font(.headline)
                TextEditor(text: $model.practice)
                    .font(.body)
                    .frame(height: 70)
                    .overlay(RoundedRectangle(cornerRadius: 6).stroke(.quaternary))
                Text("Double-tap for hands-free · Esc cancels · select text and hold to edit it by voice · say “send it” to press Return · ⌃⌘V pastes the last dictation")
                    .font(.caption).foregroundStyle(.secondary).fixedSize(horizontal: false, vertical: true)
            }
            HStack {
                Text("Speak lives in the menu bar (waveform icon).").font(.caption).foregroundStyle(.secondary)
                Spacer()
                Button("Done") { NSApp.keyWindow?.close() }.keyboardShortcut(.defaultAction)
            }
        }
        .padding(22)
        .frame(width: 520)
        .onAppear { model.refresh() }
        .onReceive(timer) { _ in model.refresh() }
    }

    private func open(_ pane: String) {
        NSWorkspace.shared.open(URL(string: "x-apple.systempreferences:com.apple.preference.security?\(pane)")!)
    }

    @ViewBuilder
    private func row(ok: Bool, title: String, detail: String, optional: Bool = false, action: @escaping () -> Void) -> some View {
        HStack {
            Image(systemName: ok ? "checkmark.circle.fill" : (optional ? "circle.dashed" : "exclamationmark.circle.fill"))
                .foregroundStyle(ok ? .green : (optional ? .secondary : .orange))
                .frame(width: 20)
            VStack(alignment: .leading, spacing: 1) {
                Text(title).font(.body.weight(.medium))
                Text(detail).font(.caption).foregroundStyle(.secondary)
            }
            Spacer()
            if !ok { Button("Allow…", action: action) }
        }
    }
}

@MainActor
final class WelcomeWindow {
    let model = WelcomeModel()
    private var window: NSWindow?

    func show() {
        model.refresh()
        if window == nil {
            let w = NSWindow(contentRect: NSRect(x: 0, y: 0, width: 520, height: 460),
                             styleMask: [.titled, .closable], backing: .buffered, defer: false)
            w.title = "Speak"
            w.isReleasedWhenClosed = false
            w.contentView = NSHostingView(rootView: WelcomeView(model: model))
            w.center()
            window = w
        }
        NSApp.activate(ignoringOtherApps: true)
        window?.makeKeyAndOrderFront(nil)
    }
}

/// "Check for updates…": one request to GitHub, only when you click it.
enum Updates {
    static let repo = "TheDude0007/speak"
    static let downloadPage = URL(string: "https://github.com/\(repo)/releases/latest")!

    static func check() async -> (latest: String, newer: Bool)? {
        var req = URLRequest(url: URL(string: "https://api.github.com/repos/\(repo)/releases/latest")!, timeoutInterval: 8)
        req.setValue("application/vnd.github+json", forHTTPHeaderField: "Accept")
        guard let (data, resp) = try? await URLSession.shared.data(for: req),
              (resp as? HTTPURLResponse)?.statusCode == 200,
              let json = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let tag = json["tag_name"] as? String else { return nil }
        let latest = tag.trimmingCharacters(in: CharacterSet(charactersIn: "vV"))
        let current = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? "0"
        return (latest, latest.compare(current, options: .numeric) == .orderedDescending)
    }
}
