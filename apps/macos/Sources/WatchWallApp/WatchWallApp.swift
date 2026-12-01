import AppKit
import SwiftUI
import WatchWallAppCore

@main
struct WatchWallApp: App {
    @State private var model = WatchWallAppModel()

    init() {
        // Lets `swift run` launches show a Dock icon, a menu bar, and a key window.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        // A single window: the shared display layer can only live in one view hierarchy.
        Window("WatchWall", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 860, minHeight: 540)
                .onAppear { NSApplication.shared.activate() }
        }
        .defaultSize(width: 1120, height: 700)
    }
}
