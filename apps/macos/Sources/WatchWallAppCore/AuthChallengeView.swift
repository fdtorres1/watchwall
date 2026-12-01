import AppKit
import SwiftUI
import WatchWallProtocol
import WatchWallVideo

/// Eufy account auth status, CAPTCHA, and two-factor challenge UI.
///
/// Pure value-in / closure-out view. Challenge answers live only in local `@State`
/// and are wiped on submit, on any challenge/auth-state change, and on disappear.
/// Answers and codes are never logged or printed.
struct AuthChallengeView: View {
    let authState: AuthState
    let bridgeConnected: Bool
    let updatedAtMs: UInt64?
    let isLiveHubMode: Bool
    let isConnected: Bool
    let isRefreshing: Bool
    let isSubmitting: Bool
    let feedbackMessage: String?
    let feedbackIsError: Bool

    let onRefresh: () -> Void
    let onSubmitCaptcha: (_ challengeId: String, _ answer: String) -> Void
    let onSubmitTwoFactor: (_ challengeId: String, _ code: String) -> Void
    var onSimulateMockAuth: ((AuthState) -> Void)?

    @State private var captchaAnswer = ""
    @State private var twoFactorCode = ""

    var body: some View {
        VStack(alignment: .leading, spacing: 14) {
            statusCard
            stateContent
            if let feedbackMessage {
                feedbackRow(feedbackMessage)
            }
            if !isLiveHubMode, let onSimulateMockAuth {
                mockSandbox(onSimulateMockAuth)
            }
        }
        .onChange(of: authState) { _, _ in clearSecrets() }
        .onChange(of: activeChallengeId) { _, _ in clearSecrets() }
        .onDisappear { clearSecrets() }
    }

    // MARK: Secrets hygiene

    private var activeChallengeId: String? {
        switch authState {
        case let .captchaRequired(challenge): challenge.challengeId
        case let .twoFactorRequired(challenge): challenge.challengeId
        default: nil
        }
    }

    private func clearSecrets() {
        captchaAnswer = ""
        twoFactorCode = ""
    }

    private var canSubmit: Bool {
        !isSubmitting && (!isLiveHubMode || isConnected)
    }

    private func isExpired(_ expiresAtMs: UInt64?, at date: Date = Date()) -> Bool {
        guard let expiresAtMs else { return false }
        return expiresAtMs <= Self.nowMs(at: date)
    }

    private func submitCaptcha(challengeId: String, expiresAtMs: UInt64?) {
        let answer = captchaAnswer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isExpired(expiresAtMs) else { clearSecrets(); return }
        clearSecrets()
        guard !answer.isEmpty else { return }
        onSubmitCaptcha(challengeId, answer)
    }

    private func submitTwoFactor(challengeId: String, expiresAtMs: UInt64?) {
        let code = twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !isExpired(expiresAtMs) else { clearSecrets(); return }
        clearSecrets()
        guard !code.isEmpty else { return }
        onSubmitTwoFactor(challengeId, code)
    }

    // MARK: Status card

    private var statusCard: some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack(alignment: .firstTextBaseline) {
                    Label("Eufy Account", systemImage: "person.badge.key")
                        .font(.headline)
                    Spacer()
                    Button {
                        onRefresh()
                    } label: {
                        if isRefreshing {
                            HStack(spacing: 6) {
                                ProgressView().controlSize(.small)
                                Text("Refreshing…")
                            }
                        } else {
                            Label("Refresh Status", systemImage: "arrow.clockwise")
                        }
                    }
                    .disabled(isRefreshing || (isLiveHubMode && !isConnected))
                    .help("Ask the hub for the current Eufy authentication status")
                }

                HStack(spacing: 8) {
                    statusChip(
                        title: "Bridge",
                        value: bridgeConnected ? "Connected" : "Disconnected",
                        color: bridgeConnected ? .green : .orange,
                        symbol: bridgeConnected ? "link" : "link.badge.plus"
                    )
                    let badge = authBadge
                    statusChip(title: "Auth", value: badge.label, color: badge.color, symbol: badge.symbol)
                    Spacer(minLength: 0)
                }

                Text(updatedAtMs.map { "Last updated \(Self.formatTimestamp($0))" } ?? "Not yet updated")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .monospacedDigit()
            }
        }
    }

    private func statusChip(title: String, value: String, color: Color, symbol: String) -> some View {
        HStack(spacing: 5) {
            Image(systemName: symbol)
                .foregroundStyle(color)
            Text(title).foregroundStyle(.secondary)
            Text(value).fontWeight(.semibold)
        }
        .font(.caption)
        .padding(.horizontal, 8)
        .padding(.vertical, 4)
        .background(color.opacity(0.14), in: Capsule())
        .accessibilityElement(children: .combine)
    }

    private var authBadge: (label: String, color: Color, symbol: String) {
        switch authState {
        case .unconfigured: ("Not configured", .secondary, "gearshape")
        case .connecting: ("Connecting", .orange, "network")
        case .authenticated: ("Authenticated", .green, "checkmark.seal.fill")
        case .captchaRequired: ("CAPTCHA required", .orange, "exclamationmark.shield")
        case .twoFactorRequired: ("2FA required", .orange, "lock.shield")
        case .failed: ("Failed", .red, "xmark.octagon.fill")
        }
    }

    // MARK: State content

    @ViewBuilder
    private var stateContent: some View {
        switch authState {
        case .unconfigured:
            unconfiguredView
        case .connecting:
            connectingView
        case let .authenticated(sessionExpiresAtMs, authenticatedAtMs):
            authenticatedView(sessionExpiresAtMs: sessionExpiresAtMs, authenticatedAtMs: authenticatedAtMs)
        case let .captchaRequired(challenge):
            captchaView(challenge)
        case let .twoFactorRequired(challenge):
            twoFactorView(challenge)
        case let .failed(code, message, retryable):
            failedView(code: code, message: message, retryable: retryable)
        }
    }

    private var unconfiguredView: some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Label("Eufy account not configured", systemImage: "gearshape.2")
                    .font(.headline)
                Text("Eufy account setup lives on the hub and its Eufy sidecar, which keep credentials in a local store readable only by the hub user (file mode 0600).")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
                Text("This app never stores Eufy cloud credentials. It only relays CAPTCHA and two-factor answers to the hub when the cloud asks for them.")
                    .font(.callout)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    private var connectingView: some View {
        card {
            HStack(spacing: 10) {
                ProgressView().controlSize(.small)
                Text("Connecting to Eufy cloud…")
                    .font(.callout)
            }
            .accessibilityElement(children: .combine)
        }
    }

    private func authenticatedView(sessionExpiresAtMs: UInt64?, authenticatedAtMs: UInt64?) -> some View {
        card {
            VStack(alignment: .leading, spacing: 8) {
                Label("Signed in to Eufy", systemImage: "checkmark.circle.fill")
                    .font(.headline)
                    .foregroundStyle(.green)
                if let authenticatedAtMs {
                    detailRow("Authenticated", Self.formatTimestamp(authenticatedAtMs))
                }
                if let sessionExpiresAtMs {
                    detailRow("Session expires", Self.formatTimestamp(sessionExpiresAtMs))
                }
                if authenticatedAtMs == nil && sessionExpiresAtMs == nil {
                    Text("No session timestamps reported.")
                        .font(.caption)
                        .foregroundStyle(.secondary)
                }
            }
        }
    }

    private func captchaView(_ challenge: CaptchaChallenge) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("CAPTCHA required", systemImage: "exclamationmark.shield")
                        .font(.headline)
                    Spacer()
                    expiryBadge(challenge.expiresAtMs)
                }
                Text("Type the characters shown below to continue signing in.")
                    .font(.callout)
                    .foregroundStyle(.secondary)

                CaptchaImageCard(imageBase64: challenge.imageBase64, challengeId: challenge.challengeId)

                TextField("Answer", text: $captchaAnswer)
                    .textFieldStyle(.roundedBorder)
                    .autocorrectionDisabled()
                    .disabled(!canSubmit)
                    .onSubmit { submitCaptcha(challengeId: challenge.challengeId, expiresAtMs: challenge.expiresAtMs) }
                    .accessibilityLabel("CAPTCHA answer")

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let expired = isExpired(challenge.expiresAtMs, at: context.date)
                    submitRow(
                        title: "Submit CAPTCHA",
                        help: "Send the CAPTCHA answer to the hub",
                        expired: expired,
                        isEmpty: captchaAnswer.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) { submitCaptcha(challengeId: challenge.challengeId, expiresAtMs: challenge.expiresAtMs) }
                }
            }
        }
    }

    private func twoFactorView(_ challenge: TwoFactorChallenge) -> some View {
        card {
            VStack(alignment: .leading, spacing: 10) {
                HStack {
                    Label("Two-factor code required", systemImage: "lock.shield")
                        .font(.headline)
                    Spacer()
                    expiryBadge(challenge.expiresAtMs)
                }

                HStack(spacing: 10) {
                    Image(systemName: Self.symbol(for: challenge.method))
                        .font(.title2)
                        .foregroundStyle(.tint)
                        .frame(width: 30)
                    VStack(alignment: .leading, spacing: 2) {
                        Text(Self.label(for: challenge.method))
                            .font(.callout.weight(.semibold))
                        if let hint = challenge.destinationHint, !hint.isEmpty {
                            Text("Sent to \(hint)")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                                .monospacedDigit()
                        } else {
                            Text("Enter the code from your verification method.")
                                .font(.caption)
                                .foregroundStyle(.secondary)
                        }
                    }
                }
                .accessibilityElement(children: .combine)

                TextField("Verification code", text: $twoFactorCode)
                    .textFieldStyle(.roundedBorder)
                    .textContentType(.oneTimeCode)
                    .autocorrectionDisabled()
                    .monospacedDigit()
                    .disabled(!canSubmit)
                    .onSubmit { submitTwoFactor(challengeId: challenge.challengeId, expiresAtMs: challenge.expiresAtMs) }
                    .accessibilityLabel("Two-factor verification code")

                TimelineView(.periodic(from: .now, by: 1)) { context in
                    let expired = isExpired(challenge.expiresAtMs, at: context.date)
                    submitRow(
                        title: "Verify Code",
                        help: "Send the verification code to the hub",
                        expired: expired,
                        isEmpty: twoFactorCode.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
                    ) { submitTwoFactor(challengeId: challenge.challengeId, expiresAtMs: challenge.expiresAtMs) }
                }
            }
        }
    }

    /// Submit button row. Disabled once the challenge expires, with guidance on how to get a fresh one.
    private func submitRow(
        title: String, help: String, expired: Bool, isEmpty: Bool, action: @escaping () -> Void
    ) -> some View {
        HStack {
            if expired {
                Label("Challenge expired. Use Refresh Status to request a new one.", systemImage: "clock.badge.exclamationmark")
                    .font(.caption)
                    .foregroundStyle(.red)
                    .fixedSize(horizontal: false, vertical: true)
            }
            if isSubmitting {
                ProgressView().controlSize(.small)
            }
            Spacer()
            Button(title, action: action)
                .buttonStyle(.borderedProminent)
                .keyboardShortcut(.defaultAction)
                .disabled(!canSubmit || expired || isEmpty)
                .help(expired ? "This challenge has expired" : help)
        }
    }

    private func failedView(code: String, message: String, retryable: Bool) -> some View {
        card(tint: .red) {
            VStack(alignment: .leading, spacing: 8) {
                HStack {
                    Label("Authentication failed", systemImage: "xmark.octagon.fill")
                        .font(.headline)
                        .foregroundStyle(.red)
                    Spacer()
                    Text(retryable ? "Retryable" : "Not retryable")
                        .font(.caption.weight(.semibold))
                        .padding(.horizontal, 8)
                        .padding(.vertical, 3)
                        .background((retryable ? Color.orange : Color.red).opacity(0.18), in: Capsule())
                        .foregroundStyle(retryable ? Color.orange : Color.red)
                }
                detailRow("Code", code)
                Text(message)
                    .font(.callout)
                    .fixedSize(horizontal: false, vertical: true)
                Text(retryable
                    ? "This may be temporary. Once the cause is resolved, use Refresh Status to try again."
                    : "Retrying won't help. Fix the Eufy account setup on the hub, then use Refresh Status to check again.")
                    .font(.caption)
                    .foregroundStyle(.secondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
    }

    // MARK: Feedback & sandbox

    private func feedbackRow(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 8) {
            Image(systemName: feedbackIsError ? "exclamationmark.triangle.fill" : "checkmark.circle.fill")
                .foregroundStyle(feedbackIsError ? Color.red : Color.green)
            Text(message)
                .font(.callout)
                .fixedSize(horizontal: false, vertical: true)
            Spacer(minLength: 0)
        }
        .padding(10)
        .background((feedbackIsError ? Color.red : Color.green).opacity(0.12), in: .rect(cornerRadius: 8))
        .accessibilityElement(children: .combine)
    }

    private func mockSandbox(_ simulate: @escaping (AuthState) -> Void) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Divider()
            Label("Mock Challenge Sandbox", systemImage: "testtube.2")
                .font(.caption.weight(.semibold))
                .foregroundStyle(.secondary)
            HStack(spacing: 6) {
                Button("Authenticated") {
                    let now = Self.nowMs()
                    simulate(.authenticated(sessionExpiresAtMs: now + 24 * 3_600_000, authenticatedAtMs: now))
                }
                Button("CAPTCHA") {
                    let captcha = MockCatalog.makeSyntheticCaptchaPNG()
                    simulate(.captchaRequired(challenge: CaptchaChallenge(
                        challengeId: "mock-captcha-1",
                        imageBase64: captcha.base64,
                        mimeType: captcha.mimeType,
                        expiresAtMs: Self.nowMs() + 300_000
                    )))
                }
                Button("2FA (Email)") {
                    simulate(.twoFactorRequired(challenge: TwoFactorChallenge(
                        challengeId: "mock-2fa-1",
                        method: .email,
                        destinationHint: "u***@example.com",
                        expiresAtMs: Self.nowMs() + 300_000
                    )))
                }
                Button("Failed") {
                    simulate(.failed(code: "MOCK_FAILURE", message: "Simulated authentication failure.", retryable: true))
                }
            }
            .controlSize(.small)
            .buttonStyle(.bordered)
        }
    }

    // MARK: Building blocks

    private func card<Content: View>(tint: Color? = nil, @ViewBuilder content: () -> Content) -> some View {
        content()
            .padding(12)
            .frame(maxWidth: .infinity, alignment: .leading)
            .background((tint ?? Color.primary).opacity(tint == nil ? 0.05 : 0.08), in: .rect(cornerRadius: 10))
            .overlay(
                RoundedRectangle(cornerRadius: 10)
                    .strokeBorder((tint ?? Color.primary).opacity(tint == nil ? 0.10 : 0.30), lineWidth: 0.5)
            )
    }

    private func detailRow(_ title: String, _ value: String) -> some View {
        HStack(alignment: .firstTextBaseline, spacing: 8) {
            Text(title)
                .font(.caption)
                .foregroundStyle(.secondary)
                .frame(width: 100, alignment: .leading)
            Text(value)
                .font(.callout)
                .monospacedDigit()
                .textSelection(.enabled)
        }
    }

    /// Live countdown that flips to "Expired" without waiting for another status update.
    @ViewBuilder
    private func expiryBadge(_ expiresAtMs: UInt64?) -> some View {
        if let expiresAtMs {
            TimelineView(.periodic(from: .now, by: 1)) { context in
                let remainingMs = Int64(clamping: expiresAtMs) - Int64(clamping: Self.nowMs(at: context.date))
                let expired = remainingMs <= 0
                let seconds = max(0, Int((remainingMs + 999) / 1_000))
                Label(
                    expired ? "Expired" : String(format: "Expires in %d:%02d", seconds / 60, seconds % 60),
                    systemImage: expired ? "clock.badge.exclamationmark" : "clock"
                )
                .font(.caption)
                .monospacedDigit()
                .padding(.horizontal, 8)
                .padding(.vertical, 3)
                .background((expired ? Color.red : Color.orange).opacity(0.15), in: Capsule())
                .foregroundStyle(expired ? Color.red : Color.orange)
            }
        }
    }

    // MARK: Helpers

    private static func nowMs(at date: Date = Date()) -> UInt64 {
        UInt64(max(0, date.timeIntervalSince1970 * 1000))
    }

    private static func date(fromMs ms: UInt64) -> Date {
        Date(timeIntervalSince1970: TimeInterval(ms) / 1000)
    }

    private static func formatTimestamp(_ ms: UInt64) -> String {
        date(fromMs: ms).formatted(date: .abbreviated, time: .standard)
    }

    private static func label(for method: TwoFactorMethod) -> String {
        switch method {
        case .email: "Email"
        case .sms: "SMS"
        case .authenticatorApp: "Authenticator App"
        case .unknown: "Verification Code"
        }
    }

    private static func symbol(for method: TwoFactorMethod) -> String {
        switch method {
        case .email: "envelope.fill"
        case .sms: "message.fill"
        case .authenticatorApp: "key.viewfinder"
        case .unknown: "lock.shield"
        }
    }
}

// MARK: - CAPTCHA image

/// Decodes and caches the CAPTCHA image once per challenge and shows it on a white card
/// so dark-ink or dark-mode CAPTCHAs stay fully legible.
private struct CaptchaImageCard: View {
    let imageBase64: String
    let challengeId: String

    @State private var image: NSImage?
    @State private var didAttemptDecode = false

    var body: some View {
        Group {
            if let image {
                Image(nsImage: image)
                    .resizable()
                    .interpolation(.high)
                    .aspectRatio(contentMode: .fit)
                    .frame(maxWidth: 320, maxHeight: 120)
                    .padding(10)
                    .accessibilityLabel("CAPTCHA image")
            } else if didAttemptDecode {
                Label("CAPTCHA image could not be decoded. Refresh status to request a new challenge.", systemImage: "exclamationmark.triangle.fill")
                    .font(.callout)
                    .foregroundStyle(.orange)
                    .padding(12)
            } else {
                ProgressView().controlSize(.small).padding(12)
            }
        }
        .frame(maxWidth: .infinity)
        // The card is always white, so force light-scheme colors for the spinner and error caption.
        .environment(\.colorScheme, .light)
        .background(Color.white, in: .rect(cornerRadius: 10))
        .overlay(
            RoundedRectangle(cornerRadius: 10)
                .strokeBorder(Color.black.opacity(0.18), lineWidth: 1)
        )
        .task(id: challengeId) {
            image = Data(base64Encoded: imageBase64, options: .ignoreUnknownCharacters).flatMap { NSImage(data: $0) }
            didAttemptDecode = true
        }
    }
}
