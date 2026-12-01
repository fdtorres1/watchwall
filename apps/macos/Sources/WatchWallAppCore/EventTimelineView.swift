import SwiftUI
import WatchWallProtocol

struct EventTimelineView: View {
    @Bindable var model: WatchWallAppModel
    /// Event whose clip the user asked to play; the row shows a spinner while its recordings load.
    @State private var pendingEventPlaybackId: String?

    /// Below this width the list stacks above the playback pane so nothing clips at 960×600.
    private static let sideBySideMinWidth: CGFloat = 660

    private static let kinds: [EventKind] = [
        .motion, .person, .pet, .vehicle, .ring, .sound, .crying,
        .batteryLow, .cameraOffline, .cameraOnline, .unknown,
    ]

    var body: some View {
        VStack(spacing: 0) {
            filters
                .padding(12)
            Divider()
            GeometryReader { proxy in
                if proxy.size.width >= Self.sideBySideMinWidth {
                    HSplitView {
                        eventList
                            .frame(minWidth: 280, idealWidth: 400)
                        playbackPane
                            .frame(minWidth: 340, maxWidth: .infinity, maxHeight: .infinity)
                    }
                } else {
                    VSplitView {
                        eventList
                            .frame(minHeight: 150, idealHeight: 220)
                        playbackPane
                            .frame(maxWidth: .infinity, minHeight: 260, maxHeight: .infinity)
                    }
                }
            }
        }
        .onAppear {
            let needsLiveQuery = model.mode == .liveHub
                && (serverFilters.cameraId != nil || serverFilters.kind != nil || serverFilters.range != .all)
            if !model.isLoadingEvents && (model.events.isEmpty || needsLiveQuery) {
                model.loadEvents(reset: true)
            }
        }
        .onChange(of: serverFilters) {
            if model.mode == .liveHub { model.loadEvents(reset: true) }
        }
        .onChange(of: model.isLoadingRecordings) {
            playRequestedClipIfReady()
        }
        .onChange(of: model.selectedEventId) {
            // Selecting another row abandons any clip load still in flight for the previous event, so the
            // new event's window is fetched instead of being skipped by the pending-playback guard.
            if model.selectedEventId != pendingEventPlaybackId { pendingEventPlaybackId = nil }
            loadRecordingsForSelectedEvent()
        }
        // Stop here (not in SdPlaybackView) so resizing across the split breakpoint, which swaps the
        // HSplitView/VSplitView and recreates the playback pane, never kills an active clip.
        .onDisappear { model.stopSdPlayback() }
    }

    private var playbackPane: some View {
        VStack(alignment: .leading, spacing: 0) {
            if let selectedEvent = model.events.first(where: { $0.id == model.selectedEventId }) {
                eventSummary(selectedEvent)
                Divider()
            }
            SdPlaybackView(model: model)
        }
    }

    private struct ServerFilters: Equatable {
        let cameraId: CameraId?
        let kind: EventKind?
        let range: WatchWallAppModel.EventTimeRange
    }

    private var serverFilters: ServerFilters {
        ServerFilters(cameraId: model.eventFilterCameraId, kind: model.eventFilterKind, range: model.eventFilterTimeRange)
    }

    private var hasFilters: Bool {
        model.eventFilterCameraId != nil || model.eventFilterKind != nil || model.eventFilterTimeRange != .all
            || model.eventOnlyWithRecording || !model.eventSearchText.isEmpty
    }

    private var filters: some View {
        VStack(alignment: .leading, spacing: 8) {
            ViewThatFits(in: .horizontal) {
                HStack(spacing: 12) {
                    cameraPicker
                    kindPicker
                    rangePicker
                    sdClipToggle
                    Spacer(minLength: 0)
                }
                .fixedSize(horizontal: true, vertical: false)
                VStack(alignment: .leading, spacing: 8) {
                    HStack(spacing: 12) {
                        cameraPicker
                        kindPicker
                        Spacer(minLength: 0)
                    }
                    HStack(spacing: 12) {
                        rangePicker
                        sdClipToggle
                        Spacer(minLength: 0)
                    }
                }
            }
            HStack(spacing: 10) {
                TextField("Search events…", text: $model.eventSearchText)
                    .textFieldStyle(.roundedBorder)
                    .frame(maxWidth: 260)
                Button("Refresh", systemImage: "arrow.clockwise") { model.loadEvents(reset: true) }
                if hasFilters {
                    Button("Clear Filters", action: clearFilters)
                }
                Spacer(minLength: 0)
            }
        }
        .controlSize(.small)
    }

    private var cameraPicker: some View {
        Picker("Camera", selection: $model.eventFilterCameraId) {
            Text("All Cameras").tag(nil as CameraId?)
            ForEach(model.cameras, id: \.id) { camera in
                Text(camera.name).tag(Optional(camera.id))
            }
        }
    }

    private var kindPicker: some View {
        Picker("Kind", selection: $model.eventFilterKind) {
            Text("All Kinds").tag(nil as EventKind?)
            ForEach(Self.kinds, id: \.self) { kind in
                Text(EventKindBadge.title(for: kind)).tag(Optional(kind))
            }
        }
    }

    private var rangePicker: some View {
        Picker("Time range", selection: $model.eventFilterTimeRange) {
            Text("All").tag(WatchWallAppModel.EventTimeRange.all)
            Text("Last Hour").tag(WatchWallAppModel.EventTimeRange.lastHour)
            Text("Today").tag(WatchWallAppModel.EventTimeRange.today)
            Text("7 Days").tag(WatchWallAppModel.EventTimeRange.last7Days)
        }
    }

    private var sdClipToggle: some View {
        Toggle("Has SD Clip", isOn: $model.eventOnlyWithRecording)
    }

    private var eventList: some View {
        let events = model.filteredEvents
        return VStack(spacing: 0) {
            if events.isEmpty {
                if model.isLoadingEvents {
                    ProgressView("Loading events…")
                        .frame(maxHeight: .infinity)
                } else {
                    ContentUnavailableView(
                        "No Events",
                        systemImage: "clock",
                        description: hasFilters ? Text("No events match these filters.") : nil
                    )
                }
            } else {
                List(selection: $model.selectedEventId) {
                    ForEach(events, id: \.id) { event in
                        eventRow(event).tag(event.id)
                    }
                }
                .listStyle(.inset)
            }
            if model.eventsNextCursor != nil {
                Divider()
                Button("Load More") { model.loadMoreEvents() }
                    .disabled(model.isLoadingEvents)
                    .padding(10)
            }
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity)
    }

    private func eventRow(_ event: EventRecord) -> some View {
        let camera = model.cameras.first { $0.id == event.cameraId }
        let date = timelineDate(event.occurredAtMs)
        return HStack(spacing: 10) {
            TimelineThumbnail(
                model: model, path: event.thumbnailUrl, cameraId: event.cameraId,
                subtitle: event.kind.rawValue.uppercased()
            )
            VStack(alignment: .leading, spacing: 4) {
                HStack(spacing: 6) {
                    EventKindBadge(kind: event.kind)
                    Text(camera?.name ?? event.cameraId).font(.callout.weight(.medium))
                }
                .lineLimit(1)
                HStack(spacing: 5) {
                    Text(date, format: .dateTime.month().day().hour().minute())
                    Text("·")
                    TimelineView(.periodic(from: .now, by: 30)) { _ in
                        Text(date, format: .relative(presentation: .named))
                    }
                    if let duration = event.durationMs {
                        Text(clipTime(duration))
                            .padding(.horizontal, 5)
                            .background(.primary.opacity(0.08), in: Capsule())
                    }
                }
                .font(.caption.monospacedDigit())
                .foregroundStyle(.secondary)
                .lineLimit(1)
                eventMetadata(event)
            }
            Spacer(minLength: 0)
            if pendingEventPlaybackId == event.id && model.isLoadingRecordings {
                ProgressView()
                    .controlSize(.small)
                    .help("Looking for this event's SD clip…")
                    .accessibilityLabel("Loading clip")
            } else if event.recordingId != nil {
                Button("Play Clip", systemImage: "play.fill") { requestClip(for: event) }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Play Clip")
            } else if camera?.hasCapability(.sdPlayback) == true {
                Button("Clips", systemImage: "film.stack") { browseClips(for: event) }
                    .buttonStyle(.borderless)
                    .labelStyle(.iconOnly)
                    .help("Browse this camera's SD clips around this event")
            }
        }
        .padding(.vertical, 4)
        .contentShape(Rectangle())
    }

    private func eventSummary(_ event: EventRecord) -> some View {
        VStack(alignment: .leading, spacing: 6) {
            HStack {
                Text(model.cameras.first { $0.id == event.cameraId }?.name ?? event.cameraId)
                    .font(.headline)
                EventKindBadge(kind: event.kind)
            }
            Text(timelineDate(event.occurredAtMs), format: .dateTime.year().month().day().hour().minute().second())
                .font(.callout)
                .foregroundStyle(.secondary)
            eventMetadata(event)
        }
        .padding(12)
    }

    @ViewBuilder
    private func eventMetadata(_ event: EventRecord) -> some View {
        if event.label != nil || event.confidence != nil {
            HStack(spacing: 5) {
                if let label = event.label { Text(label) }
                if let confidence = event.confidence { Text(confidence, format: .percent.precision(.fractionLength(0))) }
            }
            .font(.caption)
            .foregroundStyle(.secondary)
            .lineLimit(1)
        }
    }

    private func clearFilters() {
        model.eventFilterCameraId = nil
        model.eventFilterKind = nil
        model.eventFilterTimeRange = .all
        model.eventOnlyWithRecording = false
        model.eventSearchText = ""
    }

    private func requestClip(for event: EventRecord) {
        pendingEventPlaybackId = nil
        let loadedMatch = matchingRecording(for: event)
        model.stopSdPlayback()
        model.openEventInTimeline(event)
        if let loadedMatch {
            model.startSdPlayback(recording: loadedMatch)
        } else {
            pendingEventPlaybackId = event.id
            playRequestedClipIfReady()
        }
    }

    /// Events without a linked recording open the clip browser instead of guessing a clip.
    private func browseClips(for event: EventRecord) {
        pendingEventPlaybackId = nil
        model.stopSdPlayback()
        model.openEventInTimeline(event)
    }

    /// Selecting a row loads that camera's recordings around the event, without auto-playing.
    private func loadRecordingsForSelectedEvent() {
        guard let event = model.events.first(where: { $0.id == model.selectedEventId }),
              pendingEventPlaybackId == nil,
              camera(for: event)?.hasCapability(.sdPlayback) == true else { return }
        // A fetch still in flight is never trusted: fall through so it is cancelled and this event's
        // window is loaded instead. Once loaded, a clip already in the list is just re-selected.
        if model.sdRecordingsCameraId == event.cameraId, !model.isLoadingRecordings {
            if let match = matchingRecording(for: event) {
                model.selectedRecordingId = match.recordingId
                model.clearSdRecordingsFeedback()
                return
            }
            // No loaded clip covers this event: drop the previous event's selection so Play never
            // targets a stale clip, then fetch this event's window (the clip may lie outside the old one).
            model.selectedRecordingId = nil
        }
        let paddingMs: UInt64 = 600_000
        let fromMs = max(event.occurredAtMs, paddingMs) - paddingMs
        let eventEnd = event.occurredAtMs + min(max(event.durationMs ?? 0, 60_000), UInt64.max - event.occurredAtMs)
        let toMs = eventEnd + min(paddingMs, UInt64.max - eventEnd)
        model.loadRecordings(
            for: event.cameraId,
            fromMs: fromMs,
            toMs: toMs,
            selecting: event.recordingId
        )
    }

    private func camera(for event: EventRecord) -> CameraInfo? {
        model.cameras.first { $0.id == event.cameraId }
    }

    private func playRequestedClipIfReady() {
        guard !model.isLoadingRecordings, let eventId = pendingEventPlaybackId else { return }
        pendingEventPlaybackId = nil
        guard let event = model.events.first(where: { $0.id == eventId }),
              model.selectedEventId == event.id, model.sdRecordingsCameraId == event.cameraId,
              model.sdPlaybackState == .idle, let recording = matchingRecording(for: event) else { return }
        model.startSdPlayback(recording: recording)
    }

    private func matchingRecording(for event: EventRecord) -> SdRecording? {
        model.sdRecordings.first { recording in
            guard recording.cameraId == event.cameraId else { return false }
            if let recordingId = event.recordingId { return recording.recordingId == recordingId }
            return recording.startTimeMs <= event.occurredAtMs && event.occurredAtMs <= recording.endTimeMs
        }
    }
}

struct TimelineThumbnail: View {
    let model: WatchWallAppModel
    let path: String?
    let cameraId: CameraId
    let subtitle: String

    var body: some View {
        Color.secondary.opacity(0.12)
            .frame(width: 96, height: 54)
            .overlay {
                if let path, let image = model.thumbnailCache.image(for: path) {
                    Image(nsImage: image)
                        .resizable()
                        .scaledToFill()
                } else {
                    Image(systemName: "video")
                        .foregroundStyle(.secondary)
                }
            }
            .clipShape(.rect(cornerRadius: 5))
            .accessibilityHidden(true)
            .task(id: path) {
                if let path { await model.loadThumbnail(path: path, cameraId: cameraId, subtitle: subtitle) }
            }
    }
}

struct EventKindBadge: View {
    let kind: EventKind

    var body: some View {
        Label(Self.title(for: kind), systemImage: style.symbol)
            .font(.caption2.weight(.semibold))
            .foregroundStyle(style.color)
            .padding(.horizontal, 6)
            .padding(.vertical, 3)
            .background(style.color.opacity(0.12), in: Capsule())
            .fixedSize()
    }

    static func title(for kind: EventKind) -> String {
        kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
    }

    private var style: (symbol: String, color: Color) {
        switch kind {
        case .motion: ("figure.walk.motion", .orange)
        case .person: ("person.fill", .blue)
        case .pet: ("pawprint.fill", .purple)
        case .vehicle: ("car.fill", .indigo)
        case .ring: ("bell.fill", .orange)
        case .sound: ("waveform", .teal)
        case .crying: ("waveform", .pink)
        case .batteryLow: ("battery.25percent", .orange)
        case .cameraOffline: ("video.slash.fill", .red)
        case .cameraOnline: ("video.fill", .green)
        case .unknown: ("questionmark.circle", .secondary)
        }
    }
}

func timelineDate(_ milliseconds: UInt64) -> Date {
    Date(timeIntervalSince1970: Double(milliseconds) / 1_000)
}

func clipTime(_ milliseconds: UInt64) -> String {
    let seconds = milliseconds / 1_000
    return String(format: "%02llu:%02llu", seconds / 60, seconds % 60)
}
