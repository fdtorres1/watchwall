import AppKit
import Foundation
import os
import WatchWallClient
import WatchWallProtocol
import WatchWallVideo
import XCTest
@testable import WatchWallAppCore

@MainActor
final class CompanionFeaturesTests: XCTestCase {
    func testH264MirrorReplaysCachedGopAndReceivesLiveFrames() throws {
        try checkMirrorReplay(codec: .h264)
    }

    func testH265MirrorReplaysCachedGopAndReceivesLiveFrames() throws {
        try checkMirrorReplay(codec: .h265)
    }

    private func checkMirrorReplay(codec: MediaCodec) throws {
        let slot = CameraStreamSlot(cameraId: "mirror-camera")
        let encoder = try SyntheticVideoEncoder(codec: codec, width: 320, height: 192, streamId: 9)
        let firstFrames = try encoder.encodeFrame(frameIndex: 0, ptsUs: 0, forceKeyframe: true).map(MediaFrame.decode)
        let predictedFrames = try encoder.encodeFrame(frameIndex: 1, ptsUs: 67_000).map(MediaFrame.decode)
        let nextFrames = try encoder.encodeFrame(frameIndex: 2, ptsUs: 134_000).map(MediaFrame.decode)
        for frame in firstFrames + predictedFrames { slot.enqueue(frame: frame) }

        let pipID = UUID()
        let pip = slot.attachMirror(id: pipID)
        let peek = slot.attachMirror(id: UUID())
        XCTAssertTrue(pip === slot.attachMirror(id: pipID))
        XCTAssertFalse(pip.displayLayer === slot.videoController.displayLayer)
        XCTAssertFalse(peek.displayLayer === pip.displayLayer)
        XCTAssertEqual(pip.timingMode, .liveImmediate)
        XCTAssertEqual(pip.stats.codec, codec)
        XCTAssertEqual(pip.stats.framesDecoded, 2)
        XCTAssertEqual(peek.stats.lastPtsUs, 67_000)

        for frame in nextFrames { slot.enqueue(frame: frame) }
        XCTAssertEqual(slot.decoderStats.framesDecoded, 3)
        XCTAssertEqual(pip.stats.lastPtsUs, 134_000)
        XCTAssertEqual(peek.stats.lastPtsUs, 134_000)

        slot.detachMirror(id: pipID)
        XCTAssertEqual(pip.stats.framesDecoded, 0)
        XCTAssertEqual(slot.decoderStats.framesDecoded, 3)
        let nextKeyframe = try encoder.encodeFrame(frameIndex: 3, ptsUs: 201_000, forceKeyframe: true).map(MediaFrame.decode)
        for frame in nextKeyframe { slot.enqueue(frame: frame) }
        XCTAssertEqual(pip.stats.framesDecoded, 0)
        XCTAssertEqual(peek.stats.lastPtsUs, 201_000)
        let reattached = slot.attachMirror(id: pipID)
        XCTAssertFalse(reattached === pip)
        XCTAssertEqual(reattached.stats.framesDecoded, 1)
        XCTAssertEqual(reattached.stats.lastPtsUs, 201_000)

        slot.resetVideo(removingDisplayedImage: false)
        XCTAssertEqual(slot.decoderStats.framesDecoded, 0)
        XCTAssertEqual(reattached.stats.framesDecoded, 0)
        XCTAssertEqual(peek.stats.framesDecoded, 0)
        XCTAssertEqual(slot.attachMirror(id: UUID()).stats.framesDecoded, 0)
    }

    func testMirrorOverflowWaitsForNextKeyframeAndKeepsRestorableParameterSets() throws {
        let slot = CameraStreamSlot(cameraId: "overflow-camera")
        let source = try StartupFrames(streamId: 7)
        for frame in source.all { slot.enqueue(frame: frame) }
        for _ in 0..<90 { slot.enqueue(frame: source.sps) }
        let mirror = slot.attachMirror(id: UUID())
        XCTAssertEqual(mirror.stats.framesDecoded, 1)
        let predicted = try MediaFrame(streamId: 7, codec: .h264, flags: [], ptsUs: 33_000, payload: Data([0, 0, 0, 1, 0x41, 0x80]))
        slot.enqueue(frame: predicted)
        XCTAssertEqual(mirror.stats.droppedBeforeKeyframe, 1)
        XCTAssertEqual(mirror.stats.framesDecoded, 1)
        slot.enqueue(frame: source.nextIDR)
        XCTAssertEqual(mirror.stats.keyframesDecoded, 2)
        XCTAssertEqual(slot.attachMirror(id: UUID()).stats.lastPtsUs, source.nextIDR.header.ptsUs)
    }

    func testMirrorDropsReplayAfterStreamBoundariesAndSharesExplicitRecovery() throws {
        let slot = CameraStreamSlot(cameraId: "boundary-camera")
        let source = try StartupFrames(streamId: 7)
        let existing = slot.attachMirror(id: UUID())
        for frame in source.all { slot.enqueue(frame: frame) }
        slot.requestKeyframeRecovery()
        XCTAssertEqual(existing.stats.droppedForBackpressure, slot.decoderStats.droppedForBackpressure)
        XCTAssertGreaterThan(existing.stats.droppedForBackpressure, 0)

        let discontinuity = try MediaFrame(streamId: 7, codec: .h264, flags: .discontinuity, ptsUs: 40_000, payload: Data())
        slot.enqueue(frame: discontinuity)
        XCTAssertEqual(slot.attachMirror(id: UUID()).stats.framesDecoded, 0)
        for frame in source.all { slot.enqueue(frame: frame) }

        let codecChange = try MediaFrame(streamId: 7, codec: .h265, flags: .paramSet, ptsUs: 80_000, payload: Data([0, 0, 0, 1, 0x40, 0x01]))
        slot.enqueue(frame: codecChange)
        let newCodecMirror = slot.attachMirror(id: UUID())
        XCTAssertEqual(newCodecMirror.stats.codec, .h265)
        XCTAssertEqual(newCodecMirror.stats.framesDecoded, 0)
        let eos = try MediaFrame(streamId: 7, codec: .h265, flags: .endOfStream, ptsUs: 90_000, payload: Data())
        slot.enqueue(frame: eos)
        XCTAssertTrue(existing.stats.isEnded)
        XCTAssertNil(slot.attachMirror(id: UUID()).stats.codec)
    }

    func testPreferencesDecodeLegacyJSONAndPersistCompanionOptions() throws {
        let legacy = try JSONDecoder().decode(WallPreferences.self, from: Data("""
        {"autoWakeBatteryOnMotion":false,"ptzSpeed":3,"showTelemetryBadges":false}
        """.utf8))
        XCTAssertFalse(legacy.autoWakeBatteryOnMotion)
        XCTAssertEqual(legacy.ptzSpeed, 3)
        XCTAssertTrue(legacy.notificationsEnabled)
        XCTAssertTrue(legacy.notificationSoundEnabled)
        XCTAssertTrue(legacy.notificationIncludeSnapshots)
        XCTAssertEqual(legacy.notificationCooldownSecs, 15)
        XCTAssertEqual(legacy.notifiedEventKinds, [.person, .ring, .motion, .pet, .vehicle, .crying, .batteryLow, .cameraOffline])
        XCTAssertTrue(legacy.globalHotkeyEnabled)
        XCTAssertTrue(legacy.pipAlwaysOnTop)
        XCTAssertEqual(legacy.globalHotkey, .defaultQuickPeek)

        var custom = WallPreferences(
            notificationsEnabled: false, notificationSoundEnabled: false, notificationIncludeSnapshots: false,
            notificationCooldownSecs: 301, notifiedEventKinds: [.ring], globalHotkeyEnabled: false,
            globalHotkey: GlobalHotkeyShortcut.presets[2], pipAlwaysOnTop: false
        )
        XCTAssertEqual(custom.notificationCooldownSecs, 300)
        custom.notificationCooldownSecs = .max
        XCTAssertEqual(custom.notificationCooldownSecs, 300)
        custom.notificationCooldownSecs = 0
        let store = WallPreferencesStore(suiteName: "WatchWallAppTests.\(UUID())")
        defer { store.clear() }
        store.save(custom)
        XCTAssertEqual(store.load(), custom)
        let clamped = try JSONDecoder().decode(WallPreferences.self, from: Data(#"{"notificationCooldownSecs":1000}"#.utf8))
        XCTAssertEqual(clamped.notificationCooldownSecs, 300)
        let negative = try JSONDecoder().decode(WallPreferences.self, from: Data(#"{"notificationCooldownSecs":-1}"#.utf8))
        XCTAssertEqual(negative.notificationCooldownSecs, 0)
        XCTAssertEqual(Set(GlobalHotkeyShortcut.presets.map(\.id)).count, 5)
    }

    func testCompanionSurfacesShareOffPageWiredSubscriptionUntilLastClose() async throws {
        let visible = (1...4).map { wallTestCamera("wired-\($0)") }
        let offPage = wallTestCamera("wired-5")
        let hub = try await WallTestHub(cameras: visible + [offPage])
        defer { hub.close() }
        try await hub.activate(visible[0], streamId: 11)
        let model = hub.model
        model.openPiP(visible[0].id)
        model.closePiP()
        XCTAssertEqual(model.slot(for: visible[0].id).activeStream?.streamId, 11)

        model.openPiP(offPage.id)
        XCTAssertTrue(model.isPiPVisible)
        try await hub.activate(offPage, streamId: 15)
        model.openQuickPeek(offPage.id)
        model.closePiP()
        XCTAssertEqual(model.slot(for: offPage.id).activeStream?.streamId, 15)
        XCTAssertEqual(hub.socket.subscribedCameraIds.filter { $0 == offPage.id }.count, 1)

        model.endQuickPeek()
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: offPage.id, streamId: 15))
        XCTAssertNil(model.slot(for: offPage.id).activeStream)
        XCTAssertEqual(model.slot(for: visible[0].id).activeStream?.streamId, 11)

        let after = hub.socket.sent.count
        model.peekCameraLive(offPage.id)
        try await hub.activate(offPage, streamId: 16, after: after)
        XCTAssertEqual(model.quickPeekCameraId, offPage.id)
        model.isQuickPeekPresented = false
        _ = try await hub.requestId(for: .unsubscribeStream(cameraId: offPage.id, streamId: 16), after: after)
    }

    func testQuickPeekAndPiPOnlyWakeBatteryWithExplicitLiveAction() async throws {
        let camera = CameraInfo(
            id: "solar-camera", name: "Solar Camera", powerMode: .batterySolar, capabilities: [.p2p],
            preferredProfile: .p2p, stream: StreamTelemetry(state: .idle), idleSleepTimeoutSecs: 30
        )
        let hub = try await WallTestHub(cameras: [camera])
        defer { hub.close() }
        let model = hub.model
        let slot = model.slot(for: camera.id)
        model.openQuickPeek()
        model.openPiP(camera.id)
        XCTAssertTrue(model.isQuickPeekPresented)
        XCTAssertEqual(model.quickPeekCameraId, camera.id)
        XCTAssertFalse(slot.isBatteryAwake)
        XCTAssertTrue(hub.socket.subscribedCameraIds.isEmpty)
        XCTAssertEqual(model.cameraStatusOverview.sleepingCount, 1)

        model.peekCameraLive(camera.id)
        XCTAssertTrue(slot.isBatteryAwake)
        XCTAssertEqual(slot.batteryWakeReason, .manualClick)
        XCTAssertEqual(model.cameraStatusOverview.wakingCount, 1)
        try await hub.activate(camera, streamId: 16, idleTimeoutSecs: 30)
        XCTAssertEqual(model.cameraStatusOverview.liveCount, 1)
        XCTAssertEqual(model.cameraStatusOverview.mode, .liveHub)
        model.disconnect()
        XCTAssertNil(model.pipCameraId)
        XCTAssertNil(model.quickPeekCameraId)
        XCTAssertFalse(model.isQuickPeekPresented)
    }

    func testQuickPeekOpensWithoutEnabledCameras() async throws {
        let disabled = wallTestCamera("disabled-camera", enabled: false)
        for cameras in [[], [disabled]] {
            let hub = try await WallTestHub(cameras: cameras)
            defer { hub.close() }

            hub.model.openQuickPeek()

            XCTAssertTrue(hub.model.isQuickPeekPresented)
            XCTAssertNil(hub.model.quickPeekCameraId)
        }
    }

    func testCompanionCamerasClearWhenDisabledOrRemoved() async throws {
        let wired = wallTestCamera("wired")
        let other = wallTestCamera("another-wired")
        let hub = try await WallTestHub(cameras: [wired, other])
        defer { hub.close() }
        let model = hub.model
        model.openPiP(wired.id)
        model.openQuickPeek(other.id)
        try hub.socket.push(.cameraUpdated(camera: wallTestCamera(wired.id, enabled: false)))
        try await waitFor { model.pipCameraId == nil ? true : nil }
        XCTAssertEqual(model.quickPeekCameraId, other.id)
        model.openPiP(wired.id)
        XCTAssertFalse(model.isPiPVisible)

        try hub.socket.push(.hello(hubVersion: "test", protocolVersion: WatchWallProtocol.version, cameras: [wired], auth: .unconfigured))
        try await waitFor { model.quickPeekCameraId == nil ? true : nil }
        XCTAssertFalse(model.isQuickPeekPresented)
    }

    func testCoordinatorFiltersKindsDuplicatesAndPerCameraAndKindCooldown() async throws {
        let center = MockAlertNotificationCenter()
        let clock = OSAllocatedUnfairLock(initialState: Date(timeIntervalSince1970: 100))
        let coordinator = AlertNotificationCoordinator(deliverer: center, now: { clock.withLock { $0 } })
        var preferences = WallPreferences(notificationCooldownSecs: 15, notifiedEventKinds: [.motion, .ring])
        let first = makeEvent(id: "first", kind: .motion)
        let ring = makeEvent(id: "ring", kind: .ring)
        let nextMotion = makeEvent(id: "next-motion", kind: .motion)
        let otherCameraMotion = makeEvent(id: "other-motion", cameraId: "other-camera", kind: .motion)
        preferences.notificationsEnabled = false
        XCTAssertFalse(coordinator.shouldNotify(event: first, preferences: preferences))
        preferences.notificationsEnabled = true
        XCTAssertFalse(coordinator.shouldNotify(event: makeEvent(id: "person", kind: .person), preferences: preferences))
        let snapshot = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Test Camera")
        await coordinator.notify(event: first, cameraName: "Test Camera", preferences: preferences) { snapshot }
        XCTAssertEqual(center.requests.first?.attachmentFileExtension, "jpg")
        XCTAssertEqual(center.requests.first?.attachmentData, snapshot)
        XCTAssertEqual(center.requests.first?.userInfo["cameraId"], first.cameraId)
        XCTAssertTrue(center.requests.first?.playSound == true)
        XCTAssertTrue(coordinator.shouldNotify(event: otherCameraMotion, preferences: preferences))
        preferences.notificationSoundEnabled = false
        await coordinator.notify(event: ring, cameraName: "Test Camera", preferences: preferences) { nil }
        XCTAssertEqual(center.requests.map(\.identifier), ["watchwall.event.first", "watchwall.event.ring"])
        XCTAssertNil(center.requests.last?.attachmentData)
        XCTAssertEqual(center.requests.last?.playSound, false)

        clock.withLock { $0 = $0.addingTimeInterval(14) }
        XCTAssertFalse(coordinator.shouldNotify(event: nextMotion, preferences: preferences))
        await coordinator.notify(event: nextMotion, cameraName: "Test Camera", preferences: preferences) { nil }
        XCTAssertEqual(center.requests.count, 2)
        clock.withLock { $0 = $0.addingTimeInterval(1) }
        XCTAssertTrue(coordinator.shouldNotify(event: nextMotion, preferences: preferences))
        await coordinator.notify(event: nextMotion, cameraName: "Test Camera", preferences: preferences) { nil }
        XCTAssertEqual(center.requests.last?.identifier, "watchwall.event.next-motion")

        clock.withLock { $0 = $0.addingTimeInterval(15) }
        await coordinator.notify(event: first, cameraName: "Test Camera", preferences: preferences) { nil }
        XCTAssertFalse(coordinator.shouldNotify(event: first, preferences: preferences))
        XCTAssertEqual(center.requests.count, 3)
        coordinator.resetSessionState()
        XCTAssertTrue(coordinator.shouldNotify(event: first, preferences: preferences))
    }

    func testCoordinatorTimesOutUncooperativeSnapshotAndReservesEventBeforeFetch() async throws {
        let center = MockAlertNotificationCenter()
        let coordinator = AlertNotificationCoordinator(deliverer: center, snapshotTimeout: .milliseconds(50))
        let latch = CompanionSnapshotLatch()
        let event = makeEvent(id: "pending")
        let preferences = WallPreferences()
        let pending = Task {
            await coordinator.notify(event: event, cameraName: "Test Camera", preferences: preferences) { await latch.wait() }
        }
        defer { latch.release() }
        try await waitFor { latch.isWaiting ? true : nil }
        XCTAssertFalse(coordinator.shouldNotify(event: event, preferences: preferences))
        XCTAssertFalse(coordinator.shouldNotify(event: makeEvent(id: "nearby"), preferences: preferences))
        await coordinator.notify(event: event, cameraName: "Test Camera", preferences: preferences) { nil }
        let request = try await waitFor { center.requests.first }
        XCTAssertTrue(latch.isWaiting)
        XCTAssertNil(request.attachmentData)
        XCTAssertEqual(center.requests.count, 1)
        await pending.value
    }

    func testCoordinatorBoundsHistoryAndRejectsInvalidSnapshotData() async throws {
        let center = MockAlertNotificationCenter()
        let coordinator = AlertNotificationCoordinator(deliverer: center)
        let preferences = WallPreferences(notificationIncludeSnapshots: false, notificationCooldownSecs: 0)
        for index in 0...256 {
            await coordinator.notify(event: makeEvent(id: "id-\(index)"), cameraName: "Camera", preferences: preferences) {
                XCTFail("Snapshot fetching was disabled")
                return nil
            }
        }
        XCTAssertTrue(coordinator.shouldNotify(event: makeEvent(id: "id-0"), preferences: preferences))
        XCTAssertFalse(coordinator.shouldNotify(event: makeEvent(id: "id-1"), preferences: preferences))
        let camera = wallTestCamera("test-camera")
        try await coordinator.sendTestNotification(camera: camera, snapshotData: Data([0, 1, 2]), preferences: WallPreferences())
        XCTAssertNil(center.requests.last?.attachmentData)
        XCTAssertNil(center.requests.last?.attachmentFileExtension)
        XCTAssertTrue(center.requests.last?.identifier.hasPrefix("watchwall.test.") == true)
    }

    func testModelNotifiesForMockPushButNotLoadedEvents() async throws {
        let center = MockAlertNotificationCenter()
        let model = makeModel(center)
        defer { model.disconnect() }
        model.preferences.autoWakeBatteryOnMotion = false
        model.loadEvents()
        XCTAssertFalse(model.events.isEmpty)
        XCTAssertTrue(center.requests.isEmpty)
        XCTAssertEqual(center.categoryRegistrations, 1)
        try await waitFor { model.notificationAuthorizationStatus == .authorized ? true : nil }
        center.status = .denied
        model.requestNotificationAuthorization()
        try await waitFor { model.notificationAuthorizationStatus == .denied ? true : nil }
        XCTAssertEqual(center.authorizationRequests, 1)
        center.status = .authorized
        model.refreshNotificationAuthorizationStatus()
        try await waitFor { model.notificationAuthorizationStatus == .authorized ? true : nil }

        model.simulateBatteryMotionEvent()
        let request = try await waitFor { center.requests.first }
        XCTAssertEqual(request.userInfo["eventId"], model.events.first?.id)
        let jpeg = try XCTUnwrap(request.attachmentData)
        XCTAssertEqual(jpeg.prefix(3), Data([0xFF, 0xD8, 0xFF]))
        XCTAssertNotNil(NSImage(data: jpeg))
        model.loadEvents()
        model.sendTestNotification()
        let testRequest = try await waitFor { center.requests.first { $0.identifier.hasPrefix("watchwall.test.") } }
        XCTAssertEqual(testRequest.attachmentFileExtension, "jpg")
        XCTAssertEqual(center.requests.count, 2)
    }

    func testLiveModelNotifiesOnlyForNewEventsAndFallsBackFromThumbnailToSnapshot() async throws {
        let center = MockAlertNotificationCenter()
        let socket = FakeHubSocket()
        let model = makeModel(center, socket: socket)
        defer { model.disconnect() }
        model.preferences.notificationCooldownSecs = 0
        model.hubURLInput = "https://companion-fixture.example.com"
        model.restClientFactory = { endpoint, tokens, allowInsecure in
            let configuration = URLSessionConfiguration.ephemeral
            configuration.protocolClasses = [CompanionRESTStub.self]
            return HubRESTClient(
                endpoint: endpoint, tokenStore: tokens, configuration: configuration, allowInsecureRemoteTransport: allowInsecure
            )
        }
        XCTAssertTrue(model.connect())
        let camera = wallTestCamera("test-camera")
        try socket.push(.hello(hubVersion: "test", protocolVersion: WatchWallProtocol.version, cameras: [camera], auth: .unconfigured))
        try await waitFor { model.events.contains(CompanionRESTStub.historicalEvent) ? true : nil }
        XCTAssertTrue(center.requests.isEmpty)

        let historicalUpdate = EventRecord(id: CompanionRESTStub.historicalEvent.id, cameraId: camera.id, kind: .ring, occurredAtMs: 100)
        try socket.push(.eventReceived(event: historicalUpdate))
        let fresh = EventRecord(id: "fresh", cameraId: camera.id, kind: .person, occurredAtMs: 200, thumbnailUrl: "/missing.jpg")
        try socket.push(.eventReceived(event: fresh))
        let request = try await waitFor { center.requests.first }
        XCTAssertEqual(request.userInfo["eventId"], fresh.id)
        XCTAssertEqual(request.attachmentData, CompanionRESTStub.cameraSnapshot)
        XCTAssertTrue(model.events.contains(historicalUpdate))
        XCTAssertEqual(center.requests.count, 1)

        let cached = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Cached fixture")
        model.slot(for: camera.id).cachedSnapshotData = cached
        try socket.push(.eventReceived(event: EventRecord(
            id: "cached", cameraId: camera.id, kind: .person, occurredAtMs: 300, thumbnailUrl: "/invalid.jpg"
        )))
        let cachedRequest = try await waitFor { center.requests.first { $0.userInfo["eventId"] == "cached" } }
        XCTAssertEqual(cachedRequest.attachmentData, cached)
    }

    func testNotificationActionsRouteThroughModelAndOnlyExplicitLiveActionWakesBattery() throws {
        let center = MockAlertNotificationCenter()
        let model = makeModel(center)
        defer { model.disconnect() }
        var openedWindows = 0
        model.openMainWindowHandler = { openedWindows += 1 }
        let solarID = "cam-porch-solar"
        let wiredID = try XCTUnwrap(model.visibleWallCameras.first { $0.powerMode == .wired }?.id)
        func route(_ action: NotificationActionKind, cameraId: CameraId = "cam-porch-solar", recordingId: String? = nil) {
            center.onAction?(NotificationRoutePayload(
                eventId: "event-from-banner", cameraId: cameraId, occurredAtMs: 50_000,
                kind: .person, recordingId: recordingId, action: action
            ))
        }

        route(.defaultOpen, recordingId: "clip-from-banner")
        XCTAssertEqual(model.workspaceSection, .timeline)
        XCTAssertEqual(model.selectedEventId, "event-from-banner")
        XCTAssertEqual(model.sdRecordingsCameraId, solarID)
        route(.defaultOpen)
        XCTAssertEqual(model.workspaceSection, .wall)
        XCTAssertEqual(model.focusedCameraId, solarID)
        XCTAssertFalse(model.slot(for: solarID).isBatteryAwake)
        route(.openEvent, cameraId: wiredID)
        XCTAssertEqual(model.workspaceSection, .timeline)
        XCTAssertEqual(model.sdRecordingsCameraId, wiredID)
        route(.openCamera)
        XCTAssertEqual(model.workspaceSection, .wall)
        XCTAssertEqual(model.focusedCameraId, solarID)
        XCTAssertEqual(model.slot(for: solarID).batteryWakeReason, .manualClick)
        route(.openPiP, cameraId: wiredID)
        XCTAssertEqual(model.pipCameraId, wiredID)
        XCTAssertEqual(openedWindows, 4)
        model.togglePiP(cameraId: wiredID)
        XCTAssertFalse(model.isPiPVisible)
    }

    func testSystemNotificationCenterIsSafeInUnbundledTestProcess() async throws {
        let center = SystemAlertNotificationCenter()
        XCTAssertFalse(center.isSupportedInCurrentProcess)
        let status = await center.authorizationStatus()
        let requested = await center.requestAuthorization()
        XCTAssertEqual(status, .unavailableUnbundled)
        XCTAssertEqual(requested, .unavailableUnbundled)
        center.registerCategories()
        let coordinator = AlertNotificationCoordinator(deliverer: center)
        try await coordinator.sendTestNotification(camera: wallTestCamera("camera"), snapshotData: nil, preferences: WallPreferences())
    }

    func testGlobalHotkeyRebindDisableAndCaptureRegistrationFailure() {
        let registrar = MockGlobalHotkeyRegistrar()
        let manager = GlobalHotkeyManager(registrar: registrar)
        let shortcut = GlobalHotkeyShortcut.defaultQuickPeek
        let replacement = GlobalHotkeyShortcut.presets[1]
        var triggers = 0
        manager.apply(enabled: true, shortcut: shortcut) { triggers += 1 }
        XCTAssertTrue(manager.isRegistered)
        XCTAssertEqual(manager.activeShortcut, shortcut)
        registrar.trigger?()
        XCTAssertEqual(triggers, 1)
        manager.apply(enabled: true, shortcut: shortcut) { triggers += 2 }
        registrar.trigger?()
        XCTAssertEqual(triggers, 3)
        XCTAssertEqual(registrar.registrations, [shortcut])

        manager.apply(enabled: true, shortcut: replacement) {}
        XCTAssertEqual(registrar.registrations, [shortcut, replacement])
        XCTAssertEqual(registrar.unregistrations, 1)
        manager.apply(enabled: false, shortcut: replacement) {}
        XCTAssertEqual(registrar.unregistrations, 2)
        XCTAssertFalse(manager.isRegistered)
        XCTAssertNil(manager.activeShortcut)
        XCTAssertNil(registrar.trigger)

        registrar.shouldFail = true
        manager.apply(enabled: true, shortcut: replacement) {}
        XCTAssertFalse(manager.isRegistered)
        XCTAssertNil(manager.activeShortcut)
        XCTAssertEqual(manager.lastError, "Shortcut already registered")
        manager.stop()
        XCTAssertNil(manager.lastError)
    }

    func testModelAppliesGlobalHotkeyPreferencesAndTogglesQuickPeek() {
        let registrar = MockGlobalHotkeyRegistrar()
        let model = makeModel(MockAlertNotificationCenter(), hotkeyManager: GlobalHotkeyManager(registrar: registrar))
        defer { model.disconnect() }
        model.applyGlobalHotkeyPreference()
        XCTAssertTrue(model.isGlobalHotkeyRegistered)
        registrar.trigger?()
        XCTAssertTrue(model.isQuickPeekPresented)
        registrar.trigger?()
        XCTAssertFalse(model.isQuickPeekPresented)
        model.preferences.globalHotkey = GlobalHotkeyShortcut.presets[1]
        XCTAssertEqual(registrar.registrations, [.defaultQuickPeek, GlobalHotkeyShortcut.presets[1]])
        model.preferences.globalHotkeyEnabled = false
        XCTAssertFalse(model.isGlobalHotkeyRegistered)
        XCTAssertNil(model.globalHotkeyStatusMessage)
    }

    private func makeModel(
        _ center: MockAlertNotificationCenter, socket: FakeHubSocket = FakeHubSocket(),
        hotkeyManager: GlobalHotkeyManager = GlobalHotkeyManager()
    ) -> WatchWallAppModel {
        let suite = "WatchWallAppTests.\(UUID())"
        return WatchWallAppModel(
            tokenStore: InMemoryTokenStore(), settingsStore: HubEndpointSettingsStore(suiteName: suite),
            preferencesStore: WallPreferencesStore(suiteName: suite), notificationDeliverer: center,
            globalHotkeyManager: hotkeyManager, transportFactory: { _ in socket }
        )
    }

    private func makeEvent(id: String, cameraId: CameraId = "test-camera", kind: EventKind = .person) -> EventRecord {
        EventRecord(id: id, cameraId: cameraId, kind: kind, occurredAtMs: 100)
    }
}

@MainActor
private final class MockAlertNotificationCenter: AlertNotificationDelivering {
    let isSupportedInCurrentProcess = true
    var onAction: (@MainActor (NotificationRoutePayload) -> Void)?
    var status: NotificationAuthorizationStatus = .authorized
    private(set) var requests: [AlertNotificationRequest] = []
    private(set) var categoryRegistrations = 0
    private(set) var authorizationRequests = 0

    func authorizationStatus() async -> NotificationAuthorizationStatus { status }
    func requestAuthorization() async -> NotificationAuthorizationStatus {
        authorizationRequests += 1
        return status
    }
    func registerCategories() { categoryRegistrations += 1 }
    func deliver(_ request: AlertNotificationRequest) async throws { requests.append(request) }
}

@MainActor
private final class MockGlobalHotkeyRegistrar: GlobalHotkeyRegistering {
    var shouldFail = false
    private(set) var trigger: (@MainActor () -> Void)?
    private(set) var registrations: [GlobalHotkeyShortcut] = []
    private(set) var unregistrations = 0

    func register(shortcut: GlobalHotkeyShortcut, handler: @escaping @MainActor () -> Void) throws {
        if shouldFail { throw RegistrationFailure() }
        registrations.append(shortcut)
        trigger = handler
    }

    func unregister() {
        unregistrations += 1
        trigger = nil
    }

    private struct RegistrationFailure: LocalizedError {
        var errorDescription: String? { "Shortcut already registered" }
    }
}

@MainActor
private final class CompanionSnapshotLatch {
    private var continuation: CheckedContinuation<Data?, Never>?
    var isWaiting: Bool { continuation != nil }

    func wait() async -> Data? {
        await withCheckedContinuation { continuation = $0 }
    }

    func release() {
        continuation?.resume(returning: nil)
        continuation = nil
    }
}

private final class CompanionRESTStub: URLProtocol {
    static let historicalEvent = EventRecord(id: "historical", cameraId: "test-camera", kind: .person, occurredAtMs: 100)
    static let cameraSnapshot = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "REST fixture")

    override class func canInit(with request: URLRequest) -> Bool { true }
    override class func canonicalRequest(for request: URLRequest) -> URLRequest { request }

    override func startLoading() {
        guard let url = request.url else { return }
        do {
            let stub: WallRESTStub.Response
            switch url.path {
            case "/api/v1/events": stub = try .json(EventListResponse(events: [Self.historicalEvent]))
            case "/api/v1/auth/status": stub = try .json(AuthStatusResponse(auth: .unconfigured, updatedAtMs: 1))
            case "/api/v1/cameras/test-camera/snapshot": stub = .jpeg(Self.cameraSnapshot)
            case "/invalid.jpg": stub = .jpeg(Data([0, 1, 2]))
            default: stub = WallRESTStub.Response(data: Data(), contentType: "text/plain", status: 404)
            }
            guard let response = HTTPURLResponse(
                url: url, statusCode: stub.status, httpVersion: "HTTP/1.1", headerFields: ["Content-Type": stub.contentType]
            ) else { throw URLError(.badServerResponse) }
            client?.urlProtocol(self, didReceive: response, cacheStoragePolicy: .notAllowed)
            client?.urlProtocol(self, didLoad: stub.data)
            client?.urlProtocolDidFinishLoading(self)
        } catch {
            client?.urlProtocol(self, didFailWithError: error)
        }
    }

    override func stopLoading() {}
}
