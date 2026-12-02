import AppKit
import SwiftUI
import WatchWallProtocol

public struct SettingsView: View {
    @Bindable var model: WatchWallAppModel
    private let onConnected: (() -> Void)?

    public init(model: WatchWallAppModel, onConnected: (() -> Void)? = nil) {
        self.model = model
        self.onConnected = onConnected
    }

    public var body: some View {
        TabView(selection: $model.settingsTab) {
            hubSettings
                .tabItem { Label("Hub Connection", systemImage: "network") }
                .tag(WatchWallAppModel.SettingsTab.hub)
            authSettings
                .tabItem { Label("Eufy Account", systemImage: "person.crop.circle") }
                .tag(WatchWallAppModel.SettingsTab.eufyAuth)
            wallSettings
                .tabItem { Label("Wall & Battery", systemImage: "square.grid.2x2") }
                .tag(WatchWallAppModel.SettingsTab.preferences)
            companionSettings
                .tabItem { Label("Companion & Alerts", systemImage: "bell.badge") }
                .tag(WatchWallAppModel.SettingsTab.companion)
        }
        .padding(12)
        .onChange(of: model.hubURLInput) { model.refreshStoredTokenState() }
        .onAppear {
            model.refreshStoredTokenState()
            model.refreshNotificationAuthorizationStatus()
        }
        .onReceive(NotificationCenter.default.publisher(for: NSApplication.didBecomeActiveNotification)) { _ in
            model.refreshNotificationAuthorizationStatus()
        }
        .onDisappear { model.clearSensitiveDrafts() }
    }

    private var hubSettings: some View {
        Form {
            Section {
                TextField("Hub URL", text: $model.hubURLInput, prompt: Text("http://127.0.0.1:8791"))
                    .textContentType(.URL)
                    .autocorrectionDisabled()
                    .onSubmit { model.refreshStoredTokenState() }
                if let message = model.hubURLValidationMessage {
                    Text(message).font(.caption).foregroundStyle(.red)
                } else {
                    Text("Bare remote hostnames use HTTPS (https://). Plain HTTP works for loopback, such as http://127.0.0.1:8791. Remote hubs require a bearer token.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
                if model.parsedEndpoint?.isInsecureRemote == true {
                    Label(
                        "This remote hub uses plaintext HTTP. Your bearer token and video would cross the network unencrypted.",
                        systemImage: "exclamationmark.triangle.fill"
                    )
                    .font(.callout.bold())
                    .foregroundStyle(.orange)
                    Toggle("Allow plaintext HTTP (private VPN / Tailscale only)", isOn: $model.allowInsecureRemoteTransport)
                }
            } header: {
                Text("Hub")
            }

            Section {
                SecureField("Bearer Token", text: $model.bearerTokenInput)
                    .autocorrectionDisabled()
                HStack {
                    Button("Save Token") { model.saveToken() }
                        .disabled(trimmedToken.isEmpty || model.parsedEndpoint == nil)
                    Button("Delete Token", role: .destructive) { model.deleteToken() }
                        .disabled(!model.hasStoredToken)
                    if model.hasStoredToken {
                        Button("Load Saved") { model.loadStoredToken() }
                            .help("Fill the token field from the macOS Keychain")
                    }
                    Spacer()
                    Label(
                        model.hasStoredToken ? "Saved in Keychain" : "No saved token",
                        systemImage: model.hasStoredToken ? "key.fill" : "key"
                    )
                    .font(.caption)
                    .foregroundStyle(.secondary)
                }
            } header: {
                Text("Authentication")
            } footer: {
                Text("Tokens are stored per hub in the macOS Keychain and are never written to logs.")
            }

            Section {
                HStack {
                    Button("Test Health") { model.testHubHealth() }
                        .disabled(!model.canAttemptConnection || model.isCheckingHealth)
                    if model.isCheckingHealth {
                        ProgressView().controlSize(.small)
                    }
                }
                if let status = model.healthStatus {
                    Text(status)
                        .font(.callout)
                        .foregroundStyle(.secondary)
                        .textSelection(.enabled)
                }
            } header: {
                Text("Diagnostics")
            }

            Section {
                HStack {
                    Button("Connect") {
                        if model.connect() { onConnected?() }
                    }
                    .keyboardShortcut(.defaultAction)
                    .buttonStyle(.borderedProminent)
                    .disabled(!model.canAttemptConnection)
                    Button("Disconnect") { model.disconnect() }
                        .disabled(!model.isLiveConnectionActive)
                }
            }

            if let banner = model.statusBanner {
                Section {
                    Text(banner).font(.callout).foregroundStyle(.orange)
                }
            }
        }
        .formStyle(.grouped)
    }

    private var trimmedToken: String {
        model.bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var authSettings: some View {
        ScrollView {
            AuthChallengeView(
                authState: model.authState,
                bridgeConnected: model.bridgeConnected,
                updatedAtMs: model.authUpdatedAtMs,
                isLiveHubMode: model.mode == .liveHub,
                isConnected: model.isLiveConnectionActive,
                isRefreshing: model.isRefreshingAuthStatus,
                isSubmitting: model.isSubmittingAuthChallenge,
                feedbackMessage: model.authFeedbackMessage,
                feedbackIsError: model.authFeedbackIsError,
                onRefresh: { model.refreshAuthStatus() },
                onSubmitCaptcha: { id, answer in model.submitCaptcha(challengeId: id, answer: answer) },
                onSubmitTwoFactor: { id, code in model.submitTwoFactor(challengeId: id, code: code) },
                onSimulateMockAuth: model.mode == .mockPreview ? { model.simulateMockAuthState($0) } : nil
            )
            .frame(maxWidth: .infinity, alignment: .leading)
            .padding(16)
        }
    }

    private var wallSettings: some View {
        let idleTimeout = preference(\.defaultBatteryIdleTimeoutSecs)
        let presets: [UInt32] = [15, 30, 60, 120, 300]
        let stepDuration = preference(\.ptzStepDurationMs)
        return Form {
            Section("Battery Cameras") {
                Picker("Idle sleep preset", selection: idleTimeout) {
                    ForEach(presets, id: \.self) { seconds in
                        Text("\(seconds)s").tag(seconds)
                    }
                    if !presets.contains(idleTimeout.wrappedValue) {
                        Text("Custom").tag(idleTimeout.wrappedValue)
                    }
                }
                Stepper(
                    "Sleep after \(idleTimeout.wrappedValue) seconds of inactivity",
                    value: idleTimeout, in: 10 ... 300
                )
                Toggle("Auto-wake battery cameras on motion events", isOn: preference(\.autoWakeBatteryOnMotion))
            }
            Section("Camera Wall") {
                Toggle("Show stream FPS / codec telemetry badges", isOn: preference(\.showTelemetryBadges))
            }
            Section("Pan, Tilt & Zoom") {
                Picker("PTZ speed", selection: preference(\.ptzSpeed)) {
                    Text("Slow").tag(UInt8(1))
                    Text("Normal").tag(UInt8(2))
                    Text("Fast").tag(UInt8(3))
                }
                .pickerStyle(.segmented)
                Stepper(
                    "PTZ step duration: \(stepDuration.wrappedValue) ms",
                    value: stepDuration, in: 50 ... 2_000, step: 50
                )
            }
        }
        .formStyle(.grouped)
    }

    private static let notifiableKinds: [(kind: EventKind, title: String)] = [
        (.person, "Person"), (.ring, "Doorbell Ring"), (.motion, "Motion"), (.pet, "Pet"),
        (.vehicle, "Vehicle"), (.crying, "Crying"), (.batteryLow, "Battery Low"), (.cameraOffline, "Camera Offline"),
    ]

    private var companionSettings: some View {
        let cooldown = preference(\.notificationCooldownSecs)
        let hotkey = preference(\.globalHotkey)
        return Form {
            Section {
                Toggle("Enable macOS push notifications", isOn: preference(\.notificationsEnabled))
                Toggle("Play alert sound", isOn: preference(\.notificationSoundEnabled))
                Toggle("Attach camera snapshot", isOn: preference(\.notificationIncludeSnapshots))
                Stepper(
                    "Alert cooldown per camera and event type: \(cooldown.wrappedValue)s",
                    value: cooldown, in: 0 ... 300, step: 5
                )
                DisclosureGroup("Alert on these events") {
                    ForEach(Self.notifiableKinds, id: \.kind) { entry in
                        Toggle(entry.title, isOn: notifiedKindBinding(entry.kind))
                    }
                }
                HStack {
                    Label(notificationStatusText, systemImage: notificationStatusSymbol)
                        .foregroundStyle(notificationStatusColor)
                    Spacer()
                    Button("Request Permission") { model.requestNotificationAuthorization() }
                        .disabled(model.notificationAuthorizationStatus == .unavailableUnbundled)
                    Button("Send Test Alert") { model.sendTestNotification() }
                        .disabled(model.notificationAuthorizationStatus == .unavailableUnbundled)
                }
                if model.notificationAuthorizationStatus == .unavailableUnbundled {
                    Text("Native macOS banners need the bundled app. Package and launch it with ./scripts/package-macos-app.sh; `swift run` builds cannot post notifications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                } else if model.notificationAuthorizationStatus == .denied {
                    Text("Notifications are turned off for WatchWall. Enable them in System Settings › Notifications.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            } header: {
                Text("Notifications")
            }

            Section {
                Toggle("Enable global quick-peek shortcut", isOn: preference(\.globalHotkeyEnabled))
                Picker("Global shortcut", selection: hotkey) {
                    ForEach(GlobalHotkeyShortcut.presets) { preset in
                        Text(preset.displayString).tag(preset)
                    }
                    if !GlobalHotkeyShortcut.presets.contains(hotkey.wrappedValue) {
                        Text(hotkey.wrappedValue.displayString).tag(hotkey.wrappedValue)
                    }
                }
                .disabled(!model.preferences.globalHotkeyEnabled)
                if let message = model.globalHotkeyStatusMessage {
                    Label(message, systemImage: "exclamationmark.triangle.fill")
                        .font(.caption)
                        .foregroundStyle(.orange)
                } else {
                    Label(hotkeyStatusText, systemImage: model.isGlobalHotkeyRegistered ? "checkmark.circle.fill" : "circle.dashed")
                        .font(.caption)
                        .foregroundStyle(model.isGlobalHotkeyRegistered ? Color.green : Color.secondary)
                }
                Toggle("Keep Floating PiP always on top", isOn: preference(\.pipAlwaysOnTop))
            } header: {
                Text("Menu-Bar Quick-Peek & Floating PiP")
            } footer: {
                Text("The shortcut toggles the menu-bar quick-peek from any app. Pop a camera into Picture in Picture from the wall, the quick-peek, or ⇧⌘P.")
            }
        }
        .formStyle(.grouped)
    }

    private var notificationStatusText: String {
        switch model.notificationAuthorizationStatus {
        case .notDetermined: "Permission not requested"
        case .authorized: "Notifications allowed"
        case .provisional: "Delivered quietly (provisional)"
        case .denied: "Notifications denied"
        case .unavailableUnbundled: "Unavailable (unbundled build)"
        }
    }

    private var notificationStatusSymbol: String {
        switch model.notificationAuthorizationStatus {
        case .authorized, .provisional: "checkmark.circle.fill"
        case .notDetermined: "questionmark.circle"
        case .denied: "xmark.octagon.fill"
        case .unavailableUnbundled: "exclamationmark.triangle.fill"
        }
    }

    private var notificationStatusColor: Color {
        switch model.notificationAuthorizationStatus {
        case .authorized, .provisional: .green
        case .notDetermined: .secondary
        case .denied: .red
        case .unavailableUnbundled: .orange
        }
    }

    private var hotkeyStatusText: String {
        if model.isGlobalHotkeyRegistered { return "Registered" }
        return model.preferences.globalHotkeyEnabled ? "Not registered" : "Disabled"
    }

    private func notifiedKindBinding(_ kind: EventKind) -> Binding<Bool> {
        Binding {
            model.preferences.notifiedEventKinds.contains(kind)
        } set: { enabled in
            var preferences = model.preferences
            var kinds = preferences.notifiedEventKinds
            if enabled {
                if !kinds.contains(kind) { kinds.append(kind) }
            } else {
                kinds.removeAll { $0 == kind }
            }
            preferences.notifiedEventKinds = kinds
            model.updatePreferences(preferences)
        }
    }

    private func preference<Value>(_ keyPath: WritableKeyPath<WallPreferences, Value>) -> Binding<Value> {
        Binding {
            model.preferences[keyPath: keyPath]
        } set: { value in
            var preferences = model.preferences
            preferences[keyPath: keyPath] = value
            model.updatePreferences(preferences)
        }
    }
}
