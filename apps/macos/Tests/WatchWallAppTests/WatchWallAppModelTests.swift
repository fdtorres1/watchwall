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

    private func assertReplacementDecoded(in model: WatchWallAppModel, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertEqual(model.activeStream?.subscription, replacement, file: file, line: line)
        XCTAssertEqual(model.decoderStats.framesDecoded, 1, file: file, line: line)
        XCTAssertEqual(model.decoderStats.keyframesDecoded, 1, file: file, line: line)
    }
}

private struct StartupFrames {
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
        model = WatchWallAppModel(tokenStore: InMemoryTokenStore(), settingsStore: settings) { _ in socket }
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
private func waitFor<Value>(
    file: StaticString = #filePath, line: UInt = #line, _ value: () -> Value?
) async throws -> Value {
    let deadline = ContinuousClock.now + .seconds(5)
    while ContinuousClock.now < deadline {
        if let result = value() { return result }
        try await Task.sleep(for: .milliseconds(5))
    }
    return try XCTUnwrap(value(), "Timed out waiting for the app or fake hub", file: file, line: line)
}

private final class FakeHubSocket: WebSocketTransport, WebSocketSessionTask {
    private struct SendSuspension {
        let message: WsClientMessage
        var continuation: CheckedContinuation<Void, Never>?
    }

    private let inbound = AsyncStream.makeStream(of: URLSessionWebSocketTask.Message.self)
    private let sentEnvelopes = OSAllocatedUnfairLock<[WsClientEnvelope]>(initialState: [])
    private let sendSuspension = OSAllocatedUnfairLock<SendSuspension?>(initialState: nil)

    var sent: [WsClientEnvelope] { sentEnvelopes.withLock { $0 } }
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
