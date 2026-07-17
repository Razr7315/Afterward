import AppKit
import AVFoundation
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
    @Published var microphoneLevel: Float = 0
    @Published var microphoneGain: Double {
        didSet {
            UserDefaults.standard.set(microphoneGain, forKey: "microphoneGain")
            Task { await recorder.setMicrophoneGain(Float(microphoneGain)) }
        }
    }
    @Published var audioInputs: [AudioInputDevice] = []
    @Published var selectedAudioInputID = "" {
        didSet {
            UserDefaults.standard.set(selectedAudioInputID, forKey: "selectedAudioInputID")
            Task { await recorder.setMicrophone(deviceID: selectedAudioInputID) }
        }
    }
    @Published var microphoneEnabled: Bool {
        didSet {
            UserDefaults.standard.set(microphoneEnabled, forKey: "microphoneEnabled")
            let enabled = microphoneEnabled
            Task {
                if enabled, !(await AVCaptureDevice.requestAccess(for: .audio)) {
                    microphoneEnabled = false
                    status = "Allow Microphone access in System Settings → Privacy & Security to include your mic."
                    return
                }
                await recorder.setMicrophoneEnabled(enabled)
            }
        }
    }
    @Published var microphoneMuted: Bool {
        didSet {
            UserDefaults.standard.set(microphoneMuted, forKey: "microphoneMuted")
            Task { await recorder.setMicrophoneMuted(microphoneMuted) }
        }
    }
    @Published var computerAudioEnabled: Bool {
        didSet {
            UserDefaults.standard.set(computerAudioEnabled, forKey: "computerAudioEnabled")
            Task { await recorder.setComputerAudioEnabled(computerAudioEnabled) }
        }
    }
    @Published var computerAudioScope: ComputerAudioScope {
        didSet { UserDefaults.standard.set(computerAudioScope.rawValue, forKey: "computerAudioScope") }
    }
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
    private var clipEditorWindow: ClipEditorWindowController?
    private var hasLoaded = false

    init() {
        microphoneEnabled = UserDefaults.standard.bool(forKey: "microphoneEnabled")
        microphoneMuted = UserDefaults.standard.bool(forKey: "microphoneMuted")
        microphoneGain = max(1, min(16, UserDefaults.standard.object(forKey: "microphoneGain") as? Double ?? 1))
        computerAudioEnabled = UserDefaults.standard.object(forKey: "computerAudioEnabled") as? Bool ?? true
        computerAudioScope = ComputerAudioScope(
            rawValue: UserDefaults.standard.string(forKey: "computerAudioScope") ?? ""
        ) ?? .allAudio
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
        refreshAudioInputs()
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
            if microphoneEnabled {
                let allowed = await AVCaptureDevice.requestAccess(for: .audio)
                guard allowed else {
                    status = "Allow Microphone access in System Settings → Privacy & Security, then try again."
                    return
                }
            }
            try await recorder.startBuffering(
                source: source,
                privacyWhenOutOfFocus: privacyWhenOutOfFocus,
                computerAudioEnabled: computerAudioEnabled,
                computerAudioScope: computerAudioScope,
                microphoneEnabled: microphoneEnabled,
                microphoneMuted: microphoneMuted,
                microphoneGain: Float(microphoneGain),
                microphoneDeviceID: selectedAudioInputID,
                microphoneLevelHandler: { [weak self] level in
                    Task { @MainActor [weak self] in self?.microphoneLevel = level }
                }
            )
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

    func editLastClip() {
        guard let lastClip else { return }
        if let clipEditorWindow {
            clipEditorWindow.showWindow(nil)
            clipEditorWindow.window?.makeKeyAndOrderFront(nil)
            return
        }
        let controller = ClipEditorWindowController(url: lastClip) { [weak self] output in
            self?.lastClip = output
            self?.status = "Saved edited clip \(output.lastPathComponent). Buffering continues."
        }
        clipEditorWindow = controller
        controller.onClose = { [weak self] in self?.clipEditorWindow = nil }
        controller.showWindow(nil)
        NSApplication.shared.activate(ignoringOtherApps: true)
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


    private func refreshAudioInputs() {
        let devices = AVCaptureDevice.DiscoverySession(
            deviceTypes: [.builtInMicrophone, .externalUnknown],
            mediaType: .audio,
            position: .unspecified
        ).devices
        audioInputs = devices.map { AudioInputDevice(id: $0.uniqueID, title: $0.localizedName) }
        let saved = UserDefaults.standard.string(forKey: "selectedAudioInputID") ?? ""
        if !audioInputs.contains(where: { $0.id == selectedAudioInputID }) {
            selectedAudioInputID = audioInputs.first(where: { $0.id == saved })?.id ?? audioInputs.first?.id ?? ""
        }
    }
}
