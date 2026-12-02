import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

// MARK: - Shared wall helpers (also used by SingleFocusCameraView)

/// Where a Smart Battery / Solar camera is in its wake cycle.
enum WallBatteryPhase: Equatable {
    case notBattery
    case sleeping
    case waking
    case live

    @MainActor
    init(camera: CameraInfo, slot: CameraStreamSlot?) {
        guard camera.isBatterySolar else {
            self = .notBattery
            return
        }
        let isAwake = slot?.isBatteryAwake == true
        let isStreaming = slot?.activeStream != nil || slot?.isMockStreaming == true
        if !isAwake && !isStreaming {
            self = .sleeping
        } else if (slot?.decoderStats.framesDecoded ?? 0) > 0 {
            self = .live
        } else {
            self = .waking
        }
    }
}

extension CameraBadgeSnapshot {
    /// Builds the overlay snapshot from the camera, its slot, and app-level preferences.
    @MainActor
    static func wall(
        camera: CameraInfo, slot: CameraStreamSlot?, model: WatchWallAppModel, phase: WallBatteryPhase
    ) -> CameraBadgeSnapshot {
        let isSleeping = phase == .sleeping
        let stats = slot?.decoderStats
        let dimensions: VideoDimensions? = stats?.dimensions ?? {
            guard let width = camera.stream.width, let height = camera.stream.height,
                  width > 0, height > 0 else { return nil }
            return VideoDimensions(width: Int32(clamping: width), height: Int32(clamping: height))
        }()
        let isAwake = slot?.isBatteryAwake == true
        return CameraBadgeSnapshot(
            cameraName: camera.name,
            powerMode: camera.powerMode,
            streamState: model.streamState(for: camera),
            activeProfile: isSleeping ? nil : (slot?.activeStream?.profile ?? camera.stream.activeProfile),
            codec: isSleeping ? nil : (slot?.effectiveCodec(telemetry: camera.stream) ?? camera.stream.videoCodec),
            fps: isSleeping ? nil : (slot?.effectiveFps(telemetry: camera.stream) ?? camera.stream.fps.map(Double.init)),
            dimensions: isSleeping ? nil : dimensions,
            bitrateKbps: isSleeping ? nil : camera.stream.bitrateKbps,
            droppedFrames: (stats?.droppedBeforeKeyframe ?? 0) + (stats?.droppedForBackpressure ?? 0),
            batterySolar: camera.batterySolar,
            isHdZoomActive: slot?.isHdZoomActive ?? false,
            isSleepingBatteryTile: isSleeping,
            batteryWakeCountdownSecs: isAwake ? slot?.batteryRemainingSleepSeconds : nil,
            batteryWakeReasonLabel: isAwake ? slot?.batteryWakeReason?.label : nil
        )
    }
}

/// Capsule button used for every control floating over video.
struct WallControlButtonStyle: ButtonStyle {
    var prominent = false
    var active = false
    @Environment(\.isEnabled) private var isEnabled

    private static let accent = Color(red: 0.42, green: 0.86, blue: 0.78)

    func makeBody(configuration: Configuration) -> some View {
        let highlighted = prominent || active
        configuration.label
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(highlighted ? Color.black : Color.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(
                Capsule().fill(highlighted ? Self.accent : Color.black.opacity(0.6))
            )
            .overlay(Capsule().strokeBorder(Color.white.opacity(highlighted ? 0.5 : 0.18), lineWidth: 0.5))
            .opacity(isEnabled ? (configuration.isPressed ? 0.75 : 1) : 0.4)
            .contentShape(Capsule())
    }
}

/// Cached JPEG snapshot, or a dark placeholder when none exists yet.
struct WallSnapshotImage: View {
    let data: Data?
    var contentMode: ContentMode = .fill

    var body: some View {
        ZStack {
            Color(red: 0.05, green: 0.06, blue: 0.08)
            if let data, let image = NSImage(data: data) {
                Image(nsImage: image)
                    .resizable()
                    .aspectRatio(contentMode: contentMode)
            } else {
                WallPlaceholder(symbol: "moon.zzz", caption: "No snapshot yet")
            }
        }
        .clipped()
    }
}

struct WallPlaceholder: View {
    let symbol: String
    let caption: String

    var body: some View {
        VStack(spacing: 6) {
            Image(systemName: symbol)
                .font(.system(size: 26, weight: .light))
            Text(caption)
                .font(.system(size: 12, weight: .medium))
        }
        .foregroundStyle(.white.opacity(0.4))
        .accessibilityElement(children: .combine)
    }
}

struct WallSnapshotFreshness: View {
    let capturedAtMs: UInt64?
    /// Drops the "Snapshot" prefix on narrow tiles.
    var compact = false

    @ViewBuilder
    var body: some View {
        // No fallback text: the snapshot placeholder already says "No snapshot yet".
        if let capturedAtMs {
            let date = Date(timeIntervalSince1970: Double(capturedAtMs) / 1_000)
            // Re-evaluated every 30s so the relative age never stalls on "now".
            TimelineView(.periodic(from: .now, by: 30)) { _ in
                HStack(spacing: 5) {
                    Image(systemName: "camera.fill")
                    if compact {
                        Text(date, format: .relative(presentation: .named))
                    } else {
                        Text("Snapshot")
                        Text(date, format: .relative(presentation: .named))
                    }
                }
                .font(.system(size: 11, weight: .medium))
                .foregroundStyle(.white.opacity(0.78))
                .shadow(color: .black.opacity(0.6), radius: 2, y: 1)
                .lineLimit(1)
                .accessibilityElement(children: .combine)
            }
            .allowsHitTesting(false)
        }
    }
}

/// Label that collapses to an accessible icon-only glyph on narrow tiles.
struct WallLabel: View {
    let title: String
    let symbol: String
    var iconOnly = false

    var body: some View {
        if iconOnly {
            Image(systemName: symbol)
                .accessibilityLabel(title)
        } else {
            Label(title, systemImage: symbol)
        }
    }
}

/// "Sleeps in Ns" pill shown in the bottom bar when the top bar is too narrow to carry it.
struct WallCountdownPill: View {
    let seconds: Int
    /// Why the camera is awake (e.g. "Manual wake"); appended to the tooltip when known.
    var wakeReasonLabel: String?

    var body: some View {
        HStack(spacing: 4) {
            Image(systemName: "timer")
                .foregroundStyle(Color(red: 1.0, green: 0.78, blue: 0.22))
            Text("Sleeps in \(max(seconds, 0))s")
                .monospacedDigit()
                .foregroundStyle(.white)
        }
        .font(.system(size: 11, weight: .semibold))
        .lineLimit(1)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(Color.black.opacity(0.62), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        .help(
            wakeReasonLabel.map { "Camera sleeps in \(max(seconds, 0)) seconds · Woken by \($0)" }
                ?? "Camera sleeps in \(max(seconds, 0)) seconds"
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Sleeps in \(max(seconds, 0)) seconds")
    }
}

struct WallBusyPill: View {
    let text: String
    var onCancel: (() -> Void)?

    var body: some View {
        HStack(spacing: 8) {
            ProgressView().controlSize(.small)
            Text(text)
                .font(.system(size: 12, weight: .semibold))
                .foregroundStyle(.white)
            if let onCancel {
                Button("Cancel", action: onCancel)
                    .buttonStyle(WallControlButtonStyle())
            }
        }
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 12)
        .padding(.vertical, 7)
        .background(Color.black.opacity(0.62), in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.16), lineWidth: 0.5))
        // Without a Cancel button the pill is purely informational, so clicks fall through to the tile.
        .allowsHitTesting(onCancel != nil)
    }
}

// MARK: - Tile

struct CameraTileView: View {
    let camera: CameraInfo
    @Bindable var model: WatchWallAppModel
    let slot: CameraStreamSlot?
    let isSelected: Bool
    let onFocus: () -> Void
    let onOpenTimeline: () -> Void

    @State private var isHovered = false
    @State private var tileWidth: CGFloat = 640

    /// Below this tile width, overlays drop verbose badges and collapse buttons to icons.
    private static let compactWidth: CGFloat = 430

    private var compact: Bool { tileWidth < Self.compactWidth }
    private var phase: WallBatteryPhase { WallBatteryPhase(camera: camera, slot: slot) }

    private var isStreaming: Bool {
        slot?.activeStream != nil || slot?.isMockStreaming == true
    }

    private var framesDecoded: UInt64 { slot?.decoderStats.framesDecoded ?? 0 }

    var body: some View {
        let phase = phase
        // Z-order matters: the click layer sits BEHIND every interactive overlay (busy pill + Cancel,
        // top bar, bottom controls) so none of them is shadowed, and the gradient scrims never
        // swallow clicks.
        ZStack {
            canvas(phase)
            tapLayer
            statusPill(phase)
            overlays(phase)
        }
        .aspectRatio(16.0 / 9.0, contentMode: .fit)
        .clipShape(RoundedRectangle(cornerRadius: 10, style: .continuous))
        .overlay(
            RoundedRectangle(cornerRadius: 10, style: .continuous)
                .strokeBorder(
                    isSelected ? Color(red: 0.42, green: 0.86, blue: 0.78).opacity(0.9) : Color.white.opacity(0.08),
                    lineWidth: isSelected ? 2 : 1
                )
                .allowsHitTesting(false)
        )
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { tileWidth = $0 }
        .onHover { isHovered = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(camera.name)
        .accessibilityAction(named: "Focus") { onFocus() }
        .accessibilityActions {
            if phase == .sleeping {
                Button("Wake Live P2P") { model.wakeBatteryCamera(camera.id, reason: .manualClick) }
            }
        }
    }

    // MARK: Canvas

    @ViewBuilder
    private func canvas(_ phase: WallBatteryPhase) -> some View {
        if camera.isBatterySolar {
            batteryCanvas(phase)
        } else {
            wiredCanvas
        }
    }

    private var wiredCanvas: some View {
        ZStack {
            Color.black
            if let slot {
                VideoDisplayLayerView(controller: slot.videoController, cornerRadius: 10)
                    .allowsHitTesting(false)
            }
            if !isStreaming && framesDecoded == 0 {
                let offline = model.streamState(for: camera) == .offline
                WallPlaceholder(
                    symbol: offline ? "video.slash" : "video.slash.fill",
                    caption: offline ? "Camera offline" : "Live feed idle"
                )
                .allowsHitTesting(false)
            }
        }
    }

    private func batteryCanvas(_ phase: WallBatteryPhase) -> some View {
        ZStack {
            Color.black
            // Hosted while awake so frames render the moment the first keyframe lands.
            if phase != .sleeping, let slot {
                VideoDisplayLayerView(controller: slot.videoController, cornerRadius: 10)
                    .allowsHitTesting(false)
            }
            // The cached JPEG stays up until real frames exist, avoiding a black flash while P2P wakes.
            if phase != .live {
                WallSnapshotImage(data: slot?.cachedSnapshotData)
                    .allowsHitTesting(false)
            }
        }
    }

    /// Busy pills live above the click layer so the "Cancel" button is actually clickable.
    @ViewBuilder
    private func statusPill(_ phase: WallBatteryPhase) -> some View {
        if camera.isBatterySolar {
            if phase == .waking {
                WallBusyPill(text: "Waking live P2P…") {
                    model.sleepBatteryCamera(camera.id)
                }
            }
        } else if isStreaming && framesDecoded == 0 {
            WallBusyPill(text: "Connecting stream…")
        }
    }

    // MARK: Gestures

    /// A transparent layer above the video so taps never depend on the hosted AppKit layer view.
    /// Single click selects; double click enters Single Focus. Selecting never wakes a sleeping camera —
    /// the explicit "Wake Live P2P" button does that.
    private var tapLayer: some View {
        Color.clear
            .contentShape(Rectangle())
            .onTapGesture(count: 2) { onFocus() }
            .onTapGesture { model.selectCamera(camera.id) }
    }

    // MARK: Overlays

    private func overlays(_ phase: WallBatteryPhase) -> some View {
        VStack(spacing: 0) {
            CameraTileTopBar(
                snapshot: .wall(camera: camera, slot: slot, model: model, phase: phase),
                showTelemetryBadges: model.preferences.showTelemetryBadges,
                showDetailedResolution: false,
                compactMode: compact
            )
            Spacer(minLength: 0)
            if phase == .sleeping {
                sleepingBar
            } else {
                activeBar(phase)
            }
        }
    }

    private var scrim: some View {
        LinearGradient(colors: [.clear, .black.opacity(0.68)], startPoint: .top, endPoint: .bottom)
            .allowsHitTesting(false)
    }

    private var sleepingBar: some View {
        let capturedAtMs = slot?.cachedSnapshotCapturedAtMs ?? camera.lastSnapshotAtMs
        return HStack(spacing: 8) {
            WallSnapshotFreshness(capturedAtMs: capturedAtMs, compact: compact)
            Spacer(minLength: 8)
            Button {
                model.wakeBatteryCamera(camera.id, reason: .manualClick)
            } label: {
                WallLabel(title: "Wake Live P2P", symbol: "video.fill", iconOnly: compact)
            }
            .buttonStyle(WallControlButtonStyle(prominent: true))
            .help("Wake the camera and start a live P2P stream")
            .accessibilityLabel("Wake Live P2P")

            Button {
                model.refreshCameraSnapshot(camera.id)
            } label: {
                Image(systemName: "arrow.clockwise")
            }
            .buttonStyle(WallControlButtonStyle())
            .disabled(slot?.isRefreshingSnapshot == true)
            .help("Refresh Snapshot")
            .accessibilityLabel("Refresh Snapshot")

            focusButton
            pipButton
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .padding(.top, 22)
        .frame(maxWidth: .infinity)
        .background(scrim)
    }

    /// Hover controls on the left (hidden until hover, so a selected tile never permanently covers
    /// video) plus always-visible battery pills on the right while a battery camera is live.
    private func activeBar(_ phase: WallBatteryPhase) -> some View {
        HStack(spacing: 8) {
            hoverControls
                .opacity(isHovered ? 1 : 0)
                .allowsHitTesting(isHovered)
                .animation(.easeOut(duration: 0.12), value: isHovered)
            Spacer(minLength: 0)
            if camera.isBatterySolar {
                HStack(spacing: 6) {
                    // Compact tiles can't fit the countdown in the top bar, so it lives here while awake
                    // (both while waking and once live).
                    if compact, let secs = slot?.batteryRemainingSleepSeconds {
                        WallCountdownPill(seconds: secs, wakeReasonLabel: slot?.batteryWakeReason?.label)
                    }
                    if phase == .live {
                        batteryLiveControls
                    }
                }
            }
        }
        .padding(.horizontal, 10)
        .padding(.bottom, 8)
        .padding(.top, 22)
        .frame(maxWidth: .infinity)
        .background(scrim)
    }

    private var batteryLiveControls: some View {
        HStack(spacing: 6) {
            Button {
                model.extendBatteryWake(camera.id)
            } label: {
                WallLabel(title: "Keep Awake", symbol: "timer", iconOnly: compact)
            }
            .buttonStyle(WallControlButtonStyle())
            .help("Reset auto-sleep timer to \(model.effectiveBatteryIdleTimeoutSecs(for: camera)) seconds")
            .accessibilityLabel("Keep Awake")

            Button {
                model.sleepBatteryCamera(camera.id)
            } label: {
                WallLabel(title: "Sleep Now", symbol: "moon.zzz.fill", iconOnly: compact)
            }
            .buttonStyle(WallControlButtonStyle())
            .help("Stop the live stream and let the camera sleep")
            .accessibilityLabel("Sleep Now")
        }
    }

    private var hoverControls: some View {
        HStack(spacing: 8) {
            focusButton
            if !camera.isBatterySolar {
                if model.supportsHdZoom(for: camera) {
                    Button {
                        model.toggleHdZoom(for: camera.id)
                    } label: {
                        WallLabel(title: "2K P2P", symbol: "viewfinder.circle", iconOnly: compact)
                    }
                    .buttonStyle(WallControlButtonStyle(active: slot?.isHdZoomActive == true))
                    .help("Toggle the 2K peer-to-peer stream for sharper zoom")
                    .accessibilityLabel("2K P2P, \(slot?.isHdZoomActive == true ? "on" : "off")")
                }
                if camera.hasCapability(.ptz) {
                    Button(action: onFocus) {
                        WallLabel(title: "PTZ", symbol: "dpad", iconOnly: compact)
                    }
                    .buttonStyle(WallControlButtonStyle())
                    .help("Focus this camera and open the PTZ controls")
                    .accessibilityLabel("PTZ")
                }
            }
            pipButton
            eventsButton
        }
    }

    private var pipButton: some View {
        Button {
            model.openPiP(camera.id)
        } label: {
            WallLabel(title: "PiP", symbol: "pip.enter", iconOnly: compact)
        }
        .buttonStyle(WallControlButtonStyle())
        .help("Pop out this camera in a floating Picture in Picture window")
        .accessibilityLabel("Picture in Picture")
    }

    private var focusButton: some View {
        Button(action: onFocus) {
            WallLabel(title: "Focus", symbol: "viewfinder", iconOnly: compact)
        }
        .buttonStyle(WallControlButtonStyle())
        .help("Focus this camera (double-click)")
        .accessibilityLabel("Focus")
    }

    private var eventsButton: some View {
        Button(action: onOpenTimeline) {
            WallLabel(title: "Events", symbol: "clock.arrow.circlepath", iconOnly: compact)
        }
        .buttonStyle(WallControlButtonStyle())
        .help("Open this camera's events and SD recordings")
        .accessibilityLabel("Events")
    }
}
