import SwiftUI
import WatchWallProtocol
import WatchWallVideo

struct SdPlaybackView: View {
    @Bindable var model: WatchWallAppModel
    @State private var scrubPositionMs: Double?
    @State private var isScrubbing = false

    private var playbackCameras: [CameraInfo] {
        model.cameras.filter { $0.hasCapability(.sdPlayback) }
    }

    private var selectedRecording: SdRecording? {
        model.sdRecordings.first { $0.recordingId == model.selectedRecordingId }
    }

    /// The clip the stage, transport, and replay actions describe: the one actually loaded in the player
    /// while playback is active (the user may have since selected a different row), else the selection.
    private var displayRecording: SdRecording? {
        if model.sdPlaybackState != .idle {
            return model.activePlaybackRecording ?? selectedRecording
        }
        return selectedRecording
    }

    private var canStop: Bool {
        model.sdPlaybackState == .starting || model.sdPlaybackState == .playing
    }

    var body: some View {
        ScrollView {
            VStack(alignment: .leading, spacing: 12) {
                cameraControls
                stage
                transport
                feedbackBanner
                Divider()
                recordingsList
            }
            .padding(12)
        }
        .onAppear { loadDefaultCamera() }
        .onChange(of: playbackCameras.map(\.id)) { loadDefaultCamera() }
        .onChange(of: model.selectedRecordingId) { scrubPositionMs = nil }
    }

    private var cameraControls: some View {
        let cameraSelection = Binding<CameraId?>(
            get: { playbackCameras.first { $0.id == model.sdRecordingsCameraId }?.id },
            set: { if let id = $0 { model.loadRecordings(for: id) } }
        )
        return HStack {
            Picker("SD camera", selection: cameraSelection) {
                if cameraSelection.wrappedValue == nil {
                    Text(playbackCameras.isEmpty ? "No SD cameras" : "Select Camera").tag(nil as CameraId?)
                }
                ForEach(playbackCameras, id: \.id) { camera in
                    Text(camera.name).tag(Optional(camera.id))
                }
            }
            .disabled(playbackCameras.isEmpty)
            Spacer()
            Button("Refresh Clips", systemImage: "arrow.clockwise") {
                if let id = model.sdRecordingsCameraId { model.loadRecordings(for: id) }
            }
            .disabled(model.sdRecordingsCameraId == nil || model.isLoadingRecordings)
        }
    }

    private var stage: some View {
        Color.black
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .overlay { VideoDisplayLayerView(controller: model.sdVideoController, cornerRadius: 10) }
            .overlay { stageOverlay.padding(16) }
            .overlay(alignment: .top) { stageHeader.padding(10) }
            .environment(\.colorScheme, .dark)
            .clipShape(.rect(cornerRadius: 10))
    }

    private var stageHeader: some View {
        HStack(alignment: .top, spacing: 6) {
            VStack(alignment: .leading, spacing: 4) {
                Text("SD PLAYBACK")
                    .font(.caption2.weight(.bold))
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.indigo, in: Capsule())
                if let recording = displayRecording {
                    Text(timelineDate(recording.startTimeMs), format: .dateTime.month().day().hour().minute())
                        .font(.caption)
                        .padding(4)
                        .background(.black.opacity(0.7), in: .rect(cornerRadius: 4))
                }
            }
            Spacer(minLength: 0)
            if model.sdDecoderStats.codec != nil {
                Text(decoderDetails)
                    .font(.caption.monospacedDigit())
                    .padding(.horizontal, 8)
                    .padding(.vertical, 4)
                    .background(.black.opacity(0.7), in: Capsule())
            }
        }
        .foregroundStyle(.white)
        .allowsHitTesting(false)
    }

    private var decoderDetails: String {
        let stats = model.sdDecoderStats
        let codec: String? = switch stats.codec {
        case .h264: "H.264"
        case .h265: "H.265"
        case .aac: "AAC"
        case nil: nil
        }
        let resolution = stats.dimensions.map { "\($0.width)×\($0.height)" }
        let fps = stats.measuredFps.map { "\($0.formatted(.number.precision(.fractionLength(1)))) FPS" }
        return [codec, resolution, fps].compactMap { $0 }.joined(separator: " · ")
    }

    @ViewBuilder
    private var stageOverlay: some View {
        switch model.sdPlaybackState {
        case .idle:
            Text("Select a recording below to play from camera SD card")
                .foregroundStyle(.white.opacity(0.75))
                .multilineTextAlignment(.center)
        case .starting:
            ProgressView("Loading SD recording…")
                .padding(12)
                .background(.regularMaterial, in: .rect(cornerRadius: 8))
        case .playing:
            EmptyView()
        case .ended:
            VStack(spacing: 8) {
                Text("Playback finished")
                    .padding(.horizontal, 10)
                    .padding(.vertical, 6)
                    .background(.regularMaterial, in: Capsule())
                Button("Replay", systemImage: "arrow.counterclockwise") { playSelection() }
                    .disabled(displayRecording == nil)
            }
        case .error(let message):
            VStack(spacing: 8) {
                Label(message, systemImage: "exclamationmark.triangle.fill")
                    .foregroundStyle(.orange)
                    .multilineTextAlignment(.center)
                    .padding(10)
                    .background(.regularMaterial, in: .rect(cornerRadius: 8))
                Button("Retry", systemImage: "arrow.clockwise") {
                    playSelection(offset: model.sdPlaybackStartOffsetMs)
                }
                .disabled(displayRecording == nil)
            }
        }
    }

    private var transport: some View {
        let duration = displayRecording?.durationMs ?? 0
        let elapsed = scrubPositionMs.map { clipOffset($0, duration: duration) }
            ?? min(model.sdPlaybackElapsedMs, duration)
        return VStack(alignment: .leading, spacing: 4) {
            HStack(spacing: 10) {
                playbackButton
                if model.canSeekSdPlayback {
                    scrubSlider(duration: duration)
                } else {
                    // Live hub playback can't seek yet, so show progress only and say so.
                    ProgressView(value: Double(min(elapsed, duration)), total: Double(max(duration, 1)))
                        .progressViewStyle(.linear)
                        .accessibilityLabel("Playback progress")
                }
                Text("\(clipTime(elapsed)) / \(clipTime(duration))")
                    .font(.caption.monospacedDigit())
                    .foregroundStyle(.secondary)
                    .fixedSize()
            }
            if !model.canSeekSdPlayback {
                Text("Live SD playback starts from beginning of clip")
                    .font(.caption)
                    .foregroundStyle(.secondary)
            }
        }
    }

    @ViewBuilder
    private var playbackButton: some View {
        if canStop {
            Button("Stop", systemImage: "stop.fill") {
                scrubPositionMs = nil
                model.stopSdPlayback()
            }
        } else {
            let ended = model.sdPlaybackState == .ended
            Button(ended ? "Replay" : "Play", systemImage: ended ? "arrow.counterclockwise" : "play.fill") {
                playSelection()
            }
            .disabled(displayRecording == nil)
        }
    }

    private func scrubSlider(duration: UInt64) -> some View {
        Slider(
            value: Binding(
                get: { scrubPositionMs ?? Double(min(model.sdPlaybackElapsedMs, duration)) },
                set: { position in
                    if isScrubbing {
                        scrubPositionMs = position
                    } else {
                        model.seekSdPlayback(toOffsetMs: clipOffset(position, duration: duration))
                    }
                }
            ),
            in: 0 ... Double(max(duration, 1))
        ) {
            Text("Playback position")
        } onEditingChanged: { editing in
            isScrubbing = editing
            guard !editing, let position = scrubPositionMs else { return }
            scrubPositionMs = nil
            model.seekSdPlayback(toOffsetMs: clipOffset(position, duration: duration))
        }
        .labelsHidden()
        .disabled(duration == 0)
    }

    /// Explains when an event's clip wasn't found, with a way to dismiss it.
    @ViewBuilder
    private var feedbackBanner: some View {
        if let message = model.sdRecordingsFeedbackMessage {
            HStack(alignment: .top, spacing: 8) {
                Image(systemName: "info.circle.fill").foregroundStyle(.orange)
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Spacer(minLength: 8)
                Button("Dismiss", systemImage: "xmark") { model.clearSdRecordingsFeedback() }
                    .labelStyle(.iconOnly)
                    .buttonStyle(.borderless)
                    .help("Dismiss")
            }
            .padding(10)
            .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
            .accessibilityElement(children: .contain)
        }
    }

    private func clipOffset(_ position: Double, duration: UInt64) -> UInt64 {
        position >= Double(duration) ? duration : UInt64(max(position, 0))
    }

    private var recordingsList: some View {
        LazyVStack(alignment: .leading, spacing: 8) {
            Text("SD Recordings").font(.headline)
            if model.isLoadingRecordings {
                ProgressView("Loading clips…").controlSize(.small)
            }
            if model.sdRecordings.isEmpty && !model.isLoadingRecordings {
                Text(model.sdRecordingsCameraId == nil ? "Select an SD camera to browse recordings." : "No recordings found.")
                    .foregroundStyle(.secondary)
            }
            ForEach(model.sdRecordings, id: \.recordingId) { recording in
                Button {
                    scrubPositionMs = nil
                    model.startSdPlayback(recording: recording)
                } label: {
                    recordingRow(recording)
                }
                .buttonStyle(.plain)
                .help("Play recording")
            }
        }
    }

    private func recordingRow(_ recording: SdRecording) -> some View {
        let isActive = recording.recordingId == model.activePlaybackRecording?.recordingId
            && (model.sdPlaybackState == .playing || model.sdPlaybackState == .starting)
        return HStack(spacing: 10) {
            TimelineThumbnail(
                model: model, path: recording.thumbnailUrl, cameraId: recording.cameraId,
                subtitle: recording.triggerKind?.rawValue.uppercased() ?? "SD RECORDING"
            )
            VStack(alignment: .leading, spacing: 5) {
                Text(timelineDate(recording.startTimeMs), format: .dateTime.month().day().hour().minute().second())
                    .font(.callout.weight(.medium))
                HStack(spacing: 6) {
                    if let kind = recording.triggerKind { EventKindBadge(kind: kind) }
                    Text(clipTime(recording.durationMs)).monospacedDigit()
                    if let size = recording.sizeBytes {
                        Text(ByteCountFormatter.string(fromByteCount: Int64(clamping: size), countStyle: .file))
                    }
                }
                .font(.caption)
                .foregroundStyle(.secondary)
            }
            Spacer(minLength: 0)
            if isActive {
                Label(model.sdPlaybackState == .starting ? "Loading" : "Playing", systemImage: "waveform")
                    .font(.caption)
                    .foregroundStyle(.tint)
            } else {
                Label("Play", systemImage: "play.fill").labelStyle(.iconOnly)
            }
        }
        .padding(6)
        .background(.primary.opacity(0.05), in: .rect(cornerRadius: 6))
        .contentShape(Rectangle())
    }

    private func loadDefaultCamera() {
        if model.sdRecordingsCameraId == nil, let camera = playbackCameras.first {
            model.loadRecordings(for: camera.id)
        }
    }

    private func playSelection(offset: UInt64 = 0) {
        guard let recording = displayRecording else { return }
        scrubPositionMs = nil
        model.startSdPlayback(recording: recording, startOffsetMs: offset)
    }
}
