import AppKit
import AVFoundation
import CoreMedia
import Foundation
import os
import SwiftUI
import WatchWallClient
import WatchWallProtocol
@testable import WatchWallVideo
import XCTest
@testable import WatchWallAppCore

@MainActor
final class TimelinePlaybackAuthTests: XCTestCase {
    func testEventFiltersCursorPaginationAndLiveDeduplication() async throws {
        let camera = wallTestCamera("cam-timeline")
        let nowMs = UInt64(Date().timeIntervalSince1970 * 1_000)
        let match = EventRecord(
            id: "event-match", cameraId: camera.id, kind: .person, occurredAtMs: nowMs - 1_000,
            label: "Delivery at gate", recordingId: "clip-match"
        )
        let firstPage = [
            match,
            EventRecord(id: "event-no-clip", cameraId: camera.id, kind: .person, occurredAtMs: nowMs - 2_000, label: "Delivery"),
            EventRecord(id: "event-other-label", cameraId: camera.id, kind: .person, occurredAtMs: nowMs - 3_000,
                        label: "Visitor", recordingId: "clip-visitor"),
            EventRecord(id: "event-old", cameraId: camera.id, kind: .person, occurredAtMs: nowMs - 7_200_000,
                        label: "Delivery", recordingId: "clip-old"),
            EventRecord(id: "event-pet", cameraId: camera.id, kind: .pet, occurredAtMs: nowMs - 4_000,
                        label: "Delivery", recordingId: "clip-pet"),
            EventRecord(id: "event-other-camera", cameraId: "cam-other", kind: .person, occurredAtMs: nowMs - 5_000,
                        label: "Delivery", recordingId: "clip-other"),
        ]
        let olderMatch = EventRecord(
            id: "event-page-two", cameraId: camera.id, kind: .person, occurredAtMs: nowMs - 10_000,
            label: "Delivery at door", recordingId: "clip-page-two"
        )
        let cursor = "page+2/="
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == "/api/v1/events" else { return nil }
            let items = request.url.flatMap { URLComponents(url: $0, resolvingAgainstBaseURL: false)?.queryItems }
            if items?.first(where: { $0.name == "cursor" })?.value == cursor {
                return try .json(EventListResponse(events: [olderMatch, match]))
            }
            return try .json(EventListResponse(events: firstPage, nextCursor: cursor))
        })
        defer { hub.close() }
        let model = hub.model
        model.eventFilterCameraId = camera.id
        model.eventFilterKind = .person
        model.eventFilterTimeRange = .lastHour
        model.eventSearchText = "  dELIVERY "
        model.eventOnlyWithRecording = true

        model.loadEvents()
        try await waitFor { !model.isLoadingEvents && model.eventsNextCursor == cursor ? true : nil }
        XCTAssertEqual(model.events.count, firstPage.count)
        XCTAssertEqual(model.filteredEvents.map(\.id), [match.id])

        model.loadMoreEvents()
        try await waitFor { !model.isLoadingEvents && model.events.contains(olderMatch) ? true : nil }
        XCTAssertNil(model.eventsNextCursor)
        XCTAssertEqual(model.filteredEvents.map(\.id), [match.id, olderMatch.id])
        XCTAssertEqual(model.events.count, firstPage.count + 1)
        let queries = try hub.rest.requests.filter { $0.url?.path == "/api/v1/events" }.map { request in
            XCTAssertEqual(request.httpMethod, "GET")
            let url = try XCTUnwrap(request.url)
            let items = try XCTUnwrap(URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems)
            return Dictionary(uniqueKeysWithValues: items.compactMap { item in item.value.map { (item.name, $0) } })
        }
        let first = try XCTUnwrap(queries.first)
        let since = try XCTUnwrap(first["since_ms"].flatMap { UInt64($0) })
        XCTAssertGreaterThanOrEqual(since, nowMs - 3_600_000)
        XCTAssertLessThanOrEqual(since, UInt64(Date().timeIntervalSince1970 * 1_000) - 3_600_000)
        XCTAssertEqual(first, ["camera_id": camera.id, "kind": "person", "since_ms": String(since), "limit": "50"])
        XCTAssertEqual(queries, [first, first.merging(["cursor": cursor]) { _, new in new }])

        let live = EventRecord(
            id: "event-live", cameraId: camera.id, kind: .person, occurredAtMs: nowMs,
            label: "Delivery now", recordingId: "clip-live"
        )
        let marker = EventRecord(id: "event-marker", cameraId: camera.id, kind: .sound, occurredAtMs: nowMs)
        for event in [match, live, live, marker] {
            try hub.socket.push(.eventReceived(event: event))
        }
        try await waitFor { model.events.first?.id == marker.id ? true : nil }
        XCTAssertEqual(model.filteredEvents.map(\.id), [live.id, match.id, olderMatch.id])
        XCTAssertEqual(model.events.count, firstPage.count + 3)
    }

    func testEnrichedLiveEventUpdatesExistingRecordAndSurvivesReload() async throws {
        let camera = wallTestCamera("cam-enrich")
        let initial = EventRecord(id: "event-1", cameraId: camera.id, kind: .motion, occurredAtMs: 90_000)
        let enriched = EventRecord(
            id: "event-1", cameraId: camera.id, kind: .person, occurredAtMs: 90_500, durationMs: 14_000,
            label: "Person at porch", confidence: 0.92,
            thumbnailUrl: "/api/v1/events/event-1/thumbnail", recordingId: "rec-1"
        )
        let postReload = EventRecord(
            id: "event-1", cameraId: camera.id, kind: .person, occurredAtMs: 90_500, durationMs: 15_000,
            label: "Confirmed person", confidence: 0.96,
            thumbnailUrl: "/api/v1/events/event-1/thumbnail", recordingId: "rec-1"
        )
        let releaseReload = DispatchSemaphore(value: 0)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == "/api/v1/events" else { return nil }
            guard releaseReload.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return try .json(EventListResponse(events: [initial]))
        })
        defer {
            releaseReload.signal()
            hub.close()
        }
        let model = hub.model
        model.eventOnlyWithRecording = true

        try hub.socket.push(.eventReceived(event: initial))
        try await waitFor { model.events == [initial] ? true : nil }
        XCTAssertTrue(model.filteredEvents.isEmpty)

        try hub.socket.push(.eventReceived(event: enriched))
        try await waitFor { model.events.first?.recordingId == "rec-1" ? true : nil }
        XCTAssertEqual(model.events, [enriched])
        XCTAssertEqual(model.filteredEvents, [enriched])

        model.loadEvents(reset: true)
        try await waitFor { hub.rest.requests.contains { $0.url?.path == "/api/v1/events" } ? true : nil }
        try hub.socket.push(.eventReceived(event: postReload))
        try await waitFor { model.events.first?.label == "Confirmed person" ? true : nil }
        releaseReload.signal()

        try await waitFor { !model.isLoadingEvents ? true : nil }
        XCTAssertEqual(model.events, [postReload])
        XCTAssertEqual(model.filteredEvents, [postReload])
    }

    func testLiveThumbnailCoalescesConcurrentRequestsAndMockThumbnailIsGenerated() async throws {
        let camera = wallTestCamera("cam-thumbnail")
        let path = "/api/v1/events/event-test/thumbnail"
        let jpeg = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Test thumbnail", width: 160, height: 90)
        let releaseResponse = DispatchSemaphore(value: 0)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == path else { return nil }
            guard releaseResponse.wait(timeout: .now() + 5) == .success else { throw URLError(.timedOut) }
            return .jpeg(jpeg)
        })
        defer { hub.close() }
        let first = Task { await hub.model.loadThumbnail(path: path, cameraId: camera.id, subtitle: "LIVE TEST") }
        defer {
            first.cancel()
            releaseResponse.signal()
        }
        try await waitFor { hub.rest.requests.contains { $0.url?.path == path } ? true : nil }
        var secondRequested = false
        let second = Task {
            secondRequested = true
            await hub.model.loadThumbnail(path: path, cameraId: camera.id, subtitle: "LIVE TEST")
        }
        defer { second.cancel() }
        try await waitFor { secondRequested ? true : nil }
        releaseResponse.signal()
        await first.value
        await second.value
        let image = try XCTUnwrap(hub.model.thumbnailCache.image(for: path))
        XCTAssertEqual(image.size, CGSize(width: 160, height: 90))
        await hub.model.loadThumbnail(path: path, cameraId: camera.id)
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == path }.map(\.httpMethod), ["GET"])

        let mock = makeWallTestModel()
        await mock.loadThumbnail(path: path, cameraId: "cam-living-room", subtitle: "MOCK TEST")
        let mockImage = try XCTUnwrap(mock.thumbnailCache.image(for: path))
        XCTAssertEqual(mockImage.size, CGSize(width: 320, height: 180))
    }

    func testThumbnailCacheKeepsAtMost120ImagesAndEvictsLeastRecentlyUsed() {
        let cache = ThumbnailCache()
        let jpeg = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Test thumbnail", width: 64, height: 36)
        for index in 0..<120 {
            cache.store(imageData: jpeg, for: "thumbnail-\(index)")
        }
        XCTAssertNotNil(cache.image(for: "thumbnail-0"))
        cache.store(imageData: jpeg, for: "thumbnail-120")

        XCTAssertNotNil(cache.image(for: "thumbnail-0"))
        XCTAssertNil(cache.image(for: "thumbnail-1"))
        XCTAssertNotNil(cache.image(for: "thumbnail-120"))
        XCTAssertEqual((0...120).filter { cache.image(for: "thumbnail-\($0)") != nil }.count, 120)
        cache.clear()
        XCTAssertNil(cache.image(for: "thumbnail-0"))
        XCTAssertNil(cache.image(for: "thumbnail-120"))
    }

    func testThumbnailCacheRejectsOverLimitBytesAndDownsamplesLargeImages() throws {
        let cache = ThumbnailCache()
        let jpeg = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: "Large thumbnail", width: 1280, height: 720)
        let byteLimit = 4 * 1024 * 1024
        var padded = jpeg
        padded.append(Data(repeating: 0, count: byteLimit - jpeg.count))
        cache.store(imageData: padded, for: "at-limit")
        padded.append(0)
        cache.store(imageData: padded, for: "too-large")
        XCTAssertNil(cache.image(for: "too-large"))

        cache.store(imageData: jpeg, for: "scaled")
        let image = try XCTUnwrap(cache.image(for: "scaled"))
        let representation = try XCTUnwrap(image.representations.first)
        XCTAssertEqual(representation.pixelsWide, 320)
        XCTAssertEqual(representation.pixelsHigh, 180)
        XCTAssertNotNil(cache.image(for: "at-limit"))
    }

    func testOpeningEventQueriesBoundedRecordingWindowAndReportsMissingClip() async throws {
        let camera = wallTestCamera("cam-event-recordings")
        let recording = sampleRecording(cameraId: camera.id)
        let path = "/api/v1/cameras/\(camera.id)/recordings"
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == path else { return nil }
            return try .json(SdRecordingListResponse(cameraId: camera.id, recordings: [recording]))
        })
        defer { hub.close() }
        let model = hub.model
        let event = EventRecord(
            id: "event-no-clip", cameraId: camera.id, kind: .person, occurredAtMs: 2_000_000,
            durationMs: 90_000, recordingId: "missing-clip"
        )
        model.openEventInTimeline(event)
        try await waitFor { model.sdRecordingsFeedbackMessage }
        XCTAssertEqual(model.workspaceSection, .timeline)
        XCTAssertEqual(model.selectedEventId, event.id)
        XCTAssertEqual(model.sdRecordings, [recording])
        XCTAssertNil(model.selectedRecordingId)
        XCTAssertEqual(model.sdRecordingsFeedbackMessage, "No SD clip found for this event.")

        let request = try XCTUnwrap(hub.rest.requests.first { $0.url?.path == path })
        let url = try XCTUnwrap(request.url)
        let items = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems
        XCTAssertEqual(items, [URLQueryItem(name: "from_ms", value: "1400000"), URLQueryItem(name: "to_ms", value: "2690000")])
        model.selectedRecordingId = recording.recordingId
        XCTAssertNil(model.sdRecordingsFeedbackMessage)

        let earlyEvent = EventRecord(id: "early", cameraId: camera.id, kind: .motion, occurredAtMs: 100_000,
                                     recordingId: "missing-clip")
        model.openEventInTimeline(earlyEvent)
        try await waitFor { model.sdRecordingsFeedbackMessage }
        let earlyURL = try XCTUnwrap(hub.rest.requests.last { $0.url?.path == path }?.url)
        XCTAssertEqual(URLComponents(url: earlyURL, resolvingAgainstBaseURL: false)?.queryItems, [
            URLQueryItem(name: "from_ms", value: "0"), URLQueryItem(name: "to_ms", value: "760000"),
        ])
        model.clearSdRecordingsFeedback()
        XCTAssertNil(model.sdRecordingsFeedbackMessage)
    }

    func testLivePlaybackClampsPositiveOffsetsAndHandlesZeroStreamStopAcknowledgements() async throws {
        let camera = wallTestCamera("cam-sd")
        let recording = sampleRecording(cameraId: camera.id)
        let path = "/api/v1/cameras/\(camera.id)/recordings"
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard request.url?.path == path else { return nil }
            return try .json(SdRecordingListResponse(cameraId: camera.id, recordings: [recording]))
        })
        defer { hub.close() }
        let model = hub.model
        XCTAssertFalse(model.canSeekSdPlayback)
        model.loadRecordings(for: camera.id)
        try await waitFor { !model.isLoadingRecordings && model.sdRecordings == [recording] ? true : nil }
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == path }.map(\.httpMethod), ["GET"])

        model.startSdPlayback(recording: recording, startOffsetMs: 500)
        XCTAssertEqual(model.sdPlaybackStartOffsetMs, 0)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 0)
        XCTAssertEqual(model.sdPlaybackState, .starting)
        let first = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "sd-a", streamId: 80)
        let frames = try StartupFrames(streamId: first.streamId)
        try hub.socket.push(frames.all + [frames.nextIDR])
        try await waitFor { model.sdDecoderStats.framesDecoded == 2 ? true : nil }
        try await waitFor { model.sdPlaybackElapsedMs == 67 ? true : nil }
        XCTAssertEqual(model.sdVideoController.stats, model.sdDecoderStats)
        XCTAssertEqual(model.slot(for: camera.id).decoderStats.framesDecoded, 0)

        let seekIndex = hub.socket.sent.count
        model.seekSdPlayback(toOffsetMs: 900)
        let seekStop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: first.sessionId))
        let stopId = try await hub.requestId(for: seekStop, after: seekIndex)
        XCTAssertEqual(model.activeSdPlaybackSession, first)
        XCTAssertFalse(hub.socket.sent.dropFirst(seekIndex).contains { $0.message == startMessage(recording: recording, offset: 0) })
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: first.sessionId, streamId: 0), requestId: stopId)
        let second = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "sd-b",
                                               streamId: 81, after: seekIndex)
        let seekMessages = hub.socket.sent.dropFirst(seekIndex).map(\.message)
        XCTAssertEqual(Array(seekMessages.filter(isPlayback).prefix(2)), [
            seekStop, startMessage(recording: recording, offset: 0),
        ])
        XCTAssertEqual(model.sdPlaybackStartOffsetMs, 0)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 0)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 0)
        try hub.socket.push(StartupFrames(streamId: second.streamId).all)
        try await waitFor { model.sdDecoderStats.framesDecoded == 1 ? true : nil }

        model.stopSdPlayback()
        let manualStop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: second.sessionId))
        let manualStopId = try await hub.requestId(for: manualStop)
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: second.sessionId, streamId: 0),
                            requestId: manualStopId)
        XCTAssertEqual(model.sdPlaybackState, .idle)
        try await waitFor { model.activeSdPlaybackSession == nil ? true : nil }
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 0)

        let restartIndex = hub.socket.sent.count
        model.startSdPlayback(recording: recording)
        let third = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "sd-c",
                                              streamId: 81, after: restartIndex)
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: third.sessionId, streamId: 0))
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertNil(model.activeSdPlaybackSession)
    }

    func testReplacementWaitsForInFlightStartAndItsStopAcknowledgement() async throws {
        let camera = wallTestCamera("cam-sd-serialized")
        let recording = sampleRecording(cameraId: camera.id)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false)
        defer { hub.close() }
        let model = hub.model
        let start = startMessage(recording: recording, offset: 0)
        model.startSdPlayback(recording: recording)
        let originalId = try await hub.requestId(for: start)
        let replacementIndex = hub.socket.sent.count
        model.startSdPlayback(recording: recording)
        try await passControlBarrier(camera: camera, in: hub)
        XCTAssertTrue(hub.socket.sent.dropFirst(replacementIndex).map(\.message).filter(isPlayback).isEmpty)

        let orphan = SdPlaybackSession(
            sessionId: "orphan", cameraId: camera.id, recordingId: recording.recordingId, streamId: 82, startedAtMs: 1
        )
        try hub.socket.push(.sdPlaybackStarted(session: orphan), requestId: originalId)
        let stop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: orphan.sessionId))
        let stopId = try await hub.requestId(for: stop, after: replacementIndex)
        try await passControlBarrier(camera: camera, in: hub)
        XCTAssertEqual(model.sdPlaybackState, .starting)
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(hub.socket.sent.dropFirst(replacementIndex).map(\.message).filter(isPlayback), [stop])

        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: orphan.sessionId, streamId: 0), requestId: stopId)
        _ = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "replacement",
                                      streamId: 83, after: replacementIndex)
        XCTAssertEqual(hub.socket.sent.dropFirst(replacementIndex).map(\.message).filter(isPlayback), [stop, start])
    }

    func testDisconnectSendsPlaybackStopBeforeClosingSocket() async throws {
        let camera = wallTestCamera("cam-sd-disconnect")
        let recording = sampleRecording(cameraId: camera.id)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        hub.model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "disconnect", streamId: 84)
        let stop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: session.sessionId))
        hub.socket.suspendNextSend(of: stop)
        defer { hub.socket.resumeSuspendedSend() }
        hub.model.disconnect()
        try await waitFor { clock.pendingDurations == [.seconds(2)] ? true : nil }
        try await waitFor { hub.socket.isSendSuspended ? true : nil }
        XCTAssertFalse(hub.socket.isClosed)
        let stopId = try await hub.requestId(for: stop)
        hub.socket.resumeSuspendedSend()
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0),
                            requestId: stopId)
        try await waitFor { hub.socket.isClosed ? true : nil }
        XCTAssertEqual(hub.model.sdPlaybackState, .idle)
        XCTAssertNil(hub.model.activeSdPlaybackSession)
    }

    func testDisconnectStopsLatePlaybackStartAndWaitsForStopAcknowledgement() async throws {
        let camera = wallTestCamera("cam-sd-late-start")
        let recording = sampleRecording(cameraId: camera.id)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model
        let start = startMessage(recording: recording, offset: 0)
        hub.socket.suspendNextSend(of: start)
        defer { hub.socket.resumeSuspendedSend() }
        model.startSdPlayback(recording: recording)
        try await waitFor { hub.socket.isSendSuspended ? true : nil }
        let startId = try await hub.requestId(for: start)

        model.disconnect()
        XCTAssertEqual(model.connectionState, .disconnected)
        XCTAssertEqual(model.sdPlaybackState, .idle)
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertNil(model.activePlaybackRecording)
        XCTAssertTrue(model.slotsByCameraId.isEmpty)
        try await waitFor { clock.pendingDurations == [.seconds(16)] ? true : nil }
        clock.advance(by: .seconds(2))
        XCTAssertEqual(clock.pendingDurations, [.seconds(14)])
        XCTAssertFalse(hub.socket.isClosed)

        let session = SdPlaybackSession(
            sessionId: "late-start", cameraId: camera.id, recordingId: recording.recordingId,
            streamId: 84, startedAtMs: 60_000
        )
        try hub.socket.push(.sdPlaybackStarted(session: session), requestId: startId)
        let stop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: session.sessionId))
        let stopId = try await hub.requestId(for: stop)
        XCTAssertFalse(hub.socket.isClosed)

        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0),
                            requestId: stopId)
        try await waitFor { hub.socket.isClosed ? true : nil }
        XCTAssertEqual(model.sdPlaybackState, .idle)
        XCTAssertNil(model.activeSdPlaybackSession)
    }

    func testDisconnectTimesOutWhenPlaybackStartDoesNotReceiveAReply() async throws {
        let camera = wallTestCamera("cam-sd-unanswered-start")
        let recording = sampleRecording(cameraId: camera.id)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model
        let timeout = Duration.milliseconds(50)
        model.playbackDisconnectPendingStartTimeout = timeout
        let start = startMessage(recording: recording, offset: 0)
        model.startSdPlayback(recording: recording)
        _ = try await hub.requestId(for: start)

        model.disconnect()
        XCTAssertEqual(model.connectionState, .disconnected)
        XCTAssertEqual(model.sdPlaybackState, .idle)
        XCTAssertFalse(hub.socket.isClosed)
        try await waitFor { clock.pendingDurations == [timeout] ? true : nil }
        clock.advance(by: timeout)
        try await waitFor { hub.socket.isClosed ? true : nil }
        XCTAssertEqual(hub.socket.sent.map(\.message).filter(isPlayback), [start])
    }

    func testDisconnectTimesOutWhilePlaybackStopSendIsSuspended() async throws {
        let camera = wallTestCamera("cam-sd-suspended-stop")
        let recording = sampleRecording(cameraId: camera.id)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model
        let timeout = Duration.milliseconds(250)
        model.playbackDisconnectStopTimeout = timeout
        model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0,
                                                sessionId: "suspended-stop", streamId: 84)
        let stop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: session.sessionId))
        hub.socket.suspendNextSend(of: stop)
        defer { hub.socket.resumeSuspendedSend() }

        model.disconnect()
        _ = try await hub.requestId(for: stop)
        try await waitFor { clock.pendingDurations == [timeout] ? true : nil }
        clock.advance(by: timeout)
        try await waitFor { hub.socket.isClosed ? true : nil }
        XCTAssertFalse(hub.socket.isSendSuspended)
        XCTAssertEqual(model.sdPlaybackState, .idle)
    }

    func testActivePlaybackRecordingSurvivesSameCameraRecordingReloadAndEnd() async throws {
        let camera = wallTestCamera("cam-sd-reload")
        let first = sampleRecording(cameraId: camera.id)
        let second = SdRecording(recordingId: "next-clip", cameraId: camera.id, startTimeMs: 70_000,
                                 endTimeMs: 75_000, durationMs: 5_000)
        let path = "/api/v1/cameras/\(camera.id)/recordings"
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, handler: { request, _ in
            guard let url = request.url, url.path == path else { return nil }
            let from = URLComponents(url: url, resolvingAgainstBaseURL: false)?.queryItems?.first { $0.name == "from_ms" }
            return try .json(SdRecordingListResponse(cameraId: camera.id, recordings: [from == nil ? first : second]))
        })
        defer { hub.close() }
        let model = hub.model
        model.loadRecordings(for: camera.id, selecting: first.recordingId)
        try await waitFor { model.selectedRecordingId == first.recordingId ? true : nil }
        model.startSdPlayback(recording: first)
        XCTAssertEqual(model.activePlaybackRecording, first)
        let session = try await confirmPlayback(in: hub, recording: first, offset: 0, sessionId: "reload", streamId: 88)

        model.loadRecordings(for: camera.id, fromMs: second.startTimeMs, selecting: second.recordingId)
        try await waitFor { model.selectedRecordingId == second.recordingId ? true : nil }
        XCTAssertEqual(model.sdRecordings, [second])
        XCTAssertEqual(model.activePlaybackRecording, first)
        XCTAssertEqual(model.activeSdPlaybackSession, session)

        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0))
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertEqual(model.activePlaybackRecording, first)
        model.stopSdPlayback()
        XCTAssertNil(model.activePlaybackRecording)
        XCTAssertEqual(model.selectedRecordingId, second.recordingId)
    }

    func testBurstPlaybackDrainsMediaBeforeControlEndCanFinishPlayback() async throws {
        let camera = wallTestCamera("cam-sd-burst")
        let recording = sampleRecording(cameraId: camera.id)
        let gatedMedia = AsyncStream<ScopedMediaFrame>.makeStream()
        var sourceMedia: AsyncStream<ScopedMediaFrame>?
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, configureModel: { model in
            model.makeLiveMediaFrameStream = { manager in
                sourceMedia = await manager.makeScopedMediaFrameStream(maxBufferedFrames: 120, finishOnDisconnect: true)
                return gatedMedia.stream
            }
        })
        defer {
            gatedMedia.continuation.finish()
            hub.close()
        }
        let model = hub.model
        XCTAssertEqual(model.sdVideoController.timingMode, .timedPresentation)
        model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "burst", streamId: 85)
        let frames = try StartupFrames(streamId: session.streamId)
        let tail = try (1...12).map { index in
            try MediaFrame(streamId: session.streamId, codec: .h264, flags: frames.nextIDR.header.flags,
                           ptsUs: UInt64(index) * 67_000, payload: frames.nextIDR.payload)
        }
        let eos = MediaFrame.endOfStream(streamId: session.streamId, codec: .h264, ptsUs: 13 * 67_000)
        try hub.socket.push(frames.all + tail + [eos])
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0))
        try await passControlBarrier(camera: camera, in: hub)
        XCTAssertEqual(model.sdPlaybackState, .playing)
        XCTAssertEqual(model.activeSdPlaybackSession, session)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 0)

        let source = try XCTUnwrap(sourceMedia)
        let feeder = Task {
            for await frame in source {
                gatedMedia.continuation.yield(frame)
                if frame.frame.header.flags.isEndOfStream { break }
            }
        }
        defer { feeder.cancel() }
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 13)
        XCTAssertEqual(model.sdPlaybackElapsedMs, recording.durationMs)
        XCTAssertTrue(model.sdDecoderStats.isEnded)
    }

    func testLivePlaybackStaysPlayingUntilFutureTimedTailPresents() async throws {
        let camera = wallTestCamera("cam-sd-timed-end")
        let recording = sampleRecording(cameraId: camera.id, durationMs: 46_000)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model

        let timebase = try await startPlaybackWithTimedTail(
            in: hub, camera: camera, recording: recording, tailPtsUs: 45_000_000
        )
        try await waitFor { clock.pendingDurations == [.seconds(30)] ? true : nil }
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(model.sdPlaybackState, .playing)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 0)
        XCTAssertTrue(model.sdDecoderStats.isEnded)

        XCTAssertEqual(CMTimebaseSetTime(timebase, time: CMTime(value: 30, timescale: 1)), noErr)
        clock.advance(by: .seconds(30))
        try await waitFor { clock.pendingDurations == [.seconds(15)] ? true : nil }
        try await waitFor { model.sdPlaybackElapsedMs == 30_000 ? true : nil }
        XCTAssertEqual(model.sdPlaybackState, .playing)

        XCTAssertEqual(CMTimebaseSetTime(timebase, time: CMTime(value: 44, timescale: 1)), noErr)
        clock.advance(by: .seconds(14))
        try await waitFor { model.sdPlaybackElapsedMs == 44_000 ? true : nil }
        XCTAssertEqual(model.sdPlaybackState, .playing)
        XCTAssertEqual(CMTimebaseSetTime(timebase, time: CMTime(value: 45, timescale: 1)), noErr)
        clock.advance(by: .seconds(1))
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertEqual(model.sdPlaybackElapsedMs, recording.durationMs)
    }

    func testLivePlaybackReportsStalledDisplayClockAsError() async throws {
        let camera = wallTestCamera("cam-sd-stalled-clock")
        let recording = sampleRecording(cameraId: camera.id, durationMs: 46_000)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model
        let timebase = try await startPlaybackWithTimedTail(
            in: hub, camera: camera, recording: recording, tailPtsUs: 45_000_000
        )

        try await waitFor { clock.pendingDurations == [.seconds(30)] ? true : nil }
        XCTAssertEqual(CMTimebaseSetTime(timebase, time: CMTime(value: 30, timescale: 1)), noErr)
        clock.advance(by: .seconds(30))
        try await waitFor { clock.pendingDurations == [.seconds(15)] ? true : nil }
        clock.advance(by: .seconds(15))
        try await waitFor { clock.pendingDurations == [.seconds(15)] ? true : nil }
        XCTAssertEqual(model.sdPlaybackState, .playing)
        clock.advance(by: .seconds(15))

        let state = try await waitFor { model.sdPlaybackState == .playing ? nil : model.sdPlaybackState }
        XCTAssertEqual(state, .error("Playback clock stalled before reaching the end of the clip."))
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(model.activePlaybackRecording, recording)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 30_000)
        XCTAssertEqual(model.sdVideoController.pendingTimedCount, 0)
        XCTAssertTrue(clock.pendingDurations.isEmpty)
    }

    func testPlaybackReportsRendererFailureWhenEndMarkerArrives() async throws {
        try await assertPlaybackRendererFailure(.endMarker)
    }

    func testPlaybackReportsDecodeFailureNotificationBeforeEndMarkerWithoutFailedStatus() async throws {
        try await assertPlaybackRendererFailure(.preEndDecodeNotification)
    }

    func testPlaybackReportsRendererFailureWhenReadinessCallbackWakesAfterEndMarker() async throws {
        try await assertPlaybackRendererFailure(.readinessCallback)
    }

    func testPlaybackReportsRendererFailureAfterEndMarkerWithoutReadinessCallback() async throws {
        try await assertPlaybackRendererFailure(.observer)
    }

    func testPlaybackReportsDecodeFailureNotificationAfterEndMarkerWithoutFailedStatus() async throws {
        try await assertPlaybackRendererFailure(.decodeNotification)
    }

    func testStopSdPlaybackCancelsPendingTimedTailCompletion() async throws {
        let camera = wallTestCamera("cam-sd-timed-cancel")
        let recording = sampleRecording(cameraId: camera.id)
        let clock = PlaybackTestClock()
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false, sleep: clock.sleep)
        defer { hub.close() }
        let model = hub.model

        _ = try await startPlaybackWithTimedTail(in: hub, camera: camera, recording: recording, tailPtsUs: 2_000_000)
        try await waitFor { clock.pendingDurations == [.seconds(2)] ? true : nil }
        XCTAssertEqual(model.sdPlaybackState, .playing)

        model.stopSdPlayback()
        try await waitFor { clock.pendingDurations.isEmpty ? true : nil }
        clock.advance(by: .seconds(2))
        try await passControlBarrier(camera: camera, in: hub)
        XCTAssertEqual(model.sdPlaybackState, .idle)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 0)
        XCTAssertNil(model.activePlaybackRecording)
        XCTAssertFalse(model.sdDecoderStats.isEnded)
        XCTAssertFalse(hub.socket.sent.contains {
            if case .stopSdPlayback = $0.message { return true }
            return false
        })
    }

    func testPlaybackBuffersFramesAndEndMarkerThatArriveBeforeStartAcknowledgement() async throws {
        let camera = wallTestCamera("cam-sd-early-media")
        let recording = sampleRecording(cameraId: camera.id)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false)
        defer { hub.close() }
        let model = hub.model
        model.startSdPlayback(recording: recording)
        let requestId = try await hub.requestId(for: startMessage(recording: recording, offset: 0))
        let session = SdPlaybackSession(
            sessionId: "early-media", cameraId: camera.id, recordingId: recording.recordingId, streamId: 87, startedAtMs: 1
        )
        let subscription = StreamSubscriptionInstance(streamId: session.streamId, sequence: 1)
        let frames = try StartupFrames(streamId: session.streamId)
        let eos = MediaFrame.endOfStream(streamId: session.streamId, codec: .h264, ptsUs: 134_000)
        for frame in frames.all + [frames.nextIDR, eos] {
            model.renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        }
        XCTAssertEqual(model.sdPlaybackState, .starting)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 0)

        try hub.socket.push(.sdPlaybackStarted(session: session), requestId: requestId)
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 2)
        XCTAssertTrue(model.sdDecoderStats.isEnded)
        XCTAssertNil(model.activeSdPlaybackSession)
    }

    func testFiniteMockSdPlaybackDecodesAndEndsAtRecordingDuration() async throws {
        let model = makeWallTestModel()
        defer { model.stopSdPlayback() }
        let recording = sampleRecording(cameraId: "cam-living-room", durationMs: 220)
        XCTAssertTrue(model.canSeekSdPlayback)
        model.startSdPlayback(recording: recording, startOffsetMs: 50)
        XCTAssertEqual(model.sdPlaybackStartOffsetMs, 50)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 50)
        try await waitFor { model.sdPlaybackState == .ended ? true : nil }
        XCTAssertGreaterThan(model.sdDecoderStats.framesDecoded, 0)
        XCTAssertEqual(model.sdPlaybackElapsedMs, recording.durationMs)
        XCTAssertNil(model.activeSdPlaybackSession)
    }

    func testCaptchaAndTwoFactorUseRestAndUpdateAuthAttention() async throws {
        let captcha = captchaChallenge()
        let twoFactor = twoFactorChallenge()
        let authenticated = AuthState.authenticated(authenticatedAtMs: 10_000)
        let submissions = OSAllocatedUnfairLock(initialState: [AuthChallengeSubmission]())
        let hub = try await WallTestHub(cameras: [], auth: .captchaRequired(challenge: captcha),
                                        autoStartWallOnConnect: false, handler: { request, body in
            guard request.url?.path == "/api/v1/auth/challenge", request.httpMethod == "POST" else { return nil }
            let submission = try WatchWallJSON.makeDecoder().decode(AuthChallengeSubmission.self, from: body)
            submissions.withLock { $0.append(submission) }
            switch submission {
            case .captcha:
                return try .json(AuthChallengeResponse(accepted: true, auth: .twoFactorRequired(challenge: twoFactor)))
            case .twoFactor:
                return try .json(AuthChallengeResponse(accepted: true, auth: authenticated))
            }
        })
        defer { hub.close() }
        let model = hub.model
        XCTAssertEqual(model.authState, .captchaRequired(challenge: captcha))
        XCTAssertTrue(model.requiresAuthAttention)

        model.submitCaptcha(challengeId: captcha.challengeId, answer: "  TEST  ")
        try await waitFor { !model.isSubmittingAuthChallenge && model.authState == .twoFactorRequired(challenge: twoFactor)
            ? true : nil }
        XCTAssertTrue(model.requiresAuthAttention)
        XCTAssertFalse(model.authFeedbackIsError)

        model.submitTwoFactor(challengeId: twoFactor.challengeId, code: " 123456 ")
        try await waitFor { !model.isSubmittingAuthChallenge && model.authState == authenticated ? true : nil }
        XCTAssertFalse(model.requiresAuthAttention)
        XCTAssertFalse(model.authFeedbackIsError)
        XCTAssertEqual(submissions.withLock { $0 }, [
            .captcha(challengeId: captcha.challengeId, answer: "TEST"),
            .twoFactor(challengeId: twoFactor.challengeId, code: "123456"),
        ])
        XCTAssertEqual(hub.rest.requests.filter { $0.url?.path == "/api/v1/auth/challenge" }.map(\.httpMethod), ["POST", "POST"])
        XCTAssertFalse(hub.socket.sent.contains { if case .submitAuthChallenge = $0.message { true } else { false } })

        let failed = AuthState.failed(code: "test_failure", message: "Synthetic failure", retryable: true)
        try hub.socket.push(.authStateChanged(auth: failed, bridgeConnected: true, updatedAtMs: 15_000))
        try await waitFor { model.authState == failed ? true : nil }
        XCTAssertTrue(model.requiresAuthAttention)
        XCTAssertTrue(model.bridgeConnected)
        try hub.socket.push(.authStateChanged(auth: authenticated, bridgeConnected: true, updatedAtMs: 16_000))
        try await waitFor { model.authState == authenticated ? true : nil }
        XCTAssertFalse(model.requiresAuthAttention)
    }

    func testWallPreferencesPersistAndClampInitialUpdatedAndStoredValues() throws {
        let suite = "WatchWallAppTests.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        let store = WallPreferencesStore(suiteName: suite)
        defer { store.clear() }
        XCTAssertEqual(store.load(), WallPreferences())
        var preferences = WallPreferences(
            defaultBatteryIdleTimeoutSecs: 1, autoWakeBatteryOnMotion: false, showTelemetryBadges: false,
            ptzStepDurationMs: 2_500, ptzSpeed: 99, presetLabelsByCamera: ["cam-test": ["preset-1": "Gate"]]
        )
        XCTAssertEqual(preferences.defaultBatteryIdleTimeoutSecs, 10)
        XCTAssertEqual(preferences.ptzSpeed, 3)
        XCTAssertEqual(preferences.ptzStepDurationMs, 2_000)
        preferences.defaultBatteryIdleTimeoutSecs = 1_000
        preferences.ptzSpeed = 0
        preferences.ptzStepDurationMs = 1
        store.save(preferences)

        let loaded = WallPreferencesStore(suiteName: suite).load()
        XCTAssertEqual(loaded, preferences)
        XCTAssertEqual(loaded.defaultBatteryIdleTimeoutSecs, 300)
        XCTAssertEqual(loaded.ptzSpeed, 1)
        XCTAssertEqual(loaded.ptzStepDurationMs, 50)

        defaults.set(Data(#"{"defaultBatteryIdleTimeoutSecs":999,"ptzSpeed":0}"#.utf8), forKey: WallPreferencesStore.defaultKey)
        XCTAssertEqual(store.load(), WallPreferences(defaultBatteryIdleTimeoutSecs: 300, ptzSpeed: 1))
    }

    func testAppViewsLayOutInHostingViews() throws {
        _ = NSApplication.shared
        let model = makeWallTestModel()
        let camera = try XCTUnwrap(model.cameras.first)
        defer {
            model.stopMockWall()
            model.stopSdPlayback()
        }
        model.loadEvents()
        model.loadRecordings(for: camera.id)
        let window = NSWindow(
            contentRect: NSRect(x: 0, y: 0, width: 1_000, height: 700),
            styleMask: [.borderless], backing: .buffered, defer: false
        )
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }
        assertHosts(ContentView(model: model), in: window)
        assertHosts(CameraWallView(model: model), in: window)
        assertHosts(
            SingleFocusCameraView(camera: camera, model: model, slot: model.slot(for: camera.id), onOpenTimeline: {}),
            in: window
        )
        assertHosts(EventTimelineView(model: model), in: window)
        assertHosts(SdPlaybackView(model: model), in: window)
        assertHosts(SettingsView(model: model), in: window)
        let states: [AuthState] = [
            .authenticated(authenticatedAtMs: 10_000),
            .captchaRequired(challenge: captchaChallenge()),
            .twoFactorRequired(challenge: twoFactorChallenge()),
            .failed(code: "test_failure", message: "Synthetic auth failure", retryable: true),
        ]
        for state in states {
            assertHosts(AuthChallengeView(
                authState: state, bridgeConnected: true, updatedAtMs: 10_000, isLiveHubMode: true, isConnected: true,
                isRefreshing: false, isSubmitting: false, feedbackMessage: nil, feedbackIsError: false,
                onRefresh: {}, onSubmitCaptcha: { _, _ in }, onSubmitTwoFactor: { _, _ in }
            ), in: window, requiresNonZeroFittingSize: true)
        }
        assertHosts(PtzControlOverlay(
            cameraName: "Test PTZ camera", supportsHdZoom: true, isHdZoomActive: false, digitalZoomScale: 1,
            ptzSpeed: 2, presetLabels: ["preset-1": "Gate"], activePresetId: "preset-1", isSweeping: false,
            feedbackMessage: "Test result", feedbackIsError: false, highlightedDirection: .left,
            virtualPositionText: "0° pan, 0° tilt", onStep: { _ in }, onStop: {}, onPreset: { _ in },
            onSweep360: {}, onCalibrate: {}, onSpeedChange: { _ in }, onToggleHdZoom: {},
            onDigitalZoomChange: { _ in }, onResetDigitalZoom: {}
        ), in: window, requiresNonZeroFittingSize: true)
    }

    func testMountedWallAndFocusMoveDisplayLayerAndLeavingTimelineStopsPlayback() async throws {
        _ = NSApplication.shared
        let camera = wallTestCamera("cam-mounted")
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false)
        defer { hub.close() }
        let model = hub.model
        let displayLayer = model.slot(for: camera.id).videoController.displayLayer
        let frame = NSRect(x: 0, y: 0, width: 1200, height: 800)
        let window = NSWindow(contentRect: frame, styleMask: [.titled], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let hostingView = NSHostingView(rootView: ContentView(model: model))
        window.contentView = hostingView
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        func displayHost(in view: NSView) -> NSView? {
            if let parent = displayLayer.superlayer, view.layer === parent { return view }
            return view.subviews.lazy.compactMap { displayHost(in: $0) }.first
        }

        let gridHost = try await waitFor {
            hostingView.layoutSubtreeIfNeeded()
            return displayHost(in: hostingView)
        }
        XCTAssertTrue(gridHost.window === window)
        model.enterSingleFocus(camera.id)
        let focusHost = try await waitFor {
            hostingView.layoutSubtreeIfNeeded()
            guard let host = displayHost(in: hostingView), host !== gridHost else { return nil as NSView? }
            return host
        }
        XCTAssertTrue(focusHost.window === window)
        model.exitSingleFocus()
        let returnedHost = try await waitFor {
            hostingView.layoutSubtreeIfNeeded()
            guard let host = displayHost(in: hostingView), host !== focusHost else { return nil as NSView? }
            return host
        }
        XCTAssertTrue(returnedHost.window === window)
        XCTAssertTrue(displayLayer.superlayer === returnedHost.layer)

        model.workspaceSection = .timeline
        try await waitFor {
            hostingView.layoutSubtreeIfNeeded()
            return displayLayer.superlayer == nil ? true : nil
        }
        let recording = sampleRecording(cameraId: camera.id)
        model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "mounted", streamId: 86)
        model.workspaceSection = .wall
        XCTAssertEqual(model.sdPlaybackState, .idle)
        let stop = WsClientMessage.stopSdPlayback(request: .init(cameraId: camera.id, sessionId: session.sessionId))
        let stopId = try await hub.requestId(for: stop)
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0),
                            requestId: stopId)
        try await waitFor { model.activeSdPlaybackSession == nil ? true : nil }
    }

    func testMountedTimelineKeepsPlayingAcrossSplitResize() async throws {
        _ = NSApplication.shared
        let camera = wallTestCamera("cam-timeline-resize")
        let recording = sampleRecording(cameraId: camera.id)
        let hub = try await WallTestHub(cameras: [camera], autoStartWallOnConnect: false)
        defer { hub.close() }
        let model = hub.model
        model.workspaceSection = .timeline
        let size = NSSize(width: 760, height: 700)
        let window = NSWindow(contentRect: NSRect(origin: .zero, size: size),
                              styleMask: [.titled, .resizable], backing: .buffered, defer: false)
        window.isReleasedWhenClosed = false
        window.alphaValue = 0
        let host = NSHostingView(rootView: EventTimelineView(model: model))
        host.sizingOptions = []
        window.contentView = host
        window.orderFront(nil)
        defer {
            window.orderOut(nil)
            window.contentView = nil
            window.close()
        }

        let display = model.sdVideoController.displayLayer
        func playbackHost(width: CGFloat, previous: CALayer? = nil) async throws -> CALayer {
            window.setContentSize(NSSize(width: width, height: size.height))
            return try await waitFor {
                host.layoutSubtreeIfNeeded()
                guard host.bounds.width == width, let layer = display.superlayer, layer !== previous else { return nil }
                return layer
            }
        }

        let wide = try await playbackHost(width: 760)
        model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "resize", streamId: 90)
        try hub.socket.push(StartupFrames(streamId: session.streamId).all)
        try await waitFor { model.sdDecoderStats.framesDecoded == 1 ? true : nil }

        let narrow = try await playbackHost(width: 580, previous: wide)
        XCTAssertEqual(model.sdPlaybackState, .playing)
        _ = try await playbackHost(width: 760, previous: narrow)
        XCTAssertEqual(model.sdPlaybackState, .playing)
        XCTAssertEqual(model.activeSdPlaybackSession, session)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 1)
    }

    private func passControlBarrier(camera: CameraInfo, in hub: WallTestHub) async throws {
        let event = EventRecord(id: UUID().uuidString, cameraId: camera.id, kind: .person, occurredAtMs: 1)
        try hub.socket.push(.eventReceived(event: event))
        try await waitFor { hub.model.events.contains(event) ? true : nil }
    }

    private enum RendererFailureDelivery {
        case endMarker
        case preEndDecodeNotification
        case readinessCallback
        case observer
        case decodeNotification
    }

    private func assertPlaybackRendererFailure(_ delivery: RendererFailureDelivery) async throws {
        let readinessAction: BlockedPlaybackRenderer.ReadinessAction = switch delivery {
        case .endMarker: .failStatus
        case .preEndDecodeNotification: .decodeNotification
        case .readinessCallback, .observer, .decodeNotification: .none
        }
        let renderer = BlockedPlaybackRenderer(readinessAction: readinessAction)
        let controller = VideoLayerController(timingMode: .timedPresentation, renderer: renderer)
        let suite = "WatchWallAppTests.\(UUID())"
        let settings = HubEndpointSettingsStore(suiteName: suite)
        let preferences = WallPreferencesStore(suiteName: suite)
        let model = WatchWallAppModel(
            tokenStore: InMemoryTokenStore(), settingsStore: settings, preferencesStore: preferences,
            autoStartWallOnConnect: false, exclusiveSingleSelection: false,
            sleep: { try await Task.sleep(for: $0) }, sdVideoController: controller,
            transportFactory: { _ in FakeHubSocket() }
        )
        defer {
            model.stopSdPlayback()
            settings.clear()
            preferences.clear()
        }
        let reportFailure = try XCTUnwrap(controller.onTimedPlaybackFailed)
        var failures: [String] = []
        controller.onTimedPlaybackFailed = { message in
            failures.append(message)
            reportFailure(message)
        }
        let recording = sampleRecording(cameraId: "cam-living-room", durationMs: 50)
        model.startSdPlayback(recording: recording)

        let expectedMessage: String
        if delivery == .endMarker || delivery == .preEndDecodeNotification {
            expectedMessage = "Video renderer failed before completing playback."
        } else {
            try await waitFor { model.sdDecoderStats.isEnded ? true : nil }
            XCTAssertEqual(model.sdPlaybackState, .playing)
            XCTAssertEqual(controller.pendingTimedCount, 1)
            let drain = try XCTUnwrap(renderer.readyCallback)
            switch delivery {
            case .endMarker, .preEndDecodeNotification:
                preconditionFailure("Handled above")
            case .readinessCallback:
                renderer.status = .failed
                drain()
                expectedMessage = "Video renderer failed before draining remaining frames."
            case .observer:
                renderer.status = .failed
                expectedMessage = "Video renderer failed while finishing playback."
            case .decodeNotification:
                renderer.simulateDecodeFailureNotification()
                expectedMessage = "Video renderer failed while finishing playback."
            }
        }

        let state = try await waitFor {
            model.sdPlaybackState == .starting || model.sdPlaybackState == .playing ? nil : model.sdPlaybackState
        }
        XCTAssertEqual(failures, [expectedMessage])
        XCTAssertEqual(state, .error(expectedMessage))
        XCTAssertNil(model.activeSdPlaybackSession)
        XCTAssertEqual(model.activePlaybackRecording, recording)
        XCTAssertEqual(model.sdPlaybackElapsedMs, 0)
        XCTAssertEqual(model.sdDecoderStats.framesDecoded, 1)
        XCTAssertEqual(controller.pendingTimedCount, 0)
        XCTAssertNil(renderer.readyCallback)
        XCTAssertEqual(renderer.stopRequestCount, 1)
        XCTAssertEqual(renderer.flushes, [true, false])
        if delivery == .preEndDecodeNotification {
            XCTAssertEqual(renderer.status, .rendering)
        }
    }

    private func startPlaybackWithTimedTail(
        in hub: WallTestHub, camera: CameraInfo, recording: SdRecording, tailPtsUs: UInt64
    ) async throws -> CMTimebase {
        let model = hub.model
        model.startSdPlayback(recording: recording)
        let session = try await confirmPlayback(in: hub, recording: recording, offset: 0, sessionId: "future-tail", streamId: 89)
        let frames = try StartupFrames(streamId: session.streamId)
        try hub.socket.push(frames.all)
        try await waitFor { model.sdDecoderStats.framesDecoded == 1 ? true : nil }
        let timebase = try XCTUnwrap(model.sdVideoController.displayLayer.controlTimebase)
        XCTAssertEqual(CMTimebaseSetRate(timebase, rate: 0), noErr)
        XCTAssertEqual(CMTimebaseSetTime(timebase, time: .zero), noErr)

        let tail = try MediaFrame(streamId: session.streamId, codec: .h264, flags: frames.nextIDR.header.flags,
                                  ptsUs: tailPtsUs, payload: frames.nextIDR.payload)
        try hub.socket.push([tail, .endOfStream(streamId: session.streamId, codec: .h264, ptsUs: tailPtsUs + 100_000)])
        try hub.socket.push(.sdPlaybackStopped(cameraId: camera.id, sessionId: session.sessionId, streamId: 0))
        try await passControlBarrier(camera: camera, in: hub)
        return timebase
    }

    private func sampleRecording(cameraId: CameraId, durationMs: UInt64 = 3_000) -> SdRecording {
        SdRecording(
            recordingId: "test-clip", cameraId: cameraId, startTimeMs: 50_000,
            endTimeMs: 50_000 + durationMs, durationMs: durationMs, triggerKind: .person, storagePath: "clips/test-clip"
        )
    }

    private func startMessage(recording: SdRecording, offset: UInt64) -> WsClientMessage {
        .startSdPlayback(request: .init(
            cameraId: recording.cameraId, recordingId: recording.recordingId,
            startOffsetMs: offset, storagePath: recording.storagePath
        ))
    }

    private func isPlayback(_ message: WsClientMessage) -> Bool {
        switch message {
        case .startSdPlayback, .stopSdPlayback: true
        default: false
        }
    }

    private func confirmPlayback(
        in hub: WallTestHub, recording: SdRecording, offset: UInt64, sessionId: String, streamId: UInt32, after index: Int = 0
    ) async throws -> SdPlaybackSession {
        let startId = try await hub.requestId(for: startMessage(recording: recording, offset: offset), after: index)
        let session = SdPlaybackSession(
            sessionId: sessionId, cameraId: recording.cameraId, recordingId: recording.recordingId,
            streamId: streamId, startedAtMs: 60_000
        )
        try hub.socket.push(.sdPlaybackStarted(session: session), requestId: startId)
        try await waitFor { hub.model.activeSdPlaybackSession == session ? true : nil }
        XCTAssertEqual(hub.model.sdPlaybackState, .playing)
        return session
    }

    private func captchaChallenge() -> CaptchaChallenge {
        let image = MockCatalog.makeSyntheticCaptchaPNG(code: "TEST")
        return CaptchaChallenge(challengeId: "test-captcha", imageBase64: image.base64, mimeType: image.mimeType)
    }

    private func twoFactorChallenge() -> TwoFactorChallenge {
        TwoFactorChallenge(challengeId: "test-2fa", method: .email, destinationHint: "u***@example.com")
    }

    private func assertHosts<Hosted: View>(
        _ view: Hosted,
        in window: NSWindow,
        requiresNonZeroFittingSize: Bool = false,
        file: StaticString = #filePath,
        line: UInt = #line
    ) {
        let host = NSHostingView(rootView: view)
        host.sizingOptions = []
        host.frame = NSRect(x: 0, y: 0, width: 1_000, height: 700)
        window.contentView = host
        host.layoutSubtreeIfNeeded()
        XCTAssertEqual(host.bounds.size, NSSize(width: 1_000, height: 700), "\(Hosted.self)", file: file, line: line)
        let hostSize = host.fittingSize
        XCTAssertTrue(hostSize.width.isFinite && hostSize.height.isFinite, "\(Hosted.self)", file: file, line: line)
        if requiresNonZeroFittingSize {
            let measured = NSHostingView(rootView: view)
            measured.frame = NSRect(x: 0, y: 0, width: 1_000, height: 700)
            measured.layoutSubtreeIfNeeded()
            let size = measured.fittingSize
            XCTAssertTrue(size.width.isFinite && size.height.isFinite, "\(Hosted.self)", file: file, line: line)
            XCTAssertGreaterThan(size.width, 0, "\(Hosted.self)", file: file, line: line)
            XCTAssertGreaterThan(size.height, 0, "\(Hosted.self)", file: file, line: line)
        }
    }
}

@MainActor
private final class BlockedPlaybackRenderer: VideoSampleBufferRendering {
    enum ReadinessAction {
        case none
        case failStatus
        case decodeNotification
    }

    var status: AVQueuedSampleBufferRenderingStatus = .rendering {
        didSet {
            guard oldValue != .failed, status == .failed, let failureHandler,
                  let observedGeneration = recordFailure?({ true }) else { return }
            Task { @MainActor in failureHandler(observedGeneration) }
        }
    }
    let isReadyForMoreMediaData = false
    private let readinessAction: ReadinessAction
    private(set) var readyCallback: (@Sendable () -> Void)?
    private(set) var stopRequestCount = 0
    private(set) var flushes: [Bool] = []
    private var recordFailure: (@Sendable (@Sendable () -> Bool) -> UInt64?)?
    private var failureHandler: (@MainActor @Sendable (UInt64) -> Void)?

    init(readinessAction: ReadinessAction) {
        self.readinessAction = readinessAction
    }

    func enqueue(_ sampleBuffer: CMSampleBuffer) {
        XCTFail("A blocked renderer cannot accept samples")
    }

    func requestMediaDataWhenReady(on queue: DispatchQueue, using block: @escaping @Sendable () -> Void) {
        readyCallback = block
        switch readinessAction {
        case .none: break
        case .failStatus: status = .failed
        case .decodeNotification: simulateDecodeFailureNotification()
        }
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

    func simulateDecodeFailureNotification() {
        guard let observedGeneration = recordFailure?({ true }) else { return }
        failureHandler?(observedGeneration)
    }

    func flush(removingDisplayedImage: Bool, completionHandler: (@Sendable () -> Void)?) {
        flushes.append(removingDisplayedImage)
        completionHandler?()
    }
}

private final class PlaybackTestClock: Sendable {
    private struct Wait: Sendable {
        let deadline: Duration
        let continuation: AsyncStream<Void>.Continuation
    }

    private struct State: Sendable {
        var now: Duration = .zero
        var waits: [UUID: Wait] = [:]
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    var pendingDurations: [Duration] {
        state.withLock { state in state.waits.values.map { $0.deadline - state.now }.sorted() }
    }

    func sleep(for duration: Duration) async throws {
        let (stream, continuation) = AsyncStream<Void>.makeStream(bufferingPolicy: .bufferingOldest(1))
        let id = UUID()
        state.withLock { $0.waits[id] = Wait(deadline: $0.now + duration, continuation: continuation) }
        defer { state.withLock { $0.waits[id] = nil } }
        var iterator = stream.makeAsyncIterator()
        _ = await iterator.next()
        try Task.checkCancellation()
    }

    func advance(by duration: Duration) {
        let ready = state.withLock { state in
            state.now += duration
            let ready = state.waits.filter { $0.value.deadline <= state.now }
            for id in ready.keys { state.waits[id] = nil }
            return ready.values.map(\.continuation)
        }
        for continuation in ready {
            continuation.yield(())
            continuation.finish()
        }
    }
}
