import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

/// One camera filling the workspace, with PTZ HUD, digital zoom, battery controls, and scoped keyboard shortcuts.
struct SingleFocusCameraView: View {
    let camera: CameraInfo
    @Bindable var model: WatchWallAppModel
    let slot: CameraStreamSlot?
    let onOpenTimeline: () -> Void

    /// Keyboard focus lives on the video stage only, so typing in other panes never triggers PTZ.
    @FocusState private var isViewportFocused: Bool
    @State private var showsPtzHud = true
    @State private var panStart: CGSize?
    @State private var isFullScreen = false

    private static let zoomSteps: [CGFloat] = [1, 1.5, 2, 3]

    private var phase: WallBatteryPhase { WallBatteryPhase(camera: camera, slot: slot) }
    private var hasPtz: Bool { camera.hasCapability(.ptz) }
    private var supportsHdZoom: Bool { model.supportsHdZoom(for: camera) }
    /// False while a sleeping battery PTZ camera cannot act on commands.
    private var isPtzInteractive: Bool { hasPtz && model.isPtzInteractive(for: camera) }
    private var showsKeysActive: Bool { isViewportFocused && isPtzInteractive }

    var body: some View {
        VStack(spacing: 0) {
            focusBar
            stage
        }
    }

    // MARK: Top focus bar

    private var focusBar: some View {
        let phase = phase
        return HStack(spacing: 12) {
            Button {
                model.exitSingleFocus()
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: "chevron.left")
                    Text("2×2 Wall")
                    Text("Esc")
                        .font(.system(size: 10, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 5)
                        .padding(.vertical, 1)
                        .background(Color.white.opacity(0.14), in: RoundedRectangle(cornerRadius: 4, style: .continuous))
                }
            }
            .keyboardShortcut(.escape, modifiers: [])
            .help("Back to the 2×2 wall (Esc)")
            .accessibilityLabel("Back to 2×2 Wall")

            Divider().frame(height: 16)

            HStack(spacing: 8) {
                Text(camera.name)
                    .font(.system(size: 14, weight: .semibold))
                    .lineLimit(1)
                StreamStateBadge(
                    state: model.streamState(for: camera),
                    isSleepingBatteryTile: phase == .sleeping,
                    compact: true
                )
            }

            HStack(spacing: 2) {
                Button {
                    model.focusPreviousCamera()
                } label: {
                    Image(systemName: "chevron.up")
                }
                .help("Previous camera")
                .accessibilityLabel("Previous camera")
                Button {
                    model.focusNextCamera()
                } label: {
                    Image(systemName: "chevron.down")
                }
                .help("Next camera")
                .accessibilityLabel("Next camera")
            }

            Spacer(minLength: 8)

            if showsKeysActive {
                Label("Keys Active", systemImage: "keyboard")
                    .font(.system(size: 10, weight: .semibold))
                    .foregroundStyle(Color(red: 0.42, green: 0.86, blue: 0.78))
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color(red: 0.42, green: 0.86, blue: 0.78).opacity(0.14), in: Capsule())
                    .help("Arrow keys, 1–4 and Space control this camera. Click the video to keep keyboard focus here.")
                    .accessibilityLabel("PTZ keyboard shortcuts active")
            }

            Button {
                model.openPiP(camera.id)
            } label: {
                Label("PiP", systemImage: "pip.enter")
            }
            .help("Pop out this camera in a floating Picture in Picture window")
            .accessibilityLabel("Picture in Picture")

            Button(action: onOpenTimeline) {
                Label("Events & SD", systemImage: "clock.arrow.circlepath")
            }
            .help("Open this camera's events and SD recordings")

            Button {
                NSApp.keyWindow?.toggleFullScreen(nil)
            } label: {
                Image(systemName: isFullScreen ? "arrow.down.right.and.arrow.up.left" : "arrow.up.left.and.arrow.down.right")
            }
            .help(isFullScreen ? "Exit full screen" : "Enter full screen")
            .accessibilityLabel(isFullScreen ? "Exit full screen" : "Enter full screen")
        }
        .buttonStyle(.plain)
        .foregroundStyle(.white.opacity(0.9))
        .font(.system(size: 12, weight: .medium))
        .padding(.horizontal, 14)
        .padding(.vertical, 9)
        .frame(maxWidth: .infinity)
        .background(Color.black.opacity(0.35))
        .environment(\.colorScheme, .dark)
        .onAppear { isFullScreen = NSApp.keyWindow?.styleMask.contains(.fullScreen) == true }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didEnterFullScreenNotification)) { _ in
            isFullScreen = true
        }
        .onReceive(NotificationCenter.default.publisher(for: NSWindow.didExitFullScreenNotification)) { _ in
            isFullScreen = false
        }
    }

    // MARK: Stage

    private var stage: some View {
        let phase = phase
        return GeometryReader { proxy in
            ZStack {
                Color.black
                stageCanvas(phase, size: proxy.size)
                    .clipped()

                VStack(spacing: 0) {
                    CameraTileTopBar(
                        snapshot: .wall(camera: camera, slot: slot, model: model, phase: phase),
                        showTelemetryBadges: model.preferences.showTelemetryBadges,
                        showDetailedResolution: true,
                        compactMode: proxy.size.width < 430
                    )
                    Spacer(minLength: 0)
                }

                bottomOverlays(phase, stageSize: proxy.size)
            }
        }
        .contentShape(Rectangle())
        .onTapGesture { isViewportFocused = true }
        .focusable()
        .focusEffectDisabled()
        .focused($isViewportFocused)
        .onAppear { isViewportFocused = true }
        .onKeyPress(phases: [.down, .repeat]) { press in handleKey(press) }
    }

    @ViewBuilder
    private func stageCanvas(_ phase: WallBatteryPhase, size: CGSize) -> some View {
        let scale = slot?.digitalZoomScale ?? 1
        let offset = slot?.digitalZoomOffset ?? .zero
        ZStack {
            if phase != .sleeping, let slot {
                VideoDisplayLayerView(
                    controller: slot.videoController,
                    zoomScale: scale,
                    zoomOffset: offset,
                    cornerRadius: 10
                )
                .allowsHitTesting(false)
            }
            if camera.isBatterySolar, phase != .live {
                WallSnapshotImage(data: slot?.cachedSnapshotData, contentMode: .fit)
                    .allowsHitTesting(false)
            } else if !camera.isBatterySolar, phase == .notBattery,
                      slot?.activeStream == nil, slot?.isMockStreaming != true,
                      (slot?.decoderStats.framesDecoded ?? 0) == 0 {
                let offline = model.streamState(for: camera) == .offline
                WallPlaceholder(
                    symbol: "video.slash",
                    caption: offline ? "Camera offline" : "Live feed idle"
                )
            }
            if phase == .waking {
                WallBusyPill(text: "Waking live P2P…") {
                    model.sleepBatteryCamera(camera.id)
                }
            } else if !camera.isBatterySolar,
                      slot?.activeStream != nil || slot?.isMockStreaming == true,
                      (slot?.decoderStats.framesDecoded ?? 0) == 0 {
                WallBusyPill(text: "Connecting stream…")
            }
        }
        .frame(width: size.width, height: size.height)
        .contentShape(Rectangle())
        .gesture(panGesture(size: size))
        .onTapGesture(count: 2) { model.resetDigitalZoom(for: camera.id) }
        .onTapGesture { isViewportFocused = true }
    }

    /// Drag-to-pan while digitally zoomed; the offset is clamped so the video never leaves the stage.
    private func panGesture(size: CGSize) -> some Gesture {
        DragGesture(minimumDistance: 2)
            .onChanged { value in
                guard let slot, slot.digitalZoomScale > 1 else { return }
                let start = panStart ?? slot.digitalZoomOffset
                panStart = start
                slot.digitalZoomOffset = Self.clamped(
                    CGSize(width: start.width + value.translation.width, height: start.height + value.translation.height),
                    scale: slot.digitalZoomScale,
                    size: size
                )
            }
            .onEnded { _ in panStart = nil }
    }

    private static func clamped(_ offset: CGSize, scale: CGFloat, size: CGSize) -> CGSize {
        let maxX = max(size.width * (scale - 1) / 2, 0)
        let maxY = max(size.height * (scale - 1) / 2, 0)
        return CGSize(
            width: min(max(offset.width, -maxX), maxX),
            height: min(max(offset.height, -maxY), maxY)
        )
    }

    // MARK: Bottom overlays

    private func bottomOverlays(_ phase: WallBatteryPhase, stageSize: CGSize) -> some View {
        VStack(spacing: 0) {
            Spacer(minLength: 0)
            HStack(alignment: .bottom, spacing: 12) {
                VStack(alignment: .leading, spacing: 8) {
                    Spacer(minLength: 0)
                    if camera.isBatterySolar { batteryStrip(phase) }
                    if !hasPtz { zoomPillBar(phase) }
                }
                Spacer(minLength: 0)
                if hasPtz { ptzDock(stageSize: stageSize) }
            }
            .padding(14)
        }
        .environment(\.colorScheme, .dark)
    }

    private func batteryStrip(_ phase: WallBatteryPhase) -> some View {
        HStack(spacing: 8) {
            if phase == .sleeping {
                Button {
                    model.wakeBatteryCamera(camera.id, reason: .manualClick)
                } label: {
                    Label("Wake Live P2P", systemImage: "video.fill")
                }
                .buttonStyle(WallControlButtonStyle(prominent: true))
            } else {
                Button {
                    model.extendBatteryWake(camera.id)
                } label: {
                    Label("Keep Awake", systemImage: "timer")
                }
                .buttonStyle(WallControlButtonStyle())
                .help("Reset auto-sleep timer to \(model.effectiveBatteryIdleTimeoutSecs(for: camera)) seconds")

                Button {
                    model.sleepBatteryCamera(camera.id)
                } label: {
                    Label("Sleep Now", systemImage: "moon.zzz.fill")
                }
                .buttonStyle(WallControlButtonStyle())
            }
            Button {
                model.refreshCameraSnapshot(camera.id)
            } label: {
                Label("Refresh Snapshot", systemImage: "arrow.clockwise")
            }
            .buttonStyle(WallControlButtonStyle())
            .disabled(slot?.isRefreshingSnapshot == true)

            if phase == .sleeping {
                WallSnapshotFreshness(capturedAtMs: slot?.cachedSnapshotCapturedAtMs ?? camera.lastSnapshotAtMs)
            }
        }
    }

    /// Compact 2K P2P + digital zoom controls for cameras without a PTZ HUD.
    @ViewBuilder
    private func zoomPillBar(_ phase: WallBatteryPhase) -> some View {
        if phase != .sleeping {
            let scale = slot?.digitalZoomScale ?? 1
            HStack(spacing: 6) {
                if supportsHdZoom, camera.powerMode == .wired {
                    Button {
                        model.toggleHdZoom(for: camera.id)
                    } label: {
                        Label("2K P2P Zoom", systemImage: "viewfinder.circle")
                    }
                    .buttonStyle(WallControlButtonStyle(active: slot?.isHdZoomActive == true))
                    .help("Switch to the 2K peer-to-peer stream for sharper zoom")
                }
                ForEach(Self.zoomSteps, id: \.self) { step in
                    Button {
                        model.setDigitalZoom(step, for: camera.id)
                    } label: {
                        Text(step == step.rounded() ? "\(Int(step))×" : String(format: "%.1f×", Double(step)))
                            .monospacedDigit()
                    }
                    .buttonStyle(WallControlButtonStyle(active: abs(scale - step) < 0.01))
                    .help("Digital zoom")
                }
            }
        }
    }

    private func ptzDock(stageSize: CGSize) -> some View {
        VStack(alignment: .trailing, spacing: 8) {
            if showsPtzHud {
                ViewThatFits(in: .vertical) {
                    ptzOverlay
                    ScrollView(.vertical) { ptzOverlay }
                        .scrollIndicators(.visible)
                }
                .frame(maxHeight: max(stageSize.height - 130, 120))
            }
            Button {
                showsPtzHud.toggle()
            } label: {
                Label("PTZ", systemImage: "dpad")
            }
            .buttonStyle(WallControlButtonStyle(prominent: showsPtzHud))
            .help(showsPtzHud ? "Hide the PTZ controls" : "Show the PTZ controls")
            .accessibilityLabel("PTZ controls")
            .accessibilityValue(showsPtzHud ? "Shown" : "Hidden")
        }
    }

    private var ptzOverlay: some View {
        PtzControlOverlay(
            cameraName: camera.name,
            supportsHdZoom: supportsHdZoom,
            isInteractive: isPtzInteractive,
            onWake: phase == .sleeping ? { model.wakeBatteryCamera(camera.id, reason: .manualClick) } : nil,
            isHdZoomActive: slot?.isHdZoomActive ?? false,
            digitalZoomScale: slot?.digitalZoomScale ?? 1,
            ptzSpeed: model.preferences.ptzSpeed,
            presetLabels: model.preferences.presetLabelsByCamera[camera.id] ?? [:],
            activePresetId: slot?.mockActivePresetId,
            isSweeping: slot?.isMockSweeping ?? false,
            feedbackMessage: slot?.lastPtzFeedback?.message,
            feedbackIsError: !(slot?.lastPtzFeedback?.accepted ?? true),
            highlightedDirection: model.highlightedPtzDirection,
            virtualPositionText: virtualPositionText,
            onStep: { model.sendPtz(.step(direction: $0), for: camera.id) },
            onStop: { model.sendPtz(.stop, for: camera.id) },
            onPreset: { model.sendPtz(.preset(presetId: $0), for: camera.id) },
            onSweep360: { model.sendPtz(.sweep360, for: camera.id) },
            onCalibrate: { model.sendPtz(.calibrate, for: camera.id) },
            onSpeedChange: {
                var prefs = model.preferences
                prefs.ptzSpeed = $0
                model.updatePreferences(prefs)
            },
            onToggleHdZoom: { model.toggleHdZoom(for: camera.id) },
            onDigitalZoomChange: { model.setDigitalZoom($0, for: camera.id) },
            onResetDigitalZoom: { model.resetDigitalZoom(for: camera.id) }
        )
    }

    private var virtualPositionText: String? {
        guard model.mode == .mockPreview, let slot else { return nil }
        return "Pan \(Int(slot.mockPanDegrees))° · Tilt \(Int(slot.mockTiltDegrees))°"
    }

    // MARK: Keyboard

    private func handleKey(_ press: KeyPress) -> KeyPress.Result {
        // Leave ⌘ / ⌥ / ⌃ / ⇧ combinations to the system and menu shortcuts instead of swallowing them
        // as PTZ nudges. (Arrow keys carry `.numericPad`/`.function` flags, so only real modifiers count.)
        guard press.modifiers.isDisjoint(with: [.command, .option, .control, .shift]) else { return .ignored }
        if press.key == .escape {
            // A held Escape must not repeat; swallow it so it never reaches another handler.
            if press.phase == .down { model.exitSingleFocus() }
            return .handled
        }
        guard isPtzInteractive else { return .ignored }
        let direction: PtzDirection? = switch press.key {
        case .upArrow: .up
        case .downArrow: .down
        case .leftArrow: .left
        case .rightArrow: .right
        default: nil
        }
        // Holding an arrow nudges repeatedly; Space and presets fire once per physical press.
        guard press.phase == .down || direction != nil else { return .ignored }
        if let direction {
            model.sendPtz(.step(direction: direction), for: camera.id)
            return .handled
        }
        if press.key == .space {
            model.sendPtz(.stop, for: camera.id)
            return .handled
        }
        if let number = Int(press.characters), (1...4).contains(number) {
            model.sendPtz(.preset(presetId: "preset-\(number)"), for: camera.id)
            return .handled
        }
        return .ignored
    }
}
