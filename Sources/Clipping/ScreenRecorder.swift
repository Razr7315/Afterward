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

    func startBuffering(
        source: CaptureSource,
        privacyWhenOutOfFocus: Bool,
        computerAudioEnabled: Bool,
        computerAudioScope: ComputerAudioScope,
        microphoneEnabled: Bool,
        microphoneMuted: Bool,
        microphoneGain: Float,
        microphoneDeviceID: String,
        microphoneLevelHandler: @escaping @Sendable (Float) -> Void
    ) async throws {
        if session != nil { return }
        let content = try await SCShareableContent.excludingDesktopWindows(false, onScreenWindowsOnly: true)
        let filter: SCContentFilter
        let width: Int
        let height: Int
        let targetWindowID: CGWindowID?
        let systemAudioFilter: SCContentFilter?

        switch source {
        case .display(let id, _):
            guard let display = content.displays.first(where: { $0.displayID == id }) else { throw RecorderError.sourceUnavailable }
            filter = SCContentFilter(display: display, excludingWindows: [])
            width = display.width
            height = display.height
            targetWindowID = nil
            systemAudioFilter = nil
        case .window(let id, _, _):
            guard let window = content.windows.first(where: { $0.windowID == id }) else { throw RecorderError.sourceUnavailable }
            filter = SCContentFilter(desktopIndependentWindow: window)
            width = Int(window.frame.width)
            height = Int(window.frame.height)
            targetWindowID = id
            // A desktop-independent window filter also limits the stream's audio
            // to that window. Use a display filter for a separate, system-wide
            // audio stream while retaining the selected window for video.
            let audioDisplay = content.displays.max { lhs, rhs in
                lhs.frame.intersection(window.frame).width * lhs.frame.intersection(window.frame).height <
                    rhs.frame.intersection(window.frame).width * rhs.frame.intersection(window.frame).height
            }
            systemAudioFilter = computerAudioScope == .allAudio
                ? audioDisplay.map { SCContentFilter(display: $0, excludingWindows: []) }
                : nil
        }

        let newSession = try RollingCaptureSession(
            filter: filter, width: width, height: height, targetWindowID: targetWindowID,
            privacyWhenOutOfFocus: privacyWhenOutOfFocus,
            computerAudioEnabled: computerAudioEnabled,
            microphoneEnabled: microphoneEnabled,
            microphoneMuted: microphoneMuted,
            microphoneGain: microphoneGain,
            microphoneDeviceID: microphoneDeviceID,
            microphoneLevelHandler: microphoneLevelHandler,
            systemAudioFilter: systemAudioFilter
        )
        try await newSession.start()
        session = newSession
    }

    func setPrivacyMode(_ enabled: Bool) {
        session?.setPrivacyMode(enabled)
    }

    func setComputerAudioEnabled(_ enabled: Bool) { session?.setComputerAudioEnabled(enabled) }
    func setMicrophoneEnabled(_ enabled: Bool) { session?.setMicrophoneEnabled(enabled) }
    func setMicrophoneMuted(_ muted: Bool) { session?.setMicrophoneMuted(muted) }
    func setMicrophoneGain(_ gain: Float) { session?.setMicrophoneGain(gain) }
    func setMicrophone(deviceID: String) { session?.setMicrophone(deviceID: deviceID) }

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
        var audioTracks: [AVMutableCompositionTrack] = []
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
            let sourceAudioTracks = try await asset.loadTracks(withMediaType: .audio)
            while audioTracks.count < sourceAudioTracks.count {
                if let audioTrack = composition.addMutableTrack(withMediaType: .audio, preferredTrackID: kCMPersistentTrackID_Invalid) {
                    audioTracks.append(audioTrack)
                }
            }
            for (index, sourceAudioTrack) in sourceAudioTracks.enumerated() where index < audioTracks.count {
                try? audioTracks[index].insertTimeRange(
                    CMTimeRange(start: start, duration: length), of: sourceAudioTrack, at: cursor
                )
            }
            cursor = cursor + length
            skip = .zero
        }
        guard cursor > .zero else { throw RecorderError.noFrames }

        let directory = FileManager.default.urls(for: .moviesDirectory, in: .userDomainMask).first!
            .appendingPathComponent("Afterward", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let formatter = DateFormatter()
        formatter.dateFormat = "yyyy-MM-dd 'at' HH.mm.ss"
        var output = directory.appendingPathComponent("Clip \(formatter.string(from: Date())).mp4")
        var suffix = 2
        while FileManager.default.fileExists(atPath: output.path) {
            output = directory.appendingPathComponent("Clip \(formatter.string(from: Date())) (\(suffix)).mp4")
            suffix += 1
        }
        guard let exporter = AVAssetExportSession(asset: composition, presetName: AVAssetExportPresetHighestQuality) else {
            throw RecorderError.exportFailed
        }
        exporter.outputURL = output
        exporter.outputFileType = .mp4
        exporter.shouldOptimizeForNetworkUse = true
        if !audioTracks.isEmpty {
            let mix = AVMutableAudioMix()
            mix.inputParameters = audioTracks.map {
                let parameters = AVMutableAudioMixInputParameters(track: $0)
                parameters.setVolume(1, at: .zero)
                return parameters
            }
            exporter.audioMix = mix
        }
        await withCheckedContinuation { continuation in
            exporter.exportAsynchronously { continuation.resume() }
        }
        guard exporter.status == .completed else {
            throw exporter.error ?? RecorderError.exportFailed
        }
        return output
    }
}

private final class RollingCaptureSession: NSObject, SCStreamOutput, SCStreamDelegate, AVCaptureAudioDataOutputSampleBufferDelegate, @unchecked Sendable {
    private struct Segment {
        let sequence: UInt64
        let url: URL
        let duration: CMTime
    }

    private var stream: SCStream!
    private var systemAudioStream: SCStream?
    private let width: Int
    private let height: Int
    private let targetWindowID: CGWindowID?
    private let queue = DispatchQueue(label: "app.afterward.replay-buffer", qos: .userInitiated)
    private var writer: SegmentWriter?
    private var segments: [Segment] = []
    private var snapshotWaiters: [(Result<[URL], Error>) -> Void] = []
    private var nextSegmentSequence: UInt64 = 0
    private var pendingSegmentFinishes = 0
    private var livenessTimer: DispatchSourceTimer?
    private var lastScreenSampleTime = ProcessInfo.processInfo.systemUptime
    private var recoveryInProgress = false
    private var isStopping = false
    private var privacyWhenOutOfFocus: Bool
    private var privacyFrame: CVPixelBuffer?
    private var privacyFormat: CMVideoFormatDescription?
    private var selectedWindowIsFrontmost = true
    private var lastFocusCheck = TimeInterval.zero
    private var computerAudioEnabled: Bool
    private var microphoneEnabled: Bool
    private var microphoneMuted: Bool
    private var microphoneGain: Float
    private var microphoneDeviceID: String
    private let microphoneLevelHandler: @Sendable (Float) -> Void
    private var microphoneSession: AVCaptureSession?
    private let segmentLength = CMTime(seconds: 2, preferredTimescale: 600)
    private let retainedLength = CMTime(seconds: 310, preferredTimescale: 600)

    init(
        filter: SCContentFilter, width: Int, height: Int, targetWindowID: CGWindowID?,
        privacyWhenOutOfFocus: Bool, computerAudioEnabled: Bool,
        microphoneEnabled: Bool, microphoneMuted: Bool, microphoneGain: Float, microphoneDeviceID: String,
        microphoneLevelHandler: @escaping @Sendable (Float) -> Void,
        systemAudioFilter: SCContentFilter?
    ) throws {
        self.width = max(2, width - width % 2)
        self.height = max(2, height - height % 2)
        self.targetWindowID = targetWindowID
        self.privacyWhenOutOfFocus = privacyWhenOutOfFocus
        self.computerAudioEnabled = computerAudioEnabled
        self.microphoneEnabled = microphoneEnabled
        self.microphoneMuted = microphoneMuted
        self.microphoneGain = microphoneGain
        self.microphoneDeviceID = microphoneDeviceID
        self.microphoneLevelHandler = microphoneLevelHandler
        let configuration = SCStreamConfiguration()
        configuration.width = self.width
        configuration.height = self.height
        configuration.minimumFrameInterval = CMTime(value: 1, timescale: 30)
        configuration.queueDepth = 6
        configuration.pixelFormat = kCVPixelFormatType_32BGRA
        configuration.showsCursor = true
        configuration.capturesAudio = systemAudioFilter == nil
        configuration.excludesCurrentProcessAudio = false
        configuration.sampleRate = 48_000
        configuration.channelCount = 2
        super.init()
        stream = SCStream(filter: filter, configuration: configuration, delegate: self)
        if let systemAudioFilter {
            let audioConfiguration = SCStreamConfiguration()
            audioConfiguration.width = 2
            audioConfiguration.height = 2
            audioConfiguration.capturesAudio = true
            audioConfiguration.excludesCurrentProcessAudio = false
            audioConfiguration.sampleRate = 48_000
            audioConfiguration.channelCount = 2
            systemAudioStream = SCStream(filter: systemAudioFilter, configuration: audioConfiguration, delegate: self)
        } else {
            systemAudioStream = nil
        }
        try stream.addStreamOutput(self, type: .screen, sampleHandlerQueue: queue)
        if let systemAudioStream {
            try systemAudioStream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        } else {
            try stream.addStreamOutput(self, type: .audio, sampleHandlerQueue: queue)
        }
    }

    func start() async throws {
        try await stream.startCapture()
        try await systemAudioStream?.startCapture()
        queue.async {
            self.lastScreenSampleTime = ProcessInfo.processInfo.systemUptime
            self.startLivenessMonitor()
            if self.microphoneEnabled { self.startMicrophone() }
        }
    }

    func setPrivacyMode(_ enabled: Bool) {
        queue.async { self.privacyWhenOutOfFocus = enabled }
    }

    func setComputerAudioEnabled(_ enabled: Bool) {
        queue.async { self.computerAudioEnabled = enabled }
    }

    func setMicrophoneEnabled(_ enabled: Bool) {
        queue.async {
            self.microphoneEnabled = enabled
            if enabled { self.startMicrophone() } else { self.stopMicrophone() }
        }
    }

    func setMicrophoneMuted(_ muted: Bool) {
        queue.async { self.microphoneMuted = muted }
    }

    func setMicrophoneGain(_ gain: Float) {
        queue.async { self.microphoneGain = max(1, min(16, gain)) }
    }

    func setMicrophone(deviceID: String) {
        queue.async {
            guard self.microphoneDeviceID != deviceID else { return }
            self.microphoneDeviceID = deviceID
            if self.microphoneEnabled {
                self.stopMicrophone()
                self.startMicrophone()
            }
        }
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
        await withCheckedContinuation { continuation in
            queue.async {
                self.isStopping = true
                self.stopLivenessMonitor()
                self.stopMicrophone()
                continuation.resume()
            }
        }
        try await stream.stopCapture()
        try await systemAudioStream?.stopCapture()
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
        if type == .screen {
            lastScreenSampleTime = ProcessInfo.processInfo.systemUptime
        }
        guard sampleBuffer.isValid, CMSampleBufferDataIsReady(sampleBuffer) else { return }
        if type == .audio {
            guard computerAudioEnabled else { return }
            do { try writer?.appendAudio(sampleBuffer, source: .computer) } catch { }
            return
        }
        guard type == .screen,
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

    func stream(_ stream: SCStream, didStopWithError error: Error) {
        scheduleRecovery()
    }

    private func startLivenessMonitor() {
        guard livenessTimer == nil else { return }
        let timer = DispatchSource.makeTimerSource(queue: queue)
        timer.schedule(deadline: .now() + 5, repeating: 5)
        timer.setEventHandler { [weak self] in
            guard let self, !self.isStopping, !self.recoveryInProgress else { return }
            if ProcessInfo.processInfo.systemUptime - self.lastScreenSampleTime > 15 {
                self.scheduleRecoveryOnQueue()
            }
        }
        livenessTimer = timer
        timer.resume()
    }

    private func stopLivenessMonitor() {
        livenessTimer?.cancel()
        livenessTimer = nil
    }

    private func scheduleRecovery() {
        queue.async { self.scheduleRecoveryOnQueue() }
    }

    private func scheduleRecoveryOnQueue() {
        guard !isStopping, !recoveryInProgress else { return }
        recoveryInProgress = true
        finishCurrentSegment()
        let videoStream = stream!
        let audioStream = systemAudioStream
        Task {
            try? await videoStream.stopCapture()
            try? await audioStream?.stopCapture()
            do {
                try await videoStream.startCapture()
                try await audioStream?.startCapture()
                self.queue.async {
                    self.lastScreenSampleTime = ProcessInfo.processInfo.systemUptime
                    self.recoveryInProgress = false
                }
            } catch {
                self.queue.async {
                    self.recoveryInProgress = false
                    // Retry through the liveness monitor. This also handles a
                    // transient ScreenCaptureKit interruption during wake/login.
                    self.lastScreenSampleTime = 0
                }
            }
        }
    }

    func captureOutput(_ output: AVCaptureOutput, didOutput sampleBuffer: CMSampleBuffer, from connection: AVCaptureConnection) {
        let peakDB = connection.audioChannels.map(\.averagePowerLevel).max() ?? -80
        // Display a decibel-scaled meter: linear amplitude makes ordinary speech
        // appear almost silent even when it is being recorded at a useful level.
        let boostedDB = peakDB + 20 * log10(microphoneGain)
        microphoneLevelHandler(max(0, min(1, (boostedDB + 60) / 60)))
        guard microphoneEnabled, !microphoneMuted else { return }
        Self.applyGain(microphoneGain, to: sampleBuffer)
        do { try writer?.appendAudio(sampleBuffer, source: .microphone) } catch { }
    }

    private static func applyGain(_ gain: Float, to sampleBuffer: CMSampleBuffer) {
        guard gain > 1,
              let formatDescription = CMSampleBufferGetFormatDescription(sampleBuffer),
              let description = CMAudioFormatDescriptionGetStreamBasicDescription(formatDescription),
              description.pointee.mFormatID == kAudioFormatLinearPCM else { return }

        var requiredSize = 0
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: &requiredSize, bufferListOut: nil,
            bufferListSize: 0, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: nil
        ) == noErr else { return }

        let storage = UnsafeMutableRawPointer.allocate(
            byteCount: requiredSize, alignment: MemoryLayout<AudioBufferList>.alignment
        )
        defer { storage.deallocate() }
        let list = storage.bindMemory(to: AudioBufferList.self, capacity: 1)
        var retainedBlock: CMBlockBuffer?
        guard CMSampleBufferGetAudioBufferListWithRetainedBlockBuffer(
            sampleBuffer, bufferListSizeNeededOut: nil, bufferListOut: list,
            bufferListSize: requiredSize, blockBufferAllocator: nil, blockBufferMemoryAllocator: nil,
            flags: 0, blockBufferOut: &retainedBlock
        ) == noErr else { return }

        let flags = description.pointee.mFormatFlags
        let bits = description.pointee.mBitsPerChannel
        for buffer in UnsafeMutableAudioBufferListPointer(list) {
            guard let data = buffer.mData else { continue }
            if flags & kAudioFormatFlagIsFloat != 0, bits == 32 {
                let samples = data.bindMemory(to: Float.self, capacity: Int(buffer.mDataByteSize) / 4)
                for index in 0..<(Int(buffer.mDataByteSize) / 4) {
                    samples[index] = max(-1, min(1, samples[index] * gain))
                }
            } else if flags & kAudioFormatFlagIsSignedInteger != 0, bits == 16 {
                let samples = data.bindMemory(to: Int16.self, capacity: Int(buffer.mDataByteSize) / 2)
                for index in 0..<(Int(buffer.mDataByteSize) / 2) {
                    let amplified = Float(samples[index]) * gain
                    samples[index] = Int16(max(Float(Int16.min), min(Float(Int16.max), amplified)))
                }
            }
        }
        withExtendedLifetime(retainedBlock) { }
    }

    private func startMicrophone() {
        guard microphoneSession == nil, !microphoneDeviceID.isEmpty,
              let device = AVCaptureDevice(uniqueID: microphoneDeviceID) else { return }
        do {
            let captureSession = AVCaptureSession()
            captureSession.beginConfiguration()
            let input = try AVCaptureDeviceInput(device: device)
            guard captureSession.canAddInput(input) else { return }
            captureSession.addInput(input)
            let output = AVCaptureAudioDataOutput()
            guard captureSession.canAddOutput(output) else { return }
            captureSession.addOutput(output)
            output.setSampleBufferDelegate(self, queue: queue)
            captureSession.commitConfiguration()
            microphoneSession = captureSession
            captureSession.startRunning()
        } catch { }
    }

    private func stopMicrophone() {
        microphoneSession?.stopRunning()
        microphoneSession = nil
        microphoneLevelHandler(0)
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
            if pendingSegmentFinishes == 0 { resolveWaiters() }
            return
        }
        writer = nil
        let sequence = nextSegmentSequence
        nextSegmentSequence += 1
        pendingSegmentFinishes += 1
        current.finish { result in
            self.queue.async {
                self.pendingSegmentFinishes -= 1
                if case .success(let segment) = result {
                    self.segments.append(Segment(
                        sequence: sequence, url: segment.url, duration: segment.duration
                    ))
                    // AVAssetWriter finishes on its own internal queue. Preserve
                    // capture order even when two adjacent writers complete out
                    // of order (for example, while a snapshot is requested).
                    self.segments.sort { $0.sequence < $1.sequence }
                    self.trimOldSegments()
                }
                // A snapshot must include every segment that was being finalized
                // when it was requested. Resolving on the first completion can
                // repeatedly export the same stale set of completed segments.
                if self.pendingSegmentFinishes == 0 {
                    self.resolveWaiters()
                }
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

private enum AudioSource { case computer, microphone }

private final class SegmentWriter: @unchecked Sendable {
    let url: URL
    private let writer: AVAssetWriter
    private let input: AVAssetWriterInput
    private let computerAudioInput: AVAssetWriterInput
    private let microphoneAudioInput: AVAssetWriterInput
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

        let audioSettings: [String: Any] = [
            AVFormatIDKey: kAudioFormatMPEG4AAC,
            AVSampleRateKey: 48_000,
            AVNumberOfChannelsKey: 2,
            AVEncoderBitRateKey: 128_000
        ]
        computerAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        microphoneAudioInput = AVAssetWriterInput(mediaType: .audio, outputSettings: audioSettings)
        computerAudioInput.expectsMediaDataInRealTime = true
        microphoneAudioInput.expectsMediaDataInRealTime = true
        guard writer.canAdd(computerAudioInput), writer.canAdd(microphoneAudioInput) else {
            throw RecorderError.cannotCreateWriter
        }
        writer.add(computerAudioInput)
        writer.add(microphoneAudioInput)
        guard writer.startWriting() else { throw writer.error ?? RecorderError.cannotCreateWriter }
    }

    func append(_ sampleBuffer: CMSampleBuffer) throws {
        let time = sampleBuffer.presentationTimeStamp
        if startTime == nil {
            startTime = time
            writer.startSession(atSourceTime: time)
        }
        if input.isReadyForMoreMediaData {
            guard input.append(sampleBuffer) else {
                throw writer.error ?? RecorderError.cannotCreateWriter
            }
            endTime = time
        }
        if writer.status == .failed { throw writer.error ?? RecorderError.cannotCreateWriter }
    }

    func appendAudio(_ sampleBuffer: CMSampleBuffer, source: AudioSource) throws {
        guard startTime != nil else { return }
        let audioInput = source == .computer ? computerAudioInput : microphoneAudioInput
        if audioInput.isReadyForMoreMediaData, !audioInput.append(sampleBuffer), writer.status == .failed {
            throw writer.error ?? RecorderError.cannotCreateWriter
        }
        if writer.status == .failed { throw writer.error ?? RecorderError.cannotCreateWriter }
    }

    func finish(completion: @escaping (Result<(url: URL, duration: CMTime), Error>) -> Void) {
        guard startTime != nil else {
            cancel()
            completion(.failure(RecorderError.noFrames))
            return
        }
        input.markAsFinished()
        computerAudioInput.markAsFinished()
        microphoneAudioInput.markAsFinished()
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
