import AppKit
import SwiftUI
import WatchWallProtocol

/// Owns the borderless-feeling, always-on-top Picture-in-Picture `NSPanel`.
@MainActor
public final class FloatingPiPPanelController: NSObject, NSWindowDelegate {
    private static let frameAutosaveName = "WatchWallFloatingPiP"
    private static let defaultSize = NSSize(width: 420, height: 236)
    private static let minSize = NSSize(width: 280, height: 158)
    private static let maxSize = NSSize(width: 960, height: 540)

    private let model: WatchWallAppModel
    private var panel: NSPanel?
    private var hostingView: NSHostingView<AnyView>?
    private var alwaysOnTop: Bool
    private var isClosingProgrammatically = false

    public private(set) var currentCameraId: CameraId?
    public var onClose: (() -> Void)?
    public var isVisible: Bool { panel?.isVisible == true }

    public init(model: WatchWallAppModel, alwaysOnTop: Bool = true) {
        self.model = model
        self.alwaysOnTop = alwaysOnTop
        super.init()
    }

    public func show(cameraId: CameraId) {
        let panel = ensurePanel()
        currentCameraId = cameraId
        hostingView?.rootView = makeRootView(cameraId: cameraId)
        panel.level = alwaysOnTop ? .floating : .normal
        panel.orderFrontRegardless()
    }

    public func close() {
        currentCameraId = nil
        guard let panel, panel.isVisible else {
            tearDownContent()
            return
        }
        isClosingProgrammatically = true
        panel.close()
        isClosingProgrammatically = false
        tearDownContent()
    }

    public func setAlwaysOnTop(_ enabled: Bool) {
        alwaysOnTop = enabled
        panel?.level = enabled ? .floating : .normal
    }

    /// Resizes while keeping the panel's top-right corner anchored and on-screen.
    public func resize(to size: CGSize) {
        guard let panel else { return }
        let width = min(max(size.width, Self.minSize.width), Self.maxSize.width)
        let height = min(max(size.height, Self.minSize.height), Self.maxSize.height)
        let frame = panel.frame
        var next = NSRect(x: frame.maxX - width, y: frame.maxY - height, width: width, height: height)
        if let visible = (panel.screen ?? NSScreen.main)?.visibleFrame {
            next.origin.x = max(visible.minX, min(next.origin.x, visible.maxX - next.width))
            next.origin.y = max(visible.minY, min(next.origin.y, visible.maxY - next.height))
        }
        panel.setFrame(next, display: true, animate: true)
    }

    public func windowWillClose(_ notification: Notification) {
        guard !isClosingProgrammatically else { return }
        currentCameraId = nil
        tearDownContent()
        onClose?()
    }

    // MARK: Panel construction

    private func makeRootView(cameraId: CameraId) -> AnyView {
        AnyView(
            FloatingPiPView(model: model, cameraId: cameraId) { [weak self] size in
                self?.resize(to: size)
            }
        )
    }

    /// Replacing the root view fires `onDisappear`, which detaches the PiP's mirror video controller.
    private func tearDownContent() {
        hostingView?.rootView = AnyView(Color.black)
    }

    private func ensurePanel() -> NSPanel {
        if let panel { return panel }
        let hasSavedFrame = UserDefaults.standard.object(forKey: "NSWindow Frame \(Self.frameAutosaveName)") != nil
        let panel = NSPanel(
            contentRect: Self.defaultFrame(),
            styleMask: [.titled, .closable, .resizable, .fullSizeContentView, .nonactivatingPanel],
            backing: .buffered,
            defer: false
        )
        panel.title = "WatchWall PiP"
        panel.isFloatingPanel = true
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.level = alwaysOnTop ? .floating : .normal
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.titleVisibility = .hidden
        panel.titlebarAppearsTransparent = true
        panel.isMovableByWindowBackground = true
        panel.contentAspectRatio = NSSize(width: 16, height: 9)
        panel.minSize = Self.minSize
        panel.maxSize = Self.maxSize
        panel.backgroundColor = .black
        panel.delegate = self
        // The in-view top bar carries close / pin / size controls, so the stock traffic lights stay hidden.
        for button in [NSWindow.ButtonType.closeButton, .miniaturizeButton, .zoomButton] {
            panel.standardWindowButton(button)?.isHidden = true
        }

        let hosting = NSHostingView(rootView: AnyView(Color.black))
        hosting.sizingOptions = []
        panel.contentView = hosting
        hostingView = hosting

        if !hasSavedFrame { panel.setFrame(Self.defaultFrame(), display: false) }
        panel.setFrameAutosaveName(Self.frameAutosaveName)
        normalizeRestoredFrame(panel)
        self.panel = panel
        return panel
    }

    private static func defaultFrame() -> NSRect {
        let visible = NSScreen.main?.visibleFrame ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let inset: CGFloat = 24
        return NSRect(
            x: visible.maxX - defaultSize.width - inset,
            y: visible.minY + inset,
            width: defaultSize.width,
            height: defaultSize.height
        )
    }

    /// A restored frame may predate the aspect ratio or a display change; pull it back to 16:9 and on-screen.
    private func normalizeRestoredFrame(_ panel: NSPanel) {
        var frame = panel.frame
        let width = min(max(frame.width, Self.minSize.width), Self.maxSize.width)
        let height = (width * 9 / 16).rounded()
        frame = NSRect(x: frame.minX, y: frame.maxY - height, width: width, height: height)
        let screens = NSScreen.screens
        if !screens.contains(where: { $0.visibleFrame.intersects(frame) }) {
            frame = Self.defaultFrame()
        }
        if frame != panel.frame { panel.setFrame(frame, display: false) }
    }
}
