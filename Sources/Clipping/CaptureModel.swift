import AppKit
import ScreenCaptureKit
import SwiftUI

@MainActor
final class CaptureModel: ObservableObject {
    @Published var sources: [CaptureSource] = []
    @Published var selectedSourceID = ""
    @Published var duration = 30
    @Published var isBuffering = false
    @Published var privacyWhenOutOfFocus = UserDefaults.standard.bool(forKey: "privacyWhenOutOfFocus") {
        didSet {
            UserDefaults.standard.set(privacyWhenOutOfFocus, forKey: "privacyWhenOutOfFocus")
            Task { await recorder.setPrivacyMode(privacyWhenOutOfFocus) }
        }
    }
    @Published var isSaving = false
    @Published var status = "Choose what to keep buffered."
    @Published var lastClip: URL?
    @Published var hotKeyEnabled: Bool {
        didSet {
            UserDefaults.standard.set(hotKeyEnabled, forKey: "hotKeyEnabled")
            configureHotKey()
        }
    }
    @Published var hotKeyChoice: HotKeyChoice {
        didSet {
            UserDefaults.standard.set(hotKeyChoice.rawValue, forKey: "hotKeyChoice")
            configureHotKey()
        }
    }

    private let recorder = ScreenRecorder()
    private let hotKeyManager = GlobalHotKeyManager()
    private var hasLoaded = false

    init() {
        hotKeyEnabled = UserDefaults.standard.object(forKey: "hotKeyEnabled") as? Bool ?? true
        hotKeyChoice = HotKeyChoice(
            rawValue: UserDefaults.standard.string(forKey: "hotKeyChoice") ?? ""
        ) ?? .controlOptionC
        hotKeyManager.onPressed = { [weak self] in
            guard let self, self.isBuffering, !self.isSaving else { return }
            Task { await self.saveReplay() }
        }
        configureHotKey()
    }

    var selectedSourceIsWindow: Bool {
        sources.first(where: { $0.id == selectedSourceID })?.isWindow == true
    }

    func refreshSources() async {
        do {
            let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
            var result: [CaptureSource] = content.displays.enumerated().map { index, display in
                .display(display.displayID, "Display \(index + 1) — \(display.width)×\(display.height)")
            }
            result += content.windows.compactMap { window in
                guard let title = window.title, !title.isEmpty,
                      let app = window.owningApplication?.applicationName,
                      window.frame.width >= 100, window.frame.height >= 100 else { return nil }
                return .window(window.windowID, "\(app) — \(title)", pid: window.owningApplication?.processID ?? 0)
            }
            sources = result
            let savedID = UserDefaults.standard.string(forKey: "selectedSourceID") ?? ""
            if !result.contains(where: { $0.id == selectedSourceID }) {
                selectedSourceID = result.first(where: { $0.id == savedID })?.id ?? result.first?.id ?? ""
            }
            status = result.isEmpty ? "No capturable screens or windows found." : "Ready to start the replay buffer."
            if !hasLoaded, !selectedSourceID.isEmpty {
                hasLoaded = true
                await startBuffering()
            }
        } catch {
            status = "Allow Screen Recording in System Settings → Privacy & Security, then relaunch Afterward."
        }
    }

    func startBuffering() async {
        guard let source = sources.first(where: { $0.id == selectedSourceID }) else { return }
        do {
            UserDefaults.standard.set(selectedSourceID, forKey: "selectedSourceID")
            try await recorder.startBuffering(source: source, privacyWhenOutOfFocus: privacyWhenOutOfFocus)
            isBuffering = true
            status = "Buffering. Click Save to capture the previous \(duration) seconds."
        } catch {
            status = "Couldn’t start the replay buffer: \(error.localizedDescription)"
        }
    }

    func saveReplay() async {
        isSaving = true
        status = "Saving the previous \(duration) seconds…"
        defer { isSaving = false }
        do {
            lastClip = try await recorder.saveLast(seconds: duration)
            status = "Saved \(lastClip?.lastPathComponent ?? "clip"). Buffering continues."
        } catch {
            status = "Couldn’t save: \(error.localizedDescription)"
        }
    }

    func stopBuffering() async {
        do { try await recorder.stop() } catch { status = "Couldn’t stop cleanly: \(error.localizedDescription)" }
        isBuffering = false
        status = "Replay buffer stopped."
    }

    func revealLastClip() {
        guard let lastClip else { return }
        NSWorkspace.shared.activateFileViewerSelecting([lastClip])
    }

    func quit() async {
        if isBuffering { try? await recorder.stop() }
        NSApplication.shared.terminate(nil)
    }

    private func configureHotKey() {
        guard hotKeyEnabled else {
            hotKeyManager.unregister()
            return
        }
        if !hotKeyManager.register(hotKeyChoice) {
            status = "That keyboard shortcut is already used by another app."
        }
    }
}
