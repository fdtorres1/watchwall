import SwiftUI
import WatchWallProtocol
import WatchWallVideo

public struct ContentView: View {
    @Bindable var model: WatchWallAppModel
    @State private var showingHubSheet = false

    public init(model: WatchWallAppModel) {
        self.model = model
    }

    public var body: some View {
        NavigationSplitView {
            SidebarView(model: model, showingHubSheet: $showingHubSheet)
                .navigationSplitViewColumnWidth(min: 250, ideal: 290, max: 380)
        } detail: {
            DetailView(model: model, showingHubSheet: $showingHubSheet)
        }
        .sheet(isPresented: $showingHubSheet) {
            HubConnectionSheet(model: model)
        }
    }
}

// MARK: - Sidebar

private struct SidebarView: View {
    @Bindable var model: WatchWallAppModel
    @Binding var showingHubSheet: Bool

    var body: some View {
        VStack(spacing: 12) {
            VStack(spacing: 10) {
                Picker("Mode", selection: Binding(get: { model.mode }, set: { model.setMode($0) })) {
                    ForEach(WatchWallAppModel.Mode.allCases) { mode in
                        Text(mode.title).tag(mode)
                    }
                }
                .pickerStyle(.segmented)
                .labelsHidden()

                StatusBadge(text: model.statusLabel, tone: model.statusTone)
                    .frame(maxWidth: .infinity, alignment: .leading)

                if model.mode == .mockPreview {
                    Picker("Codec", selection: Binding(get: { model.mockCodec }, set: { model.setMockCodec($0) })) {
                        Text("H.264").tag(MediaCodec.h264)
                        Text("H.265").tag(MediaCodec.h265)
                    }
                    .pickerStyle(.segmented)
                }

                if model.mode == .liveHub, model.isLiveConnectionActive {
                    Button("Disconnect", systemImage: "bolt.slash") { model.disconnect() }
                        .frame(maxWidth: .infinity, alignment: .leading)
                }
            }
            .padding(.horizontal, 12)
            .padding(.top, 8)

            cameraList
        }
        .safeAreaInset(edge: .bottom) {
            VStack(spacing: 0) {
                Divider()
                Button("Hub Settings…", systemImage: "gearshape") { showingHubSheet = true }
                    .buttonStyle(.borderless)
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(12)
            }
            .background(.bar)
        }
    }

    @ViewBuilder
    private var cameraList: some View {
        if model.cameras.isEmpty {
            ContentUnavailableView(
                "No Cameras",
                systemImage: "video.slash",
                description: Text(
                    model.mode == .liveHub
                        ? "Connect to a hub to see its cameras."
                        : "The mock catalog is empty."
                )
            )
        } else {
            List(selection: Binding(get: { model.selectedCameraId }, set: { model.selectCamera($0) })) {
                Section("Cameras") {
                    ForEach(model.cameras, id: \.id) { camera in
                        CameraRow(camera: camera, state: model.streamState(for: camera))
                            .tag(camera.id)
                    }
                }
            }
            .listStyle(.sidebar)
        }
    }
}

private struct CameraRow: View {
    let camera: CameraInfo
    let state: StreamState

    var body: some View {
        HStack(spacing: 8) {
            Image(systemName: camera.powerMode == .wired ? "powerplug" : "bolt.batteryblock")
                .foregroundStyle(.secondary)
                .frame(width: 18)
                .help(camera.powerMode == .wired ? "Wired" : "Battery / solar")
                .accessibilityLabel(camera.powerMode == .wired ? "Wired camera" : "Battery and solar camera")
            Text(camera.name)
                .lineLimit(1)
            Spacer(minLength: 4)
            StreamStateBadge(state: state)
        }
    }
}

private struct StreamStateBadge: View {
    let state: StreamState

    var body: some View {
        Text(state.rawValue.capitalized)
            .font(.caption2.weight(.semibold))
            .padding(.horizontal, 6)
            .padding(.vertical, 2)
            .foregroundStyle(color)
            .background(color.opacity(0.15), in: Capsule())
    }

    private var color: Color {
        switch state {
        case .live: .green
        case .waking, .connecting, .reconnecting: .orange
        case .offline: .red
        case .idle: .secondary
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

// MARK: - Detail

private struct DetailView: View {
    @Bindable var model: WatchWallAppModel
    @Binding var showingHubSheet: Bool

    var body: some View {
        VStack(spacing: 12) {
            if let banner = model.statusBanner {
                BannerView(message: banner) { model.statusBanner = nil }
            }

            ZStack {
                Color.black
                VideoDisplayLayerView(controller: model.videoController)
                overlay
            }
            .aspectRatio(16.0 / 9.0, contentMode: .fit)
            .clipShape(.rect(cornerRadius: 10))
            .overlay(RoundedRectangle(cornerRadius: 10).strokeBorder(.white.opacity(0.08)))
            .frame(maxWidth: .infinity, maxHeight: .infinity)
        }
        .padding(16)
        .navigationTitle(model.selectedCamera?.name ?? "WatchWall")
    }

    @ViewBuilder
    private var overlay: some View {
        if !model.isStreaming {
            EmptyStateView(model: model, showingHubSheet: $showingHubSheet)
        } else {
            if model.decoderStats.framesDecoded == 0 {
                ProgressView("Waiting for video…")
                    .controlSize(.large)
                    .colorScheme(.dark)
            }
            HUDView(model: model)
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

private struct EmptyStateView: View {
    @Bindable var model: WatchWallAppModel
    @Binding var showingHubSheet: Bool

    var body: some View {
        VStack(spacing: 14) {
            Image(systemName: "video.badge.waveform")
                .font(.system(size: 44))
                .foregroundStyle(.white.opacity(0.7))
            Text("No video playing")
                .font(.title3.weight(.semibold))
                .foregroundStyle(.white)
            Text("Run the synthetic mock stream, or connect to a WatchWall hub.")
                .font(.callout)
                .foregroundStyle(.white.opacity(0.7))
                .multilineTextAlignment(.center)
            HStack(spacing: 10) {
                Button("Start Mock Preview", systemImage: "play.fill") { model.startMockPreview() }
                    .buttonStyle(.borderedProminent)
                Button("Configure Hub…", systemImage: "gearshape") { showingHubSheet = true }
                    .buttonStyle(.bordered)
            }
            .controlSize(.large)
        }
        .padding(24)
    }
}

private struct HUDView: View {
    let model: WatchWallAppModel

    var body: some View {
        VStack {
            HStack(alignment: .top) {
                VStack(alignment: .leading, spacing: 2) {
                    Text(model.selectedCamera?.name ?? "Camera")
                        .font(.headline)
                    Text(detailLine)
                        .font(.caption.monospacedDigit())
                    Text(frameLine)
                        .font(.caption.monospacedDigit())
                }
                .foregroundStyle(.white)
                .padding(.horizontal, 10)
                .padding(.vertical, 8)
                .background(.black.opacity(0.55), in: .rect(cornerRadius: 8))

                Spacer()

                if model.mode == .mockPreview {
                    Text("MOCK PREVIEW")
                        .font(.caption.weight(.heavy))
                        .foregroundStyle(.black)
                        .padding(.horizontal, 8)
                        .padding(.vertical, 4)
                        .background(.yellow, in: Capsule())
                }
            }
            Spacer()
        }
        .padding(12)
        .allowsHitTesting(false)
    }

    private var detailLine: String {
        let codec = model.decoderStats.codec.map(Self.codecName) ?? "—"
        let resolution = model.decoderStats.dimensions.map { "\($0.width)×\($0.height)" } ?? "—"
        return "\(codec) · \(resolution)"
    }

    private var frameLine: String {
        let stats = model.decoderStats
        return "Frames \(stats.framesDecoded) · Dropped before keyframe \(stats.droppedBeforeKeyframe)"
    }

    private static func codecName(_ codec: MediaCodec) -> String {
        switch codec {
        case .h264: "H.264"
        case .h265: "H.265"
        case .aac: "AAC"
        }
    }
}
