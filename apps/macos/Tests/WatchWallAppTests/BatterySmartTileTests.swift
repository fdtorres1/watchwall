import Foundation
import os
import WatchWallProtocol
import WatchWallVideo
import XCTest
@testable import WatchWallAppCore

@MainActor
final class BatterySmartTileTests: XCTestCase {
    func testManualWakeUsesCameraTimeoutOrGlobalPreferenceAndManualSleepCancelsCountdown() async throws {
        let cameras = [batteryCamera("cam-override", timeout: 18), batteryCamera("cam-global")]
        let clock = BatteryTestClock()
        let hub = try await WallTestHub(cameras: cameras, sleep: { try await clock.sleep(for: $0) })
        defer { hub.close() }
        hub.model.preferences.defaultBatteryIdleTimeoutSecs = 42
        hub.model.batteryTimerTick = .milliseconds(25)

        for (index, camera) in cameras.enumerated() {
            let timeout = camera.idleSleepTimeoutSecs ?? 42
            let streamId = UInt32(index + 20)
            let slot = hub.model.slot(for: camera.id)
            let requestedTimeout: UInt32? = index == 0 ? 9 : nil
            hub.model.wakeBatteryCamera(camera.id, reason: .manualClick, idleTimeoutSecs: requestedTimeout)
            XCTAssertTrue(slot.isBatteryAwake)
            XCTAssertEqual(slot.batteryWakeReason, .manualClick)
            XCTAssertNil(slot.batteryRemainingSleepSeconds)
            XCTAssertNil(slot.batterySleepDeadline)
            try await waitFor { clock.pendingDuration }
            XCTAssertEqual(clock.pendingDuration, .seconds(20))
            try await hub.activate(camera, streamId: streamId, idleTimeoutSecs: requestedTimeout ?? timeout)
            hub.model.extendBatteryWake(camera.id)
            let frames = try StartupFrames(streamId: streamId)
            try hub.socket.push([frames.sps, frames.pps])
            try await waitFor { slot.decoderStats.parameterSetUpdates > 0 ? true : nil }
            XCTAssertNil(slot.batteryRemainingSleepSeconds)
            XCTAssertNil(slot.batterySleepDeadline)
            try hub.socket.push([frames.idr])
            try await waitFor { slot.batteryRemainingSleepSeconds == Int(timeout) ? true : nil }
            XCTAssertNotNil(slot.batterySleepDeadline)
            try await waitFor { clock.pendingDuration == .milliseconds(25) ? true : nil }
            clock.advance()
            try await waitFor { slot.batteryRemainingSleepSeconds == Int(timeout) - 1 ? true : nil }

            hub.model.sleepBatteryCamera(camera.id)
            assertSleeping(slot)
            _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: streamId))
            try await waitFor { clock.pendingDuration == nil ? true : nil }
        }
    }

    func testStartupTimeoutSleepsBatteryCameraWithoutUsableFrames() async throws {
        let camera = batteryCamera("cam-timeout", timeout: 45)
        let clock = BatteryTestClock()
        let hub = try await WallTestHub(cameras: [camera], sleep: { try await clock.sleep(for: $0) })
        defer { hub.close() }
        let slot = hub.model.slot(for: camera.id)
        hub.model.batteryWakeStartupTimeoutSecs = 8
        hub.model.wakeBatteryCamera(camera.id)
        try await hub.activate(camera, streamId: 29, idleTimeoutSecs: 45)
        hub.model.extendBatteryWake(camera.id)
        XCTAssertNil(slot.batterySleepDeadline)
        XCTAssertNil(slot.batteryRemainingSleepSeconds)
        try await waitFor { clock.pendingDuration == .seconds(8) ? true : nil }
        clock.advance()
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: 29))
        assertSleeping(slot)
        XCTAssertEqual(hub.model.statusBanner, "Could not wake \(camera.name) in time.")
    }

    func testEveryMotionEventKindWakesBatteryCameraAndOtherEventsRespectPreference() async throws {
        let camera = batteryCamera("cam-porch-solar", timeout: 30)
        let hub = try await WallTestHub(cameras: [camera])
        defer { hub.close() }
        let model = hub.model
        let slot = model.slot(for: camera.id)
        let batteryLow = makeEvent(kind: .batteryLow, camera: camera)
        try await deliver(batteryLow, to: hub)
        assertSleeping(slot)

        model.preferences.autoWakeBatteryOnMotion = false
        try await deliver(makeEvent(kind: .motion, camera: camera), to: hub)
        assertSleeping(slot)
        XCTAssertTrue(hub.socket.streamMessages.isEmpty)

        model.preferences.autoWakeBatteryOnMotion = true
        let wakeKinds: [EventKind] = [.motion, .person, .pet, .vehicle, .ring]
        for (index, kind) in wakeKinds.enumerated() {
            let event = makeEvent(kind: kind, camera: camera)
            let startIndex = hub.socket.sent.count
            let streamId = UInt32(index + 30)
            try await deliver(event, to: hub)
            XCTAssertTrue(slot.isBatteryAwake, "Expected a wake for \(kind)")
            XCTAssertEqual(slot.batteryWakeReason, .motionEvent(kind, occurredAtMs: event.occurredAtMs))
            try await hub.activate(camera, streamId: streamId, idleTimeoutSecs: 30, after: startIndex)
            model.sleepBatteryCamera(camera.id)
            _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: streamId))
        }
        XCTAssertEqual(hub.socket.subscribedCameraIds, Array(repeating: camera.id, count: wakeKinds.count))
    }

    func testRepeatedMotionExtendsCountdownWithoutReplacingActiveStream() async throws {
        let camera = batteryCamera("cam-porch-solar", timeout: 12)
        let clock = BatteryTestClock()
        let hub = try await WallTestHub(cameras: [camera], sleep: { try await clock.sleep(for: $0) })
        defer { hub.close() }

        try await deliver(makeEvent(kind: .motion, camera: camera), to: hub)
        try await hub.activate(camera, streamId: 52, idleTimeoutSecs: 12)
        let slot = hub.model.slot(for: camera.id)
        let active = try XCTUnwrap(slot.activeStream)
        try hub.socket.push(StartupFrames(streamId: 52).all)
        try await waitFor { slot.batteryRemainingSleepSeconds == 12 ? true : nil }
        let originalDeadline = try XCTUnwrap(slot.batterySleepDeadline)
        try await waitFor { clock.pendingDuration == .seconds(1) ? true : nil }
        clock.advance()
        try await waitFor { slot.batteryRemainingSleepSeconds == 11 ? true : nil }

        try await deliver(makeEvent(kind: .person, camera: camera), to: hub)
        XCTAssertEqual(slot.batteryRemainingSleepSeconds, 12)
        XCTAssertGreaterThan(try XCTUnwrap(slot.batterySleepDeadline), originalDeadline)
        XCTAssertEqual(slot.activeStream, active)
        XCTAssertEqual(hub.socket.streamMessages, [
            .subscribeStream(cameraId: camera.id, profile: .p2pHd, idleTimeoutSecs: 12),
        ])
    }

    func testCountdownExpiryUnsubscribesFlushesAndFetchesFreshCachedSnapshot() async throws {
        let camera = batteryCamera("cam-porch-solar", timeout: 3)
        let path = "/api/v1/cameras/\(camera.id)/snapshot"
        let initial = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Initial test snapshot")
        let fresh = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Fresh test snapshot")
        let snapshot = OSAllocatedUnfairLock(initialState: initial)
        let clock = BatteryTestClock()
        let hub = try await WallTestHub(cameras: [camera], sleep: { try await clock.sleep(for: $0) }, handler: { request, _ in
            request.url?.path == path ? .jpeg(snapshot.withLock { $0 }) : nil
        })
        defer { hub.close() }
        let slot = hub.model.slot(for: camera.id)
        try await waitFor { slot.cachedSnapshotData == initial ? true : nil }
        hub.model.batteryTimerTick = .milliseconds(17)
        hub.model.wakeBatteryCamera(camera.id, reason: .manualClick)
        try await hub.activate(camera, streamId: 60, idleTimeoutSecs: 3)
        try hub.socket.push(StartupFrames(streamId: 60).all)
        try await waitFor { slot.decoderStats.framesDecoded == 1 ? true : nil }
        snapshot.withLock { $0 = fresh }
        for remaining in [2, 1] {
            try await waitFor { clock.pendingDuration }
            XCTAssertEqual(clock.pendingDuration, .milliseconds(17))
            clock.advance()
            try await waitFor { slot.batteryRemainingSleepSeconds == remaining ? true : nil }
            XCTAssertTrue(slot.isBatteryAwake)
        }
        try await waitFor { clock.pendingDuration }
        clock.advance()

        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: 60))
        try await waitFor { slot.cachedSnapshotData == fresh ? true : nil }
        assertSleeping(slot)
        XCTAssertEqual(slot.decoderStats, VideoDecoderStats())
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == path }.map(\.httpMethod), ["GET", "GET"])
    }

    func testSnapshotUpdatedFetchesNewBytesAndTimestampWithoutWakingBattery() async throws {
        let camera = batteryCamera("cam-porch-solar")
        let path = "/api/v1/cameras/\(camera.id)/snapshot"
        let initial = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Initial test snapshot")
        let updated = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Updated test snapshot")
        let snapshot = OSAllocatedUnfairLock(initialState: initial)
        let hub = try await WallTestHub(cameras: [camera], handler: { request, _ in
            request.url?.path == path ? .jpeg(snapshot.withLock { $0 }) : nil
        })
        defer { hub.close() }
        let slot = hub.model.slot(for: camera.id)
        try await waitFor { slot.cachedSnapshotData == initial ? true : nil }
        snapshot.withLock { $0 = updated }
        let metadata = SnapshotMetadata(
            cameraId: camera.id, capturedAtMs: 100_000, contentType: "image/jpeg", byteLen: UInt64(updated.count)
        )
        try hub.socket.push(.snapshotUpdated(snapshot: metadata))
        try await waitFor { slot.cachedSnapshotData == updated ? true : nil }
        XCTAssertEqual(slot.cachedSnapshotCapturedAtMs, metadata.capturedAtMs)
        assertSleeping(slot)
        XCTAssertTrue(hub.socket.streamMessages.isEmpty)
    }

    func testSnapshotUpdatesDuringManualRefreshCoalesceIntoOneFollowupFetch() async throws {
        let camera = batteryCamera("cam-snapshot-refresh")
        let path = "/api/v1/cameras/\(camera.id)/snapshot"
        let jpeg = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Manual refresh")
        let freshJPEG = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "New snapshot event")
        let refreshMetadata = SnapshotMetadata(
            cameraId: camera.id, capturedAtMs: 20_000, contentType: "image/jpeg", byteLen: UInt64(jpeg.count)
        )
        let latestMetadata = SnapshotMetadata(
            cameraId: camera.id, capturedAtMs: 30_000, contentType: "image/jpeg", byteLen: UInt64(freshJPEG.count)
        )
        let releaseRefresh = DispatchSemaphore(value: 0)
        let gets = OSAllocatedUnfairLock(initialState: 0)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == path else { return nil }
            if request.httpMethod == "POST" {
                guard releaseRefresh.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
                return try .json(SnapshotRefreshResponse(snapshot: refreshMetadata))
            }
            let count = gets.withLock {
                $0 += 1
                return $0
            }
            return .jpeg(count == 1 ? jpeg : freshJPEG)
        })
        defer {
            releaseRefresh.signal()
            hub.close()
        }
        let slot = hub.model.slot(for: camera.id)
        hub.model.refreshCameraSnapshot(camera.id)
        try await waitFor { hub.rest.requests.contains { $0.url?.path == path && $0.httpMethod == "POST" } ? true : nil }
        try hub.socket.push(.snapshotUpdated(snapshot: latestMetadata))
        try hub.socket.push(.snapshotUpdated(snapshot: latestMetadata))
        try await waitFor { hub.model.cameras.first?.lastSnapshotAtMs == latestMetadata.capturedAtMs ? true : nil }
        XCTAssertTrue(slot.isRefreshingSnapshot)
        releaseRefresh.signal()

        try await waitFor { slot.cachedSnapshotData == freshJPEG ? true : nil }
        XCTAssertEqual(slot.cachedSnapshotCapturedAtMs, latestMetadata.capturedAtMs)
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == path }.map(\.httpMethod), ["POST", "GET", "GET"])
        assertSleeping(slot)
    }

    func testMockMotionPrependsEventAndStartsBatteryStream() async throws {
        let model = makeWallTestModel()
        defer { model.stopMockWall() }
        model.loadEvents()
        let historicalEvents = model.events
        let slot = model.slot(for: "cam-porch-solar")
        assertSleeping(slot)

        model.simulateBatteryMotionEvent(kind: .person)

        let event = try XCTUnwrap(model.events.first)
        XCTAssertEqual(Array(model.events.dropFirst()), historicalEvents)
        XCTAssertEqual(event.cameraId, slot.cameraId)
        XCTAssertEqual(event.kind, .person)
        XCTAssertTrue(slot.isBatteryAwake)
        XCTAssertTrue(slot.isMockStreaming)
        XCTAssertEqual(slot.batteryWakeReason, .motionEvent(.person, occurredAtMs: event.occurredAtMs))
        XCTAssertNil(slot.batterySleepDeadline)
        try await waitFor { slot.batterySleepDeadline }
        XCTAssertGreaterThan(slot.decoderStats.framesDecoded, 0)
        let camera = try XCTUnwrap(model.cameras.first { $0.id == slot.cameraId })
        XCTAssertEqual(slot.batteryRemainingSleepSeconds, Int(model.effectiveBatteryIdleTimeoutSecs(for: camera)))
    }

    func testEnrichedEventUpdateDoesNotRewakeOrExtendBatteryCamera() async throws {
        let camera = batteryCamera("cam-porch-solar", timeout: 12)
        let clock = BatteryTestClock()
        let hub = try await WallTestHub(cameras: [camera], sleep: { try await clock.sleep(for: $0) }, handler: { request, _ in
            guard request.url?.path == "/api/v1/events" else { return nil }
            return try .json(EventListResponse(events: []))
        })
        defer { hub.close() }

        let initial = EventRecord(id: "event-enrich", cameraId: camera.id, kind: .motion, occurredAtMs: 50_000)
        try await deliver(initial, to: hub)
        try await hub.activate(camera, streamId: 61, idleTimeoutSecs: 12)
        let slot = hub.model.slot(for: camera.id)
        try hub.socket.push(StartupFrames(streamId: 61).all)
        try await waitFor { slot.batteryRemainingSleepSeconds == 12 ? true : nil }
        let originalDeadline = try XCTUnwrap(slot.batterySleepDeadline)
        try await waitFor { clock.pendingDuration == .seconds(1) ? true : nil }
        clock.advance()
        try await waitFor { slot.batteryRemainingSleepSeconds == 11 ? true : nil }

        let enriched = EventRecord(
            id: initial.id, cameraId: camera.id, kind: .person, occurredAtMs: 50_000, durationMs: 18_000,
            label: "Delivery", thumbnailUrl: "/api/v1/events/\(initial.id)/thumbnail",
            recordingId: "clip-1"
        )
        try hub.socket.push(.eventReceived(event: enriched))
        try await waitFor { hub.model.events.first?.recordingId == "clip-1" ? true : nil }
        XCTAssertEqual(hub.model.events.filter { $0.id == initial.id }, [enriched])
        XCTAssertEqual(slot.batteryRemainingSleepSeconds, 11)
        XCTAssertEqual(slot.batterySleepDeadline, originalDeadline)

        hub.model.sleepBatteryCamera(camera.id)
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: camera.id, streamId: 61))
        assertSleeping(slot)

        hub.model.eventFilterCameraId = "cam-other"
        hub.model.loadEvents(reset: true)
        try await waitFor { !hub.model.isLoadingEvents && hub.model.events.isEmpty ? true : nil }

        let postReloadUpdate = EventRecord(
            id: initial.id, cameraId: camera.id, kind: .person, occurredAtMs: 50_000, durationMs: 20_000,
            label: "Delivery updated", thumbnailUrl: "/api/v1/events/\(initial.id)/thumbnail",
            recordingId: "clip-1"
        )
        try await deliver(postReloadUpdate, to: hub)
        assertSleeping(slot)
        XCTAssertEqual(hub.model.events.filter { $0.id == initial.id }, [postReloadUpdate])
        XCTAssertEqual(hub.socket.subscribedCameraIds, [camera.id])
    }

    private func assertSleeping(_ slot: CameraStreamSlot, file: StaticString = #filePath, line: UInt = #line) {
        XCTAssertFalse(slot.isBatteryAwake, file: file, line: line)
        XCTAssertNil(slot.batteryWakeReason, file: file, line: line)
        XCTAssertNil(slot.batterySleepDeadline, file: file, line: line)
        XCTAssertNil(slot.batteryRemainingSleepSeconds, file: file, line: line)
        XCTAssertNil(slot.activeStream, file: file, line: line)
    }

    private func batteryCamera(_ id: CameraId, timeout: UInt32? = nil) -> CameraInfo {
        CameraInfo(
            id: id, name: id, powerMode: .batterySolar, capabilities: [.p2p],
            preferredProfile: .p2pHd, stream: StreamTelemetry(state: .idle),
            lastSnapshotAtMs: 10_000, idleSleepTimeoutSecs: timeout
        )
    }

    private func makeEvent(kind: EventKind, camera: CameraInfo) -> EventRecord {
        EventRecord(id: UUID().uuidString, cameraId: camera.id, kind: kind, occurredAtMs: 50_000)
    }

    private func deliver(_ event: EventRecord, to hub: WallTestHub) async throws {
        try hub.socket.push(.eventReceived(event: event))
        try await waitFor { hub.model.events.first?.id == event.id ? true : nil }
    }
}

/// Each sleep has a separate stream so cancelling an old countdown cannot cancel the next one.
private final class BatteryTestClock: Sendable {
    private struct Tick: Sendable {
        let id: UUID
        let duration: Duration
        let continuation: AsyncStream<Void>.Continuation
    }

    private let pending = OSAllocatedUnfairLock(initialState: [Tick]())
    var pendingDuration: Duration? { pending.withLock { $0.first?.duration } }

    func sleep(for duration: Duration) async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = UUID()
        pending.withLock { $0.append(Tick(id: id, duration: duration, continuation: continuation)) }
        defer { pending.withLock { $0.removeAll { $0.id == id } } }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func advance() {
        let next = pending.withLock { $0.isEmpty ? nil : $0.removeFirst() }
        next?.continuation.yield(())
        next?.continuation.finish()
    }
}
