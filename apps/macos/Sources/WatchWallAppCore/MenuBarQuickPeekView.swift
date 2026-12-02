import AppKit
import SwiftUI
import WatchWallProtocol

/// Menu-bar status item label: state glyph plus a compact live-camera count.
public struct MenuBarExtraLabel: View {
    let model: WatchWallAppModel

    public init(model: WatchWallAppModel) {
        self.model = model
    }

    public var body: some View {
        let overview = model.cameraStatusOverview
        HStack(spacing: 3) {
            Image(systemName: symbol)
            if overview.liveCount > 0 {
                Text("\(overview.liveCount)").monospacedDigit()
            }
        }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(accessibilityText(overview))
    }

    private var symbol: String {
        if model.requiresAuthAttention { return "exclamationmark.triangle.fill" }
        if model.mode == .liveHub, !model.isLiveConnectionActive { return "video.slash" }
        return "video.fill"
    }

    private func accessibilityText(_ overview: CameraStatusOverview) -> String {
        if model.requiresAuthAttention { return "WatchWall, Eufy authentication required" }
        if model.mode == .liveHub, !model.isLiveConnectionActive { return "WatchWall, disconnected" }
        return "WatchWall, \(overview.liveCount) of \(overview.totalCount) cameras live"
    }
}

/// ~360pt quick-peek popover shown from the menu bar item, the global shortcut, or a fallback panel.
public struct MenuBarQuickPeekView: View {
    let model: WatchWallAppModel
    let runtime: CompanionRuntimeController?

    @Environment(\.openWindow) private var openWindow
    @State private var uiActive = false

    public init(model: WatchWallAppModel, runtime: CompanionRuntimeController? = nil) {
        self.model = model
        self.runtime = runtime
    }

    private var selectedCamera: CameraInfo? {
        guard let id = model.quickPeekCameraId else { return nil }
        return model.cameras.first { $0.id == id && $0.enabled }
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 10) {
            header
            stage
            if let camera = selectedCamera { actionStrip(camera) }
            Divider()
            cameraList
            if !model.events.isEmpty {
                Divider()
                recentAlerts
            }
            Divider()
            footer
        }
        .padding(12)
        .frame(width: 360)
        .background(WindowVisibilityObserver { visible in
            if visible { handleAppear() } else { handleDisappear() }
        })
        .onAppear { handleAppear() }
        .onDisappear { handleDisappear() }
    }

    // MARK: Lifecycle

    private func handleAppear() {
        guard !uiActive else { return }
        uiActive = true
        if model.openMainWindowHandler == nil {
            model.openMainWindowHandler = { [openWindow] in
                NSApplication.shared.activate()
                openWindow(id: "main")
            }
        }
        runtime?.setQuickPeekUIVisible(true)
        if !model.isQuickPeekPresented { model.openQuickPeek() }
    }

    private func handleDisappear() {
        guard uiActive else { return }
        uiActive = false
        runtime?.setQuickPeekUIVisible(false)
        model.endQuickPeek()
    }

    // MARK: Header

    private var header: some View {
        let overview = model.cameraStatusOverview
        return VStack(alignment: .leading, spacing: 8) {
            HStack(spacing: 8) {
                HStack(spacing: 6) {
                    Circle().fill(toneColor).frame(width: 8, height: 8)
                    Text(model.statusLabel).font(.callout).lineLimit(1)
                }
                .accessibilityElement(children: .combine)
                Spacer(minLength: 4)
                if model.preferences.globalHotkeyEnabled {
                    Text(model.preferences.globalHotkey.displayString)
                        .font(.system(size: 11, weight: .semibold, design: .rounded))
                        .padding(.horizontal, 6)
                        .padding(.vertical, 2)
                        .background(.quaternary, in: .rect(cornerRadius: 5))
                        .help("Global quick-peek shortcut")
                        .accessibilityLabel("Global shortcut \(model.preferences.globalHotkey.displayString)")
                }
                Button("Open Wall", systemImage: "rectangle.on.rectangle") { openMainWindow() }
                    .controlSize(.small)
            }
            HStack(spacing: 6) {
                CountPill(count: overview.liveCount, title: "live", color: .green)
                if overview.wakingCount > 0 {
                    CountPill(count: overview.wakingCount, title: "waking", color: .orange)
                }
                CountPill(count: overview.sleepingCount, title: "sleeping", color: .indigo)
                CountPill(count: overview.offlineCount, title: "offline", color: .red)
                if model.requiresAuthAttention {
                    Label("Auth needed", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                }
            }
        }
    }

    private var toneColor: Color {
        switch model.statusTone {
        case .neutral: .secondary
        case .ok: .green
        case .warning: .orange
        case .error: .red
        }
    }

    // MARK: Stage

    @ViewBuilder
    private var stage: some View {
        if let camera = selectedCamera {
            let slot = model.slotsByCameraId[camera.id]
            let phase = WallBatteryPhase(camera: camera, slot: slot)
            ZStack {
                CompanionMirrorStage(model: model, cameraId: camera.id, isActive: uiActive, cornerRadius: 8)
                if phase == .sleeping {
                    VStack(spacing: 8) {
                        Spacer(minLength: 0)
                        Button {
                            model.peekCameraLive(camera.id)
                        } label: {
                            Label("Wake Live P2P", systemImage: "video.fill")
                                .font(.system(size: 13, weight: .semibold))
                                .padding(.horizontal, 6)
                        }
                        .buttonStyle(WallControlButtonStyle(prominent: true))
                        .help("Wake the camera and start a live P2P stream")
                        Spacer(minLength: 0)
                    }
                } else if camera.isBatterySolar {
                    VStack {
                        HStack {
                            Spacer()
                            if let secs = slot?.batteryRemainingSleepSeconds {
                                WallCountdownPill(seconds: secs, wakeReasonLabel: slot?.batteryWakeReason?.label)
                            }
                        }
                        Spacer(minLength: 0)
                        HStack(spacing: 6) {
                            Spacer()
                            Button {
                                model.extendBatteryWake(camera.id)
                            } label: {
                                Label("Keep Awake", systemImage: "timer")
                            }
                            .buttonStyle(WallControlButtonStyle())
                            Button {
                                model.sleepBatteryCamera(camera.id)
                            } label: {
                                Label("Sleep Now", systemImage: "moon.zzz.fill")
                            }
                            .buttonStyle(WallControlButtonStyle())
                        }
                    }
                    .padding(8)
                }
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(RoundedRectangle(cornerRadius: 8, style: .continuous))
            .environment(\.colorScheme, .dark)
            .overlay(alignment: .topLeading) {
                Text(camera.name)
                    .font(.system(size: 11, weight: .semibold))
                    .foregroundStyle(.white)
                    .padding(.horizontal, 7)
                    .padding(.vertical, 3)
                    .background(Color.black.opacity(0.6), in: Capsule())
                    .padding(8)
                    .allowsHitTesting(false)
            }
        } else {
            WallPlaceholder(symbol: "video.slash", caption: "No camera selected")
                .frame(maxWidth: .infinity)
                .aspectRatio(16.0 / 9.0, contentMode: .fit)
                .background(Color.black, in: .rect(cornerRadius: 8))
        }
    }

    private func actionStrip(_ camera: CameraInfo) -> some View {
        HStack(spacing: 6) {
            Button("Pop out PiP", systemImage: "pip.enter") { model.openPiP(camera.id) }
                .help("Float this camera above other windows")
            Button("Focus in Wall", systemImage: "viewfinder") {
                openMainWindow()
                model.workspaceSection = .wall
                model.enterSingleFocus(camera.id)
            }
            Button("Events", systemImage: "clock.arrow.circlepath") {
                openMainWindow()
                model.openCameraTimeline(camera.id)
            }
        }
        .controlSize(.small)
        .labelStyle(CompactActionLabelStyle())
    }

    // MARK: Camera list

    @ViewBuilder
    private var cameraList: some View {
        let cameras = model.cameras.filter(\.enabled)
        if cameras.isEmpty {
            Text("Connect to a hub to see its cameras.")
                .font(.callout)
                .foregroundStyle(.secondary)
        } else if cameras.count > 6 {
            ScrollView { cameraRows(cameras) }
                .frame(height: 6 * 32)
        } else {
            cameraRows(cameras)
        }
    }

    private func cameraRows(_ cameras: [CameraInfo]) -> some View {
        VStack(spacing: 2) {
            ForEach(cameras, id: \.id) { camera in
                cameraRow(camera)
            }
        }
    }

    private func cameraRow(_ camera: CameraInfo) -> some View {
        let status = status(for: camera)
        let isSelected = camera.id == model.quickPeekCameraId
        return HStack(spacing: 4) {
            Button {
                model.peekCameraLive(camera.id)
            } label: {
                HStack(spacing: 6) {
                    Image(systemName: camera.isBatterySolar ? "bolt.batteryblock" : "powerplug")
                        .foregroundStyle(.secondary)
                        .frame(width: 16)
                        .accessibilityHidden(true)
                    Text(camera.name)
                        .lineLimit(1)
                        .fontWeight(isSelected ? .semibold : .regular)
                    Spacer(minLength: 4)
                    if let percent = camera.batterySolar?.batteryPercent {
                        Text("\(percent)%")
                            .font(.caption)
                            .monospacedDigit()
                            .foregroundStyle(percent < 15 ? Color.red : Color.secondary)
                            .accessibilityLabel("Battery \(percent) percent")
                    }
                    HStack(spacing: 4) {
                        Circle().fill(status.color).frame(width: 7, height: 7)
                        Text(status.label).font(.caption).foregroundStyle(.secondary)
                    }
                    .fixedSize()
                    .accessibilityElement(children: .ignore)
                    .accessibilityLabel("Stream \(status.label)")
                }
                .padding(.horizontal, 6)
                .padding(.vertical, 5)
                .background(
                    RoundedRectangle(cornerRadius: 6, style: .continuous)
                        .fill(isSelected ? Color.accentColor.opacity(0.14) : Color.clear)
                )
                .contentShape(Rectangle())
            }
            .buttonStyle(.plain)
            .help(camera.isBatterySolar ? "Peek live (wakes the camera if sleeping)" : "Peek live")

            Button {
                model.openPiP(camera.id)
            } label: {
                Image(systemName: "pip.enter")
            }
            .buttonStyle(.borderless)
            .help("Pop out \(camera.name) in Picture in Picture")
            .accessibilityLabel("Pop out \(camera.name) in Picture in Picture")
        }
    }

    private func status(for camera: CameraInfo) -> (label: String, color: Color) {
        let slot = model.slotsByCameraId[camera.id]
        switch WallBatteryPhase(camera: camera, slot: slot) {
        case .sleeping: return ("Sleeping", .indigo)
        case .waking: return ("Waking", .orange)
        case .live: return ("Live", .green)
        case .notBattery:
            switch model.streamState(for: camera) {
            case .live: return ("Live", .green)
            case .waking, .connecting, .reconnecting: return ("Waking", .orange)
            case .offline: return ("Offline", .red)
            case .idle: return ("Idle", .secondary)
            }
        }
    }

    // MARK: Alerts

    private var recentAlerts: some View {
        VStack(alignment: .leading, spacing: 4) {
            Text("Recent Alerts")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            ForEach(Array(model.events.prefix(2)), id: \.id) { event in
                Button {
                    openMainWindow()
                    model.openEventInTimeline(event)
                } label: {
                    HStack(spacing: 6) {
                        Image(systemName: "bell.badge").foregroundStyle(.orange)
                        Text(eventTitle(event)).lineLimit(1)
                        Spacer(minLength: 4)
                        Text(
                            Date(timeIntervalSince1970: Double(event.occurredAtMs) / 1_000),
                            format: .relative(presentation: .named)
                        )
                        .font(.caption)
                        .foregroundStyle(.secondary)
                    }
                    .font(.callout)
                    .contentShape(Rectangle())
                }
                .buttonStyle(.plain)
                .help("Open this event in the timeline")
            }
        }
    }

    private func eventTitle(_ event: EventRecord) -> String {
        let kind = event.kind.rawValue.replacingOccurrences(of: "_", with: " ").capitalized
        let name = model.cameras.first { $0.id == event.cameraId }?.name ?? event.cameraId
        return "\(kind) · \(name)"
    }

    // MARK: Footer

    private var footer: some View {
        HStack(spacing: 8) {
            Button("Open WatchWall") { openMainWindow() }
            SettingsLink { Text("Settings…") }
                .simultaneousGesture(TapGesture().onEnded { NSApplication.shared.activate() })
            if model.mode == .mockPreview {
                Button("Simulate Motion", systemImage: "figure.walk.motion") {
                    model.simulateBatteryMotionEvent()
                }
                .labelStyle(.iconOnly)
                .help("Simulate porch motion")
            }
            Spacer(minLength: 4)
            Button("Quit") { NSApplication.shared.terminate(nil) }
        }
        .controlSize(.small)
    }

    private func openMainWindow() {
        NSApplication.shared.activate()
        if let handler = model.openMainWindowHandler {
            handler()
        } else {
            openWindow(id: "main")
        }
    }
}

// MARK: - Helpers

private struct CountPill: View {
    let count: Int
    let title: String
    let color: Color

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 6, height: 6)
            Text("\(count) \(title)").monospacedDigit()
        }
        .font(.caption)
        .padding(.horizontal, 7)
        .padding(.vertical, 3)
        .background(.quaternary, in: Capsule())
        .accessibilityElement(children: .combine)
    }
}

private struct CompactActionLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.icon
            configuration.title.lineLimit(1)
        }
    }
}

/// Reports window visibility, because `onDisappear` is not reliable for window-style menu-bar popovers.
private struct WindowVisibilityObserver: NSViewRepresentable {
    let onChange: @MainActor (Bool) -> Void

    func makeNSView(context: Context) -> ObserverView {
        let view = ObserverView()
        view.onChange = onChange
        return view
    }

    func updateNSView(_ nsView: ObserverView, context: Context) {
        nsView.onChange = onChange
    }

    static func dismantleNSView(_ nsView: ObserverView, coordinator: ()) {
        nsView.stopObserving()
    }

    final class ObserverView: NSView {
        var onChange: (@MainActor (Bool) -> Void)?

        override func viewDidMoveToWindow() {
            super.viewDidMoveToWindow()
            stopObserving()
            guard let window else { return }
            let center = NotificationCenter.default
            center.addObserver(
                self, selector: #selector(occlusionChanged(_:)),
                name: NSWindow.didChangeOcclusionStateNotification, object: window
            )
            center.addObserver(
                self, selector: #selector(windowWillClose(_:)), name: NSWindow.willCloseNotification, object: window
            )
        }

        @objc private func occlusionChanged(_ notification: Notification) {
            onChange?(window?.occlusionState.contains(.visible) ?? false)
        }

        @objc private func windowWillClose(_ notification: Notification) {
            onChange?(false)
        }

        func stopObserving() {
            NotificationCenter.default.removeObserver(self)
        }
    }
}
