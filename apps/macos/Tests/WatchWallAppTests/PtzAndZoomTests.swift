import Foundation
import WatchWallProtocol
import WatchWallVideo
import XCTest
@testable import WatchWallAppCore

@MainActor
final class PtzAndZoomTests: XCTestCase {
    func testPtzCommandsUseWebSocketAndPublishPerCameraResultAndError() async throws {
        let camera = wallTestCamera("cam-ptz")
        let otherCamera = wallTestCamera("cam-other")
        let hub = try await WallTestHub(cameras: [camera, otherCamera])
        defer { hub.close() }
        let model = hub.model
        model.preferences.ptzSpeed = 3
        model.preferences.ptzStepDurationMs = 425
        let slot = model.slot(for: camera.id)
        let commands: [(input: PtzCommand, expected: PtzCommand)] = [
            (.step(direction: .left), .step(direction: .left, durationMs: 425, speed: 3)),
            (.stop, .stop),
            (.preset(presetId: "preset-2"), .preset(presetId: "preset-2")),
            (.sweep360, .sweep360),
            (.calibrate, .calibrate),
        ]
        var requestIds: Set<String> = []
        for (index, pair) in commands.enumerated() {
            model.sendPtz(pair.input, for: camera.id)
            if index == 0 { XCTAssertEqual(model.highlightedPtzDirection, .left) }
            let requestId = try await hub.requestId(for: .ptzCommand(cameraId: camera.id, command: pair.expected))
            XCTAssertTrue(requestIds.insert(requestId).inserted)
            let message = "Synthetic PTZ result \(index)"
            try hub.socket.push(.ptzResult(result: PtzCommandResponse(
                cameraId: camera.id, accepted: true, message: message
            )), requestId: requestId)
            try await waitFor { slot.lastPtzFeedback?.message == message ? true : nil }
            XCTAssertEqual(slot.lastPtzFeedback?.accepted, true)
        }

        let startIndex = hub.socket.sent.count
        model.sendPtz(.stop, for: camera.id)
        let rejected = try await hub.requestId(for: .ptzCommand(cameraId: camera.id, command: .stop), after: startIndex)
        let failure = ApiError(code: .internalError, message: "Synthetic PTZ failure")
        try hub.socket.push(.error(error: failure), requestId: rejected)
        try await waitFor { slot.lastPtzFeedback?.message == failure.message ? true : nil }
        XCTAssertEqual(slot.lastPtzFeedback?.accepted, false)
        XCTAssertNil(model.slot(for: otherCamera.id).lastPtzFeedback)
        XCTAssertFalse(hub.rest.requests.contains { $0.url?.path.hasSuffix("/ptz") == true })
        try await waitFor { model.highlightedPtzDirection == nil ? true : nil }
    }

    func testNonPtzCameraRejectsCommandLocally() async throws {
        let hub = try await WallTestHub(cameras: MockCatalog.cameras)
        defer { hub.close() }
        let camera = try XCTUnwrap(MockCatalog.cameras.first { $0.capabilities.contains(.ptz) })
        let batteryId = "cam-porch-solar"

        hub.model.sendPtz(.sweep360, for: batteryId)
        let feedback = try XCTUnwrap(hub.model.slot(for: batteryId).lastPtzFeedback)
        XCTAssertFalse(feedback.accepted)
        XCTAssertFalse(feedback.message.isEmpty)

        hub.model.sendPtz(.stop, for: camera.id)
        _ = try await hub.requestId(for: .ptzCommand(cameraId: camera.id, command: .stop))
        let commands = hub.socket.sent.map(\.message).filter {
            if case .ptzCommand = $0 { return true }
            return false
        }
        XCTAssertEqual(commands, [.ptzCommand(cameraId: camera.id, command: .stop)])
        XCTAssertFalse(hub.rest.requests.contains { $0.url?.path.hasSuffix("/ptz") == true })
    }

    func testHdZoomReplacesOnlyTargetSubscriptionInBothDirections() async throws {
        let hub = try await WallTestHub(cameras: MockCatalog.cameras)
        defer { hub.close() }
        let cameras = MockCatalog.cameras.filter { $0.powerMode == .wired }
        let target = try XCTUnwrap(cameras.first)
        let siblings = cameras.dropFirst().map { hub.model.slot(for: $0.id) }
        for (index, camera) in cameras.enumerated() {
            try await hub.activate(camera, streamId: UInt32(index + 70))
        }
        try hub.socket.push(StartupFrames(streamId: 71).all)
        try hub.socket.push(StartupFrames(streamId: 72).all)
        try await waitFor { siblings.allSatisfy { $0.decoderStats.framesDecoded == 1 } ? true : nil }
        let siblingStreams = siblings.map(\.activeStream)
        let siblingStats = siblings.map(\.decoderStats)
        let slot = hub.model.slot(for: target.id)
        let initialStreamCount = hub.socket.streamMessages.count

        var sentIndex = hub.socket.sent.count
        hub.model.toggleHdZoom(for: target.id)
        XCTAssertFalse(slot.isHdZoomActive)
        try await hub.activate(target, streamId: 73, profile: .p2pHd, after: sentIndex)
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: target.id, streamId: 70), after: sentIndex)
        XCTAssertEqual(slot.activeStream?.profile, .p2pHd)
        XCTAssertTrue(slot.isHdZoomActive)
        XCTAssertEqual(siblings.map(\.activeStream), siblingStreams)
        XCTAssertEqual(siblings.map(\.decoderStats), siblingStats)

        sentIndex = hub.socket.sent.count
        hub.model.toggleHdZoom(for: target.id)
        XCTAssertTrue(slot.isHdZoomActive)
        try await hub.activate(target, streamId: 73, profile: .rtsp, after: sentIndex)
        XCTAssertFalse(slot.isHdZoomActive)
        XCTAssertEqual(slot.activeStream?.profile, .rtsp)
        XCTAssertEqual(siblings.map(\.activeStream), siblingStreams)
        XCTAssertEqual(siblings.map(\.decoderStats), siblingStats)
        XCTAssertEqual(Array(hub.socket.streamMessages.dropFirst(initialStreamCount)), [
            .subscribeStream(cameraId: target.id, profile: .p2pHd),
            .unsubscribeStream(cameraId: target.id, streamId: 70),
            .subscribeStream(cameraId: target.id, profile: .rtsp),
        ])
    }

    func testFailedHdZoomRetainsWorkingRtspFeed() async throws {
        let camera = wallTestCamera("cam-zoom-failure")
        let hub = try await WallTestHub(cameras: [camera])
        defer { hub.close() }
        let slot = hub.model.slot(for: camera.id)
        try await hub.activate(camera, streamId: 70)
        let frames = try StartupFrames(streamId: 70)
        try hub.socket.push(frames.all)
        try await waitFor { slot.decoderStats.framesDecoded == 1 ? true : nil }
        let workingStream = try XCTUnwrap(slot.activeStream)

        hub.model.toggleHdZoom(for: camera.id)
        XCTAssertTrue(hub.model.supportsHdZoom(for: camera))
        XCTAssertEqual(slot.desiredProfile, .p2pHd)
        XCTAssertEqual(slot.activeStream, workingStream)
        XCTAssertFalse(slot.isHdZoomActive)
        let id = try await hub.requestId(for: .subscribeStream(cameraId: camera.id, profile: .p2pHd))
        let error = ApiError(code: .internalError, message: "Synthetic HD zoom failure")
        try hub.socket.push(.error(error: error), requestId: id)
        try await waitFor { hub.model.statusBanner == error.message ? true : nil }
        try hub.socket.push([frames.nextIDR])
        try await waitFor { slot.decoderStats.framesDecoded == 2 ? true : nil }

        XCTAssertEqual(slot.activeStream, workingStream)
        XCTAssertEqual(slot.desiredProfile, .rtsp)
        XCTAssertFalse(slot.isHdZoomActive)
        XCTAssertEqual(hub.socket.streamMessages, [
            .subscribeStream(cameraId: camera.id, profile: .rtsp),
            .subscribeStream(cameraId: camera.id, profile: .p2pHd),
        ])
    }

    func testSleepingBatteryCameraRejectsPtzUntilAwake() async throws {
        let camera = CameraInfo(
            id: "cam-battery-ptz", name: "Battery PTZ", powerMode: .batterySolar, capabilities: [.ptz, .p2p],
            preferredProfile: .p2pHd, stream: StreamTelemetry(state: .idle)
        )
        let hub = try await WallTestHub(cameras: [camera])
        defer { hub.close() }
        let model = hub.model
        let slot = model.slot(for: camera.id)
        XCTAssertFalse(model.isPtzInteractive(for: camera))
        XCTAssertFalse(model.supportsHdZoom(for: camera))
        model.sendPtz(.step(direction: .up), for: camera.id)
        XCTAssertEqual(slot.lastPtzFeedback?.message, "Wake camera to use PTZ.")
        XCTAssertEqual(slot.lastPtzFeedback?.accepted, false)
        XCTAssertNil(model.highlightedPtzDirection)
        model.wakeBatteryCamera(camera.id)
        XCTAssertTrue(model.isPtzInteractive(for: camera))
        model.sendPtz(.step(direction: .up), for: camera.id)
        let requestId = try await hub.requestId(for: .ptzCommand(
            cameraId: camera.id, command: .step(
                direction: .up, durationMs: model.preferences.ptzStepDurationMs, speed: model.preferences.ptzSpeed
            )
        ))
        try hub.socket.push(.ptzResult(result: PtzCommandResponse(cameraId: camera.id, accepted: true)), requestId: requestId)
        try await waitFor { slot.lastPtzFeedback?.accepted == true ? true : nil }
        XCTAssertEqual(slot.lastPtzFeedback?.accepted, true)
    }

    func testDigitalZoomClampsAndResetClearsOffset() {
        let model = makeWallTestModel()
        let cameraId = "cam-living-room"
        let slot = model.slot(for: cameraId)

        model.setDigitalZoom(8, for: cameraId)
        XCTAssertEqual(slot.digitalZoomScale, 3)
        slot.digitalZoomOffset = CGSize(width: 20, height: -15)
        model.setDigitalZoom(0.5, for: cameraId)
        XCTAssertEqual(slot.digitalZoomScale, 1)
        XCTAssertEqual(slot.digitalZoomOffset, .zero)

        model.setDigitalZoom(2.5, for: cameraId)
        XCTAssertEqual(slot.digitalZoomScale, 2.5)
        slot.digitalZoomOffset = CGSize(width: 10, height: 10)
        model.resetDigitalZoom(for: cameraId)
        XCTAssertEqual(slot.digitalZoomScale, 1)
        XCTAssertEqual(slot.digitalZoomOffset, .zero)
    }

    func testMockPtzTrackingSupportsStepsPresetsSweepStopAndCalibrate() {
        let model = makeWallTestModel()
        let cameraId = "cam-living-room"
        let slot = model.slot(for: cameraId)
        model.preferences.ptzSpeed = 2
        model.preferences.ptzStepDurationMs = 250
        model.preferences.presetLabelsByCamera = [cameraId: ["preset-2": "Test preset"]]

        model.sendPtz(.step(direction: .right), for: cameraId)
        model.sendPtz(.step(direction: .up), for: cameraId)
        XCTAssertEqual(slot.mockPanDegrees, 10)
        XCTAssertEqual(slot.mockTiltDegrees, 10)
        XCTAssertEqual(slot.lastPtzFeedback?.accepted, true)

        model.sendPtz(.preset(presetId: "preset-2"), for: cameraId)
        XCTAssertEqual(slot.mockActivePresetId, "preset-2")
        XCTAssertEqual(slot.lastPtzFeedback?.message, "Preset Test preset selected.")

        model.sendPtz(.sweep360, for: cameraId)
        XCTAssertTrue(slot.isMockSweeping)
        XCTAssertNil(slot.mockActivePresetId)
        XCTAssertEqual(slot.lastPtzFeedback?.message, "Sweep started.")
        model.sendPtz(.stop, for: cameraId)
        XCTAssertFalse(slot.isMockSweeping)
        XCTAssertEqual(slot.lastPtzFeedback?.message, "PTZ stopped.")

        model.sendPtz(.calibrate, for: cameraId)
        XCTAssertEqual(slot.mockPanDegrees, 0)
        XCTAssertEqual(slot.mockTiltDegrees, 0)
        XCTAssertEqual(slot.lastPtzFeedback?.message, "PTZ calibrated.")
    }
}
