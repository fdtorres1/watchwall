import AVFoundation
import os
import OSLog
import SwiftUI
import WatchWallProtocol

@MainActor
protocol VideoSampleBufferRendering {
    var status: AVQueuedSampleBufferRenderingStatus { get }
    var isReadyForMoreMediaData: Bool { get }
    func enqueue(_ sampleBuffer: CMSampleBuffer)
    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void)
    func stopRequestingMediaData()
    func observeFailure(
        recordFailure: @escaping @Sendable (_ isConfirmedFailed: @Sendable () -> Bool) -> UInt64?,
        using handler: @escaping @MainActor @Sendable (_ observedGeneration: UInt64) -> Void
    ) -> AnyObject?
    func flush(removingDisplayedImage: Bool, completionHandler: (@Sendable () -> Void)?)
}

extension AVSampleBufferVideoRenderer: VideoSampleBufferRendering {
    @MainActor
    func observeFailure(
        recordFailure: @escaping @Sendable (_ isConfirmedFailed: @Sendable () -> Bool) -> UInt64?,
        using handler: @escaping @MainActor @Sendable (_ observedGeneration: UInt64) -> Void
    ) -> AnyObject? {
        let deliver: @Sendable (@Sendable () -> Bool) -> Void = { isConfirmedFailed in
            guard let observedGeneration = recordFailure(isConfirmedFailed) else { return }
            if Thread.isMainThread {
                MainActor.assumeIsolated { handler(observedGeneration) }
            } else {
                DispatchQueue.main.async {
                    MainActor.assumeIsolated { handler(observedGeneration) }
                }
            }
        }
        let statusObserver = observe(\.status, options: []) { @Sendable renderer, _ in
            nonisolated(unsafe) let observedRenderer = renderer
            deliver { observedRenderer.status == .failed }
        }
        let decodeObserver = NotificationCenter.default.addObserver(
            forName: AVSampleBufferVideoRenderer.didFailToDecodeNotification, object: self, queue: nil
        ) { _ in
            deliver { true }
        }
        return RendererFailureObservation(statusObserver: statusObserver, decodeObserver: decodeObserver)
    }
}

private final class RendererFailureObservation {
    private let statusObserver: NSKeyValueObservation
    private let decodeObserver: NSObjectProtocol

    init(statusObserver: NSKeyValueObservation, decodeObserver: NSObjectProtocol) {
        self.statusObserver = statusObserver
        self.decodeObserver = decodeObserver
    }

    deinit {
        statusObserver.invalidate()
        NotificationCenter.default.removeObserver(decodeObserver)
    }
}

@MainActor
public final class VideoLayerController {
    public let displayLayer: AVSampleBufferDisplayLayer
    public let timingMode: VideoPlaybackTimingMode
    public var onStatsUpdate: ((VideoDecoderStats) -> Void)?
    public var onTimedPlaybackCompleted: (() -> Void)?
    public var onTimedPlaybackFailed: ((String) -> Void)?
    public var stats: VideoDecoderStats { pipeline.stats }
    public private(set) var lastTimedPresentationElapsedMs: UInt64?
    public var videoGravity: AVLayerVideoGravity {
        get { displayLayer.videoGravity }
        set { displayLayer.videoGravity = newValue }
    }

    private let pipeline: VideoStreamPipeline
    private let renderer: any VideoSampleBufferRendering
    private let stopRequestingMediaData: @MainActor @Sendable () -> Void
    private let timedCompletionSleep: @Sendable (Duration) async throws -> Void
    private let currentTimedTime: (@MainActor () -> CMTime?)?
    private static let maxPendingTimedSamples = 300
    private static let maxPendingTimedBytes = 32 * 1024 * 1024
    private var pendingTimedSamples: [CMSampleBuffer?] = []
    private var pendingTimedHead = 0
    private var pendingTimedBytes = 0
    var pendingTimedCount: Int { pendingTimedSamples.count - pendingTimedHead }
    private var rendererFailureObserver: AnyObject?
    private var rendererFailureFlushPending = false
    // A discontinuity can flush the renderer before a recovery keyframe arrives.
    private var hasUnrecoveredTimedFailure = false
    private var lastAcceptedTimedFormat: CMFormatDescription?
    private var lastAcceptedTimedPts: CMTime?
    private var isWaitingForMediaData = false
    private var needsTimebaseAnchor = true
    private var lastTimedPts: CMTime?
    private var timedSegmentAnchorPts: CMTime?
    private var timedSegmentBaseSeconds: Double = 0
    private struct ObservedFailureState: Sendable {
        var sessionGeneration: UInt64 = 0
        var hasActiveTimedMedia = false
        var hasPendingFailure = false
    }

    private var timedEndReached = false
    private var timedCompletionTask: Task<Void, Never>?
    private var timedGeneration: UInt64 = 0
    private let observedFailureState = OSAllocatedUnfairLock(initialState: ObservedFailureState())
    private let logger = Logger(subsystem: "WatchWall", category: "Video")

    var currentPlaybackSessionGeneration: UInt64 {
        observedFailureState.withLock { $0.sessionGeneration }
    }

    var hasActiveTimedMedia: Bool {
        observedFailureState.withLock { $0.hasActiveTimedMedia }
    }

    private var hasPendingObservedFailure: Bool {
        observedFailureState.withLock { $0.hasPendingFailure }
    }

    private var hasTimedFailure: Bool {
        hasUnrecoveredTimedFailure || hasPendingObservedFailure
    }

    private func markActiveTimedMedia() {
        observedFailureState.withLock { $0.hasActiveTimedMedia = true }
    }

    private func advancePlaybackSessionGeneration() {
        observedFailureState.withLock { state in
            state.sessionGeneration &+= 1
            state.hasActiveTimedMedia = false
            state.hasPendingFailure = false
        }
    }

    private func tryCompletePlaybackSessionGeneration() -> Bool {
        observedFailureState.withLock { state in
            let isRendererFailed = MainActor.assumeIsolated { self.renderer.status == .failed }
            guard !isRendererFailed, !state.hasPendingFailure else { return false }
            state.sessionGeneration &+= 1
            state.hasActiveTimedMedia = false
            return true
        }
    }

    private func consumePendingObservedFailure(for expectedGeneration: UInt64? = nil) -> Bool {
        observedFailureState.withLock { state in
            if let expectedGeneration, state.sessionGeneration != expectedGeneration {
                return false
            }
            guard state.hasPendingFailure else { return false }
            state.hasPendingFailure = false
            return true
        }
    }

    public convenience init(timingMode: VideoPlaybackTimingMode = .liveImmediate) {
        self.init(timingMode: timingMode, renderer: nil)
    }

    package convenience init(
        timingMode: VideoPlaybackTimingMode,
        timedCompletionSleep: @escaping @Sendable (Duration) async throws -> Void
    ) {
        self.init(timingMode: timingMode, renderer: nil, timedCompletionSleep: timedCompletionSleep)
    }

    init(
        timingMode: VideoPlaybackTimingMode,
        renderer: (any VideoSampleBufferRendering)?,
        timedCompletionSleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        currentTimedTime: (@MainActor () -> CMTime?)? = nil
    ) {
        let displayLayer = AVSampleBufferDisplayLayer()
        self.displayLayer = displayLayer
        self.timingMode = timingMode
        self.timedCompletionSleep = timedCompletionSleep
        self.currentTimedTime = currentTimedTime
        pipeline = VideoStreamPipeline(timingMode: timingMode)
        let renderer = renderer ?? displayLayer.sampleBufferRenderer
        self.renderer = renderer
        stopRequestingMediaData = { renderer.stopRequestingMediaData() }
        displayLayer.videoGravity = .resizeAspect
        displayLayer.backgroundColor = NSColor.black.cgColor
        if timingMode == .timedPresentation {
            var timebase: CMTimebase?
            if CMTimebaseCreateWithSourceClock(
                allocator: kCFAllocatorDefault, sourceClock: CMClockGetHostTimeClock(), timebaseOut: &timebase
            ) == noErr {
                displayLayer.controlTimebase = timebase
            }
            let observedFailureState = self.observedFailureState
            rendererFailureObserver = renderer.observeFailure(
                recordFailure: { isConfirmedFailed in
                    observedFailureState.withLock { state in
                        guard state.hasActiveTimedMedia, isConfirmedFailed() else { return nil }
                        state.hasPendingFailure = true
                        return state.sessionGeneration
                    }
                }
            ) { [weak self] observedGeneration in
                self?.handleObservedRendererFailure(observedGeneration: observedGeneration)
            }
        }
    }

    deinit {
        timedCompletionTask?.cancel()
        guard isWaitingForMediaData else { return }
        // Retain the renderer until its outstanding readiness request can be cancelled on the main actor.
        let stopRequestingMediaData = stopRequestingMediaData
        Task { @MainActor in stopRequestingMediaData() }
    }

    public func enqueue(frame: MediaFrame) {
        let previousStats = stats
        defer {
            if stats != previousStats { onStatsUpdate?(stats) }
        }
        let flags = frame.header.flags
        let consumedFailure = timingMode == .timedPresentation && consumePendingObservedFailure()
        if renderer.status == .failed || consumedFailure {
            if timingMode == .liveImmediate {
                renderer.flush(removingDisplayedImage: false, completionHandler: nil)
                pipeline.requestKeyframeRecovery(reason: .rendererFailure)
            } else if flags.isEndOfStream {
                failTimedPlayback("Video renderer failed before completing playback.")
                return
            } else {
                let shouldRequestRecovery = !hasUnrecoveredTimedFailure
                if pendingTimedCount > 0 { clearTimedQueue() }
                rendererFailureFlushPending = true
                hasUnrecoveredTimedFailure = true
                if shouldRequestRecovery {
                    pipeline.requestKeyframeRecovery(reason: .rendererFailure)
                }
            }
        }

        if timingMode == .liveImmediate, frame.header.codec.isVideo, !flags.isKeyframe, !flags.isParamSet,
           !flags.isDiscontinuity, !flags.isEndOfStream, !renderer.isReadyForMoreMediaData {
            pipeline.requestKeyframeRecovery(reason: .backpressure)
            return
        }

        do {
            switch try pipeline.process(frame: frame) {
            case .enqueue(let sample, let flushFirst, _):
                if timingMode == .timedPresentation {
                    acceptTimedSample(sample, flushFirst: flushFirst)
                } else {
                    if flushFirst { flushRenderer(removingDisplayedImage: false) }
                    renderer.enqueue(sample)
                }
            case .flush:
                // Defer standalone recovery parameter sets to the next picture's format and PTS check.
                if timingMode == .timedPresentation, flags.isDiscontinuity, flags.isParamSet, !frame.payload.isEmpty,
                   !rendererFailureFlushPending, pendingTimedCount > 0 || lastAcceptedTimedPts != nil {
                    break
                }
                flushRenderer(removingDisplayedImage: false)
            case .endOfStream:
                // Timed samples can still be queued for future presentation.
                if timingMode == .liveImmediate {
                    renderer.flush(removingDisplayedImage: true, completionHandler: nil)
                } else {
                    guard renderer.status != .failed, !hasTimedFailure else {
                        failTimedPlayback("Video renderer failed before completing playback.")
                        return
                    }
                    timedEndReached = true
                    scheduleTimedCompletionIfDrained()
                }
            case .formatUpdated, .droppedAwaitingKeyframe, .ignoredAudio:
                break
            }
        } catch {
            logger.error("Could not prepare video frame: \(String(describing: error), privacy: .public)")
        }
    }

    public func requestKeyframeRecovery() {
        if timingMode == .liveImmediate {
            renderer.flush(removingDisplayedImage: false, completionHandler: nil)
        }
        pipeline.requestKeyframeRecovery(reason: .backpressure)
        onStatsUpdate?(stats)
    }

    public var timedPresentationElapsedMs: UInt64? {
        guard timingMode == .timedPresentation,
              timedSegmentAnchorPts != nil || timedSegmentBaseSeconds > 0 else { return nil }
        let totalSeconds = timedSegmentBaseSeconds + currentTimedSegmentElapsedSeconds
        guard totalSeconds.isFinite, totalSeconds >= 0 else { return nil }
        return UInt64((totalSeconds * 1_000.0).rounded(.down))
    }

    private var currentTimedSegmentElapsedSeconds: Double {
        guard let anchor = timedSegmentAnchorPts,
              let current = currentTimedTime?() ?? displayLayer.controlTimebase.map(CMTimebaseGetTime),
              anchor.isValid, current.isValid else { return 0 }
        let effectiveCurrent: CMTime
        if let lastTimedPts, lastTimedPts.isValid, CMTimeCompare(current, lastTimedPts) > 0 {
            effectiveCurrent = lastTimedPts
        } else {
            effectiveCurrent = current
        }
        let delta = CMTimeGetSeconds(CMTimeSubtract(effectiveCurrent, anchor))
        return delta.isFinite && delta > 0 ? delta : 0
    }

    public func flushAndReset(removingDisplayedImage: Bool = true) {
        advancePlaybackSessionGeneration()
        hasUnrecoveredTimedFailure = false
        timedSegmentAnchorPts = nil
        timedSegmentBaseSeconds = 0
        lastTimedPresentationElapsedMs = nil
        flushRenderer(removingDisplayedImage: removingDisplayedImage)
        pipeline.reset()
        onStatsUpdate?(stats)
    }

    private func acceptTimedSample(_ sample: CMSampleBuffer, flushFirst: Bool) {
        let format = CMSampleBufferGetFormatDescription(sample)
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        // A same-format recovery keyframe can follow accepted samples in presentation order.
        let canPreserveQueue = !rendererFailureFlushPending
            && (lastAcceptedTimedFormat.map { CMFormatDescriptionEqual($0, otherFormatDescription: format) } ?? false)
            && (lastAcceptedTimedPts.map { CMTimeCompare(pts, $0) >= 0 } ?? true)
        if flushFirst, !canPreserveQueue {
            flushRenderer(removingDisplayedImage: false)
        }
        // Renderer calls can synchronously report a new decode failure.
        if pendingTimedCount == 0, renderer.isReadyForMoreMediaData {
            lastAcceptedTimedFormat = format
            lastAcceptedTimedPts = pts
            hasUnrecoveredTimedFailure = false
            lastTimedPresentationElapsedMs = nil
            markActiveTimedMedia()
            enqueueTimedSample(sample)
        } else {
            let sampleSize = sampleByteSize(sample)
            // An individual protocol frame fits within the byte limit.
            guard pendingTimedCount < Self.maxPendingTimedSamples,
                  pendingTimedBytes + sampleSize <= Self.maxPendingTimedBytes else {
                pipeline.requestKeyframeRecovery(reason: .backpressure)
                return
            }
            pendingTimedSamples.append(sample)
            pendingTimedBytes += sampleSize
            lastAcceptedTimedFormat = format
            lastAcceptedTimedPts = pts
            hasUnrecoveredTimedFailure = false
            lastTimedPresentationElapsedMs = nil
            markActiveTimedMedia()
            ensureMediaDataDrain()
        }
    }

    private func sampleByteSize(_ sample: CMSampleBuffer) -> Int {
        CMSampleBufferGetDataBuffer(sample).map(CMBlockBufferGetDataLength) ?? 0
    }

    private func enqueueTimedSample(_ sample: CMSampleBuffer) {
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        lastTimedPts = pts
        if needsTimebaseAnchor {
            timedSegmentAnchorPts = pts
            if let timebase = displayLayer.controlTimebase {
                CMTimebaseSetTime(timebase, time: pts)
                CMTimebaseSetRate(timebase, rate: 1.0)
            }
            needsTimebaseAnchor = false
        }
        renderer.enqueue(sample)
    }

    private func ensureMediaDataDrain() {
        guard !isWaitingForMediaData else { return }
        isWaitingForMediaData = true
        let expectedGeneration = timedGeneration
        renderer.requestMediaDataWhenReady(on: .main) { [weak self] in
            MainActor.assumeIsolated {
                guard let self, self.timedGeneration == expectedGeneration else { return }
                self.drainPendingTimedSamples()
            }
        }
    }

    private func drainPendingTimedSamples() {
        guard isWaitingForMediaData else { return }
        let expectedGeneration = timedGeneration
        while renderer.status != .failed, !hasPendingObservedFailure,
              timedGeneration == expectedGeneration, pendingTimedCount > 0, renderer.isReadyForMoreMediaData,
              let sample = pendingTimedSamples[pendingTimedHead] {
            pendingTimedSamples[pendingTimedHead] = nil
            pendingTimedHead += 1
            pendingTimedBytes -= sampleByteSize(sample)
            enqueueTimedSample(sample)
        }
        guard timedGeneration == expectedGeneration else { return }
        let consumedFailure = consumePendingObservedFailure()
        if renderer.status == .failed || consumedFailure {
            if timedEndReached {
                failTimedPlayback("Video renderer failed before draining remaining frames.")
            } else if !hasUnrecoveredTimedFailure {
                recoverTimedRenderer()
            }
            return
        }
        if pendingTimedCount == 0 {
            pendingTimedSamples.removeAll(keepingCapacity: true)
            pendingTimedHead = 0
            stopTimedDrain()
            scheduleTimedCompletionIfDrained()
        } else if pendingTimedHead >= 64, pendingTimedHead * 2 >= pendingTimedSamples.count {
            pendingTimedSamples.removeFirst(pendingTimedHead)
            pendingTimedHead = 0
        }
    }

    private func handleObservedRendererFailure(observedGeneration: UInt64) {
        guard timingMode == .timedPresentation else { return }
        guard consumePendingObservedFailure(for: observedGeneration) else { return }
        if timedEndReached {
            failTimedPlayback("Video renderer failed while finishing playback.")
        } else if !hasUnrecoveredTimedFailure {
            recoverTimedRenderer()
        }
    }

    private func recoverTimedRenderer() {
        timedSegmentBaseSeconds += currentTimedSegmentElapsedSeconds
        timedSegmentAnchorPts = nil
        clearTimedQueue()
        rendererFailureFlushPending = true
        hasUnrecoveredTimedFailure = true
        pipeline.requestKeyframeRecovery(reason: .rendererFailure)
        onStatsUpdate?(stats)
    }

    private func scheduleTimedCompletionIfDrained() {
        guard timingMode == .timedPresentation, timedEndReached, pendingTimedCount == 0,
              timedCompletionTask == nil else { return }
        guard renderer.status != .failed, !hasTimedFailure else {
            failTimedPlayback("Video renderer failed while finishing playback.")
            return
        }
        let remainingSeconds = remainingTimedSeconds
        guard remainingSeconds.isFinite, remainingSeconds > 0.01 else {
            completeTimedPlayback()
            return
        }
        let expectedGeneration = timedGeneration
        timedCompletionTask = Task { [weak self, timedCompletionSleep] in
            var previousRemaining: Double?
            var stalledSlices = 0
            while !Task.isCancelled, self?.timedGeneration == expectedGeneration {
                guard self?.pendingTimedCount == 0 else {
                    self?.timedCompletionTask = nil
                    return
                }
                if self?.renderer.status == .failed || self?.hasTimedFailure == true {
                    self?.failTimedPlayback("Video renderer failed while finishing playback.")
                    return
                }
                guard let remainingSeconds = self?.remainingTimedSeconds,
                      remainingSeconds.isFinite, remainingSeconds > 0.01 else { break }
                if let previousRemaining, remainingSeconds >= previousRemaining - 0.001 {
                    stalledSlices += 1
                    if stalledSlices == 2 {
                        self?.failTimedPlayback("Playback clock stalled before reaching the end of the clip.")
                        return
                    }
                } else {
                    stalledSlices = 0
                }
                previousRemaining = remainingSeconds
                let wait = Duration.seconds(min(remainingSeconds, 30.0))
                try? await timedCompletionSleep(wait)
            }
            guard !Task.isCancelled, self?.timedGeneration == expectedGeneration else { return }
            self?.completeTimedPlayback()
        }
    }

    private var remainingTimedSeconds: Double {
        let currentTime = currentTimedTime?() ?? displayLayer.controlTimebase.map(CMTimebaseGetTime)
        guard let lastTimedPts, let currentTime, lastTimedPts.isValid, currentTime.isValid else { return 0 }
        return CMTimeGetSeconds(CMTimeSubtract(lastTimedPts, currentTime))
    }

    private func completeTimedPlayback() {
        guard !hasUnrecoveredTimedFailure,
              tryCompletePlaybackSessionGeneration() else {
            failTimedPlayback("Video renderer failed while finishing playback.")
            return
        }
        lastTimedPresentationElapsedMs = timedPresentationElapsedMs
        timedSegmentAnchorPts = nil
        timedSegmentBaseSeconds = 0
        timedCompletionTask?.cancel()
        timedCompletionTask = nil
        timedEndReached = false
        lastTimedPts = nil
        lastAcceptedTimedPts = nil
        needsTimebaseAnchor = true
        onTimedPlaybackCompleted?()
    }

    private func failTimedPlayback(_ message: String) {
        advancePlaybackSessionGeneration()
        hasUnrecoveredTimedFailure = false
        lastTimedPresentationElapsedMs = timedPresentationElapsedMs
        timedSegmentAnchorPts = nil
        timedSegmentBaseSeconds = 0
        flushRenderer(removingDisplayedImage: false)
        onTimedPlaybackFailed?(message)
    }

    private func stopTimedDrain() {
        guard isWaitingForMediaData else { return }
        isWaitingForMediaData = false
        renderer.stopRequestingMediaData()
    }

    private func clearTimedQueue() {
        timedGeneration &+= 1
        timedCompletionTask?.cancel()
        timedCompletionTask = nil
        timedEndReached = false
        lastTimedPts = nil
        lastAcceptedTimedFormat = nil
        lastAcceptedTimedPts = nil
        stopTimedDrain()
        pendingTimedSamples.removeAll()
        pendingTimedHead = 0
        pendingTimedBytes = 0
    }

    private func flushRenderer(removingDisplayedImage: Bool) {
        if timingMode == .timedPresentation {
            timedSegmentBaseSeconds += currentTimedSegmentElapsedSeconds
            timedSegmentAnchorPts = nil
        }
        clearTimedQueue()
        rendererFailureFlushPending = false
        renderer.flush(removingDisplayedImage: removingDisplayedImage, completionHandler: nil)
        resetTimebaseAnchor()
    }

    private func resetTimebaseAnchor() {
        guard timingMode == .timedPresentation else { return }
        needsTimebaseAnchor = true
        if let timebase = displayLayer.controlTimebase {
            CMTimebaseSetRate(timebase, rate: 0)
        }
    }
}

public struct VideoDisplayLayerView: NSViewRepresentable {
    public let controller: VideoLayerController
    private let zoomScale: CGFloat
    private let zoomOffset: CGSize
    private let cornerRadius: CGFloat

    public init(
        controller: VideoLayerController,
        zoomScale: CGFloat = 1,
        zoomOffset: CGSize = .zero,
        cornerRadius: CGFloat = 0
    ) {
        self.controller = controller
        self.zoomScale = zoomScale
        self.zoomOffset = zoomOffset
        self.cornerRadius = cornerRadius
    }

    public func makeNSView(context: Context) -> NSView {
        let host = LayerHostView()
        updateHost(host)
        return host
    }

    public func updateNSView(_ nsView: NSView, context: Context) {
        if let host = nsView as? LayerHostView { updateHost(host) }
    }

    public static func dismantleNSView(_ nsView: NSView, coordinator: ()) {
        (nsView as? LayerHostView)?.detachDisplayLayer()
    }

    func updateHost(_ host: LayerHostView) {
        host.update(displayLayer: controller.displayLayer, zoomScale: zoomScale, zoomOffset: zoomOffset, cornerRadius: cornerRadius)
    }

    final class LayerHostView: NSView {
        private weak var displayLayer: AVSampleBufferDisplayLayer?
        private var zoomScale: CGFloat = 1
        private var zoomOffset: CGSize = .zero
        private var cornerRadius: CGFloat = 0

        func update(
            displayLayer: AVSampleBufferDisplayLayer, zoomScale: CGFloat, zoomOffset: CGSize, cornerRadius: CGFloat
        ) {
            if !wantsLayer { wantsLayer = true }
            guard let layer else { return }
            if self.displayLayer !== displayLayer {
                detachDisplayLayer()
                self.displayLayer = displayLayer
                layer.addSublayer(displayLayer)
            } else if displayLayer.superlayer == nil {
                layer.addSublayer(displayLayer)
            }
            self.zoomScale = zoomScale.isFinite ? max(zoomScale, 1) : 1
            self.zoomOffset = zoomOffset
            self.cornerRadius = max(cornerRadius, 0)
            resizeDisplayLayer()
        }

        func detachDisplayLayer() {
            if let displayLayer, let layer, displayLayer.superlayer === layer {
                displayLayer.removeFromSuperlayer()
            }
            displayLayer = nil
        }

        override func layout() {
            super.layout()
            resizeDisplayLayer()
        }

        private func resizeDisplayLayer() {
            guard let layer else { return }
            CATransaction.begin()
            CATransaction.setDisableActions(true)
            defer { CATransaction.commit() }
            layer.backgroundColor = NSColor.black.cgColor
            layer.masksToBounds = true
            layer.cornerRadius = cornerRadius
            guard let displayLayer, displayLayer.superlayer === layer else { return }

            let maxOffsetX = bounds.width * (zoomScale - 1) / 2
            let maxOffsetY = bounds.height * (zoomScale - 1) / 2
            let x = min(max(zoomOffset.width, -maxOffsetX), maxOffsetX)
            let y = min(max(zoomOffset.height, -maxOffsetY), maxOffsetY)
            displayLayer.bounds = CGRect(origin: .zero, size: bounds.size)
            displayLayer.position = CGPoint(x: bounds.midX, y: bounds.midY)
            displayLayer.setAffineTransform(CGAffineTransform(
                a: zoomScale, b: 0, c: 0, d: zoomScale, tx: x, ty: layer.isGeometryFlipped ? y : -y
            ))
        }
    }
}
