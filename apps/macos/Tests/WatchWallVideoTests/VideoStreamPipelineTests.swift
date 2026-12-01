import AppKit
import AVFoundation
import CoreMedia
import Foundation
import ImageIO
import UniformTypeIdentifiers
import WatchWallProtocol
@testable import WatchWallVideo
import XCTest

final class VideoStreamPipelineTests: XCTestCase {
    private struct Frames {
        let parameterSets: MediaFrame
        let keyframe: MediaFrame
        let delta: MediaFrame
    }

    @MainActor
    private final class RecordingRenderer: VideoSampleBufferRendering {
        var status: AVQueuedSampleBufferRenderingStatus = .rendering {
            didSet {
                guard !suppressStatusNotification, oldValue != .failed, status == .failed, let failureHandler,
                      let observedGeneration = recordFailure?({ MainActor.assumeIsolated { self.status == .failed } }) else { return }
                Task { @MainActor in failureHandler(observedGeneration) }
            }
        }
        var isReadyForMoreMediaData = true
        var enqueueLimit: Int?
        var failOnEnqueue = false
        var notifyDecodeFailureOnEnqueue = false
        private(set) var readyCallback: (@Sendable () -> Void)?
        private(set) var queuedPTS: [CMTime] = []
        private(set) var flushes: [Bool] = []
        private(set) var stopRequestCount = 0
        private var suppressStatusNotification = false
        private var recordFailure: (@Sendable (@Sendable () -> Bool) -> UInt64?)?
        private var failureHandler: (@MainActor @Sendable (UInt64) -> Void)?

        func setStatusSilently(_ newStatus: AVQueuedSampleBufferRenderingStatus) {
            suppressStatusNotification = true
            status = newStatus
            suppressStatusNotification = false
        }

        func enqueue(_ sampleBuffer: CMSampleBuffer) {
            XCTAssertTrue(isReadyForMoreMediaData)
            queuedPTS.append(CMSampleBufferGetPresentationTimeStamp(sampleBuffer))
            if queuedPTS.count == enqueueLimit { isReadyForMoreMediaData = false }
            if notifyDecodeFailureOnEnqueue { simulateDecodeFailureNotification() }
            if failOnEnqueue { status = .failed }
        }

        func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
            XCTAssertNil(readyCallback)
            readyCallback = block
        }

        func stopRequestingMediaData() {
            stopRequestCount += 1
            readyCallback = nil
        }

        func observeFailure(
            recordFailure: @escaping @Sendable (@Sendable () -> Bool) -> UInt64?,
            using handler: @escaping @MainActor @Sendable (UInt64) -> Void
        ) -> AnyObject? {
            self.recordFailure = recordFailure
            failureHandler = handler
            return nil
        }

        func recordBackgroundStatusFailure() -> UInt64? {
            recordFailure?({ MainActor.assumeIsolated { self.status == .failed } })
        }

        func recordBackgroundDecodeFailure() -> UInt64? {
            recordFailure?({ true })
        }

        func deliverDeferredFailure(observedGeneration: UInt64) {
            failureHandler?(observedGeneration)
        }

        func simulateDecodeFailureNotification(observedGeneration: UInt64? = nil) {
            if let observedGeneration {
                failureHandler?(observedGeneration)
            } else if let generation = recordFailure?({ true }) {
                failureHandler?(generation)
            }
        }

        func flush(removingDisplayedImage: Bool, completionHandler: (@Sendable () -> Void)?) {
            flushes.append(removingDisplayedImage)
            queuedPTS.removeAll()
            completionHandler?()
        }
    }

    @MainActor
    private final class TimedTestClock {
        var time = CMTime.zero
        var waits: [Duration] = []
    }

    @MainActor
    func testTimedControllerDrainsInOrderAndWaitsForFinalPresentationTime() async throws {
        let ptsUs: [UInt64] = [1_000_000, 5_000_000, 45_000_000]
        let encoder = try SyntheticVideoEncoder(
            codec: .h264, width: 320, height: 192, streamId: 7, cameraLabel: "cam-playback"
        )
        let frames = try ptsUs.enumerated().flatMap { index, pts in
            try encoder.encodeFrame(frameIndex: UInt64(index), ptsUs: pts).map(MediaFrame.decode)
        }
        XCTAssertEqual(frames.map(\.header.flags), [.paramSet, .keyframe, [], []])

        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let clock = TimedTestClock()
        let controller = VideoLayerController(
            timingMode: .timedPresentation, renderer: renderer,
            timedCompletionSleep: { wait in
                await MainActor.run {
                    clock.waits.append(wait)
                    clock.time = CMTime(value: clock.waits.count == 1 ? 30 : 45, timescale: 1)
                }
            },
            currentTimedTime: { clock.time }
        )
        let completed = expectation(description: "Final timed sample is due")
        var didComplete = false
        controller.onTimedPlaybackCompleted = {
            XCTAssertEqual(clock.time, CMTime(value: 45, timescale: 1))
            didComplete = true
            completed.fulfill()
        }
        for frame in frames { controller.enqueue(frame: frame) }
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 46_000_000))

        XCTAssertTrue(controller.stats.isEnded)
        XCTAssertEqual(controller.stats.framesDecoded, 3)
        XCTAssertEqual(controller.stats.droppedBeforeKeyframe, 0)
        XCTAssertEqual(controller.stats.droppedForBackpressure, 0)
        XCTAssertEqual(controller.stats.rendererRecoveries, 0)
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
        XCTAssertTrue(clock.waits.isEmpty)
        XCTAssertFalse(didComplete)
        let timebase = try XCTUnwrap(controller.displayLayer.controlTimebase)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 0)

        renderer.isReadyForMoreMediaData = true
        let drain = try XCTUnwrap(renderer.readyCallback)
        drain()

        let expectedPTS = ptsUs.map { CMTime(value: Int64($0), timescale: 1_000_000) }
        XCTAssertEqual(renderer.queuedPTS, expectedPTS)
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertFalse(didComplete)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1)
        XCTAssertGreaterThanOrEqual(CMTimebaseGetTime(timebase), expectedPTS[0])
        XCTAssertLessThan(CMTimebaseGetTime(timebase), expectedPTS[0] + CMTime(value: 1, timescale: 1))

        await fulfillment(of: [completed], timeout: 2)
        XCTAssertEqual(clock.waits, [.seconds(30), .seconds(15)])
    }

    @MainActor
    func testTimedControllerFailsAfterTwoStalledClockSlices() async throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        let clock = TimedTestClock()
        clock.time = CMTime(value: 30, timescale: 1)
        let controller = VideoLayerController(
            timingMode: .timedPresentation, renderer: renderer,
            timedCompletionSleep: { wait in await MainActor.run { clock.waits.append(wait) } },
            currentTimedTime: { clock.time }
        )
        let failed = expectation(description: "Stalled playback reports an error")
        controller.onTimedPlaybackFailed = { message in
            XCTAssertEqual(message, "Playback clock stalled before reaching the end of the clip.")
            failed.fulfill()
        }
        controller.onTimedPlaybackCompleted = { XCTFail("A stalled clock cannot finish playback") }
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 45_000_000, payload: frames.keyframe.payload
        ))
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 46_000_000))

        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(clock.waits, [.seconds(15), .seconds(15)])
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(controller.stats.framesDecoded, 1)
        XCTAssertEqual(CMTimebaseGetRate(try XCTUnwrap(controller.displayLayer.controlTimebase)), 0)
    }

    @MainActor
    func testTimedRendererFailureAtEndOfStreamClearsPendingSamples() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        var failures: [String] = []
        controller.onTimedPlaybackFailed = { failures.append($0) }
        controller.onTimedPlaybackCompleted = { XCTFail("A failed renderer cannot finish playback") }
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] { controller.enqueue(frame: frame) }
        XCTAssertEqual(controller.pendingTimedCount, 2)
        let drain = try XCTUnwrap(renderer.readyCallback)

        renderer.status = .failed
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        renderer.status = .rendering
        renderer.isReadyForMoreMediaData = true
        drain()

        XCTAssertEqual(failures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
    }

    @MainActor
    func testTimedRendererFailureDuringPostEndOfStreamDrainClearsPendingSamples() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        var failures: [String] = []
        controller.onTimedPlaybackFailed = { failures.append($0) }
        controller.onTimedPlaybackCompleted = { XCTFail("A failed renderer cannot finish playback") }
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] { controller.enqueue(frame: frame) }
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(controller.pendingTimedCount, 2)
        XCTAssertTrue(failures.isEmpty)

        renderer.failOnEnqueue = true
        renderer.isReadyForMoreMediaData = true
        try XCTUnwrap(renderer.readyCallback)()

        XCTAssertEqual(failures, ["Video renderer failed before draining remaining frames."])
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
    }

    @MainActor
    func testTimedRendererFailureAfterEndOfStreamClearsQueueWithoutReadinessCallback() async throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        let failed = expectation(description: "The failure observer ends blocked playback")
        controller.onTimedPlaybackFailed = { message in
            XCTAssertEqual(message, "Video renderer failed while finishing playback.")
            failed.fulfill()
        }
        controller.onTimedPlaybackCompleted = { XCTFail("A failed renderer cannot finish playback") }
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] { controller.enqueue(frame: frame) }
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertTrue(controller.stats.isEnded)
        XCTAssertEqual(controller.pendingTimedCount, 2)
        XCTAssertNotNil(renderer.readyCallback)

        renderer.status = .failed

        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
    }

    @MainActor
    func testTimedDecodeFailureNotificationAfterEndOfStreamFailsWithoutFailedStatus() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        var failureMessage: String?
        controller.onTimedPlaybackFailed = { failureMessage = $0 }
        controller.onTimedPlaybackCompleted = { XCTFail("A decode failure notification cannot finish playback") }
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] { controller.enqueue(frame: frame) }
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(controller.pendingTimedCount, 2)
        XCTAssertNotNil(renderer.readyCallback)

        XCTAssertEqual(renderer.status, .rendering)
        renderer.simulateDecodeFailureNotification()

        XCTAssertEqual(failureMessage, "Video renderer failed while finishing playback.")
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.flushes, [false])
    }

    @MainActor
    func testTimedDecodeFailureNotificationBeforeEndOfStreamFailsWithoutRecoveryKeyframe() throws {
        enum Scenario: CaseIterable {
            case immediate
            case discontinuityWithParamSet
            case emptyDiscontinuity
        }

        let frames = try encodedFrames(codec: .h264)
        let end = MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000)

        for scenario in Scenario.allCases {
            let renderer = RecordingRenderer()
            renderer.isReadyForMoreMediaData = scenario != .discontinuityWithParamSet
            let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
            var failures: [String] = []
            controller.onTimedPlaybackFailed = { failures.append($0) }
            controller.onTimedPlaybackCompleted = { XCTFail("An unrecovered decode failure cannot finish playback") }

            controller.enqueue(frame: frames.parameterSets)
            controller.enqueue(frame: frames.keyframe)
            if scenario == .discontinuityWithParamSet {
                controller.enqueue(frame: frames.delta)
                XCTAssertEqual(controller.pendingTimedCount, 2)
            }
            XCTAssertEqual(renderer.status, .rendering)
            renderer.simulateDecodeFailureNotification()
            XCTAssertTrue(failures.isEmpty)

            switch scenario {
            case .immediate:
                break
            case .discontinuityWithParamSet:
                let discontinuity = try MediaFrame(
                    streamId: 7, codec: .h264, flags: [.discontinuity, .paramSet],
                    ptsUs: 100_000, payload: frames.parameterSets.payload
                )
                controller.enqueue(frame: discontinuity)
                XCTAssertEqual(renderer.flushes, [false])
            case .emptyDiscontinuity:
                let discontinuity = try MediaFrame(
                    streamId: 7, codec: .h264, flags: .discontinuity,
                    ptsUs: 100_000, payload: Data()
                )
                controller.enqueue(frame: discontinuity)
                XCTAssertEqual(renderer.flushes, [false])
            }
            controller.enqueue(frame: end)

            XCTAssertEqual(failures, ["Video renderer failed before completing playback."])
            switch scenario {
            case .immediate:
                XCTAssertEqual(renderer.flushes, [false])
                XCTAssertEqual(controller.stats.rendererRecoveries, 1)
            case .discontinuityWithParamSet:
                XCTAssertEqual(controller.pendingTimedCount, 0)
                XCTAssertEqual(renderer.stopRequestCount, 1)
                XCTAssertEqual(renderer.flushes, [false, false])
            case .emptyDiscontinuity:
                XCTAssertEqual(renderer.flushes, [false, false])
                XCTAssertEqual(controller.stats.rendererRecoveries, 1)
            }
        }
    }

    @MainActor
    func testTimedDecodeFailureNotificationBeforeEndOfStreamRecoversAfterKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let recoveryTime = CMTime(value: 100_000, timescale: 1_000_000)
        let renderer = RecordingRenderer()
        let controller = VideoLayerController(
            timingMode: .timedPresentation, renderer: renderer, currentTimedTime: { recoveryTime }
        )
        var completions = 0
        controller.onTimedPlaybackCompleted = { completions += 1 }
        controller.onTimedPlaybackFailed = { XCTFail("Playback recovered on a keyframe: \($0)") }

        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: frames.keyframe)
        XCTAssertEqual(renderer.status, .rendering)
        renderer.simulateDecodeFailureNotification()
        controller.enqueue(frame: frames.delta)
        XCTAssertEqual(controller.stats.droppedBeforeKeyframe, 1)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 100_000, payload: frames.keyframe.payload
        ))
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 150_000))

        XCTAssertEqual(completions, 1)
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertEqual(renderer.queuedPTS, [recoveryTime])
    }

    @MainActor
    func testTimedDecodeFailureNotificationDuringDirectEnqueueAndDrain() throws {
        let frames = try encodedFrames(codec: .h264)

        let directRenderer = RecordingRenderer()
        directRenderer.isReadyForMoreMediaData = true
        directRenderer.notifyDecodeFailureOnEnqueue = true
        let directController = VideoLayerController(timingMode: .timedPresentation, renderer: directRenderer)
        var directFailures: [String] = []
        var directCompletions = 0
        directController.onTimedPlaybackFailed = { directFailures.append($0) }
        directController.onTimedPlaybackCompleted = { directCompletions += 1 }

        directController.enqueue(frame: frames.parameterSets)
        directController.enqueue(frame: frames.keyframe)
        XCTAssertEqual(directController.stats.rendererRecoveries, 1)
        XCTAssertTrue(directFailures.isEmpty)

        directController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(directFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(directCompletions, 0)
        XCTAssertEqual(directRenderer.flushes, [false])

        let drainRenderer = RecordingRenderer()
        drainRenderer.isReadyForMoreMediaData = false
        drainRenderer.notifyDecodeFailureOnEnqueue = true
        let drainController = VideoLayerController(timingMode: .timedPresentation, renderer: drainRenderer)
        var drainFailures: [String] = []
        var drainCompletions = 0
        drainController.onTimedPlaybackFailed = { [weak drainController] message in
            drainFailures.append(message)
            drainRenderer.notifyDecodeFailureOnEnqueue = false
            drainRenderer.isReadyForMoreMediaData = false
            drainController?.enqueue(frame: frames.parameterSets)
            if let nextClipKeyframe = try? MediaFrame(
                streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 500_000, payload: frames.keyframe.payload
            ) {
                drainController?.enqueue(frame: nextClipKeyframe)
            }
            drainRenderer.isReadyForMoreMediaData = true
        }
        drainController.onTimedPlaybackCompleted = { drainCompletions += 1 }

        for frame in [frames.parameterSets, frames.keyframe, frames.delta] {
            drainController.enqueue(frame: frame)
        }
        drainController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(drainController.pendingTimedCount, 2)
        XCTAssertTrue(drainFailures.isEmpty)

        drainRenderer.isReadyForMoreMediaData = true
        try XCTUnwrap(drainRenderer.readyCallback)()

        XCTAssertEqual(drainFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(drainCompletions, 0)
        XCTAssertEqual(drainController.pendingTimedCount, 1)
        XCTAssertEqual(drainRenderer.stopRequestCount, 1)
        XCTAssertNotNil(drainRenderer.readyCallback)
        XCTAssertEqual(drainController.stats.rendererRecoveries, 0)
        XCTAssertEqual(drainRenderer.flushes, [false])
        XCTAssertTrue(drainRenderer.queuedPTS.isEmpty)

        // Isolate the post-loop timedGeneration guard when Clip 2 has an active pending decode failure
        // and stays unready so the while loop itself exits immediately.
        let postLoopRenderer = RecordingRenderer()
        postLoopRenderer.isReadyForMoreMediaData = false
        postLoopRenderer.notifyDecodeFailureOnEnqueue = true
        let postLoopController = VideoLayerController(timingMode: .timedPresentation, renderer: postLoopRenderer)
        var postLoopFailures: [String] = []
        var postLoopCompletions = 0
        var clip2FailGen: UInt64?
        postLoopController.onTimedPlaybackFailed = { [weak postLoopController] message in
            postLoopFailures.append(message)
            postLoopRenderer.notifyDecodeFailureOnEnqueue = false
            postLoopRenderer.isReadyForMoreMediaData = false
            postLoopController?.enqueue(frame: frames.parameterSets)
            if let nextClipKeyframe = try? MediaFrame(
                streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 500_000, payload: frames.keyframe.payload
            ) {
                postLoopController?.enqueue(frame: nextClipKeyframe)
            }
            clip2FailGen = postLoopRenderer.recordBackgroundDecodeFailure()
        }
        postLoopController.onTimedPlaybackCompleted = { postLoopCompletions += 1 }

        for frame in [frames.parameterSets, frames.keyframe, frames.delta] {
            postLoopController.enqueue(frame: frame)
        }
        postLoopController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        postLoopRenderer.isReadyForMoreMediaData = true
        try XCTUnwrap(postLoopRenderer.readyCallback)()

        XCTAssertEqual(postLoopFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(postLoopCompletions, 0)
        XCTAssertEqual(postLoopController.pendingTimedCount, 1)
        XCTAssertEqual(postLoopController.stats.rendererRecoveries, 0)
        XCTAssertEqual(postLoopRenderer.stopRequestCount, 1)
        XCTAssertNotNil(postLoopRenderer.readyCallback)

        postLoopRenderer.deliverDeferredFailure(observedGeneration: try XCTUnwrap(clip2FailGen))
        XCTAssertEqual(postLoopController.stats.rendererRecoveries, 1)
        XCTAssertEqual(postLoopController.pendingTimedCount, 0)
        XCTAssertEqual(postLoopRenderer.stopRequestCount, 2)
    }

    @MainActor
    func testProductionDecodeFailureNotificationIsInlineAndScopedAcrossCompletionAndReset() throws {
        let frames = try encodedFrames(codec: .h264)
        let recoveryTime = CMTime(value: 100_000, timescale: 1_000_000)

        let liveController = VideoLayerController(
            timingMode: .timedPresentation, renderer: nil, currentTimedTime: { recoveryTime }
        )
        var liveFailures: [String] = []
        var liveCompletions = 0
        liveController.onTimedPlaybackFailed = { liveFailures.append($0) }
        liveController.onTimedPlaybackCompleted = { liveCompletions += 1 }

        liveController.enqueue(frame: frames.parameterSets)
        liveController.enqueue(frame: frames.keyframe)
        NotificationCenter.default.post(
            name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: liveController.displayLayer.sampleBufferRenderer
        )
        XCTAssertEqual(liveController.stats.rendererRecoveries, 1)
        XCTAssertTrue(liveFailures.isEmpty)

        liveController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(liveFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(liveCompletions, 0)

        liveFailures.removeAll()
        liveController.flushAndReset()
        XCTAssertEqual(liveController.stats.rendererRecoveries, 0)
        liveController.enqueue(frame: frames.parameterSets)
        liveController.enqueue(frame: frames.keyframe)
        liveController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(liveCompletions, 1)
        XCTAssertTrue(liveFailures.isEmpty)

        NotificationCenter.default.post(
            name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
            object: liveController.displayLayer.sampleBufferRenderer
        )
        XCTAssertEqual(liveController.stats.rendererRecoveries, 0)
        XCTAssertTrue(liveFailures.isEmpty)

        let resetRenderer = RecordingRenderer()
        let resetController = VideoLayerController(
            timingMode: .timedPresentation, renderer: resetRenderer, currentTimedTime: { recoveryTime }
        )
        var resetFailures: [String] = []
        var resetCompletions = 0
        resetController.onTimedPlaybackFailed = { resetFailures.append($0) }
        resetController.onTimedPlaybackCompleted = { resetCompletions += 1 }

        resetController.enqueue(frame: frames.parameterSets)
        resetController.enqueue(frame: frames.keyframe)
        XCTAssertTrue(resetController.hasActiveTimedMedia)
        let clip1Gen = resetController.currentPlaybackSessionGeneration
        resetController.flushAndReset()
        XCTAssertFalse(resetController.hasActiveTimedMedia)

        resetController.enqueue(frame: frames.parameterSets)
        resetController.enqueue(frame: frames.keyframe)
        resetRenderer.deliverDeferredFailure(observedGeneration: clip1Gen)
        XCTAssertEqual(resetController.stats.rendererRecoveries, 0)

        resetController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(resetCompletions, 1)
        XCTAssertTrue(resetFailures.isEmpty)

        let postEndRenderer = RecordingRenderer()
        let postEndController = VideoLayerController(
            timingMode: .timedPresentation, renderer: postEndRenderer, currentTimedTime: { recoveryTime }
        )
        var postEndFailures: [String] = []
        var postEndCompletions = 0
        postEndController.onTimedPlaybackFailed = { postEndFailures.append($0) }
        postEndController.onTimedPlaybackCompleted = { postEndCompletions += 1 }

        postEndController.enqueue(frame: frames.parameterSets)
        postEndController.enqueue(frame: frames.keyframe)
        XCTAssertTrue(postEndController.hasActiveTimedMedia)
        let completedGen = postEndController.currentPlaybackSessionGeneration
        postEndController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(postEndCompletions, 1)
        XCTAssertFalse(postEndController.hasActiveTimedMedia)

        // Start a second clip directly without resetting so the new session has active media.
        postEndController.enqueue(frame: frames.parameterSets)
        postEndController.enqueue(frame: frames.keyframe)
        XCTAssertTrue(postEndController.hasActiveTimedMedia)
        let clip2Gen = postEndController.currentPlaybackSessionGeneration
        XCTAssertNotEqual(completedGen, clip2Gen)
        postEndRenderer.deliverDeferredFailure(observedGeneration: completedGen)
        XCTAssertEqual(postEndController.stats.rendererRecoveries, 0)

        postEndController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(postEndCompletions, 2)
        XCTAssertTrue(postEndFailures.isEmpty)

        // With an active pending failure on Clip 3, a wrong generation cannot consume or trigger it.
        postEndController.enqueue(frame: frames.parameterSets)
        postEndController.enqueue(frame: frames.keyframe)
        let clip3Gen = try XCTUnwrap(postEndRenderer.recordBackgroundDecodeFailure())
        XCTAssertEqual(clip3Gen, completedGen + 2)
        postEndRenderer.deliverDeferredFailure(observedGeneration: completedGen)
        XCTAssertEqual(postEndController.stats.rendererRecoveries, 0)
        postEndRenderer.deliverDeferredFailure(observedGeneration: clip3Gen)
        XCTAssertEqual(postEndController.stats.rendererRecoveries, 1)
    }

    @MainActor
    func testBackgroundDecodeFailureSurvivesDiscontinuityAndOvertakingEndOfStream() async throws {
        let frames = try encodedFrames(codec: .h264)
        let recoveryTime = CMTime(value: 100_000, timescale: 1_000_000)

        let discontinuityRenderer = RecordingRenderer()
        let discontinuityController = VideoLayerController(
            timingMode: .timedPresentation, renderer: discontinuityRenderer, currentTimedTime: { recoveryTime }
        )
        var discontinuityFailures: [String] = []
        var discontinuityCompletions = 0
        discontinuityController.onTimedPlaybackFailed = { discontinuityFailures.append($0) }
        discontinuityController.onTimedPlaybackCompleted = { discontinuityCompletions += 1 }

        discontinuityController.enqueue(frame: frames.parameterSets)
        discontinuityController.enqueue(frame: frames.keyframe)
        let discontinuityGen = try XCTUnwrap(discontinuityRenderer.recordBackgroundDecodeFailure())
        discontinuityController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .discontinuity, ptsUs: 100_000, payload: Data()
        ))
        XCTAssertEqual(discontinuityRenderer.flushes, [false])
        XCTAssertEqual(discontinuityController.stats.rendererRecoveries, 1)

        discontinuityRenderer.deliverDeferredFailure(observedGeneration: discontinuityGen)
        XCTAssertEqual(discontinuityController.stats.rendererRecoveries, 1)

        discontinuityController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(discontinuityFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(discontinuityCompletions, 0)

        let eosRenderer = RecordingRenderer()
        let eosController = VideoLayerController(
            timingMode: .timedPresentation, renderer: eosRenderer, currentTimedTime: { recoveryTime }
        )
        var eosFailures: [String] = []
        var eosCompletions = 0
        eosController.onTimedPlaybackFailed = { eosFailures.append($0) }
        eosController.onTimedPlaybackCompleted = { eosCompletions += 1 }

        eosController.enqueue(frame: frames.parameterSets)
        eosController.enqueue(frame: frames.keyframe)
        let eosGen = try XCTUnwrap(eosRenderer.recordBackgroundDecodeFailure())
        eosController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(eosFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(eosCompletions, 0)

        eosRenderer.deliverDeferredFailure(observedGeneration: eosGen)
        XCTAssertEqual(eosFailures.count, 1)
        XCTAssertEqual(eosController.stats.rendererRecoveries, 0)

        let liveController = VideoLayerController(
            timingMode: .timedPresentation, renderer: nil, currentTimedTime: { recoveryTime }
        )
        var liveFailures: [String] = []
        var liveCompletions = 0
        liveController.onTimedPlaybackFailed = { liveFailures.append($0) }
        liveController.onTimedPlaybackCompleted = { liveCompletions += 1 }

        liveController.enqueue(frame: frames.parameterSets)
        liveController.enqueue(frame: frames.keyframe)
        postDecodeFailureOffMainThread(on: liveController.displayLayer.sampleBufferRenderer)
        liveController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(liveFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(liveCompletions, 0)

        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
        XCTAssertEqual(liveFailures.count, 1)
        XCTAssertEqual(liveController.stats.rendererRecoveries, 0)
    }

    @MainActor
    func testTimedCompletionAtomicallyFailsIfBackgroundDecodeFailureArrivesBeforeLock() async throws {
        let frames = try encodedFrames(codec: .h264)
        let recoveryTime = CMTime(value: 100_000, timescale: 1_000_000)

        let immediateRenderer = RecordingRenderer()
        var immediateGen: UInt64?
        let immediateController = VideoLayerController(
            timingMode: .timedPresentation, renderer: immediateRenderer,
            currentTimedTime: {
                if immediateGen == nil { immediateGen = immediateRenderer.recordBackgroundDecodeFailure() }
                return recoveryTime
            }
        )
        var immediateFailures: [String] = []
        var immediateCompletions = 0
        immediateController.onTimedPlaybackFailed = { immediateFailures.append($0) }
        immediateController.onTimedPlaybackCompleted = { immediateCompletions += 1 }

        immediateController.enqueue(frame: frames.parameterSets)
        immediateController.enqueue(frame: frames.keyframe)
        immediateController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(immediateFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(immediateCompletions, 0)

        immediateRenderer.deliverDeferredFailure(observedGeneration: try XCTUnwrap(immediateGen))
        XCTAssertEqual(immediateFailures.count, 1)
        XCTAssertEqual(immediateController.stats.rendererRecoveries, 0)

        let immediateStatusRenderer = RecordingRenderer()
        var immediateStatusGen: UInt64?
        let immediateStatusController = VideoLayerController(
            timingMode: .timedPresentation, renderer: immediateStatusRenderer,
            currentTimedTime: {
                if immediateStatusGen == nil {
                    immediateStatusRenderer.setStatusSilently(.failed)
                    immediateStatusGen = immediateStatusRenderer.recordBackgroundStatusFailure()
                    immediateStatusRenderer.setStatusSilently(.rendering)
                }
                return recoveryTime
            }
        )
        var immediateStatusFailures: [String] = []
        var immediateStatusCompletions = 0
        immediateStatusController.onTimedPlaybackFailed = { immediateStatusFailures.append($0) }
        immediateStatusController.onTimedPlaybackCompleted = { immediateStatusCompletions += 1 }

        immediateStatusController.enqueue(frame: frames.parameterSets)
        immediateStatusController.enqueue(frame: frames.keyframe)
        immediateStatusController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(immediateStatusFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(immediateStatusCompletions, 0)

        immediateStatusRenderer.deliverDeferredFailure(observedGeneration: try XCTUnwrap(immediateStatusGen))
        XCTAssertEqual(immediateStatusFailures.count, 1)
        XCTAssertEqual(immediateStatusController.stats.rendererRecoveries, 0)

        let taskRenderer = RecordingRenderer()
        var timeCallCount = 0
        var taskGen: UInt64?
        let taskFailed = expectation(description: "Late background failure aborts task completion under lock")
        let taskController = VideoLayerController(
            timingMode: .timedPresentation, renderer: taskRenderer,
            timedCompletionSleep: { _ in },
            currentTimedTime: {
                timeCallCount += 1
                switch timeCallCount {
                case 1, 2:
                    return .zero
                default:
                    if taskGen == nil { taskGen = taskRenderer.recordBackgroundDecodeFailure() }
                    return CMTime(value: 5, timescale: 1)
                }
            }
        )
        var taskFailures: [String] = []
        var taskCompletions = 0
        taskController.onTimedPlaybackFailed = { message in
            taskFailures.append(message)
            taskFailed.fulfill()
        }
        taskController.onTimedPlaybackCompleted = { taskCompletions += 1 }

        taskController.enqueue(frame: frames.parameterSets)
        taskController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 5_000_000, payload: frames.keyframe.payload
        ))
        taskController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 6_000_000))

        await fulfillment(of: [taskFailed], timeout: 2)
        XCTAssertEqual(taskFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(taskCompletions, 0)

        taskRenderer.deliverDeferredFailure(observedGeneration: try XCTUnwrap(taskGen))
        XCTAssertEqual(taskFailures.count, 1)
        XCTAssertEqual(taskController.stats.rendererRecoveries, 0)

        let taskStatusRenderer = RecordingRenderer()
        var statusCallCount = 0
        var taskStatusGen: UInt64?
        let taskStatusFailed = expectation(description: "Late status failure aborts task completion under lock")
        let taskStatusController = VideoLayerController(
            timingMode: .timedPresentation, renderer: taskStatusRenderer,
            timedCompletionSleep: { _ in },
            currentTimedTime: {
                statusCallCount += 1
                switch statusCallCount {
                case 1, 2:
                    return .zero
                default:
                    if taskStatusGen == nil {
                        taskStatusRenderer.setStatusSilently(.failed)
                        taskStatusGen = taskStatusRenderer.recordBackgroundStatusFailure()
                        taskStatusRenderer.setStatusSilently(.rendering)
                    }
                    return CMTime(value: 5, timescale: 1)
                }
            }
        )
        var taskStatusFailures: [String] = []
        var taskStatusCompletions = 0
        taskStatusController.onTimedPlaybackFailed = { message in
            taskStatusFailures.append(message)
            taskStatusFailed.fulfill()
        }
        taskStatusController.onTimedPlaybackCompleted = { taskStatusCompletions += 1 }

        taskStatusController.enqueue(frame: frames.parameterSets)
        taskStatusController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 5_000_000, payload: frames.keyframe.payload
        ))
        taskStatusController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 6_000_000))

        await fulfillment(of: [taskStatusFailed], timeout: 2)
        XCTAssertEqual(taskStatusFailures, ["Video renderer failed while finishing playback."])
        XCTAssertEqual(taskStatusCompletions, 0)

        taskStatusRenderer.deliverDeferredFailure(observedGeneration: try XCTUnwrap(taskStatusGen))
        XCTAssertEqual(taskStatusFailures.count, 1)
        XCTAssertEqual(taskStatusController.stats.rendererRecoveries, 0)

        for _ in 0..<20 {
            let raceController = VideoLayerController(
                timingMode: .timedPresentation, renderer: nil, currentTimedTime: { recoveryTime }
            )
            var raceFailures: [String] = []
            var raceCompletions = 0
            raceController.onTimedPlaybackFailed = { raceFailures.append($0) }
            raceController.onTimedPlaybackCompleted = { raceCompletions += 1 }

            raceController.enqueue(frame: frames.parameterSets)
            raceController.enqueue(frame: frames.keyframe)

            let readyToRace = DispatchSemaphore(value: 0)
            let backgroundPosted = DispatchSemaphore(value: 0)
            nonisolated(unsafe) let targetRenderer = raceController.displayLayer.sampleBufferRenderer
            Thread.detachNewThread {
                readyToRace.signal()
                NotificationCenter.default.post(
                    name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                    object: targetRenderer
                )
                backgroundPosted.signal()
            }
            waitForSemaphore(readyToRace)
            raceController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
            waitForSemaphore(backgroundPosted)

            await withCheckedContinuation { continuation in
                DispatchQueue.main.async { continuation.resume() }
            }
            XCTAssertEqual(raceCompletions + raceFailures.count, 1)
            XCTAssertLessThanOrEqual(raceCompletions, 1)
            XCTAssertLessThanOrEqual(raceFailures.count, 1)
            XCTAssertEqual(raceController.stats.rendererRecoveries, 0)
        }
    }

    @MainActor
    func testStatusObserverLockConfirmationFlushRetentionAndSingleRecoveryCount() throws {
        let frames = try encodedFrames(codec: .h264)
        let recoveryTime = CMTime(value: 100_000, timescale: 1_000_000)

        // 1. A paused status observer from Clip 1 cannot latch onto Clip 2 or an idle reset session.
        let clipSwitchRenderer = RecordingRenderer()
        let clipSwitchController = VideoLayerController(
            timingMode: .timedPresentation, renderer: clipSwitchRenderer, currentTimedTime: { recoveryTime }
        )
        var clipSwitchFailures: [String] = []
        var clipSwitchCompletions = 0
        clipSwitchController.onTimedPlaybackFailed = { clipSwitchFailures.append($0) }
        clipSwitchController.onTimedPlaybackCompleted = { clipSwitchCompletions += 1 }

        clipSwitchController.enqueue(frame: frames.parameterSets)
        clipSwitchController.enqueue(frame: frames.keyframe)
        clipSwitchRenderer.setStatusSilently(.failed)
        clipSwitchController.flushAndReset()
        XCTAssertNil(clipSwitchRenderer.recordBackgroundStatusFailure())

        clipSwitchRenderer.setStatusSilently(.rendering)
        clipSwitchController.enqueue(frame: frames.parameterSets)
        clipSwitchController.enqueue(frame: frames.keyframe)
        XCTAssertNil(clipSwitchRenderer.recordBackgroundStatusFailure())

        clipSwitchController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(clipSwitchCompletions, 1)
        XCTAssertTrue(clipSwitchFailures.isEmpty)
        XCTAssertEqual(clipSwitchController.stats.rendererRecoveries, 0)

        // 2. A confirmed status failure survives an intervening flush before deferred delivery runs.
        let flushedRenderer = RecordingRenderer()
        let flushedController = VideoLayerController(
            timingMode: .timedPresentation, renderer: flushedRenderer, currentTimedTime: { recoveryTime }
        )
        var flushedFailures: [String] = []
        var flushedCompletions = 0
        flushedController.onTimedPlaybackFailed = { flushedFailures.append($0) }
        flushedController.onTimedPlaybackCompleted = { flushedCompletions += 1 }

        flushedController.enqueue(frame: frames.parameterSets)
        flushedController.enqueue(frame: frames.keyframe)
        flushedRenderer.setStatusSilently(.failed)
        let confirmedGen = try XCTUnwrap(flushedRenderer.recordBackgroundStatusFailure())
        flushedRenderer.setStatusSilently(.rendering)
        flushedRenderer.deliverDeferredFailure(observedGeneration: confirmedGen)
        XCTAssertEqual(flushedController.stats.rendererRecoveries, 1)

        flushedController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 100_000))
        XCTAssertEqual(flushedFailures, ["Video renderer failed before completing playback."])
        XCTAssertEqual(flushedCompletions, 0)

        // 3. Persistent .failed status across multiple non-EOS frames counts only one recovery.
        let persistentRenderer = RecordingRenderer()
        let persistentController = VideoLayerController(
            timingMode: .timedPresentation, renderer: persistentRenderer, currentTimedTime: { recoveryTime }
        )
        var persistentFailures: [String] = []
        var persistentCompletions = 0
        persistentController.onTimedPlaybackFailed = { persistentFailures.append($0) }
        persistentController.onTimedPlaybackCompleted = { persistentCompletions += 1 }

        persistentController.enqueue(frame: frames.parameterSets)
        persistentController.enqueue(frame: frames.keyframe)
        persistentRenderer.setStatusSilently(.failed)
        for _ in 0..<3 {
            persistentController.enqueue(frame: frames.delta)
        }
        XCTAssertEqual(persistentController.stats.rendererRecoveries, 1)
        XCTAssertEqual(persistentController.stats.droppedBeforeKeyframe, 3)

        persistentRenderer.setStatusSilently(.rendering)
        persistentController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 100_000, payload: frames.keyframe.payload
        ))
        persistentController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 150_000))
        XCTAssertEqual(persistentCompletions, 1)
        XCTAssertTrue(persistentFailures.isEmpty)
        XCTAssertEqual(persistentController.stats.rendererRecoveries, 1)
    }

    @MainActor
    func testTimedPresentationElapsedTracksClockClampsToLastSampleAndAccumulatesAcrossDiscontinuity() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let clock = TimedTestClock()
        let controller = VideoLayerController(
            timingMode: .timedPresentation, renderer: renderer, currentTimedTime: { clock.time }
        )

        XCTAssertNil(controller.timedPresentationElapsedMs)
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 1_000_000, payload: frames.keyframe.payload
        ))
        XCTAssertNil(controller.timedPresentationElapsedMs)

        renderer.isReadyForMoreMediaData = true
        try XCTUnwrap(renderer.readyCallback)()
        clock.time = CMTime(value: 1, timescale: 1)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [], ptsUs: 45_000_000, payload: frames.delta.payload
        ))
        XCTAssertEqual(controller.timedPresentationElapsedMs, 0)

        clock.time = CMTime(value: 10, timescale: 1)
        XCTAssertEqual(controller.timedPresentationElapsedMs, 9_000)

        clock.time = CMTime(value: 60, timescale: 1)
        XCTAssertEqual(controller.timedPresentationElapsedMs, 44_000)

        let segClock = TimedTestClock()
        segClock.time = CMTime(value: 1, timescale: 1)
        let segRenderer = RecordingRenderer()
        let segController = VideoLayerController(
            timingMode: .timedPresentation, renderer: segRenderer, currentTimedTime: { segClock.time }
        )
        segController.enqueue(frame: frames.parameterSets)
        segController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 1_000_000, payload: frames.keyframe.payload
        ))
        segController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [], ptsUs: 3_000_000, payload: frames.delta.payload
        ))
        segClock.time = CMTime(value: 3, timescale: 1)
        XCTAssertEqual(segController.timedPresentationElapsedMs, 2_000)

        segController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .discontinuity, ptsUs: 4_000_000, payload: Data()
        ))
        XCTAssertEqual(segController.timedPresentationElapsedMs, 2_000)

        segClock.time = CMTime(value: 500_000, timescale: 1_000_000)
        segController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 500_000, payload: frames.keyframe.payload
        ))
        segController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [], ptsUs: 1_500_000, payload: frames.delta.payload
        ))
        segClock.time = CMTime(value: 1_500_000, timescale: 1_000_000)
        XCTAssertEqual(segController.timedPresentationElapsedMs, 3_000)

        segController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 2_000_000))
        XCTAssertNil(segController.timedPresentationElapsedMs)
        XCTAssertEqual(segController.lastTimedPresentationElapsedMs, 3_000)

        segController.flushAndReset()
        XCTAssertNil(segController.timedPresentationElapsedMs)
        XCTAssertNil(segController.lastTimedPresentationElapsedMs)

        let failClock = TimedTestClock()
        failClock.time = CMTime(value: 1, timescale: 1)
        let failRenderer = RecordingRenderer()
        let failController = VideoLayerController(
            timingMode: .timedPresentation, renderer: failRenderer, currentTimedTime: { failClock.time }
        )
        failController.enqueue(frame: frames.parameterSets)
        failController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 1_000_000, payload: frames.keyframe.payload
        ))
        failController.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [], ptsUs: 4_000_000, payload: frames.delta.payload
        ))
        failClock.time = CMTime(value: 3_500_000, timescale: 1_000_000)
        failRenderer.setStatusSilently(.failed)
        failController.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 4_000_000))
        XCTAssertNil(failController.timedPresentationElapsedMs)
        XCTAssertEqual(failController.lastTimedPresentationElapsedMs, 2_500)
    }

    private nonisolated func waitForSemaphore(_ semaphore: DispatchSemaphore) {
        semaphore.wait()
    }

    private nonisolated func postDecodeFailureOffMainThread(on renderer: AVSampleBufferVideoRenderer) {
        let posted = DispatchSemaphore(value: 0)
        nonisolated(unsafe) let targetRenderer = renderer
        Thread.detachNewThread {
            XCTAssertFalse(Thread.isMainThread)
            NotificationCenter.default.post(
                name: AVSampleBufferVideoRenderer.didFailToDecodeNotification,
                object: targetRenderer
            )
            posted.signal()
        }
        posted.wait()
    }

    @MainActor
    func testTimedRendererFailureInterruptsWaitForFinalPresentationTime() async throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        let waiting = expectation(description: "Playback is waiting for the last presentation time")
        let controller = VideoLayerController(
            timingMode: .timedPresentation, renderer: renderer,
            timedCompletionSleep: { _ in
                waiting.fulfill()
                try await Task.sleep(for: .seconds(60))
            },
            currentTimedTime: { .zero }
        )
        let failed = expectation(description: "The failure observer interrupts the presentation wait")
        controller.onTimedPlaybackFailed = { message in
            XCTAssertEqual(message, "Video renderer failed while finishing playback.")
            failed.fulfill()
        }
        controller.onTimedPlaybackCompleted = { XCTFail("A failed renderer cannot finish playback") }
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 5_000_000, payload: frames.keyframe.payload
        ))
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 6_000_000))
        await fulfillment(of: [waiting], timeout: 2)
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertNil(renderer.readyCallback)

        renderer.status = .failed

        await fulfillment(of: [failed], timeout: 2)
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
    }

    @MainActor
    func testObservedTimedRendererFailureRecoversBeforeEndOfStream() async throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        let recovering = expectation(description: "The failure observer reports keyframe recovery")
        controller.onStatsUpdate = { stats in
            if stats.rendererRecoveries == 1 { recovering.fulfill() }
        }
        controller.onTimedPlaybackFailed = { _ in XCTFail("The open stream can recover on the next keyframe") }
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] { controller.enqueue(frame: frame) }
        XCTAssertEqual(controller.pendingTimedCount, 2)
        XCTAssertNotNil(renderer.readyCallback)

        renderer.status = .failed
        await fulfillment(of: [recovering], timeout: 2)
        controller.onStatsUpdate = nil
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertEqual(controller.stats.rendererRecoveries, 1)

        renderer.status = .rendering
        renderer.isReadyForMoreMediaData = true
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 100_000, payload: frames.keyframe.payload
        ))
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertEqual(renderer.queuedPTS, [CMTime(value: 100_000, timescale: 1_000_000)])
    }

    @MainActor
    func testTimedFormatChangeFlushesQueuedSamplesBeforeResizedKeyframe() throws {
        let original = try encodedFrames(codec: .h264, width: 320, height: 192)
        let resized = try encodedFrames(codec: .h264, width: 640, height: 360)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        for frame in [original.parameterSets, original.keyframe, original.delta] { controller.enqueue(frame: frame) }
        XCTAssertEqual(controller.stats.dimensions, VideoDimensions(width: 320, height: 192))
        XCTAssertEqual(controller.pendingTimedCount, 2)
        let oldDrain = try XCTUnwrap(renderer.readyCallback)

        controller.enqueue(frame: resized.parameterSets)
        XCTAssertEqual(controller.stats.dimensions, VideoDimensions(width: 640, height: 360))
        XCTAssertEqual(controller.pendingTimedCount, 2)
        XCTAssertTrue(renderer.flushes.isEmpty)

        renderer.isReadyForMoreMediaData = true
        let resizedPTS: UInt64 = 100_000
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: resizedPTS, payload: resized.keyframe.payload
        ))
        oldDrain()
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.queuedPTS, [CMTime(value: Int64(resizedPTS), timescale: 1_000_000)])
    }

    @MainActor
    func testTimedUpstreamRecoveryPreservesQueuedSamplesInOrder() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        for frame in [frames.parameterSets, frames.keyframe, frames.delta] {
            controller.enqueue(frame: frame)
        }
        let drain = try XCTUnwrap(renderer.readyCallback)
        let recoveryPTS: UInt64 = 100_000
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .paramSet], ptsUs: recoveryPTS,
            payload: frames.parameterSets.payload
        ))
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .keyframe], ptsUs: recoveryPTS,
            payload: frames.keyframe.payload
        ))
        XCTAssertTrue(renderer.queuedPTS.isEmpty)

        renderer.isReadyForMoreMediaData = true
        drain()
        let expectedPTS = [frames.keyframe.header.ptsUs, frames.delta.header.ptsUs, recoveryPTS].map {
            CMTime(value: Int64($0), timescale: 1_000_000)
        }
        XCTAssertEqual(renderer.queuedPTS, expectedPTS)
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertNil(renderer.readyCallback)
    }

    @MainActor
    func testTimedUpstreamRecoveryFlushesWhenPTSPrecedesLastQueuedSample() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: frames.keyframe)
        renderer.isReadyForMoreMediaData = false
        controller.enqueue(frame: frames.delta)

        // This keyframe is later than the last rendered PTS and earlier than the queued delta.
        let recoveryPTS: UInt64 = 50_000
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .paramSet], ptsUs: recoveryPTS,
            payload: frames.parameterSets.payload
        ))
        XCTAssertTrue(renderer.flushes.isEmpty)
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .keyframe], ptsUs: recoveryPTS,
            payload: frames.keyframe.payload
        ))
        XCTAssertEqual(renderer.flushes, [false])

        renderer.isReadyForMoreMediaData = true
        try XCTUnwrap(renderer.readyCallback)()
        XCTAssertEqual(renderer.queuedPTS, [CMTime(value: Int64(recoveryPTS), timescale: 1_000_000)])
        XCTAssertNil(renderer.readyCallback)
    }

    @MainActor
    func testTimedRendererFailureFlushesOnForwardRecoveryKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: frames.keyframe)

        renderer.status = .failed
        controller.enqueue(frame: frames.delta)
        XCTAssertEqual(controller.stats.rendererRecoveries, 1)
        XCTAssertTrue(renderer.flushes.isEmpty)

        renderer.status = .rendering
        let recoveryPTS: UInt64 = 100_000
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: recoveryPTS, payload: frames.keyframe.payload
        ))
        XCTAssertEqual(renderer.flushes, [false])
        XCTAssertEqual(renderer.queuedPTS, [CMTime(value: Int64(recoveryPTS), timescale: 1_000_000)])
    }

    @MainActor
    func testTimedQueueCapsSamplesAndDrainsInFIFOOrderAcrossRefill() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        controller.enqueue(frame: frames.parameterSets)

        // All input frames are keyframes, including the two dropped during the stall.
        for pts in 1...302 {
            controller.enqueue(frame: try MediaFrame(
                streamId: 7, codec: .h264, flags: .keyframe, ptsUs: UInt64(pts), payload: frames.keyframe.payload
            ))
        }
        XCTAssertEqual(controller.stats.droppedForBackpressure, 2)
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
        XCTAssertTrue(renderer.flushes.isEmpty)

        let drain = try XCTUnwrap(renderer.readyCallback)
        renderer.enqueueLimit = 180
        renderer.isReadyForMoreMediaData = true
        drain()
        XCTAssertEqual(renderer.queuedPTS.map(\.value), (1...180).map(Int64.init))
        XCTAssertNotNil(renderer.readyCallback)

        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 303, payload: frames.keyframe.payload
        ))
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 304))
        renderer.enqueueLimit = nil
        renderer.isReadyForMoreMediaData = true
        drain()
        XCTAssertEqual(renderer.queuedPTS.map(\.value), (1...300).map(Int64.init) + [303])
        XCTAssertEqual(controller.stats.droppedForBackpressure, 2)
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertNil(renderer.readyCallback)
    }

    @MainActor
    func testTimedQueueCapsPayloadBytesAndFreesCapacityOnPop() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        renderer.isReadyForMoreMediaData = false
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        controller.enqueue(frame: frames.parameterSets)

        // The fake renderer only inspects timestamps. A padded IDR NAL exercises the real sample-buffer size.
        var largePayload = Data(repeating: 0xFF, count: Int(WatchWallBinaryProtocol.maxPayloadBytes))
        largePayload.replaceSubrange(0..<5, with: [0, 0, 0, 1, 0x65])
        for pts in 1...2 {
            controller.enqueue(frame: try MediaFrame(
                streamId: 7, codec: .h264, flags: .keyframe, ptsUs: UInt64(pts), payload: largePayload
            ))
        }
        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 3, payload: frames.keyframe.payload
        ))
        XCTAssertEqual(controller.stats.droppedForBackpressure, 1)
        XCTAssertTrue(renderer.queuedPTS.isEmpty)

        let drain = try XCTUnwrap(renderer.readyCallback)
        renderer.enqueueLimit = 1
        renderer.isReadyForMoreMediaData = true
        drain()
        XCTAssertEqual(renderer.queuedPTS.map(\.value), [1])

        controller.enqueue(frame: try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: 4, payload: largePayload
        ))
        controller.enqueue(frame: .endOfStream(streamId: 7, codec: .h264, ptsUs: 5))
        renderer.enqueueLimit = nil
        renderer.isReadyForMoreMediaData = true
        drain()
        XCTAssertEqual(renderer.queuedPTS.map(\.value), [1, 2, 4])
        XCTAssertEqual(controller.stats.droppedForBackpressure, 1)
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertNil(renderer.readyCallback)
    }

    func testH264VideoToolboxWireRoundTrip() throws {
        try checkWireRoundTrip(codec: .h264)
    }

    func testH265VideoToolboxWireRoundTrip() throws {
        try checkWireRoundTrip(codec: .h265)
    }

    func testAccumulatesSplitH264ParameterSets() throws {
        try checkSplitParameterSets(codec: .h264)
    }

    func testAccumulatesSplitH265ParameterSets() throws {
        try checkSplitParameterSets(codec: .h265)
    }

    func testDropsDeltaBeforeFirstKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta without a format to be dropped")
        }
        _ = try pipeline.process(frame: frames.parameterSets)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta without a keyframe to be dropped")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 2)
        XCTAssertEqual(pipeline.stats.framesDecoded, 0)
        XCTAssertNil(pipeline.stats.lastPtsUs)
    }

    func testDiscontinuityFlushesAndWaitsForNextKeyframe() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        _ = try pipeline.process(frame: frames.delta)
        XCTAssertEqual(try XCTUnwrap(pipeline.stats.measuredFps), 15, accuracy: 0.001)
        let discontinuity = try MediaFrame(streamId: 7, codec: .h264, flags: .discontinuity, ptsUs: 100_000, payload: Data())

        guard case .flush = try pipeline.process(frame: discontinuity) else {
            return XCTFail("Expected an empty discontinuity to flush immediately")
        }
        XCTAssertNil(pipeline.stats.measuredFps)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected to drop a delta following a discontinuity")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 1)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: frames.keyframe) else {
            return XCTFail("Expected the next keyframe to resume decoding")
        }
        XCTAssertTrue(flushFirst)
        guard case .enqueue(_, let flushAgain, _) = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected delta frames following the keyframe to resume")
        }
        XCTAssertFalse(flushAgain)

        let seekKeyframe = try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .keyframe], ptsUs: 6_000_000, payload: frames.keyframe.payload
        )
        guard case .enqueue(let sample, let flushOnSeek, _) = try pipeline.process(frame: seekKeyframe) else {
            return XCTFail("Expected a discontinuity with a keyframe to enqueue immediately")
        }
        XCTAssertTrue(flushOnSeek)
        XCTAssertNil(pipeline.stats.measuredFps)
        XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).value, 6_000_000)
    }

    func testBackpressureRecoveryWaitsForKeyframeAndFlushes() throws {
        try checkKeyframeRecovery(reason: .backpressure, expectedBackpressureDrops: 1, expectedRendererRecoveries: 0)
    }

    func testRendererFailureRecoveryWaitsForKeyframeAndFlushes() throws {
        try checkKeyframeRecovery(reason: .rendererFailure, expectedBackpressureDrops: 0, expectedRendererRecoveries: 1)
    }

    func testEndOfStreamIgnoresPayloadAndClearsFormat() throws {
        let frames = try encodedFrames(codec: .h265)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        _ = try pipeline.process(frame: frames.delta)
        XCTAssertEqual(try XCTUnwrap(pipeline.stats.measuredFps), 15, accuracy: 0.001)
        let encodedEnd = try MediaFrame(
            streamId: 7, codec: .h265, flags: [.endOfStream, .paramSet], ptsUs: 100_000, payload: Data([0xFF])
        ).encode()

        guard case .endOfStream = try pipeline.process(frame: MediaFrame.decode(encodedEnd)) else {
            return XCTFail("Expected EOS to take precedence over payload and parameter-set flags")
        }
        XCTAssertTrue(pipeline.stats.isEnded)
        XCTAssertNil(pipeline.stats.dimensions)
        XCTAssertNil(pipeline.stats.measuredFps)
        XCTAssertEqual(pipeline.stats.framesDecoded, 2)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a fresh keyframe after EOS")
        }
        XCTAssertThrowsError(try pipeline.process(frame: frames.keyframe)) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
        pipeline.reset()
        XCTAssertEqual(pipeline.stats, VideoDecoderStats())
    }

    func testPlaybackTimingModeControlsDisplayImmediatelyAttachment() throws {
        let frames = try encodedFrames(codec: .h264)
        for mode in [VideoPlaybackTimingMode.liveImmediate, .timedPresentation] {
            let pipeline = VideoStreamPipeline(timingMode: mode)
            _ = try pipeline.process(frame: frames.parameterSets)
            for frame in [frames.keyframe, frames.delta] {
                guard case .enqueue(let sample, _, _) = try pipeline.process(frame: frame) else {
                    return XCTFail("Expected a sample in \(mode)")
                }
                let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
                let immediate = attachments?.first?[kCMSampleAttachmentKey_DisplayImmediately as String] as? Bool
                XCTAssertEqual(immediate == true, mode == .liveImmediate)
            }
        }
    }

    @MainActor
    func testTimedControllerKeepsRendererSamplesAfterEndOfStream() throws {
        let frames = try encodedFrames(codec: .h264)
        let renderer = RecordingRenderer()
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        let timebase = try XCTUnwrap(controller.displayLayer.controlTimebase)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 0)
        XCTAssertTrue(CMTimebaseCopySourceClock(timebase) === CMClockGetHostTimeClock())

        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: frames.keyframe)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1)
        let firstPTS = CMTime(value: Int64(frames.keyframe.header.ptsUs), timescale: 1_000_000)
        XCTAssertGreaterThanOrEqual(CMTimebaseGetTime(timebase), firstPTS)
        XCTAssertLessThan(CMTimebaseGetTime(timebase), firstPTS + CMTime(value: 1, timescale: 1))

        let future = try MediaFrame(
            streamId: 7, codec: .h264, flags: [], ptsUs: 5_000_000, payload: frames.delta.payload
        )
        let eos = MediaFrame.endOfStream(streamId: 7, codec: .h264, ptsUs: 6_000_000)
        controller.enqueue(frame: future)
        controller.enqueue(frame: eos)
        XCTAssertTrue(controller.stats.isEnded)
        XCTAssertEqual(controller.stats.framesDecoded, 2)
        XCTAssertEqual(renderer.queuedPTS, [firstPTS, CMTime(value: 5, timescale: 1)])
        XCTAssertTrue(renderer.flushes.isEmpty)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1)

        controller.flushAndReset()
        XCTAssertEqual(renderer.flushes, [true])
        XCTAssertTrue(renderer.queuedPTS.isEmpty)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 0)
        controller.enqueue(frame: frames.parameterSets)
        controller.enqueue(frame: frames.keyframe)
        XCTAssertEqual(CMTimebaseGetRate(timebase), 1)
        XCTAssertLessThan(CMTimebaseGetTime(timebase), firstPTS + CMTime(value: 1, timescale: 1))

        let seek = try MediaFrame(
            streamId: 7, codec: .h264, flags: [.discontinuity, .keyframe], ptsUs: 0,
            payload: frames.keyframe.payload
        )
        controller.enqueue(frame: seek)
        let seekPTS = CMTime.zero
        XCTAssertEqual(renderer.flushes, [true, false])
        XCTAssertEqual(renderer.queuedPTS, [seekPTS])
        XCTAssertGreaterThanOrEqual(CMTimebaseGetTime(timebase), seekPTS)
        XCTAssertLessThan(CMTimebaseGetTime(timebase), seekPTS + CMTime(value: 1, timescale: 1))

        let liveRenderer = RecordingRenderer()
        let live = VideoLayerController(timingMode: .liveImmediate, renderer: liveRenderer)
        XCTAssertNil(live.displayLayer.controlTimebase)
        live.enqueue(frame: frames.parameterSets)
        live.enqueue(frame: frames.keyframe)
        live.enqueue(frame: eos)
        XCTAssertEqual(liveRenderer.flushes, [true])
        XCTAssertTrue(liveRenderer.queuedPTS.isEmpty)
    }

    @MainActor
    func testDisplayLayerHostClampsZoomUpdatesCornersAndKeepsNewOwnerOnDismantle() throws {
        let controller = VideoLayerController()
        let displayLayer = controller.displayLayer
        let wall = VideoDisplayLayerView.LayerHostView(frame: CGRect(x: 0, y: 0, width: 200, height: 100))
        let first = VideoDisplayLayerView(controller: controller, cornerRadius: 5)
        first.updateHost(wall)
        let wallLayer = try XCTUnwrap(wall.layer)
        XCTAssertEqual(wallLayer.cornerRadius, 5)
        XCTAssertTrue(wallLayer.masksToBounds)
        XCTAssertEqual(displayLayer.affineTransform(), .identity)

        let zoomed = VideoDisplayLayerView(
            controller: controller, zoomScale: 2, zoomOffset: CGSize(width: 500, height: -500), cornerRadius: 12
        )
        zoomed.updateHost(wall)
        XCTAssertEqual(wallLayer.cornerRadius, 12)
        XCTAssertEqual(displayLayer.position, CGPoint(x: 100, y: 50))
        XCTAssertEqual(displayLayer.affineTransform().a, 2)
        XCTAssertEqual(displayLayer.affineTransform().d, 2)
        XCTAssertEqual(displayLayer.affineTransform().tx, 100)
        XCTAssertEqual(abs(displayLayer.affineTransform().ty), 50)
        wall.setFrameSize(CGSize(width: 100, height: 80))
        wall.layout()
        XCTAssertEqual(displayLayer.position, CGPoint(x: 50, y: 40))
        XCTAssertEqual(displayLayer.affineTransform().tx, 50)
        XCTAssertEqual(abs(displayLayer.affineTransform().ty), 40)

        let focus = VideoDisplayLayerView.LayerHostView(frame: CGRect(x: 0, y: 0, width: 400, height: 200))
        VideoDisplayLayerView(
            controller: controller, zoomScale: 0.5, zoomOffset: CGSize(width: 40, height: 40)
        ).updateHost(focus)
        let focusLayer = try XCTUnwrap(focus.layer)
        XCTAssertTrue(displayLayer.superlayer === focusLayer)
        XCTAssertEqual(displayLayer.affineTransform(), .identity)
        zoomed.updateHost(wall)
        XCTAssertTrue(displayLayer.superlayer === focusLayer)
        VideoDisplayLayerView.dismantleNSView(wall, coordinator: ())
        XCTAssertTrue(displayLayer.superlayer === focusLayer)
        VideoDisplayLayerView.dismantleNSView(focus, coordinator: ())
        XCTAssertNil(displayLayer.superlayer)
    }

    func testMeasuredFpsUsesLastThirtyFramesAndResetsForNonIncreasingTimestamps() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        XCTAssertNil(pipeline.stats.measuredFps)

        let startUs: UInt64 = 1_000_000
        let finalUs = startUs + 29 * 66_667
        for index in 0..<30 {
            let frame = try MediaFrame(
                streamId: 7, codec: .h264, flags: [], ptsUs: startUs + UInt64(index) * 66_667,
                payload: frames.delta.payload
            )
            _ = try pipeline.process(frame: frame)
        }
        XCTAssertEqual(try XCTUnwrap(pipeline.stats.measuredFps), 15, accuracy: 0.001)

        for ptsUs in [finalUs, finalUs + 66_667, UInt64(5), UInt64(66_672)] {
            let frame = try MediaFrame(streamId: 7, codec: .h264, flags: [], ptsUs: ptsUs, payload: frames.delta.payload)
            _ = try pipeline.process(frame: frame)
            if ptsUs == finalUs || ptsUs == 5 {
                XCTAssertNil(pipeline.stats.measuredFps)
            } else {
                XCTAssertEqual(try XCTUnwrap(pipeline.stats.measuredFps), 15, accuracy: 0.001)
            }
        }
        pipeline.reset()
        XCTAssertEqual(pipeline.stats, VideoDecoderStats())
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        XCTAssertNil(pipeline.stats.measuredFps)
    }

    func testIgnoresAACWithoutChangingVideoState() throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        let previousStats = pipeline.stats
        let audio = try MediaFrame(streamId: 7, codec: .aac, flags: [], ptsUs: 10, payload: Data([0xFF, 0xF1]))
        guard case .ignoredAudio = try pipeline.process(frame: audio) else { return XCTFail("Expected AAC to be ignored") }
        XCTAssertEqual(pipeline.stats, previousStats)
    }

    func testParameterSetChangeRebuildsFormatAndDuplicatesDoNot() throws {
        let original = try encodedFrames(codec: .h264, width: 320, height: 192)
        let resized = try encodedFrames(codec: .h264, width: 640, height: 360)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: original.parameterSets)
        _ = try pipeline.process(frame: original.keyframe)
        _ = try pipeline.process(frame: original.parameterSets)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        guard case .enqueue(_, let duplicateFlush, _) = try pipeline.process(frame: original.delta) else {
            return XCTFail("Expected a duplicate parameter set to preserve decoding state")
        }
        XCTAssertFalse(duplicateFlush)

        guard case .formatUpdated(let newDimensions) = try pipeline.process(frame: resized.parameterSets) else {
            return XCTFail("Expected new parameter sets to rebuild the format")
        }
        XCTAssertEqual(newDimensions, VideoDimensions(width: 640, height: 360))
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 2)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: resized.delta) else {
            return XCTFail("Expected to re-sync after the format changes")
        }
        guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: resized.keyframe) else {
            return XCTFail("Expected to enqueue a keyframe in the new format")
        }
        XCTAssertTrue(flushFirst)
        XCTAssertEqual(dimensions, newDimensions)
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))), newDimensions)
    }

    func testInBandParameterSetsAreUsedAndStrippedForBothCodecs() throws {
        for codec in [MediaCodec.h264, .h265] {
            let frames = try encodedFrames(codec: codec)
            let inBand = try MediaFrame(
                streamId: 7, codec: codec, flags: [], ptsUs: 12_345, payload: frames.parameterSets.payload + frames.keyframe.payload
            )
            let pipeline = VideoStreamPipeline()
            guard case .enqueue(let sample, let flushFirst, _) = try pipeline.process(frame: inBand) else {
                return XCTFail("Expected an in-band \(codec) keyframe to establish its format")
            }
            XCTAssertFalse(flushFirst)
            XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
            XCTAssertEqual(pipeline.stats.keyframesDecoded, 1)

            let block = try XCTUnwrap(CMSampleBufferGetDataBuffer(sample))
            var sampleBytes = Data(count: CMBlockBufferGetDataLength(block))
            let status = try sampleBytes.withUnsafeMutableBytes { (bytes: UnsafeMutableRawBufferPointer) in
                CMBlockBufferCopyDataBytes(block, atOffset: 0, dataLength: bytes.count, destination: try XCTUnwrap(bytes.baseAddress))
            }
            XCTAssertEqual(status, noErr)
            let expected = AnnexBParser.stripParameterSetNALs(AnnexBParser.split(frames.keyframe.payload), codec: codec)
            XCTAssertEqual(sampleBytes, try AnnexBParser.convertToLengthPrefixed(expected))
        }
    }

    func testCodecSwitchRequiresAFormatForTheNewCodec() throws {
        let h264 = try encodedFrames(codec: .h264)
        let h265 = try encodedFrames(codec: .h265)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: h264.parameterSets)
        _ = try pipeline.process(frame: h264.keyframe)
        _ = try pipeline.process(frame: h264.delta)
        XCTAssertNotNil(pipeline.stats.measuredFps)

        XCTAssertThrowsError(try pipeline.process(frame: h265.keyframe)) {
            XCTAssertEqual($0 as? VideoDecoderError, .missingParameterSets)
        }
        XCTAssertEqual(pipeline.stats.codec, .h265)
        XCTAssertNil(pipeline.stats.dimensions)
        XCTAssertNil(pipeline.stats.measuredFps)
        _ = try pipeline.process(frame: h265.parameterSets)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: h265.keyframe) else {
            return XCTFail("Expected the first keyframe with the new codec to enqueue")
        }
        XCTAssertTrue(flushFirst)
        XCTAssertNil(pipeline.stats.measuredFps)
    }

    func testPresentationTimeClampsToSignedMicroseconds() throws {
        let frames = try encodedFrames(codec: .h264)
        let saturated = try MediaFrame(
            streamId: 7, codec: .h264, flags: .keyframe, ptsUs: UInt64.max, payload: frames.keyframe.payload
        )
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        guard case .enqueue(let sample, _, _) = try pipeline.process(frame: saturated) else {
            return XCTFail("Expected a keyframe with a large timestamp to enqueue")
        }
        let pts = CMSampleBufferGetPresentationTimeStamp(sample)
        XCTAssertEqual(pts.value, Int64.max)
        XCTAssertEqual(pts.timescale, 1_000_000)
        XCTAssertEqual(pipeline.stats.lastPtsUs, UInt64.max)
    }

    @MainActor
    func testMockStreamEmitsWirePacketsAndEndOfStreamOnStop() async throws {
        let player = MockVideoStreamPlayer(cameraId: "cam-garage", streamId: 7, width: 320, height: 192)
        let stream = try await player.start()
        var iterator = stream.makeAsyncIterator()
        let parameterPacket = await iterator.next()
        let keyframePacket = await iterator.next()
        let parameters = try MediaFrame.decode(XCTUnwrap(parameterPacket))
        let keyframe = try MediaFrame.decode(XCTUnwrap(keyframePacket))
        XCTAssertEqual(parameters.header.flags, .paramSet)
        XCTAssertEqual(keyframe.header.flags, .keyframe)
        XCTAssertEqual(keyframe.header.streamId, 7)

        await player.stop()
        var finalPacket: Data?
        while let packet = await iterator.next() { finalPacket = packet }
        let end = try XCTUnwrap(finalPacket)
        XCTAssertEqual(end.count, WatchWallBinaryProtocol.headerLength)
        XCTAssertEqual(try MediaFrame.decode(end).header.flags, .endOfStream)
    }

    @MainActor
    func testFiniteMockStreamEmitsThreeFramesAndTerminates() async throws {
        let player = MockVideoStreamPlayer(streamId: 7, width: 320, height: 192, maxFrames: 3)
        let stream = try await player.start()
        let timeout = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return false }
            await player.stop()
            return true
        }
        defer { timeout.cancel() }

        var frames: [MediaFrame] = []
        for await packet in stream {
            frames.append(try MediaFrame.decode(packet))
            guard frames.count <= 5 else {
                await player.stop()
                return XCTFail("Expected a finite sequence of five packets")
            }
        }
        timeout.cancel()
        let didTimeOut = await timeout.value
        XCTAssertFalse(didTimeOut)
        XCTAssertEqual(frames.map(\.header.flags), [.paramSet, .keyframe, [], [], .endOfStream])
        XCTAssertEqual(frames.map(\.header.ptsUs), [0, 0, 66_666, 133_333, 133_333])
        XCTAssertTrue(frames.allSatisfy { $0.header.streamId == 7 })
        XCTAssertEqual(frames.last?.payload, Data())
        let error = await player.lastError
        XCTAssertNil(error)
    }

    func testMockCatalogEncodesSyntheticImages() throws {
        let jpeg = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Porch", subtitle: "MOCK", width: 320, height: 180)
        let snapshot = try XCTUnwrap(CGImageSourceCreateWithData(jpeg as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(snapshot) as String?, UTType.jpeg.identifier)
        let image = try XCTUnwrap(CGImageSourceCreateImageAtIndex(snapshot, 0, nil))
        XCTAssertEqual(image.width, 320)
        XCTAssertEqual(image.height, 180)

        let captcha = MockCatalog.makeSyntheticCaptchaPNG()
        XCTAssertEqual(captcha.mimeType, "image/png")
        let png = try XCTUnwrap(Data(base64Encoded: captcha.base64))
        let source = try XCTUnwrap(CGImageSourceCreateWithData(png as CFData, nil))
        XCTAssertEqual(CGImageSourceGetType(source) as String?, UTType.png.identifier)
        XCTAssertNotNil(CGImageSourceCreateImageAtIndex(source, 0, nil))
    }

    func testMockCatalogEventsMatchTheirCameraRecordings() throws {
        let nowMs: UInt64 = 1_767_225_000_000
        let events = MockCatalog.makeSampleEvents(nowMs: nowMs)
        XCTAssertTrue((8...10).contains(events.count))
        XCTAssertEqual(Set(events.map(\.id)).count, events.count)
        XCTAssertEqual(Set(events.map(\.cameraId)), Set(MockCatalog.cameras.map(\.id)))
        XCTAssertEqual(Set(events.map(\.kind)), [.person, .motion, .pet, .vehicle, .ring, .sound, .batteryLow])
        XCTAssertEqual(MockCatalog.cameras.first { $0.id == "cam-porch-solar" }?.idleSleepTimeoutSecs, 30)
        for camera in MockCatalog.cameras {
            let recordings = MockCatalog.makeSampleRecordings(for: camera.id, nowMs: nowMs)
            XCTAssertTrue((3...4).contains(recordings.count))
            XCTAssertEqual(Set(recordings.map(\.recordingId)).count, recordings.count)
            for recording in recordings {
                XCTAssertEqual(recording.cameraId, camera.id)
                XCTAssertTrue((15_000...45_000).contains(recording.durationMs))
                XCTAssertEqual(recording.endTimeMs, recording.startTimeMs + recording.durationMs)
                XCTAssertLessThanOrEqual(recording.endTimeMs, nowMs)
                XCTAssertGreaterThan(try XCTUnwrap(recording.sizeBytes), 0)
            }
            for event in events where event.cameraId == camera.id {
                let recording = try XCTUnwrap(recordings.first { $0.recordingId == event.recordingId })
                XCTAssertEqual(event.kind, recording.triggerKind)
                XCTAssertEqual(event.occurredAtMs, recording.startTimeMs)
                XCTAssertEqual(event.thumbnailUrl, "/mock/thumbnails/\(event.id)")
                XCTAssertEqual(event.thumbnailUrl, recording.thumbnailUrl)
            }
        }
        XCTAssertTrue(MockCatalog.makeSampleRecordings(for: "cam-unknown", nowMs: nowMs).isEmpty)
    }

    @MainActor
    func testMockStreamOverflowTriggersDiscontinuityKeyframeRecovery() async throws {
        try await checkMockStreamOverflowRecovery(maxBufferedPackets: 2)
    }

    @MainActor
    func testMockStreamOneSlotOverflowRecoversAtomically() async throws {
        try await checkMockStreamOverflowRecovery(maxBufferedPackets: 1)
    }

    @MainActor
    private func checkMockStreamOverflowRecovery(maxBufferedPackets: Int) async throws {
        let player = MockVideoStreamPlayer(width: 320, height: 192, fps: 30, maxBufferedPackets: maxBufferedPackets)
        let stream = try await player.start()
        // Leave the startup packets unread so the queue overflows before consumption begins.
        try await Task.sleep(for: .milliseconds(250))

        let timeout = Task {
            do { try await Task.sleep(for: .seconds(3)) } catch { return }
            await player.stop()
        }
        defer { timeout.cancel() }

        let pipeline = VideoStreamPipeline()
        var resumedPTS: UInt64?
        for await packet in stream {
            let frame = try MediaFrame.decode(packet)
            if frame.header.flags.isDiscontinuity {
                XCTAssertEqual(frame.header.flags, [.paramSet, .keyframe, .discontinuity])
                XCTAssertGreaterThan(frame.header.ptsUs, 0)
            }

            guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: frame) else {
                XCTAssertFalse(frame.header.flags.isDiscontinuity, "A recovery packet must enqueue its own keyframe")
                continue
            }
            XCTAssertTrue(CMSampleBufferIsValid(sample))
            XCTAssertTrue(CMSampleBufferDataIsReady(sample))
            XCTAssertEqual(CMSampleBufferGetPresentationTimeStamp(sample).value, Int64(frame.header.ptsUs))
            XCTAssertEqual(dimensions, VideoDimensions(width: 320, height: 192))

            if frame.header.flags.isDiscontinuity {
                XCTAssertTrue(flushFirst)
                resumedPTS = frame.header.ptsUs
            } else if let resumedPTS, frame.header.flags.isEmpty {
                XCTAssertFalse(flushFirst)
                XCTAssertGreaterThan(frame.header.ptsUs, resumedPTS)
                await player.stop()
                return
            }
        }
        XCTFail("Expected a discontinuity, a recovery keyframe, and a subsequent delta sample")
    }

    private func checkKeyframeRecovery(
        reason: KeyframeRecoveryReason,
        expectedBackpressureDrops: UInt64,
        expectedRendererRecoveries: UInt64
    ) throws {
        let frames = try encodedFrames(codec: .h264)
        let pipeline = VideoStreamPipeline()
        _ = try pipeline.process(frame: frames.parameterSets)
        _ = try pipeline.process(frame: frames.keyframe)
        pipeline.requestKeyframeRecovery(reason: reason)

        XCTAssertEqual(pipeline.stats.droppedForBackpressure, expectedBackpressureDrops)
        XCTAssertEqual(pipeline.stats.rendererRecoveries, expectedRendererRecoveries)
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 0)
        guard case .droppedAwaitingKeyframe = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected a delta to be dropped while recovering")
        }
        XCTAssertEqual(pipeline.stats.droppedBeforeKeyframe, 1)
        guard case .enqueue(_, let flushFirst, _) = try pipeline.process(frame: frames.keyframe) else {
            return XCTFail("Expected the next keyframe to resume decoding")
        }
        XCTAssertTrue(flushFirst)
        guard case .enqueue(_, let flushAgain, _) = try pipeline.process(frame: frames.delta) else {
            return XCTFail("Expected delta frames following recovery to resume")
        }
        XCTAssertFalse(flushAgain)
    }

    private func checkWireRoundTrip(codec: MediaCodec) throws {
        let frames = try encodedFrames(codec: codec)
        let pipeline = VideoStreamPipeline()
        let expected = VideoDimensions(width: 320, height: 192)
        guard case .formatUpdated(let formatDimensions) = try pipeline.process(frame: frames.parameterSets) else {
            return XCTFail("Expected parameter sets to install the \(codec) format")
        }
        XCTAssertEqual(formatDimensions, expected)
        for frame in [frames.keyframe, frames.delta] {
            guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(frame: frame) else {
                return XCTFail("Expected a \(codec) sample buffer for flags \(frame.header.flags.rawValue)")
            }
            XCTAssertFalse(flushFirst)
            XCTAssertEqual(dimensions, expected)
            let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
            XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), expected)
            XCTAssertEqual(CMFormatDescriptionGetMediaSubType(description), codec == .h264 ? kCMVideoCodecType_H264 : kCMVideoCodecType_HEVC)
            let pts = CMSampleBufferGetPresentationTimeStamp(sample)
            XCTAssertEqual(pts.value, Int64(frame.header.ptsUs))
            XCTAssertEqual(pts.timescale, 1_000_000)
            XCTAssertFalse(CMSampleBufferGetDuration(sample).isValid)
            XCTAssertFalse(CMSampleBufferGetDecodeTimeStamp(sample).isValid)
            let attachments = CMSampleBufferGetSampleAttachmentsArray(sample, createIfNecessary: false) as? [[String: Any]]
            let values = try XCTUnwrap(attachments?.first)
            XCTAssertEqual(values[kCMSampleAttachmentKey_DisplayImmediately as String] as? Bool, true)
            XCTAssertEqual(values[kCMSampleAttachmentKey_NotSync as String] as? Bool ?? false, !frame.header.flags.isKeyframe)
        }
        XCTAssertEqual(pipeline.stats.codec, codec)
        XCTAssertEqual(pipeline.stats.dimensions, expected)
        XCTAssertEqual(pipeline.stats.framesDecoded, 2)
        XCTAssertEqual(pipeline.stats.keyframesDecoded, 1)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
        XCTAssertEqual(pipeline.stats.lastPtsUs, frames.delta.header.ptsUs)
    }

    private func checkSplitParameterSets(codec: MediaCodec) throws {
        let frames = try encodedFrames(codec: codec)
        let parameterUnits = AnnexBParser.split(frames.parameterSets.payload)
        let keyframeUnits = AnnexBParser.split(frames.keyframe.payload)
        let parameterGroups: [[Data]]
        let idrUnits: [Data]
        switch codec {
        case .h264:
            let sets = AnnexBParser.extractH264ParameterSets(from: parameterUnits)
            parameterGroups = [sets.sps, sets.pps]
            idrUnits = keyframeUnits.filter { AnnexBParser.h264NALType($0) == 5 }
        case .h265:
            let sets = AnnexBParser.extractH265ParameterSets(from: parameterUnits)
            parameterGroups = [sets.vps, sets.sps, sets.pps]
            idrUnits = keyframeUnits.filter { (19...20).contains(AnnexBParser.h265NALType($0) ?? .max) }
        case .aac:
            throw VideoDecoderError.unsupportedCodec
        }
        XCTAssertFalse(idrUnits.isEmpty)

        let expected = VideoDimensions(width: 320, height: 192)
        let pipeline = VideoStreamPipeline()
        for (index, units) in parameterGroups.enumerated() {
            XCTAssertFalse(units.isEmpty)
            let frame = try MediaFrame(
                streamId: 7, codec: codec, flags: .paramSet, ptsUs: frames.parameterSets.header.ptsUs,
                payload: annexBPayload(units)
            )
            let output = try pipeline.process(frame: MediaFrame.decode(frame.encode()))
            if index < parameterGroups.count - 1 {
                guard case .droppedAwaitingKeyframe = output else {
                    return XCTFail("Expected incomplete \(codec) parameter sets to wait for the remaining packets")
                }
                XCTAssertNil(pipeline.stats.dimensions)
                XCTAssertEqual(pipeline.stats.parameterSetUpdates, 0)
            } else {
                guard case .formatUpdated(let dimensions) = output else {
                    return XCTFail("Expected the final \(codec) parameter-set packet to establish the format")
                }
                XCTAssertEqual(dimensions, expected)
                XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
            }
        }

        let keyframe = try MediaFrame(
            streamId: 7, codec: codec, flags: .keyframe, ptsUs: frames.keyframe.header.ptsUs,
            payload: annexBPayload(idrUnits)
        )
        guard case .enqueue(let sample, let flushFirst, let dimensions) = try pipeline.process(
            frame: MediaFrame.decode(keyframe.encode())
        ) else {
            return XCTFail("Expected an IDR-only \(codec) keyframe to enqueue using the accumulated parameter sets")
        }
        XCTAssertFalse(flushFirst)
        XCTAssertTrue(CMSampleBufferIsValid(sample))
        XCTAssertTrue(CMSampleBufferDataIsReady(sample))
        XCTAssertEqual(dimensions, expected)
        let description = try XCTUnwrap(CMSampleBufferGetFormatDescription(sample))
        XCTAssertEqual(FormatDescriptionBuilder.dimensions(of: description), expected)
        XCTAssertEqual(pipeline.stats.parameterSetUpdates, 1)
    }

    private func annexBPayload(_ units: [Data]) -> Data {
        units.reduce(into: Data()) { payload, unit in
            payload.append(contentsOf: [0, 0, 0, 1])
            payload.append(unit)
        }
    }

    private func encodedFrames(codec: MediaCodec, width: Int32 = 320, height: Int32 = 192) throws -> Frames {
        let encoder = try SyntheticVideoEncoder(
            codec: codec, width: width, height: height, streamId: 7, cameraLabel: "cam-driveway"
        )
        let start = try encoder.encodeFrame(frameIndex: 0, ptsUs: 10_000)
        let next = try encoder.encodeFrame(frameIndex: 1, ptsUs: 76_667)
        let startFrames = try start.map(MediaFrame.decode)
        let nextFrames = try next.map(MediaFrame.decode)
        XCTAssertEqual(startFrames.map(\.header.flags), [.paramSet, .keyframe])
        XCTAssertEqual(nextFrames.map(\.header.flags), [[]])
        let parameterSets = try XCTUnwrap(startFrames.first)
        let keyframe = try XCTUnwrap(startFrames.last)
        let delta = try XCTUnwrap(nextFrames.first)
        for (packet, frame) in zip(start + next, startFrames + nextFrames) {
            XCTAssertEqual(packet.count, WatchWallBinaryProtocol.headerLength + frame.payload.count)
            XCTAssertEqual(try frame.encode(), packet)
            XCTAssertEqual(frame.header.streamId, 7)
            XCTAssertEqual(frame.header.codec, codec)
        }
        return Frames(parameterSets: parameterSets, keyframe: keyframe, delta: delta)
    }
}
