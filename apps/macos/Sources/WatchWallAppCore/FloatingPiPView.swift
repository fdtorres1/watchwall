import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

/// Renders one camera through its own mirror `VideoLayerController`.
///
/// An `AVSampleBufferDisplayLayer` can only live in one `CALayer` tree, so companion surfaces never host
/// `slot.videoController` directly (the wall owns it). Each stage attaches a private mirror via
/// `slot.attachMirror(id:)` and detaches it on camera change, deactivation, and disappearance.
struct CompanionMirrorStage: View {
    let model: WatchWallAppModel
    let cameraId: CameraId
    /// Lets a host that cannot rely on `onDisappear` (menu-bar popovers) release the mirror explicitly.
    var isActive = true
    var cornerRadius: CGFloat = 0

    @State private var mirrorId = UUID()
    @State private var mirror: VideoLayerController?
    @State private var attachedSlot: CameraStreamSlot?
    @State private var attachedCameraId: CameraId?

    var body: some View {
        let camera = model.cameras.first { $0.id == cameraId && $0.enabled }
        let slot = model.slotsByCameraId[cameraId]
        ZStack {
            Color.black
            if let camera {
                content(camera: camera, slot: slot)
            } else {
                WallPlaceholder(symbol: "video.slash", caption: "Camera unavailable")
            }
        }
        .clipped()
        .onAppear { syncMirror() }
        .onChange(of: cameraId) { syncMirror() }
        .onChange(of: isActive) { syncMirror() }
        .onDisappear { detachMirror() }
    }

    @ViewBuilder
    private func content(camera: CameraInfo, slot: CameraStreamSlot?) -> some View {
        let phase = WallBatteryPhase(camera: camera, slot: slot)
        let isStreaming = slot?.activeStream != nil || slot?.isMockStreaming == true
        let framesDecoded = slot?.decoderStats.framesDecoded ?? 0
        if phase != .sleeping, let mirror {
            VideoDisplayLayerView(controller: mirror, cornerRadius: cornerRadius)
                .id(ObjectIdentifier(mirror))
                .allowsHitTesting(false)
        }
        if camera.isBatterySolar {
            // The cached JPEG stays up until real frames exist, avoiding a black flash while P2P wakes.
            if phase != .live {
                WallSnapshotImage(data: slot?.cachedSnapshotData)
                    .allowsHitTesting(false)
            }
            if phase == .waking {
                WallBusyPill(text: "Waking live P2P…")
            }
        } else if !isStreaming && framesDecoded == 0 {
            let offline = model.streamState(for: camera) == .offline
            WallPlaceholder(
                symbol: offline ? "video.slash" : "video.slash.fill",
                caption: offline ? "Camera offline" : "Live feed idle"
            )
            .allowsHitTesting(false)
        } else if isStreaming && framesDecoded == 0 {
            WallBusyPill(text: "Connecting stream…")
        }
    }

    private func syncMirror() {
        let desired: CameraId? = isActive ? cameraId : nil
        if attachedCameraId == desired, desired == nil || mirror != nil { return }
        detachMirror()
        guard let desired else { return }
        let slot = model.slot(for: desired)
        mirror = slot.attachMirror(id: mirrorId)
        attachedSlot = slot
        attachedCameraId = desired
    }

    private func detachMirror() {
        attachedSlot?.detachMirror(id: mirrorId)
        attachedSlot = nil
        attachedCameraId = nil
        mirror = nil
    }
}

/// Content of the always-on-top Picture-in-Picture panel.
public struct FloatingPiPView: View {
    let model: WatchWallAppModel
    let cameraId: CameraId
    let onResize: (CGSize) -> Void

    @State private var isHovered = false
    @State private var viewWidth: CGFloat = 420

    private static let compactWidth: CGFloat = 380

    public init(model: WatchWallAppModel, cameraId: CameraId, onResize: @escaping (CGSize) -> Void = { _ in }) {
        self.model = model
        self.cameraId = cameraId
        self.onResize = onResize
    }

    private var camera: CameraInfo? { model.cameras.first { $0.id == cameraId && $0.enabled } }
    private var slot: CameraStreamSlot? { model.slotsByCameraId[cameraId] }
    private var compact: Bool { viewWidth < Self.compactWidth }

    public var body: some View {
        let phase = camera.map { WallBatteryPhase(camera: $0, slot: slot) } ?? .notBattery
        // Sleeping battery cameras keep the wake call-to-action visible without hovering.
        let showsOverlay = isHovered || phase == .sleeping
        ZStack {
            CompanionMirrorStage(model: model, cameraId: cameraId)
            if let camera {
                VStack(spacing: 0) {
                    topBar(camera: camera, phase: phase)
                    Spacer(minLength: 0)
                    bottomBar(camera: camera, phase: phase)
                }
                .opacity(showsOverlay ? 1 : 0)
                .allowsHitTesting(showsOverlay)
                .animation(.easeOut(duration: 0.12), value: showsOverlay)
            }
        }
        .environment(\.colorScheme, .dark)
        .background(Color.black)
        .ignoresSafeArea()
        .onHover { isHovered = $0 }
        .onGeometryChange(for: CGFloat.self) { $0.size.width } action: { viewWidth = $0 }
        .accessibilityElement(children: .contain)
        .accessibilityLabel(camera.map { "Picture in Picture, \($0.name)" } ?? "Picture in Picture")
    }

    // MARK: Top bar

    private func topBar(camera: CameraInfo, phase: WallBatteryPhase) -> some View {
        HStack(spacing: 6) {
            cameraSwitcher(current: camera)
            if !compact {
                StreamStateBadge(
                    state: model.streamState(for: camera),
                    isSleepingBatteryTile: phase == .sleeping,
                    compact: true
                )
                if camera.isBatterySolar, slot?.isBatteryAwake == true, let secs = slot?.batteryRemainingSleepSeconds {
                    WallCountdownPill(seconds: secs, wakeReasonLabel: slot?.batteryWakeReason?.label)
                }
            }
            Spacer(minLength: 4)
            if !compact {
                HStack(spacing: 4) {
                    sizeButton("S", size: CGSize(width: 320, height: 180))
                    sizeButton("M", size: CGSize(width: 480, height: 270))
                    sizeButton("L", size: CGSize(width: 640, height: 360))
                }
            }
            pinButton
            Button {
                model.closePiP()
            } label: {
                Image(systemName: "xmark")
            }
            .buttonStyle(WallControlButtonStyle())
            .help("Close Picture in Picture")
            .accessibilityLabel("Close Picture in Picture")
        }
        .padding(.horizontal, 8)
        .padding(.top, 8)
        .padding(.bottom, 18)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [.black.opacity(0.7), .clear], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }

    private func cameraSwitcher(current: CameraInfo) -> some View {
        Menu {
            ForEach(model.cameras.filter(\.enabled), id: \.id) { cam in
                Button {
                    model.openPiP(cam.id)
                } label: {
                    if cam.id == current.id {
                        Label(cam.name, systemImage: "checkmark")
                    } else {
                        Text(cam.name)
                    }
                }
            }
        } label: {
            HStack(spacing: 4) {
                Text(current.name).lineLimit(1)
                Image(systemName: "chevron.down").font(.system(size: 8, weight: .bold))
            }
            .font(.system(size: 12, weight: .semibold))
            .foregroundStyle(.white)
            .padding(.horizontal, 10)
            .padding(.vertical, 5)
            .background(Capsule().fill(Color.black.opacity(0.6)))
            .overlay(Capsule().strokeBorder(Color.white.opacity(0.18), lineWidth: 0.5))
        }
        .menuStyle(.button)
        .buttonStyle(.plain)
        .menuIndicator(.hidden)
        .fixedSize()
        .help("Switch Picture in Picture camera")
        .accessibilityLabel("Camera: \(current.name)")
    }

    private var pinButton: some View {
        let pinned = model.preferences.pipAlwaysOnTop
        return Button {
            var preferences = model.preferences
            preferences.pipAlwaysOnTop.toggle()
            model.updatePreferences(preferences)
        } label: {
            Image(systemName: pinned ? "pin.fill" : "pin.slash")
        }
        .buttonStyle(WallControlButtonStyle(active: pinned))
        .help(pinned ? "Always on top: on" : "Always on top: off")
        .accessibilityLabel("Keep on top, \(pinned ? "on" : "off")")
    }

    private func sizeButton(_ title: String, size: CGSize) -> some View {
        Button(title) { onResize(size) }
            .buttonStyle(WallControlButtonStyle())
            .help("Resize to \(Int(size.width))×\(Int(size.height))")
            .accessibilityLabel("Resize \(title)")
    }

    // MARK: Bottom bar

    private func bottomBar(camera: CameraInfo, phase: WallBatteryPhase) -> some View {
        HStack(spacing: 6) {
            if camera.isBatterySolar {
                if phase == .sleeping {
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
                } else {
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
            } else if model.supportsHdZoom(for: camera) {
                Button {
                    model.toggleHdZoom(for: camera.id)
                } label: {
                    WallLabel(title: "2K P2P", symbol: "viewfinder.circle", iconOnly: compact)
                }
                .buttonStyle(WallControlButtonStyle(active: slot?.isHdZoomActive == true))
                .help("Toggle the 2K peer-to-peer stream for sharper zoom")
                .accessibilityLabel("2K P2P, \(slot?.isHdZoomActive == true ? "on" : "off")")
            }
            Spacer(minLength: 4)
            Button {
                openInWall(camera)
            } label: {
                WallLabel(title: "Open in Wall", symbol: "rectangle.on.rectangle", iconOnly: compact)
            }
            .buttonStyle(WallControlButtonStyle())
            .help("Show this camera in the main wall window")
            .accessibilityLabel("Open in Wall")
        }
        .padding(.horizontal, 8)
        .padding(.bottom, 8)
        .padding(.top, 18)
        .frame(maxWidth: .infinity)
        .background(
            LinearGradient(colors: [.clear, .black.opacity(0.7)], startPoint: .top, endPoint: .bottom)
                .allowsHitTesting(false)
        )
    }

    private func openInWall(_ camera: CameraInfo) {
        NSApplication.shared.activate()
        model.openMainWindowHandler?()
        model.workspaceSection = .wall
        model.enterSingleFocus(camera.id)
    }
}
