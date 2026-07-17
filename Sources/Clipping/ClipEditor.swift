import AppKit
import AVFoundation
import AVKit
import SwiftUI

@MainActor
final class ClipEditorWindowController: NSWindowController, NSWindowDelegate {
    var onClose: (() -> Void)?

    init(url: URL, onExport: @escaping (URL) -> Void) {
        let editor = ClipEditorModel(url: url, onExport: onExport)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 760, height: 700),
            styleMask: [.titled, .closable, .miniaturizable, .resizable],
            backing: .buffered,
            defer: false
        )
        window.title = "Edit \(url.deletingPathExtension().lastPathComponent)"
        window.minSize = NSSize(width: 620, height: 580)
        window.contentView = NSHostingView(rootView: ClipEditorView(model: editor))
        window.center()
        super.init(window: window)
        window.delegate = self
    }

    required init?(coder: NSCoder) { nil }

    func windowWillClose(_ notification: Notification) { onClose?() }
}

@MainActor
final class ClipEditorModel: ObservableObject {
    @Published var duration = 0.0
    @Published var trimStart = 0.0
    @Published var trimEnd = 0.0
    @Published var cropLeft = 0.0
    @Published var cropRight = 0.0
    @Published var cropTop = 0.0
    @Published var cropBottom = 0.0
    @Published var isExporting = false
    @Published var message = "Loading clip…"
    @Published var videoAspectRatio = 16.0 / 9.0

    let player: AVPlayer
    private let url: URL
    private let onExport: (URL) -> Void

    init(url: URL, onExport: @escaping (URL) -> Void) {
        self.url = url
        self.onExport = onExport
        player = AVPlayer(url: url)
        Task { await load() }
    }

    var cropRect: CGRect {
        CGRect(
            x: cropLeft,
            y: cropTop,
            width: max(0.1, 1 - cropLeft - cropRight),
            height: max(0.1, 1 - cropTop - cropBottom)
        )
    }

    var trimmedDuration: Double { max(0, trimEnd - trimStart) }

    func setTrimStart(_ value: Double) {
        trimStart = min(value, max(0, trimEnd - 0.1))
        seek(to: trimStart)
    }

    func setTrimEnd(_ value: Double) {
        trimEnd = max(value, min(duration, trimStart + 0.1))
        seek(to: trimEnd)
    }

    func setCrop(_ edge: CropEdge, value: Double) {
        let value = max(0, min(0.9, value))
        switch edge {
        case .left: cropLeft = min(value, 0.9 - cropRight)
        case .right: cropRight = min(value, 0.9 - cropLeft)
        case .top: cropTop = min(value, 0.9 - cropBottom)
        case .bottom: cropBottom = min(value, 0.9 - cropTop)
        }
    }

    func resetCrop() {
        cropLeft = 0; cropRight = 0; cropTop = 0; cropBottom = 0
    }

    func export() async {
        guard !isExporting, trimmedDuration >= 0.1 else { return }
        isExporting = true
        message = "Exporting edited clip…"
        defer { isExporting = false }
        do {
            let output = try await ClipExporter.export(
                source: url,
                start: trimStart,
                duration: trimmedDuration,
                normalizedCrop: cropRect
            )
            message = "Saved \(output.lastPathComponent)"
            onExport(output)
        } catch {
            message = "Couldn’t export: \(error.localizedDescription)"
        }
    }

    private func load() async {
        do {
            let asset = AVURLAsset(url: url)
            let value = try await asset.load(.duration).seconds
            guard value.isFinite, value > 0 else { throw RecorderError.noFrames }
            if let track = try await asset.loadTracks(withMediaType: .video).first {
                let size = try await track.load(.naturalSize)
                let transform = try await track.load(.preferredTransform)
                let displaySize = CGRect(origin: .zero, size: size).applying(transform).standardized.size
                if displaySize.width > 0, displaySize.height > 0 {
                    videoAspectRatio = displaySize.width / displaySize.height
                }
            }
            duration = value
            trimEnd = value
            message = "Adjust the trim and crop, then save an edited copy."
        } catch {
            message = "Couldn’t load clip: \(error.localizedDescription)"
        }
    }

    private func seek(to seconds: Double) {
        player.seek(to: CMTime(seconds: seconds, preferredTimescale: 600), toleranceBefore: .zero, toleranceAfter: .zero)
    }
}

enum CropEdge { case left, right, top, bottom }

struct ClipEditorView: View {
    @ObservedObject var model: ClipEditorModel

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            ZStack {
                NativeVideoPlayer(player: model.player)
                GeometryReader { geometry in
                    let rect = model.cropRect
                    Rectangle()
                        .fill(Color.clear)
                        .contentShape(Rectangle())
                        .overlay(Rectangle().stroke(Color.accentColor, lineWidth: 2))
                        .background(Color.clear)
                        .frame(width: geometry.size.width * rect.width, height: geometry.size.height * rect.height)
                        .position(
                            x: geometry.size.width * (rect.minX + rect.width / 2),
                            y: geometry.size.height * (rect.minY + rect.height / 2)
                        )
                    CropShade(rect: rect)
                }
                .allowsHitTesting(false)
            }
            .background(Color.black)
            .clipShape(RoundedRectangle(cornerRadius: 8))
            .aspectRatio(model.videoAspectRatio, contentMode: .fit)
            .frame(maxWidth: .infinity, maxHeight: 390)

            GroupBox("Trim") {
                VStack(spacing: 8) {
                    editorSlider("Start", value: model.trimStart, range: 0...max(model.duration, 0.1)) {
                        model.setTrimStart($0)
                    }
                    editorSlider("End", value: model.trimEnd, range: 0...max(model.duration, 0.1)) {
                        model.setTrimEnd($0)
                    }
                    Text("Keep \(time(model.trimStart)) – \(time(model.trimEnd)) (\(time(model.trimmedDuration)))")
                        .font(.caption).foregroundColor(.secondary).monospacedDigit()
                }.padding(.top, 2)
            }

            GroupBox {
                VStack(spacing: 8) {
                    cropSlider("Left", value: model.cropLeft, edge: .left)
                    cropSlider("Right", value: model.cropRight, edge: .right)
                    cropSlider("Top", value: model.cropTop, edge: .top)
                    cropSlider("Bottom", value: model.cropBottom, edge: .bottom)
                }.padding(.top, 2)
            } label: {
                HStack {
                    Text("Crop")
                    Spacer()
                    Button("Reset") { model.resetCrop() }.buttonStyle(.borderless)
                }
            }

            HStack {
                Text(model.message).font(.caption).foregroundColor(.secondary)
                Spacer()
                Button { Task { await model.export() } } label: {
                    Label(model.isExporting ? "Saving…" : "Save edited copy", systemImage: "square.and.arrow.down")
                }
                .buttonStyle(.borderedProminent)
                .disabled(model.isExporting || model.duration == 0)
            }
        }
        .padding(18)
    }

    private func editorSlider(_ title: String, value: Double, range: ClosedRange<Double>, set: @escaping (Double) -> Void) -> some View {
        HStack {
            Text(title).frame(width: 42, alignment: .leading)
            Slider(value: Binding(get: { value }, set: set), in: range)
            Text(time(value)).monospacedDigit().frame(width: 52, alignment: .trailing)
        }
    }

    private func cropSlider(_ title: String, value: Double, edge: CropEdge) -> some View {
        HStack {
            Text(title).frame(width: 52, alignment: .leading)
            Slider(value: Binding(get: { value }, set: { model.setCrop(edge, value: $0) }), in: 0...0.9)
            Text("\(Int(value * 100))% ").monospacedDigit().frame(width: 45, alignment: .trailing)
        }
    }

    private func time(_ seconds: Double) -> String {
        let whole = max(0, Int(seconds))
        return String(format: "%d:%02d", whole / 60, whole % 60)
    }
}

/// `SwiftUI.VideoPlayer` crashes while its generic metadata is initialized on
/// some macOS 13 releases. Hosting AVPlayerView directly avoids that OS bug.
private struct NativeVideoPlayer: NSViewRepresentable {
    let player: AVPlayer

    func makeNSView(context: Context) -> AVPlayerView {
        let view = AVPlayerView()
        view.player = player
        view.controlsStyle = .floating
        view.videoGravity = .resizeAspect
        return view
    }

    func updateNSView(_ view: AVPlayerView, context: Context) {
        if view.player !== player { view.player = player }
    }
}

private struct CropShade: View {
    let rect: CGRect
    var body: some View {
        GeometryReader { geometry in
            let width = geometry.size.width
            let height = geometry.size.height
            let color = Color.black.opacity(0.55)
            ZStack(alignment: .topLeading) {
                color.frame(width: width, height: height * rect.minY)
                color.frame(width: width, height: height * (1 - rect.maxY)).offset(y: height * rect.maxY)
                color.frame(width: width * rect.minX, height: height * rect.height).offset(y: height * rect.minY)
                color.frame(width: width * (1 - rect.maxX), height: height * rect.height)
                    .offset(x: width * rect.maxX, y: height * rect.minY)
            }
        }
    }
}

private enum ClipExporter {
    static func export(source: URL, start: Double, duration: Double, normalizedCrop: CGRect) async throws -> URL {
        let asset = AVURLAsset(url: source)
        guard let videoTrack = try await asset.loadTracks(withMediaType: .video).first else {
            throw RecorderError.noFrames
        }
        let naturalSize = try await videoTrack.load(.naturalSize)
        let preferredTransform = try await videoTrack.load(.preferredTransform)
        let transformedBounds = CGRect(origin: .zero, size: naturalSize).applying(preferredTransform).standardized
        let displaySize = transformedBounds.size
        var crop = CGRect(
            x: normalizedCrop.minX * displaySize.width,
            y: normalizedCrop.minY * displaySize.height,
            width: normalizedCrop.width * displaySize.width,
            height: normalizedCrop.height * displaySize.height
        ).integral
        crop.size.width = max(2, floor(crop.width / 2) * 2)
        crop.size.height = max(2, floor(crop.height / 2) * 2)

        let normalize = CGAffineTransform(translationX: -transformedBounds.minX, y: -transformedBounds.minY)
        let cropTranslation = CGAffineTransform(translationX: -crop.minX, y: -crop.minY)
        let instruction = AVMutableVideoCompositionInstruction()
        instruction.timeRange = CMTimeRange(start: .zero, duration: try await asset.load(.duration))
        let layer = AVMutableVideoCompositionLayerInstruction(assetTrack: videoTrack)
        layer.setTransform(preferredTransform.concatenating(normalize).concatenating(cropTranslation), at: .zero)
        instruction.layerInstructions = [layer]
        let composition = AVMutableVideoComposition()
        composition.instructions = [instruction]
        composition.renderSize = crop.size
        let nominalRate = try await videoTrack.load(.nominalFrameRate)
        composition.frameDuration = CMTime(value: 1, timescale: CMTimeScale(max(1, min(60, nominalRate.rounded()))))

        let output = uniqueOutputURL(beside: source)
        guard let exporter = AVAssetExportSession(asset: asset, presetName: AVAssetExportPresetHighestQuality) else {
            throw RecorderError.exportFailed
        }
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        exporter.timeRange = CMTimeRange(
            start: CMTime(seconds: start, preferredTimescale: 600),
            duration: CMTime(seconds: duration, preferredTimescale: 600)
        )
        exporter.videoComposition = composition
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else { throw exporter.error ?? RecorderError.exportFailed }
        return output
    }

    private static func uniqueOutputURL(beside source: URL) -> URL {
        let directory = source.deletingLastPathComponent()
        let base = source.deletingPathExtension().lastPathComponent + " — Edited"
        var output = directory.appendingPathComponent(base).appendingPathExtension("mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: output.path) {
            output = directory.appendingPathComponent("\(base) \(suffix)").appendingPathExtension("mp4")
            suffix += 1
        }
        return output
    }
}
