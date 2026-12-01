import AppKit
import Observation
import SwiftUI

/// Bridges the model's companion state (quick-peek, PiP, notifications, global shortcut) to AppKit surfaces.
///
/// The model owns the `GlobalHotkeyManager`; this controller never registers hotkeys itself. It only
/// reconciles `isQuickPeekPresented` / `pipCameraId` / `pipAlwaysOnTop` with the menu-bar popover (or a
/// fallback panel when the status item is unavailable) and the floating PiP panel.
@MainActor
public final class CompanionRuntimeController: NSObject, NSWindowDelegate {
    private weak var model: WatchWallAppModel?
    private var pipController: FloatingPiPPanelController?
    private var fallbackPanel: NSPanel?
    private var started = false
    private var observationGeneration = 0

    /// `true` while the menu-bar popover or the fallback panel is on screen.
    public private(set) var isQuickPeekUIVisible = false

    public override init() {
        super.init()
    }

    // MARK: Lifecycle

    public func start(model: WatchWallAppModel) {
        guard !started else { return }
        started = true
        self.model = model

        let pip = FloatingPiPPanelController(model: model, alwaysOnTop: model.preferences.pipAlwaysOnTop)
        pip.onClose = { [weak model] in model?.closePiP() }
        pipController = pip

        // Idempotent: also enables the global shortcut for unbundled `swift run` launches.
        model.applyGlobalHotkeyPreference()
        if model.preferences.notificationsEnabled, model.notificationAuthorizationStatus == .notDetermined {
            model.requestNotificationAuthorization()
        }

        observe()
        reconcile()
    }

    public func stop() {
        guard started else { return }
        started = false
        observationGeneration += 1
        dismissFallbackPanel()
        pipController?.close()
        pipController = nil
        isQuickPeekUIVisible = false
    }

    public func setQuickPeekUIVisible(_ visible: Bool) {
        isQuickPeekUIVisible = visible
    }

    // MARK: Observation

    private func observe() {
        guard started, let model else { return }
        let generation = observationGeneration
        withObservationTracking {
            _ = model.isQuickPeekPresented
            _ = model.pipCameraId
            _ = model.preferences.pipAlwaysOnTop
        } onChange: { [weak self] in
            // `onChange` fires before the mutation lands; hop so reconcile sees the new values.
            Task { @MainActor [weak self] in
                guard let self, self.started, self.observationGeneration == generation else { return }
                self.reconcile()
                self.observe()
            }
        }
    }

    private func reconcile() {
        guard started, let model else { return }
        reconcilePiP(model)
        reconcileQuickPeek(model)
    }

    private func reconcilePiP(_ model: WatchWallAppModel) {
        guard let pip = pipController else { return }
        pip.setAlwaysOnTop(model.preferences.pipAlwaysOnTop)
        if let cameraId = model.pipCameraId {
            if pip.currentCameraId != cameraId || !pip.isVisible { pip.show(cameraId: cameraId) }
        } else if pip.currentCameraId != nil || pip.isVisible {
            pip.close()
        }
    }

    private func reconcileQuickPeek(_ model: WatchWallAppModel) {
        if model.isQuickPeekPresented, !isQuickPeekUIVisible {
            presentQuickPeek(model)
        } else if !model.isQuickPeekPresented, isQuickPeekUIVisible {
            dismissQuickPeek()
        }
    }

    // MARK: Quick-peek presentation

    private func presentQuickPeek(_ model: WatchWallAppModel) {
        if let button = Self.findStatusBarButton() {
            button.performClick(nil)
        } else {
            presentFallbackPanel(model)
        }
    }

    private func dismissQuickPeek() {
        if fallbackPanel != nil {
            dismissFallbackPanel()
        } else if isQuickPeekUIVisible, let button = Self.findStatusBarButton() {
            button.performClick(nil)
        }
    }

    private static func findStatusBarButton() -> NSStatusBarButton? {
        for window in NSApplication.shared.windows
            where window.isVisible && window.occlusionState.contains(.visible) && window.screen != nil {
            if let button = findStatusBarButton(in: window.contentView) { return button }
        }
        return nil
    }

    private static func findStatusBarButton(in view: NSView?) -> NSStatusBarButton? {
        guard let view else { return nil }
        if let button = view as? NSStatusBarButton { return button }
        for subview in view.subviews {
            if let button = findStatusBarButton(in: subview) { return button }
        }
        return nil
    }

    // MARK: Fallback panel (menu bar hidden / notch overflow)

    private func presentFallbackPanel(_ model: WatchWallAppModel) {
        if let fallbackPanel {
            fallbackPanel.orderFrontRegardless()
            return
        }
        let hosting = NSHostingView(rootView: MenuBarQuickPeekView(model: model, runtime: self))
        let size = hosting.fittingSize
        let panel = QuickPeekFallbackPanel(
            contentRect: NSRect(origin: .zero, size: size),
            styleMask: [.nonactivatingPanel, .fullSizeContentView],
            backing: .buffered,
            defer: false
        )
        panel.isFloatingPanel = true
        panel.level = .statusBar
        panel.hidesOnDeactivate = false
        panel.isReleasedWhenClosed = false
        panel.isOpaque = false
        panel.backgroundColor = .clear
        panel.hasShadow = true
        panel.collectionBehavior = [.canJoinAllSpaces, .fullScreenAuxiliary]
        panel.delegate = self
        let material = NSVisualEffectView()
        material.material = .popover
        material.state = .active
        material.wantsLayer = true
        material.layer?.cornerRadius = 12
        material.layer?.masksToBounds = true
        hosting.translatesAutoresizingMaskIntoConstraints = false
        material.addSubview(hosting)
        NSLayoutConstraint.activate([
            hosting.leadingAnchor.constraint(equalTo: material.leadingAnchor),
            hosting.trailingAnchor.constraint(equalTo: material.trailingAnchor),
            hosting.topAnchor.constraint(equalTo: material.topAnchor),
            hosting.bottomAnchor.constraint(equalTo: material.bottomAnchor),
        ])
        panel.contentView = material

        let visible = (NSScreen.main ?? NSScreen.screens.first)?.visibleFrame
            ?? NSRect(x: 0, y: 0, width: 1440, height: 900)
        let height = min(size.height, visible.height - 16)
        panel.setFrame(
            NSRect(x: visible.maxX - size.width - 12, y: visible.maxY - height - 8, width: size.width, height: height),
            display: true
        )
        fallbackPanel = panel
        panel.makeKeyAndOrderFront(nil)
    }

    private func dismissFallbackPanel() {
        guard let panel = fallbackPanel else { return }
        fallbackPanel = nil
        panel.delegate = nil
        // Dropping the content fires `onDisappear` so the popover view releases its mirror controller.
        panel.contentView = NSView()
        panel.orderOut(nil)
        isQuickPeekUIVisible = false
    }

    public func windowDidResignKey(_ notification: Notification) {
        guard let panel = notification.object as? NSPanel, panel === fallbackPanel else { return }
        dismissFallbackPanel()
        model?.endQuickPeek()
    }
}

/// Borderless panels refuse key status by default; the fallback needs it to detect click-away.
private final class QuickPeekFallbackPanel: NSPanel {
    override var canBecomeKey: Bool { true }
}
