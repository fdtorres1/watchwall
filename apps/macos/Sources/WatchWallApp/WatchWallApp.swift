import AppKit
import SwiftUI
import WatchWallAppCore

@main
struct WatchWallApp: App {
    @State private var model = WatchWallAppModel()
    @State private var didAutoStart = false

    init() {
        // Lets `swift run` launches show a Dock icon, a menu bar, and a key window.
        NSApplication.shared.setActivationPolicy(.regular)
    }

    var body: some Scene {
        Window("WatchWall", id: "main") {
            ContentView(model: model)
                .frame(minWidth: 960, minHeight: 600)
                .onAppear {
                    NSApplication.shared.activate()
                    if !didAutoStart && model.isMockPreviewMode {
                        didAutoStart = true
                        model.startMockWall()
                    }
                }
        }
        .defaultSize(width: 1360, height: 840)
        .commands { WatchWallCommands(model: model) }

        Settings {
            SettingsView(model: model)
                .frame(width: 600, height: 540)
        }
    }
}

private struct WatchWallCommands: Commands {
    let model: WatchWallAppModel
    @FocusedValue(\.watchWallSettingsAction) private var openSettingsSheet

    var body: some Commands {
        CommandGroup(replacing: .appSettings) {
            if let openSettingsSheet {
                Button("Connection & Auth Settings…", action: openSettingsSheet)
                    .keyboardShortcut(",")
                SettingsLink { Text("Open Settings in Separate Window…") }
            } else {
                SettingsLink { Text("Settings…") }
                    .keyboardShortcut(",")
            }
        }
        CommandGroup(after: .sidebar) {
            Button("Camera Wall") {
                model.workspaceSection = .wall
                model.exitSingleFocus()
            }
                .keyboardShortcut("1")
            Button("Event Timeline") { model.workspaceSection = .timeline }
                .keyboardShortcut("2")
        }
    }
}
