import SwiftUI

struct HubConnectionSheet: View {
    @Bindable var model: WatchWallAppModel
    @Environment(\.dismiss) private var dismiss

    var body: some View {
        VStack(spacing: 0) {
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
                            Button("Show Saved") { model.loadStoredToken() }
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

                if let banner = model.statusBanner {
                    Section {
                        Text(banner).font(.callout).foregroundStyle(.orange)
                    }
                }
            }
            .formStyle(.grouped)
            .onChange(of: model.hubURLInput) { model.refreshStoredTokenState() }

            Divider()

            HStack {
                Button("Close", role: .cancel) { dismiss() }
                    .keyboardShortcut(.cancelAction)
                Spacer()
                Button("Connect") {
                    if model.connect() { dismiss() }
                }
                .keyboardShortcut(.defaultAction)
                .buttonStyle(.borderedProminent)
                .disabled(!model.canAttemptConnection)
            }
            .padding(12)
        }
        .frame(width: 520)
        .onAppear { model.refreshStoredTokenState() }
        .onDisappear { model.clearSensitiveDrafts() }
    }

    private var trimmedToken: String {
        model.bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
    }
}
