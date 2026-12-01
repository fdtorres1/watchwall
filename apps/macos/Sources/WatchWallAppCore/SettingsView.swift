import SwiftUI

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
        }
        .padding(12)
        .onChange(of: model.hubURLInput) { model.refreshStoredTokenState() }
        .onAppear { model.refreshStoredTokenState() }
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
