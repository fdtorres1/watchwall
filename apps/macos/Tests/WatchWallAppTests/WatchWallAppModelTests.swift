import AppKit
import Foundation
import os
import WatchWallClient
import WatchWallProtocol
import WatchWallVideo
import XCTest
@testable import WatchWallAppCore

@MainActor
final class WatchWallAppModelTests: XCTestCase {
    private let first = StreamSubscriptionInstance(streamId: 7, sequence: 1)
    private let replacement = StreamSubscriptionInstance(streamId: 7, sequence: 2)

    func testReplacementStartupFramesSurviveIgnoredAndUnsolicitedStaleStreamUnsubscribedOnReusedStreamId() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        try await hub.activateCameraA()
        let requestId = try await hub.select("cam-b")
        let unsubscribeId = try await hub.requestId(for: .unsubscribeStream(cameraId: "cam-a", streamId: 7))
        let frames = try StartupFrames()

        hub.buffer(frames.all, for: replacement)
        let staleUnsubscribe = WsServerMessage.streamUnsubscribed(cameraId: "cam-a", streamId: 7)
        hub.deliverControl(staleUnsubscribe, requestId: unsubscribeId, subscription: first)
        hub.deliverControl(staleUnsubscribe, subscription: first)
        hub.deliverControl(subscribed("cam-b"), requestId: requestId, subscription: replacement)

        assertReplacementDecoded(in: hub.model)
    }

    func testReplacementStartupFramesSurviveStaleStreamEndedOnReusedStreamId() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        try await hub.activateCameraA()
        let requestId = try await hub.select("cam-b")
        let frames = try StartupFrames()

        hub.buffer(frames.all, for: replacement)
        hub.model.handle(.streamEnded(streamId: 7, subscription: first), manager: hub.manualEventManager)
        hub.deliverControl(subscribed("cam-b"), requestId: requestId, subscription: replacement)

        assertReplacementDecoded(in: hub.model)
    }

    func testRapidSwitchStaleStreamSubscribedDoesNotEraseReplacementBufferOnReusedStreamId() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let firstRequestId = try await hub.select("cam-a")
        let replacementRequestId = try await hub.select("cam-b")
        let staleFrames = try StartupFrames(width: 640)
        let replacementFrames = try StartupFrames()

        hub.buffer(staleFrames.all, for: first)
        hub.buffer(replacementFrames.all, for: replacement)
        hub.deliverControl(subscribed("cam-a"), requestId: firstRequestId, subscription: first)
        hub.deliverControl(subscribed("cam-b"), requestId: replacementRequestId, subscription: replacement)

        assertReplacementDecoded(in: hub.model)
        XCTAssertEqual(hub.model.decoderStats.dimensions, VideoDimensions(width: 320, height: 192))
    }

    func testRapidABAStreamSwitchDoesNotSendStaleUnsubscribeForSelectedCamera() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let firstRequestId = try await hub.select("cam-a")
        let secondRequestId = try await hub.select("cam-b")
        hub.model.selectCamera("cam-a")
        let finalRequestId = try await waitFor {
            hub.socket.sent.last {
                $0.message == .subscribeStream(cameraId: "cam-a") && $0.requestId != firstRequestId
            }?.requestId
        }
        let frames = try StartupFrames()

        try hub.socket.push(subscribed("cam-a"), requestId: firstRequestId)
        try hub.socket.push(subscribed("cam-b", streamId: 8), requestId: secondRequestId)
        // Wait for B's cleanup before confirming the second A subscription so it cannot mask an erroneous A cleanup.
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: "cam-b", streamId: 8))
        try hub.socket.push(subscribed("cam-a"), requestId: finalRequestId)
        try hub.socket.push(frames.all)
        try await waitFor {
            hub.model.activeStream?.cameraId == "cam-a" && hub.model.decoderStats.keyframesDecoded >= 1 ? true : nil
        }

        let cameraAUnsubscribes = hub.socket.sent.filter {
            if case .unsubscribeStream(cameraId: "cam-a", streamId: _) = $0.message { return true }
            return false
        }
        XCTAssertTrue(cameraAUnsubscribes.isEmpty)
    }

    func testRapidABACSwitchWithSuspendedSendReleasesDeferredCameraASubscription() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let firstRequestId = try await hub.select("cam-a")

        hub.socket.suspendNextSend(of: .subscribeStream(cameraId: "cam-b"))
        defer { hub.socket.resumeSuspendedSend() }
        let secondRequestId = try await hub.select("cam-b")
        try await waitFor { hub.socket.isSendSuspended ? true : nil }

        hub.model.selectCamera("cam-a")
        try hub.socket.push(subscribed("cam-a"), requestId: firstRequestId)
        // The camera update follows the stale confirmation on the same control stream.
        let updatedCamera = CameraInfo(
            id: "cam-c", name: "Camera C", powerMode: .wired, preferredProfile: .rtsp, stream: StreamTelemetry(state: .idle)
        )
        try hub.socket.push(.cameraUpdated(camera: updatedCamera))
        try await waitFor { hub.model.cameras.contains(updatedCamera) ? true : nil }

        let unsubscribeA = WsClientMessage.unsubscribeStream(cameraId: "cam-a", streamId: 7)
        XCTAssertFalse(hub.socket.sent.contains { $0.message == unsubscribeA })
        XCTAssertNil(hub.model.activeStream)

        hub.model.selectCamera("cam-c")
        hub.socket.resumeSuspendedSend()
        let finalRequestId = try await hub.requestId(for: .subscribeStream(cameraId: "cam-c"))
        let sent = hub.socket.sent
        let unsubscribeIndex = try XCTUnwrap(
            sent.firstIndex { $0.message == unsubscribeA }, "Camera A still held its subscription when camera C subscribed"
        )
        let subscribeIndex = try XCTUnwrap(sent.firstIndex {
            $0.message == .subscribeStream(cameraId: "cam-c") && $0.requestId == finalRequestId
        })
        XCTAssertLessThan(unsubscribeIndex, subscribeIndex)
        XCTAssertEqual(sent.filter { $0.message == .subscribeStream(cameraId: "cam-a") }.count, 1)

        let frames = try StartupFrames(streamId: 9)
        try hub.socket.push(subscribed("cam-c", streamId: 9), requestId: finalRequestId)
        try hub.socket.push(frames.all)
        try await waitFor { hub.model.decoderStats.keyframesDecoded >= 1 ? true : nil }

        try hub.socket.push(subscribed("cam-b", streamId: 8), requestId: secondRequestId)
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: "cam-b", streamId: 8))
        XCTAssertEqual(hub.model.activeStream?.cameraId, "cam-c")
        XCTAssertEqual(hub.model.activeStream?.streamId, 9)
        XCTAssertGreaterThanOrEqual(hub.model.decoderStats.keyframesDecoded, 1)
    }

    func testQueuedStaleCleanupRetainsDeferredUnsubscribeWhenCameraIsReselectedThenLeft() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let subscribeA = WsClientMessage.subscribeStream(cameraId: "cam-a")
        let firstRequestId = try await hub.select("cam-a")

        hub.socket.suspendNextSend(of: .subscribeStream(cameraId: "cam-b"))
        defer { hub.socket.resumeSuspendedSend() }
        _ = try await hub.select("cam-b")
        try await waitFor { hub.socket.isSendSuspended ? true : nil }

        try hub.socket.push(subscribed("cam-a"), requestId: firstRequestId)
        // The camera update follows the stale confirmation on the same control stream.
        let updatedCamera = CameraInfo(
            id: "cam-c", name: "Camera C", powerMode: .wired, preferredProfile: .rtsp, stream: StreamTelemetry(state: .idle)
        )
        try hub.socket.push(.cameraUpdated(camera: updatedCamera))
        try await waitFor { hub.model.cameras.contains(updatedCamera) ? true : nil }
        XCTAssertEqual(hub.model.selectedCameraId, "cam-b")
        XCTAssertNil(hub.model.deferredUnsubscribesByCameraId["cam-a"])

        let mediaGate = AsyncStream<Void>.makeStream()
        defer { mediaGate.continuation.finish() }
        let makeFrames = hub.model.makeLiveMediaFrameStream
        var replacementOpening = false
        hub.model.makeLiveMediaFrameStream = { manager in
            replacementOpening = true
            var gate = mediaGate.stream.makeAsyncIterator()
            _ = await gate.next()
            return await makeFrames(manager)
        }
        hub.model.selectCamera("cam-a")
        hub.socket.resumeSuspendedSend()
        try await waitFor { replacementOpening ? true : nil }
        // A's replacement reaches this gate only after the queued stale cleanup has run.
        XCTAssertEqual(hub.model.deferredUnsubscribesByCameraId["cam-a"], [first])

        hub.model.makeLiveMediaFrameStream = makeFrames
        hub.model.selectCamera("cam-c")
        mediaGate.continuation.finish()
        let subscribeC = WsClientMessage.subscribeStream(cameraId: "cam-c")
        let finalRequestId = try await hub.requestId(for: subscribeC)
        let sent = hub.socket.sent
        let unsubscribeA = WsClientMessage.unsubscribeStream(cameraId: "cam-a", streamId: 7)
        let unsubscribeIndex = try XCTUnwrap(
            sent.firstIndex { $0.message == unsubscribeA }, "Camera A still held its subscription when camera C subscribed"
        )
        let subscribeIndex = try XCTUnwrap(sent.firstIndex { $0.message == subscribeC && $0.requestId == finalRequestId })
        XCTAssertLessThan(unsubscribeIndex, subscribeIndex)
        XCTAssertEqual(sent.filter { $0.message == subscribeA }.count, 1)

        let frames = try StartupFrames(streamId: 9)
        try hub.socket.push(subscribed("cam-c", streamId: 9), requestId: finalRequestId)
        try hub.socket.push(frames.all)
        try await waitFor { hub.model.decoderStats.keyframesDecoded > 0 ? true : nil }
        XCTAssertEqual(hub.model.activeStream?.cameraId, "cam-c")
        XCTAssertEqual(hub.model.activeStream?.streamId, 9)
        XCTAssertEqual(hub.model.decoderStats.dimensions, VideoDimensions(width: 320, height: 192))
    }

    func testReplacementSubscribeErrorReleasesDeferredSubscription() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let firstRequestId = try await hub.select("cam-a")
        _ = try await hub.select("cam-b")
        hub.model.selectCamera("cam-a")
        let replacementRequestId = try await waitFor {
            hub.socket.sent.last {
                $0.message == .subscribeStream(cameraId: "cam-a") && $0.requestId != firstRequestId
            }?.requestId
        }

        let failure = ApiError(code: .cameraOffline, message: "Camera A is offline")
        try hub.socket.push(subscribed("cam-a"), requestId: firstRequestId)
        try hub.socket.push(.error(error: failure), requestId: replacementRequestId)
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: "cam-a", streamId: 7))

        XCTAssertEqual(hub.model.selectedCameraId, "cam-a")
        XCTAssertNil(hub.model.activeStream)
        XCTAssertEqual(hub.model.statusBanner, failure.message)
    }

    func testEarlyBufferRetainsSPSAcrossOverflowAndPartialPPSUpdateInAppModel() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        let requestId = try await hub.select("cam-a")
        let frames = try StartupFrames()
        let original = try MediaFrame(
            streamId: 7, codec: .h264, flags: [.paramSet, .keyframe], ptsUs: frames.idr.header.ptsUs,
            payload: frames.sps.payload + frames.pps.payload + frames.idr.payload
        )
        let ppsUpdate = try MediaFrame(
            streamId: 7, codec: .h264, flags: .paramSet, ptsUs: 40_000, payload: frames.pps.payload
        )
        let recovered = try MediaFrame(
            streamId: 7, codec: .h264, flags: [.paramSet, .keyframe], ptsUs: frames.nextIDR.header.ptsUs,
            payload: ppsUpdate.payload + frames.nextIDR.payload
        )

        // The only SPS arrives in the eighth queued frame. Recovery must retain it after dropping that frame.
        hub.buffer(Array(repeating: frames.pps, count: 7) + [original, ppsUpdate, recovered], for: first)
        hub.deliverControl(subscribed("cam-a"), requestId: requestId, subscription: first)

        XCTAssertEqual(hub.model.activeStream?.subscription, first)
        XCTAssertEqual(hub.model.decoderStats.keyframesDecoded, 1)
        XCTAssertEqual(hub.model.decoderStats.lastPtsUs, recovered.header.ptsUs)
    }

    func testEndToEndLiveSwitchReusingStreamIdDecodesReplacementCamera() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        try await hub.activateCameraA()
        let firstFrames = try StartupFrames(width: 640)
        try hub.socket.push(firstFrames.all)
        try await waitFor { hub.model.decoderStats.keyframesDecoded > 0 ? true : nil }
        XCTAssertEqual(hub.model.decoderStats.dimensions, VideoDimensions(width: 640, height: 192))

        let requestId = try await hub.select("cam-b")
        let unsubscribeId = try await hub.requestId(for: .unsubscribeStream(cameraId: "cam-a", streamId: 7))
        let replacementFrames = try StartupFrames()
        try hub.socket.push(subscribed("cam-b"), requestId: requestId)
        try hub.socket.push(replacementFrames.all)
        try hub.socket.push(.streamUnsubscribed(cameraId: "cam-a", streamId: 7), requestId: unsubscribeId)
        try await waitFor {
            hub.model.activeStream?.cameraId == "cam-b" && hub.model.decoderStats.keyframesDecoded > 0 ? true : nil
        }

        XCTAssertEqual(hub.model.activeStream?.cameraId, "cam-b")
        XCTAssertEqual(hub.model.activeStream?.streamId, 7)
        XCTAssertEqual(hub.model.activeStream?.subscription, replacement)
        XCTAssertGreaterThanOrEqual(hub.model.decoderStats.keyframesDecoded, 1)
        XCTAssertEqual(hub.model.decoderStats.dimensions, VideoDimensions(width: 320, height: 192))
    }

    func testDelayedUnsolicitedStreamUnsubscribedForPreviousCameraDoesNotInterruptReplacementOverWire() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }
        try await hub.activateCameraA()
        let requestId = try await hub.select("cam-b")
        let frames = try StartupFrames()

        try hub.socket.push(subscribed("cam-b"), requestId: requestId)
        try hub.socket.push(frames.all)
        try hub.socket.push(.streamUnsubscribed(cameraId: "cam-a", streamId: 7))
        try hub.socket.push([frames.nextIDR])
        try await waitFor { hub.model.decoderStats.lastPtsUs == frames.nextIDR.header.ptsUs ? true : nil }

        XCTAssertEqual(hub.model.activeStream?.cameraId, "cam-b")
        XCTAssertEqual(hub.model.activeStream?.streamId, 7)
        XCTAssertGreaterThanOrEqual(hub.model.decoderStats.keyframesDecoded, 2)
    }

    func testActiveStreamStateRefreshesFromTelemetryAndCameraUpdates() async throws {
        let hub = try await LiveHub()
        defer { hub.model.disconnect() }

        let requestId = try await hub.select("cam-a")
        try hub.socket.push(
            .streamSubscribed(cameraId: "cam-a", streamId: 7, profile: .p2p, state: .waking),
            requestId: requestId
        )
        let waking = try await waitFor { hub.model.activeStream }
        XCTAssertEqual(waking.state, .waking)
        var cameraA = try XCTUnwrap(hub.model.cameras.first { $0.id == "cam-a" })
        XCTAssertEqual(hub.model.streamState(for: cameraA), .waking)

        try hub.socket.push(.streamTelemetryUpdated(cameraId: "cam-a", telemetry: StreamTelemetry(state: .live, streamId: 7)))
        try await waitFor { hub.model.activeStream?.state == .live ? true : nil }
        cameraA = try XCTUnwrap(hub.model.cameras.first { $0.id == "cam-a" })
        XCTAssertEqual(hub.model.streamState(for: cameraA), .live)
        XCTAssertEqual(cameraA.stream.state, .live)

        // Mismatched streamId updates the camera record without overwriting the confirmed active stream's state.
        try hub.socket.push(.streamTelemetryUpdated(cameraId: "cam-a", telemetry: StreamTelemetry(state: .offline, streamId: 99)))
        try await waitFor { hub.model.cameras.first { $0.id == "cam-a" }?.stream.state == .offline ? true : nil }
        XCTAssertEqual(hub.model.activeStream?.state, .live)

        let updatedCameraA = CameraInfo(
            id: "cam-a",
            name: "cam-a",
            powerMode: .wired,
            preferredProfile: .rtsp,
            stream: StreamTelemetry(state: .reconnecting, streamId: 7)
        )
        try hub.socket.push(.cameraUpdated(camera: updatedCameraA))
        try await waitFor { hub.model.activeStream?.state == .reconnecting ? true : nil }
        cameraA = try XCTUnwrap(hub.model.cameras.first { $0.id == "cam-a" })
        XCTAssertEqual(hub.model.streamState(for: cameraA), .reconnecting)

        try hub.socket.push(.streamTelemetryUpdated(cameraId: "cam-a", telemetry: StreamTelemetry(state: .offline, streamId: nil)))
        try await waitFor { hub.model.activeStream?.state == .offline ? true : nil }
        cameraA = try XCTUnwrap(hub.model.cameras.first { $0.id == "cam-a" })
        XCTAssertEqual(hub.model.streamState(for: cameraA), .offline)
    }

    func testLiveWallSubscribesVisibleWiredCamerasAndFetchesSleepingBatterySnapshot() async throws {
        let battery = try XCTUnwrap(MockCatalog.cameras.first { $0.powerMode == .batterySolar })
        let snapshotPath = "/api/v1/cameras/\(battery.id)/snapshot"
        let image = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Test battery tile")
        let cameras = [wallTestCamera("cam-disabled", enabled: false)] + MockCatalog.cameras
        let hub = try await WallTestHub(cameras: cameras, handler: { request, _ in
            request.url?.path == snapshotPath ? .jpeg(image) : nil
        })
        defer { hub.close() }

        let wired = cameras.filter { $0.enabled && $0.powerMode == .wired }
        XCTAssertEqual(hub.model.wallPageIndex, 0)
        XCTAssertEqual(hub.model.visibleWallCameras.map(\.id), MockCatalog.cameras.map(\.id))
        for camera in wired {
            _ = try await hub.requestId(for: .subscribeStream(cameraId: camera.id, profile: .rtsp))
        }
        let slot = hub.model.slot(for: battery.id)
        let snapshot = try await waitFor { slot.cachedSnapshotData }
        XCTAssertEqual(snapshot, image)
        XCTAssertEqual(slot.cachedSnapshotCapturedAtMs, battery.lastSnapshotAtMs)
        XCTAssertFalse(slot.isBatteryAwake)
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == snapshotPath }.map(\.httpMethod), ["GET"])
        let eventSubscriptions = hub.socket.sent.map(\.message).filter {
            if case .subscribeEvents = $0 { return true }
            return false
        }
        XCTAssertEqual(eventSubscriptions, [.subscribeEvents(cameraIds: [])])
        XCTAssertEqual(hub.socket.subscribedCameraIds.sorted(), wired.map(\.id).sorted())
    }

    func testInterleavedBinaryFramesDecodeIntoThreeIndependentSlots() async throws {
        let cameras = Array(MockCatalog.cameras.prefix(3))
        let hub = try await WallTestHub(cameras: cameras)
        defer { hub.close() }

        // All requests must be on the wire before any acknowledgement.
        for camera in cameras {
            _ = try await hub.requestId(for: .subscribeStream(cameraId: camera.id, profile: .rtsp))
        }
        let streams: [UInt32] = [41, 42, 43]
        let widths: [Int32] = [256, 320, 384]
        let intervals: [UInt64] = [40_000, 50_000, 80_000]
        var encoders: [SyntheticVideoEncoder] = []
        for (index, camera) in cameras.enumerated() {
            try await hub.activate(camera, streamId: streams[index])
            encoders.append(try SyntheticVideoEncoder(width: widths[index], height: 192, streamId: streams[index]))
        }
        for frameIndex in UInt64(0)...2 {
            for (index, encoder) in encoders.enumerated() where frameIndex < 2 || index == 2 {
                let bytes = try encoder.encodeFrame(
                    frameIndex: frameIndex, ptsUs: frameIndex * intervals[index], forceKeyframe: true
                )
                try hub.socket.push(bytes.map(MediaFrame.decode))
            }
        }

        let slots = cameras.map { hub.model.slot(for: $0.id) }
        try await waitFor { slots.map { $0.decoderStats.framesDecoded } == [2, 2, 3] ? true : nil }
        XCTAssertEqual(Set(slots.map { ObjectIdentifier($0.videoController) }).count, 3)
        for (index, slot) in slots.enumerated() {
            XCTAssertEqual(slot.activeStream?.streamId, streams[index])
            XCTAssertEqual(slot.decoderStats.dimensions?.width, widths[index])
            let fps = try XCTUnwrap(slot.decoderStats.measuredFps)
            XCTAssertEqual(fps, 1_000_000 / Double(intervals[index]), accuracy: 0.001)
        }
    }

    func testFocusNavigationAndWallPaginationReplaceOnlyHiddenWiredStreams() async throws {
        let cameras = MockCatalog.cameras + [wallTestCamera("cam-page-two")]
        let hub = try await WallTestHub(cameras: cameras)
        defer { hub.close() }
        for (index, camera) in cameras.prefix(3).enumerated() {
            try await hub.activate(camera, streamId: UInt32(index + 1))
        }
        XCTAssertEqual(hub.model.wallPageCount, 2)
        XCTAssertEqual(hub.model.visibleWallCameras.map(\.id), cameras.prefix(4).map(\.id))

        hub.model.enterSingleFocus(cameras[0].id)
        XCTAssertEqual(hub.model.wallLayout, .singleFocus(cameras[0].id))
        hub.model.focusNextCamera()
        XCTAssertEqual(hub.model.focusedCameraId, cameras[1].id)
        hub.model.focusPreviousCamera()
        XCTAssertEqual(hub.model.focusedCameraId, cameras[0].id)
        hub.model.toggleSingleFocus(cameras[0].id)
        XCTAssertEqual(hub.model.wallLayout, .grid2x2)
        hub.model.toggleSingleFocus(cameras[1].id)
        XCTAssertEqual(hub.model.focusedCameraId, cameras[1].id)
        hub.model.exitSingleFocus()
        XCTAssertEqual(hub.model.wallLayout, .grid2x2)
        XCTAssertEqual(hub.socket.streamMessages.count, 3)

        hub.model.enterSingleFocus(cameras[2].id)
        hub.model.setWallPage(1)
        XCTAssertEqual(hub.model.wallPageIndex, 1)
        XCTAssertEqual(hub.model.wallLayout, .grid2x2)
        XCTAssertEqual(hub.model.visibleWallCameras.map(\.id), [cameras[4].id])
        for (index, camera) in cameras.prefix(3).enumerated() {
            _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: UInt32(index + 1)))
            XCTAssertNil(hub.model.slot(for: camera.id).activeStream)
        }
        try await hub.activate(cameras[4], streamId: 5)
        XCTAssertEqual(hub.socket.subscribedCameraIds.sorted(), cameras.filter { $0.powerMode == .wired }.map(\.id).sorted())
    }

    func testMockWallStreamsH264AndH265WhileBatteryTileSleeps() async throws {
        let model = makeWallTestModel()
        model.startMockWall()
        defer { model.stopMockWall() }
        XCTAssertEqual(model.visibleWallCameras.count, 4)
        let wired = model.cameras.filter { $0.powerMode == .wired }
        try await waitFor {
            wired.allSatisfy { model.slot(for: $0.id).decoderStats.measuredFps != nil } ? true : nil
        }
        let slots = wired.map { model.slot(for: $0.id) }
        XCTAssertEqual(Set(slots.compactMap { $0.decoderStats.codec }), [.h264, .h265])
        XCTAssertTrue(slots.allSatisfy { $0.isMockStreaming && $0.decoderStats.framesDecoded >= 2 })
        let battery = model.slot(for: "cam-porch-solar")
        let snapshot = try XCTUnwrap(battery.cachedSnapshotData)
        XCTAssertEqual(snapshot.prefix(3), Data([0xFF, 0xD8, 0xFF]))
        XCTAssertNotNil(NSImage(data: snapshot))
        XCTAssertFalse(battery.isBatteryAwake)
        XCTAssertFalse(battery.isMockStreaming)

        model.stopMockWall()
        XCTAssertFalse(model.isMockStreaming)
        XCTAssertTrue(slots.allSatisfy { $0.decoderStats.framesDecoded == 0 })
    }

    private func assertReplacementDecoded(in model: WatchWallAppModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.activeStream?.subscription, replacement, file: file, line: line)
        XCTAssertEqual(model.decoderStats.framesDecoded, 1, file: file, line: line)
        XCTAssertEqual(model.decoderStats.keyframesDecoded, 1, file: file, line: line)
    }
}

struct StartupFrames {
    let sps: MediaFrame
    let pps: MediaFrame
    let idr: MediaFrame
    let nextIDR: MediaFrame

    var all: [MediaFrame] { [sps, pps, idr] }

    init(width: Int32 = 320, streamId: UInt32 = 7) throws {
        let encoder = try SyntheticVideoEncoder(width: width, height: 192, streamId: streamId)
        let frames = try encoder.encodeFrame(frameIndex: 0, ptsUs: 0, forceKeyframe: true).map(MediaFrame.decode)
        let parameterSets = try XCTUnwrap(frames.first { $0.header.flags.isParamSet })
        idr = try XCTUnwrap(frames.first { $0.header.flags.isKeyframe })
        XCTAssertTrue(AnnexBParser.containsKeyframeNAL(AnnexBParser.split(idr.payload), codec: .h264))

        let sets = AnnexBParser.extractH264ParameterSets(from: AnnexBParser.split(parameterSets.payload))
        XCTAssertFalse(sets.sps.isEmpty)
        XCTAssertFalse(sets.pps.isEmpty)
        sps = try Self.parameterFrame(sets.sps, streamId: streamId)
        pps = try Self.parameterFrame(sets.pps, streamId: streamId)

        let nextFrames = try encoder.encodeFrame(frameIndex: 1, ptsUs: 67_000, forceKeyframe: true).map(MediaFrame.decode)
        nextIDR = try XCTUnwrap(nextFrames.first { $0.header.flags.isKeyframe })
    }

    private static func parameterFrame(_ units: [Data], streamId: UInt32) throws -> MediaFrame {
        var payload = Data()
        for unit in units {
            payload.append(contentsOf: [0, 0, 0, 1])
            payload.append(unit)
        }
        return try MediaFrame(streamId: streamId, codec: .h264, flags: .paramSet, ptsUs: 0, payload: payload)
    }
}

@MainActor
private struct LiveHub {
    let model: WatchWallAppModel
    let socket = FakeHubSocket()
    // Directly injected events can schedule stale cleanup without adding traffic to the live test socket.
    let manualEventManager = HubConnectionManager(tokenStore: InMemoryTokenStore(), transport: FakeHubSocket())

    init() async throws {
        let settings = HubEndpointSettingsStore(suiteName: "WatchWallAppTests.\(UUID())")
        defer { settings.clear() }
        let socket = self.socket
        model = WatchWallAppModel(
            tokenStore: InMemoryTokenStore(), settingsStore: settings,
            preferencesStore: WallPreferencesStore(suiteName: "WatchWallAppTests.\(UUID())"),
            autoStartWallOnConnect: false, exclusiveSingleSelection: true
        ) { _ in socket }
        model.hubURLInput = HubEndpoint.localhostDefault.displayString
        XCTAssertTrue(model.connect())
        do {
            let cameraIds = ["cam-a", "cam-b", "cam-c"]
            let cameras = cameraIds.map {
                CameraInfo(id: $0, name: $0, powerMode: .wired, preferredProfile: .rtsp, stream: StreamTelemetry(state: .idle))
            }
            try socket.push(.hello(hubVersion: "test", protocolVersion: WatchWallProtocol.version, cameras: cameras, auth: .unconfigured))
            try await waitFor { model.cameras.map(\.id) == cameraIds ? true : nil }
        } catch {
            model.disconnect()
            throw error
        }
    }

    func select(_ cameraId: CameraId) async throws -> String {
        model.selectCamera(cameraId)
        return try await requestId(for: .subscribeStream(cameraId: cameraId))
    }

    func requestId(for message: WsClientMessage) async throws -> String {
        try await waitFor { socket.sent.first { $0.message == message }?.requestId }
    }

    func activateCameraA() async throws {
        let requestId = try await select("cam-a")
        try socket.push(subscribed("cam-a"), requestId: requestId)
        let active = try await waitFor { model.activeStream }
        XCTAssertEqual(active.subscription, StreamSubscriptionInstance(streamId: 7, sequence: 1))
    }

    func buffer(_ frames: [MediaFrame], for subscription: StreamSubscriptionInstance) {
        for frame in frames {
            model.renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        }
    }

    func deliverControl(_ message: WsServerMessage, requestId: String? = nil, subscription: StreamSubscriptionInstance) {
        model.handle(
            .serverEnvelope(WsServerEnvelope(requestId: requestId, message: message), subscription: subscription),
            manager: manualEventManager
        )
    }
}

private func subscribed(_ cameraId: CameraId, streamId: UInt32 = 7) -> WsServerMessage {
    .streamSubscribed(cameraId: cameraId, streamId: streamId, profile: .rtsp, state: .live)
}

@MainActor
@discardableResult
func waitFor<Value>(
    file: StaticString = #filePath, line: UInt = #line, _ value: () -> Value?
) async throws -> Value {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if let result = value() { return result }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try XCTUnwrap(value(), "Timed out waiting for the app or fake hub", file: file, line: line)
}

final class FakeHubSocket: WebSocketTransport, WebSocketSessionTask {
    private struct SendSuspension {
        let message: WsClientMessage
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let inbound = AsyncStream.makeStream(of: URLSessionWebSocketTask.Message.self)
    private let sentEnvelopes = OSAllocatedUnfairLock<[WsClientEnvelope]>(initialState: [])
    private let sendSuspension = OSAllocatedUnfairLock<SendSuspension?>(initialState: nil)
    private let closed = OSAllocatedUnfairLock(initialState: false)

    var sent: [WsClientEnvelope] { sentEnvelopes.withLock { $0 } }
    var isClosed: Bool { closed.withLock { $0 } }
    var streamMessages: [WsClientMessage] {
        sent.map(\.message).filter {
            switch $0 {
            case .subscribeStream, .unsubscribeStream: true
            default: false
            }
        }
    }
    var subscribedCameraIds: [CameraId] {
        streamMessages.compactMap {
            guard case let .subscribeStream(cameraId, _, _) = $0 else { return nil }
            return cameraId
        }
    }
    var isSendSuspended: Bool { sendSuspension.withLock { $0?.continuation != nil } }

    func suspendNextSend(of message: WsClientMessage) {
        sendSuspension.withLock { suspension in
            precondition(suspension == nil)
            suspension = SendSuspension(message: message)
        }
    }

    func resumeSuspendedSend() {
        let continuation = sendSuspension.withLock { suspension in
            let continuation = suspension?.continuation
            suspension = nil
            return continuation
        }
        continuation?.resume()
    }

    func makeTask(for request: URLRequest) -> any WebSocketSessionTask { self }
    func resume() {}
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        closed.withLock { $0 = true }
        inbound.continuation.finish()
        resumeSuspendedSend()
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        var iterator = inbound.stream.makeAsyncIterator()
        guard let message = await iterator.next() else { throw URLError(.cancelled) }
        return message
    }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        guard case let .string(text) = message else { throw URLError(.cannotDecodeContentData) }
        let envelope = try WatchWallJSON.makeDecoder().decode(WsClientEnvelope.self, from: Data(text.utf8))
        sentEnvelopes.withLock { $0.append(envelope) }
        await withCheckedContinuation { continuation in
            let shouldSuspend = sendSuspension.withLock { suspension in
                guard suspension?.message == envelope.message, suspension?.continuation == nil else { return false }
                suspension?.continuation = continuation
                return true
            }
            if !shouldSuspend { continuation.resume() }
        }
    }

    func push(_ message: WsServerMessage, requestId: String? = nil) throws {
        let envelope = WsServerEnvelope(requestId: requestId, message: message)
        let data = try WatchWallJSON.makeEncoder().encode(envelope)
        inbound.continuation.yield(.string(String(decoding: data, as: UTF8.self)))
    }

    func push(_ frames: [MediaFrame]) throws {
        for frame in frames {
            inbound.continuation.yield(.data(try frame.encode()))
        }
    }
}

func wallTestCamera(_ id: CameraId, enabled: Bool = true) -> CameraInfo {
    CameraInfo(
        id: id, name: id, powerMode: .wired, capabilities: [.rtsp, .p2p, .ptz, .sdPlayback],
        preferredProfile: .rtsp, stream: StreamTelemetry(state: .idle), enabled: enabled
    )
}

@MainActor
func makeWallTestModel() -> WatchWallAppModel {
    let suite = "WatchWallAppTests.\(UUID())"
    return WatchWallAppModel(
        tokenStore: InMemoryTokenStore(),
        settingsStore: HubEndpointSettingsStore(suiteName: suite),
        preferencesStore: WallPreferencesStore(suiteName: suite)
    )
}

@MainActor
struct WallTestHub {
    let model: WatchWallAppModel
    let socket: FakeHubSocket
    let rest: WallRESTStub
    private let host: String
    private let settings: HubEndpointSettingsStore
    private let preferences: WallPreferencesStore

    init(
        cameras: [CameraInfo],
        auth: AuthState = .unconfigured,
        autoStartWallOnConnect: Bool = true,
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        configureModel: (WatchWallAppModel) -> Void = { _ in },
        handler: @escaping WallRESTStub.Handler = { _, _ in nil }
    ) async throws {
        let id = UUID().uuidString.lowercased()
        host = "\(id).example.com"
        settings = HubEndpointSettingsStore(suiteName: "WatchWallAppTests.\(id)")
        preferences = WallPreferencesStore(suiteName: "WatchWallAppTests.\(id)")
        rest = WallRESTStub(handler: handler)
        let socket = FakeHubSocket()
        self.socket = socket
        model = WatchWallAppModel(
            tokenStore: InMemoryTokenStore(), settingsStore: settings, preferencesStore: preferences,
            autoStartWallOnConnect: autoStartWallOnConnect, sleep: sleep
        ) { _ in socket }
        WallStubURLProtocol.register(rest, host: host)
        model.restClientFactory = { endpoint, tokens, allowInsecure in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [WallStubURLProtocol.self]
            return HubRESTClient(
                endpoint: endpoint, tokenStore: tokens, configuration: configuration,
                allowInsecureRemoteTransport: allowInsecure
            )
        }
        model.hubURLInput = "https://\(host)"
        configureModel(model)
        do {
            XCTAssertTrue(model.connect())
            try socket.push(.hello(hubVersion: "test", protocolVersion: WatchWallProtocol.version, cameras: cameras, auth: auth))
            _ = try await requestId(for: .subscribeEvents(cameraIds: []))
        } catch {
            close()
            throw error
        }
    }

    func requestId(for message: WsClientMessage, after index: Int = 0) async throws -> String {
        try await waitFor { socket.sent.dropFirst(index).first { $0.message == message }?.requestId }
    }

    func activate(
        _ camera: CameraInfo, streamId: UInt32, profile: StreamProfile? = nil,
        idleTimeoutSecs: UInt32? = nil, after index: Int = 0
    ) async throws {
        let profile = profile ?? camera.preferredProfile
        let message = WsClientMessage.subscribeStream(cameraId: camera.id, profile: profile, idleTimeoutSecs: idleTimeoutSecs)
        let id = try await requestId(for: message, after: index)
        try socket.push(.streamSubscribed(cameraId: camera.id, streamId: streamId, profile: profile, state: .live), requestId: id)
        let slot = model.slot(for: camera.id)
        try await waitFor { slot.activeStream?.streamId == streamId && slot.activeStream?.profile == profile ? true : nil }
    }

    func close() {
        model.disconnect()
        settings.clear()
        preferences.clear()
        WallStubURLProtocol.unregister(host: host)
    }
}

final class WallRESTStub: Sendable {
    struct Response: Sendable {
        let data: Data
        let contentType: String
        var status = 200

        static func json<T: Encodable>(_ value: T) throws -> Self {
            try Self(data: WatchWallJSON.makeEncoder().encode(value), contentType: "application/json")
        }

        static func jpeg(_ data: Data) -> Self {
            Self(data: data, contentType: "image/jpeg")
        }
    }

    typealias Handler = @Sendable (URLRequest, Data) throws -> Response?
    private let captured = OSAllocatedUnfairLock(initialState: [URLRequest]())
    private let handler: Handler
    var requests: [URLRequest] { captured.withLock { $0 } }

    init(handler: @escaping Handler) {
        self.handler = handler
    }

    func respond(to request: URLRequest, body: Data) throws -> Response {
        captured.withLock { $0.append(request) }
        if let response = try handler(request, body) { return response }
        switch request.url?.path {
        case "/api/v1/events": return try .json(EventListResponse())
        case "/api/v1/auth/status": return try .json(AuthStatusResponse(auth: .unconfigured, updatedAtMs: 1))
        default: return Response(data: Data(), contentType: "text/plain", status: 404)
        }
    }
}

private final class WallStubURLProtocol: URLProtocol {
    private static let stubs = OSAllocatedUnfairLock(initialState: [String: WallRESTStub]())

    static func register(_ stub: WallRESTStub, host: String) {
        stubs.withLock { $0[host] = stub }
    }

    static func unregister(host: String) {
        stubs.withLock { $0[host] = nil }
    }

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url, let host = url.host, let stub = Self.stubs.withLock({ $0[host] }) else {
            client?.urlProtocol(self, didFailWithError: URLError(.unsupportedURL))
            return
        }
        do {
            let response = try stub.respond(to: request, body: Self.readBody(of: request))
            guard let http = HTTPURLResponse(
                url: url, statusCode: response.status, httpVersion: "HTTP/1.1",
                headerFields: ["Content-Type": response.contentType]
            ) else { throw URLError(.badServerResponse) }
            client?.urlProtocol(self, didReceive: http, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: response.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}

    private static func readBody(of request: URLRequest) -> Data {
        if let body = request.httpBody { return body }
        guard let stream = request.httpBodyStream else { return Data() }
        stream.open()
        defer { stream.close() }
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 1024)
        while stream.hasBytesAvailable {
            let count = stream.read(&buffer, maxLength: buffer.count)
            if count <= 0 { break }
            data.append(contentsOf: buffer.prefix(count))
        }
        return data
    }
}
