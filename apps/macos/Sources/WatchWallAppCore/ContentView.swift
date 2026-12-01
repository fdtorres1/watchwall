import AppKit
import SwiftUI
import WatchWallProtocol

public struct ContentView: View {
    @Bindable var model: WatchWallAppModel
    @Environment(\.openWindow) private var openWindow
    @State private var showingHubSheet = false

    public init(model: WatchWallAppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            SidebarView(model: model, onOpenSettings: openSettings)
                .navigationSplitViewColumnWidth(min: 180, ideal: 250, max: 320)
        } detail: {
            VStack(spacing: 0) {
                if let banner = model.statusBanner {
                    BannerView(message: banner) { model.statusBanner = nil }
                        .padding(10)
                }

                switch model.workspaceSection {
                case .wall:
                    CameraWallView(model: model, onOpenSettings: { tab in
                        model.settingsTab = tab
                        showingHubSheet = true
                    })
                case .timeline:
                    EventTimelineView(model: model)
                }
            }
            .navigationTitle(model.workspaceSection == .wall ? "Camera Wall" : "Event Timeline")
            .toolbar { workspaceToolbar }
        }
        .onAppear {
            model.openMainWindowHandler = { [openWindow] in
                NSApplication.shared.activate()
                openWindow(id: "main")
            }
        }
        .focusedSceneValue(\.watchWallSettingsAction, { showingHubSheet = true })
        .sheet(isPresented: $showingHubSheet) {
            HubConnectionSheet(model: model)
        }
    }

    @ToolbarContentBuilder
    private var workspaceToolbar: some ToolbarContent {
        // The sidebar already switches Wall / Timeline (and ⌘1 / ⌘2 do too), so the toolbar stays minimal.
        ToolbarItemGroup {
            if model.workspaceSection == .wall, model.focusedCameraId != nil {
                Button("2×2 Wall", systemImage: "square.grid.2x2") { model.exitSingleFocus() }
                    .help("Back to the 2×2 wall (Esc)")
            }
            if model.requiresAuthAttention {
                Button("Auth Required", systemImage: "exclamationmark.triangle.fill") {
                    openSettings(.eufyAuth)
                }
                .tint(.orange)
                .help("Eufy auth challenge required. Open Eufy account settings.")
            }
            Button("Settings…", systemImage: "gearshape") { showingHubSheet = true }
                .labelStyle(.iconOnly)
                .help("Connection & Auth Settings")
        }
    }

    private func openSettings(_ tab: WatchWallAppModel.SettingsTab) {
        model.settingsTab = tab
        showingHubSheet = true
    }
}

private struct SidebarView: View {
    @Bindable var model: WatchWallAppModel
    let onOpenSettings: (WatchWallAppModel.SettingsTab) -> Void

    private enum Destination: Hashable {
        case workspace(WatchWallAppModel.WorkspaceSection)
        case camera(CameraId)
    }

    var body: some View {
        VStack(spacing: 10) {
            sidebarHeader
                .padding(.horizontal, 12)
                .padding(.top, 8)
            List(selection: sidebarSelection) {
                Section("Views") {
                    Label("Camera Wall", systemImage: "square.grid.2x2")
                        .tag(Destination.workspace(.wall))
                    HStack {
                        Label("Event Timeline", systemImage: "clock")
                        Spacer(minLength: 4)
                        if !model.events.isEmpty {
                            Text("\(model.events.count)")
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                                .accessibilityLabel("\(model.events.count) events")
                        }
                    }
                    .tag(Destination.workspace(.timeline))
                }
                Section("Cameras") {
                    if model.cameras.isEmpty {
                        Text("Connect to a hub to see its cameras.")
                            .foregroundStyle(.secondary)
                    }
                    ForEach(model.cameras, id: \.id) { camera in
                        cameraRow(camera)
                            .tag(Destination.camera(camera.id))
                            .selectionDisabled(!camera.enabled)
                    }
                }
            }
            .listStyle(.sidebar)
        }
        .safeAreaInset(edge: .bottom) {
            VStack(alignment: .leading, spacing: 8) {
                Divider()
                sidebarActions
                    .padding(.horizontal, 12)
                    .padding(.bottom, 10)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
            .background(.bar)
        }
    }

    private var sidebarSelection: Binding<Destination?> {
        Binding(
            get: {
                if model.workspaceSection == .wall, let cameraId = model.focusedCameraId {
                    return .camera(cameraId)
                }
                return .workspace(model.workspaceSection)
            },
            set: { selection in
                switch selection {
                case .workspace(let section):
                    if section == .wall { model.exitSingleFocus() }
                    model.workspaceSection = section
                case .camera(let cameraId):
                    model.workspaceSection = .wall
                    model.enterSingleFocus(cameraId)
                case nil:
                    break
                }
            }
        )
    }

    private var sidebarHeader: some View {
        VStack(alignment: .leading, spacing: 8) {
            Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                ForEach(WatchWallAppModel.Mode.allCases) { mode in
                    Text(mode.title).tag(mode)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()

            StatusBadge(text: model.statusLabel, tone: model.statusTone)

            if model.requiresAuthAttention {
                Button {
                    onOpenSettings(.eufyAuth)
                } label: {
                    Label("Eufy Auth Challenge Required", systemImage: "exclamationmark.triangle.fill")
                        .font(.caption.weight(.semibold))
                        .foregroundStyle(.orange)
                        .padding(7)
                        .frame(maxWidth: .infinity, alignment: .leading)
                        .background(.orange.opacity(0.15), in: .rect(cornerRadius: 6))
                }
                .buttonStyle(.plain)
            }
        }
    }

    private var sidebarActions: some View {
        VStack(alignment: .leading, spacing: 8) {
            if model.mode == .mockPreview {
                Picker("Preview codec", selection: Binding(get: { model.mockCodec }, set: { model.setMockCodec($0) })) {
                    Text("H.264").tag(MediaCodec.h264)
                    Text("H.265").tag(MediaCodec.h265)
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                if model.isMockStreaming {
                    Button("Stop 2×2 Wall", systemImage: "stop.fill") { model.stopMockWall() }
                } else {
                    Button("Start 2×2 Wall", systemImage: "play.fill") { model.startMockWall() }
                }
                Button("Simulate Porch Motion", systemImage: "figure.walk.motion") {
                    model.simulateBatteryMotionEvent()
                }
            } else if model.isLiveConnectionActive {
                Button("Disconnect", systemImage: "bolt.slash") { model.disconnect() }
            }
            Button("Settings…", systemImage: "gearshape") { onOpenSettings(.hub) }
        }
        .buttonStyle(.borderless)
    }

    private func cameraRow(_ camera: CameraInfo) -> some View {
        HStack(spacing: 6) {
            Image(systemName: camera.isBatterySolar ? "bolt.batteryblock" : "powerplug")
                .foregroundStyle(.secondary)
                .accessibilityLabel(camera.isBatterySolar ? "Battery and solar camera" : "Wired camera")
            Text(camera.name)
                .lineLimit(1)
                .layoutPriority(1)
            Spacer(minLength: 0)
            if let percent = camera.batterySolar?.batteryPercent {
                Text("\(percent)%")
                    .font(.caption)
                    .monospacedDigit()
                    .foregroundStyle(percent < 15 ? Color.red : Color.secondary)
                    .accessibilityLabel("Battery \(percent) percent")
            }
            SidebarStatusLabel(
                state: model.streamState(for: camera),
                isSleepingBatteryTile: camera.isBatterySolar && model.slotsByCameraId[camera.id]?.isBatteryAwake != true
            )
        }
    }
}

/// Lightweight sidebar status: a native-looking dot plus a short caption, with no video-overlay pill chrome.
private struct SidebarStatusLabel: View {
    let state: StreamState
    let isSleepingBatteryTile: Bool

    var body: some View {
        HStack(spacing: 4) {
            Circle().fill(color).frame(width: 7, height: 7)
            Text(label)
                .font(.caption)
                .foregroundStyle(.secondary)
                .lineLimit(1)
        }
        .fixedSize()
        .help("Stream state: \(label)")
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Stream \(label)")
    }

    private var label: String {
        if isSleepingBatteryTile { return "Sleeping" }
        switch state {
        case .live: return "Live"
        case .waking: return "Waking"
        case .connecting: return "Connecting"
        case .reconnecting: return "Reconnecting"
        case .offline: return "Offline"
        case .idle: return "Idle"
        }
    }

    private var color: Color {
        if isSleepingBatteryTile { return .indigo }
        switch state {
        case .live: return .green
        case .offline: return .red
        case .idle: return .secondary
        case .waking, .connecting, .reconnecting: return .orange
        }
    }
}

private struct StatusBadge: View {
    let text: String
    let tone: WatchWallAppModel.StatusTone

    var body: some View {
        HStack(spacing: 6) {
            Circle().fill(color).frame(width: 8, height: 8)
            Text(text).font(.callout)
        }
        .accessibilityElement(children: .combine)
    }

    private var color: Color {
        switch tone {
        case .neutral: .secondary
        case .ok: .green
        case .warning: .orange
        case .error: .red
        }
    }
}

private struct BannerView: View {
    let message: String
    let dismiss: () -> Void

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: "exclamationmark.triangle.fill").foregroundStyle(.orange)
            Text(message).font(.callout).lineLimit(3)
            Spacer(minLength: 8)
            Button("Dismiss", systemImage: "xmark", action: dismiss)
                .labelStyle(.iconOnly)
                .buttonStyle(.borderless)
        }
        .padding(10)
        .background(.orange.opacity(0.12), in: .rect(cornerRadius: 8))
    }
}

public extension FocusedValues {
    @Entry var watchWallSettingsAction: (() -> Void)?
}

public extension WatchWallAppModel {
    var isMockPreviewMode: Bool { mode == .mockPreview }
}
