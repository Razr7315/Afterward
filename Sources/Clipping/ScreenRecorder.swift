import AVFoundation
import AppKit
@preconcurrency import ScreenCaptureKit
import CoreMedia
import CoreText

enum RecorderError: LocalizedError {
    case sourceUnavailable, cannotCreateWriter, noFrames, exportFailed

    var errorDescription: String? {
        switch self {
        case .sourceUnavailable: "The selected screen or window is no longer available."
        case .cannotCreateWriter: "The video encoder could not be initialized."
        case .noFrames: "The replay buffer does not contain any video yet."
        case .exportFailed: "The buffered clip could not be exported."
        }
    }
}

actor ScreenRecorder {
    private var session: RollingCaptureSession?

    func startBuffering(source: CaptureSource, privacyWhenOutOfFocus: Bool) async throws {
        if session != nil { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        let width: Int
        let height: Int
        let targetWindowID: CGWindowID?

        switch source {
        case .display(let id, _):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw RecorderError.sourceUnavailable }
            filter = SCContentFilter(display: display, excludingWindows: [])
            width = display.width
            height = display.height
            targetWindowID = nil
        case .window(let id, _, _):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw RecorderError.sourceUnavailable }
            filter = SCContentFilter(desktopIndependentWindow: window)
            width = Int(window.frame.width)
            height = Int(window.frame.height)
            targetWindowID = id
        }

        let newSession = try RollingCaptureSession(filter: filter, width: width, height: height, targetWindowID: targetWindowID, privacyWhenOutOfFocus: privacyWhenOutOfFocus)
        try await newSession.start()
        session = newSession
    }

    func setPrivacyMode(_ enabled: Bool) {
        session?.setPrivacyMode(enabled)
    }

    func saveLast(seconds: Int) async throws -> URL {
        guard let session else { throw RecorderError.noFrames }
        let segments = try await session.snapshot()
        guard !segments.isEmpty else { throw RecorderError.noFrames }
        return try await Self.export(segments: segments, seconds: seconds)
    }

    func stop() async throws {
        guard let current = session else { return }
        session = nil
        try await current.stop()
    }

    private static func export(segments: [URL], seconds: Int) async throws -> URL {
        let assets = segments.map(AVURLAsset.init(url:))
        var durations: [CMTime] = []
        for asset in assets { durations.append(try await asset.load(.duration)) }
        let available = durations.reduce(CMTime.zero, +)
        let wanted = min(available, CMTime(seconds: Double(seconds), preferredTimescale: 600))
        var skip = available - wanted

        let composition = AVMutableComposition()
        guard let track = composition.addMutableTrack(withMediaType: .video, preferredTrackID: kCMPersistentTrackID_Invalid) else {
            throw RecorderError.exportFailed
        }
        var cursor = CMTime.zero
        for (asset, assetDuration) in zip(assets, durations) {
            if skip >= assetDuration {
                skip = skip - assetDuration
                continue
            }
            guard let sourceTrack = try await asset.loadTracks(withMediaType: .video).first else { continue }
            let start = skip
            let length = assetDuration - start
            try track.insertTimeRange(CMTimeRange(start: start, duration: length), of: sourceTrack, at: cursor)
            cursor = cursor + length
            skip = .zero
        }
        guard cursor > .zero else { throw RecorderError.noFrames }

        let directory = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Afterward", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        let output = directory.appendingPathComponent("Clip \(formatter.string(from: Date())).mp4")
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetPassthrough) else {
            throw RecorderError.exportFailed
        }
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? RecorderError.exportFailed
        }
        return output
    }
}

private final class RollingCaptureSession: NSObject, SCStreamOutput, @unchecked Sendable {
    private struct Segment {
        let url: URL
        let duration: CMTime
    }

    private let stream: SCStream
    private let width: Int
    private let height: Int
    private let targetWindowID: CGWindowID?
    private let queue = DispatchQueue(label: "app.afterward.replay-buffer", qos: .userInitiated)
    private var writer: SegmentWriter?
    private var segments: [Segment] = []
    private var snapshotWaiters: [(Result<[URL], Error>) -> Void] = []
    private var privacyWhenOutOfFocus: Bool
    private var privacyFrame: CVPixelBuffer?
    private var privacyFormat: CMVideoFormatDescription?
    private var selectedWindowIsFrontmost = true
    private var lastFocusCheck = TimeInterval.zero
    private let segmentLength = CMTime(seconds: 2, preferredTimescale: 600)
    private let retainedLength = CMTime(seconds: 310, preferredTimescale: 600)

    init(filter: SCContentFilter, width: Int, height: Int, targetWindowID: CGWindowID?, privacyWhenOutOfFocus: Bool) throws {
        self.width = max(2, width - width % 2)
        self.height = max(2, height - height % 2)
        self.targetWindowID = targetWindowID
        self.privacyWhenOutOfFocus = privacyWhenOutOfFocus
        let configuration = SCStreamConfiguration()
        configuration.width = self.width
        configuration.height = self.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 6
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        stream = SCStream(filter: filter, configuration: configuration, delegate: nil)
        super.init()
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
    }

    func start() async throws { try await stream.startCapture() }

    func setPrivacyMode(_ enabled: Bool) {
        queue.async { self.privacyWhenOutOfFocus = enabled }
    }

    func snapshot() async throws -> [URL] {
        try await withCheckedThrowingContinuation { continuation in
            queue.async {
                self.snapshotWaiters.append { continuation.resume(with: $0) }
                self.finishCurrentSegment()
            }
        }
    }

    func stop() async throws {
        try await stream.stopCapture()
        await withCheckedContinuation { continuation in
            queue.async {
                self.snapshotWaiters.append { _ in
                    self.removeAllSegments()
                    continuation.resume()
                }
                self.finishCurrentSegment()
            }
        }
    }

    func stream(_ stream: SCStream, didOutputSampleBuffer sampleBuffer: CMSampleBuffer, of type: SCStreamOutputType) {
        guard type == .screen, sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer),
              let attachments = CMSampleBufferGetSampleAttachmentsArray(sampleBuffer, createIfNecessary: false) as? [[SCStreamFrameInfo: Any]],
              let statusRaw = attachments.first?[.status] as? Int,
              SCFrameStatus(rawValue: statusRaw) == .complete else { return }
        do {
            if writer == nil { writer = try SegmentWriter(width: width, height: height) }
            if let writer, writer.duration >= segmentLength {
                finishCurrentSegment()
                self.writer = try SegmentWriter(width: width, height: height)
            }
            let output = privacySampleIfNeeded(for: sampleBuffer) ?? sampleBuffer
            try writer?.append(output)
        } catch {
            writer?.cancel()
            writer = nil
        }
    }

    private func privacySampleIfNeeded(for sampleBuffer: CMSampleBuffer) -> CMSampleBuffer? {
        guard privacyWhenOutOfFocus, let targetWindowID else { return nil }
        let now = ProcessInfo.processInfo.systemUptime
        if now - lastFocusCheck >= 0.10 {
            selectedWindowIsFrontmost = Self.isFrontmostWindow(targetWindowID)
            lastFocusCheck = now
        }
        guard !selectedWindowIsFrontmost else { return nil }
        if privacyFrame == nil { privacyFrame = Self.makePrivacyFrame(width: width, height: height) }
        guard let privacyFrame else { return nil }
        if privacyFormat == nil {
            guard CMVideoFormatDescriptionCreateForImageBuffer(
                allocator: kCFAllocatorDefault, imageBuffer: privacyFrame, formatDescriptionOut: &privacyFormat
            ) == noErr else { return nil }
        }
        guard let privacyFormat else { return nil }
        var timing = CMSampleTimingInfo(
            duration: sampleBuffer.duration,
            presentationTimeStamp: sampleBuffer.presentationTimeStamp,
            decodeTimeStamp: sampleBuffer.decodeTimeStamp
        )
        var replacement: CMSampleBuffer?
        guard CMSampleBufferCreateReadyWithImageBuffer(
            allocator: kCFAllocatorDefault,
            imageBuffer: privacyFrame,
            formatDescription: privacyFormat,
            sampleTiming: &timing,
            sampleBufferOut: &replacement
        ) == noErr else { return nil }
        return replacement
    }

    private static func isFrontmostWindow(_ selectedID: CGWindowID) -> Bool {
        guard let windows = CGWindowListCopyWindowInfo(
            [.optionOnScreenOnly, .excludeDesktopElements], kCGNullWindowID
        ) as? [[CFString: Any]] else { return false }

        // Core Graphics returns windows front-to-back. Layer zero is normal app
        // content; panels, the menu bar, and desktop furniture use other layers.
        for window in windows {
            guard let layer = window[kCGWindowLayer] as? Int, layer == 0,
                  let number = window[kCGWindowNumber] as? CGWindowID,
                  let bounds = window[kCGWindowBounds] as? [CFString: Any],
                  let width = bounds["Width" as CFString] as? CGFloat,
                  let height = bounds["Height" as CFString] as? CGFloat,
                  width >= 50, height >= 50 else { continue }
            return number == selectedID
        }
        return false
    }

    private static func makePrivacyFrame(width: Int, height: Int) -> CVPixelBuffer? {
        var buffer: CVPixelBuffer?
        let pixelAttributes: [CFString: Any] = [
            kCVPixelBufferCGImageCompatibilityKey: true,
            kCVPixelBufferCGBitmapContextCompatibilityKey: true
        ]
        guard CVPixelBufferCreate(
            kCFAllocatorDefault, width, height, kCVPixelFormatType_32BGRA,
            pixelAttributes as CFDictionary, &buffer
        ) == kCVReturnSuccess, let buffer else { return nil }
        CVPixelBufferLockBaseAddress(buffer, [])
        defer { CVPixelBufferUnlockBaseAddress(buffer, []) }
        guard let context = CGContext(
            data: CVPixelBufferGetBaseAddress(buffer), width: width, height: height,
            bitsPerComponent: 8, bytesPerRow: CVPixelBufferGetBytesPerRow(buffer),
            space: CGColorSpaceCreateDeviceRGB(),
            bitmapInfo: CGImageAlphaInfo.premultipliedFirst.rawValue | CGBitmapInfo.byteOrder32Little.rawValue
        ) else { return nil }
        context.setFillColor(NSColor(calibratedWhite: 0.08, alpha: 1).cgColor)
        context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        let fontSize = max(24, min(CGFloat(width) / 14, 72))
        let textAttributes: [NSAttributedString.Key: Any] = [
            .font: NSFont.systemFont(ofSize: fontSize, weight: .semibold),
            .foregroundColor: NSColor.white
        ]
        let line = CTLineCreateWithAttributedString(NSAttributedString(string: "Out of Focus", attributes: textAttributes))
        let bounds = CTLineGetBoundsWithOptions(line, .useOpticalBounds)
        context.textPosition = CGPoint(x: (CGFloat(width) - bounds.width) / 2, y: (CGFloat(height) - bounds.height) / 2)
        CTLineDraw(line, context)
        return buffer
    }

    private func finishCurrentSegment() {
        guard let current = writer else {
            resolveWaiters()
            return
        }
        writer = nil
        current.finish { result in
            self.queue.async {
                if case .success(let segment) = result {
                    self.segments.append(Segment(url: segment.url, duration: segment.duration))
                    self.trimOldSegments()
                }
                self.resolveWaiters(result.map { _ in self.segments.map(\.url) })
            }
        }
    }

    private func resolveWaiters(_ result: Result<[URL], Error>? = nil) {
        let value = result ?? .success(segments.map(\.url))
        let waiters = snapshotWaiters
        snapshotWaiters.removeAll()
        waiters.forEach { $0(value) }
    }

    private func trimOldSegments() {
        var total = segments.reduce(CMTime.zero) { $0 + $1.duration }
        while segments.count > 1, total > retainedLength {
            let old = segments.removeFirst()
            total = total - old.duration
            try? FileManager.default.removeItem(at: old.url)
        }
    }

    private func removeAllSegments() {
        writer?.cancel()
        writer = nil
        segments.forEach { try? FileManager.default.removeItem(at: $0.url) }
        segments.removeAll()
    }
}

private final class SegmentWriter: @unchecked Sendable {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private var startTime: CMTime?
    private var endTime = CMTime.zero

    var duration: CMTime {
        guard let startTime else { return .zero }
        return endTime - startTime
    }

    init(width: Int, height: Int) throws {
        url = FileManager.default.temporaryDirectory
            .appendingPathComponent("afterward-\(UUID().uuidString).mp4")
        writer = try AVAssetWriter(outputURL: url, fileType: .mp4)
        input = AVAssetWriterInput(mediaType: .video, outputSettings: [
            AVVideoCodecKey: AVVideoCodecType.h264,
            AVVideoWidthKey: width,
            AVVideoHeightKey: height,
            AVVideoCompressionPropertiesKey: [
                AVVideoAverageBitRateKey: min(16_000_000, width * height * 4),
                AVVideoExpectedSourceFrameRateKey: 30,
                AVVideoMaxKeyFrameIntervalKey: 60
            ]
        ])
        input.expectsMediaDataInRealTime = true
        guard writer.canAdd(input) else { throw RecorderError.cannotCreateWriter }
        writer.add(input)
        guard writer.startWriting() else { throw writer.error ?? RecorderError.cannotCreateWriter }
    }

    func append(_ sampleBuffer: CMSampleBuffer) throws {
        let time = sampleBuffer.presentationTimeStamp
        if startTime == nil {
            startTime = time
            writer.startSession(atSourceTime: time)
        }
        if input.isReadyForMoreMediaData, input.append(sampleBuffer) { endTime = time }
        if writer.status == .failed { throw writer.error ?? RecorderError.cannotCreateWriter }
    }

    func finish(completion: @escaping (Result<(url: URL, duration: CMTime), Error>) -> Void) {
        guard startTime != nil else {
            cancel()
            completion(.failure(RecorderError.noFrames))
            return
        }
        input.markAsFinished()
        let finalDuration = duration
        writer.finishWriting {
            if self.writer.status == .completed {
                completion(.success((self.url, finalDuration)))
            } else {
                completion(.failure(self.writer.error ?? RecorderError.cannotCreateWriter))
            }
        }
    }

    func cancel() {
        writer.cancelWriting()
        try? FileManager.default.removeItem(at: url)
    }
}
