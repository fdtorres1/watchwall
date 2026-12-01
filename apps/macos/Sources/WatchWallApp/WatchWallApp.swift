import AppKit
import SwiftUI
import WatchWallAppCore

@main
struct WatchWallApp: App {
    @State private var model = WatchWallAppModel()
    @State private var runtimeController = CompanionRuntimeController()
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
                    runtimeController.start(model: model)
                    NSApplication.shared.activate()
                    if !didAutoStart && model.isMockPreviewMode {
                        didAutoStart = true
                        model.startMockWall()
                    }
                }
        }
        .defaultSize(width: 1360, height: 840)
        .commands { WatchWallCommands(model: model) }

        MenuBarExtra {
            MenuBarQuickPeekView(model: model, runtime: runtimeController)
        } label: {
            MenuBarExtraLabel(model: model)
                .onAppear { runtimeController.start(model: model) }
        }
        .menuBarExtraStyle(.window)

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
            Divider()
            Button("Toggle Floating PiP") { model.togglePiP() }
                .keyboardShortcut("p", modifiers: [.command, .shift])
            Button("Toggle Quick-Peek") {
                if model.isQuickPeekPresented { model.endQuickPeek() } else { model.openQuickPeek() }
            }
        }
    }
}
