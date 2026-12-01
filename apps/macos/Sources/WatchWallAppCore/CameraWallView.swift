import SwiftUI
import WatchWallProtocol
import WatchWallVideo

/// The monitor wall: a responsive 2×2 grid of camera tiles, or a single focused camera.
///
/// The grid and the focus view are switched mutually exclusively and never animated, so a camera's shared
/// `AVSampleBufferDisplayLayer` is never hosted by two views at once during a transition.
struct CameraWallView: View {
    @Bindable var model: WatchWallAppModel
    let onOpenSettings: (WatchWallAppModel.SettingsTab) -> Void

    private static let gap: CGFloat = 12
    private static let theater = Color(red: 0.055, green: 0.067, blue: 0.086)

    init(
        model: WatchWallAppModel,
        onOpenSettings: @escaping (WatchWallAppModel.SettingsTab) -> Void = { _ in }
    ) {
        self.model = model
        self.onOpenSettings = onOpenSettings
    }

    var body: some View {
        content
            .frame(maxWidth: .infinity, maxHeight: .infinity)
            .background(Self.theater)
            .animation(nil, value: model.focusedCameraId)
            .onExitCommand {
                if model.focusedCameraId != nil { model.exitSingleFocus() }
            }
    }

    @ViewBuilder
    private var content: some View {
        if let focusedId = model.focusedCameraId,
           let camera = model.cameras.first(where: { $0.id == focusedId }) {
            SingleFocusCameraView(
                camera: camera,
                model: model,
                slot: model.slotsByCameraId[camera.id],
                onOpenTimeline: { model.openCameraTimeline(camera.id) }
            )
        } else if model.cameras.isEmpty {
            emptyState
        } else {
            wall
        }
    }

    // MARK: Empty state

    private var emptyState: some View {
        ContentUnavailableView {
            Label("No Cameras", systemImage: "video.slash")
        } description: {
            Text("Connect to your WatchWall hub to see your cameras, or explore the app with a synthetic mock preview.")
        } actions: {
            Button("Connect to Hub") { onOpenSettings(.hub) }
                .buttonStyle(.borderedProminent)
            Button("Switch to Mock Preview") {
                model.setMode(.mockPreview)
                model.startMockWall()
            }
        }
        .environment(\.colorScheme, .dark)
    }

    // MARK: Wall

    private var wall: some View {
        VStack(spacing: Self.gap) {
            grid
            if model.wallPageCount > 1 { pager }
        }
        .padding(Self.gap)
        .overlay(alignment: .center) {
            if showsMockPrompt { mockPrompt }
        }
    }

    private var grid: some View {
        GeometryReader { proxy in
            let cameras = model.visibleWallCameras
            let columns = cameras.count <= 1 ? 1 : 2
            let rows = max(1, cameras.count <= 2 ? 1 : 2)
            let tileWidth = Self.tileWidth(in: proxy.size, columns: columns, rows: rows)
            let tileHeight = tileWidth * 9 / 16
            VStack(spacing: Self.gap) {
                ForEach(Array(stride(from: 0, to: cameras.count, by: columns)), id: \.self) { start in
                    HStack(spacing: Self.gap) {
                        ForEach(cameras[start..<min(start + columns, cameras.count)], id: \.id) { camera in
                            CameraTileView(
                                camera: camera,
                                model: model,
                                slot: model.slotsByCameraId[camera.id],
                                isSelected: model.selectedCameraId == camera.id,
                                onFocus: { model.enterSingleFocus(camera.id) },
                                onOpenTimeline: { model.openCameraTimeline(camera.id) }
                            )
                            .frame(width: tileWidth, height: tileHeight)
                        }
                    }
                }
            }
            .frame(width: proxy.size.width, height: proxy.size.height)
        }
    }

    /// Largest 16:9 tile width such that `columns × rows` tiles plus gaps fit in `size`.
    private static func tileWidth(in size: CGSize, columns: Int, rows: Int) -> CGFloat {
        let availableWidth = max(size.width - gap * CGFloat(columns - 1), 0)
        let availableHeight = max(size.height - gap * CGFloat(rows - 1), 0)
        return max(min(availableWidth / CGFloat(columns), availableHeight / CGFloat(rows) * 16 / 9), 0)
    }

    private var pager: some View {
        HStack(spacing: 12) {
            Button {
                model.setWallPage(model.wallPageIndex - 1)
            } label: {
                Label("Previous", systemImage: "chevron.left")
            }
            .disabled(model.wallPageIndex == 0)

            Text("Page \(model.wallPageIndex + 1) of \(model.wallPageCount)")
                .font(.system(size: 12, weight: .medium).monospacedDigit())
                .foregroundStyle(.white.opacity(0.75))

            Button {
                model.setWallPage(model.wallPageIndex + 1)
            } label: {
                Label("Next", systemImage: "chevron.right")
                    .labelStyle(TrailingIconLabelStyle())
            }
            .disabled(model.wallPageIndex >= model.wallPageCount - 1)
        }
        .controlSize(.small)
        .environment(\.colorScheme, .dark)
    }

    // MARK: Mock prompt

    private var showsMockPrompt: Bool {
        model.mode == .mockPreview
            && !model.isMockStreaming
            && !model.slotsByCameraId.values.contains(where: \.isBatteryAwake)
    }

    private var mockPrompt: some View {
        HStack(spacing: 10) {
            Image(systemName: "play.rectangle.on.rectangle")
                .foregroundStyle(.white.opacity(0.7))
            Text("Mock wall is stopped")
                .font(.system(size: 12, weight: .medium))
                .foregroundStyle(.white.opacity(0.85))
            Button("Start 2×2 Mock Wall") { model.startMockWall() }
                .buttonStyle(.borderedProminent)
            Button("Hub Settings…") { onOpenSettings(.hub) }
        }
        .controlSize(.small)
        .environment(\.colorScheme, .dark)
        .padding(.horizontal, 14)
        .padding(.vertical, 8)
        .background(.ultraThinMaterial, in: Capsule())
        .overlay(Capsule().strokeBorder(Color.white.opacity(0.14), lineWidth: 0.5))
        .shadow(color: .black.opacity(0.4), radius: 12, y: 4)
    }
}

private struct TrailingIconLabelStyle: LabelStyle {
    func makeBody(configuration: Configuration) -> some View {
        HStack(spacing: 4) {
            configuration.title
            configuration.icon
        }
    }
}
