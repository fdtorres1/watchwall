import Foundation
import Observation
import os
import WatchWallClient
import WatchWallProtocol
import WatchWallVideo

public struct CameraStatusOverview: Sendable, Equatable {
    public let totalCount: Int
    public let liveCount: Int
    public let sleepingCount: Int
    public let wakingCount: Int
    public let offlineCount: Int
    public let idleCount: Int
    public let requiresAuthAttention: Bool
    public let mode: WatchWallAppModel.Mode
    public let connectionState: ConnectionState
}

/// Drives the whole app: a synthetic mock preview (default) and the live hub connection.
///
/// Bearer tokens only ever travel between the secure text field, the Keychain, and the hub client.
/// This type never logs or displays them.
@MainActor
@Observable
public final class WatchWallAppModel {
    public enum Mode: String, CaseIterable, Identifiable, Sendable {
        case mockPreview
        case liveHub

        public var id: String { rawValue }

        public var title: String {
            switch self {
            case .mockPreview: "Mock Preview"
            case .liveHub: "Live Hub"
            }
        }
    }

    public enum StatusTone {
        case neutral
        case ok
        case warning
        case error
    }

    public struct ActiveStream: Equatable {
        public let cameraId: CameraId
        public let subscription: StreamSubscriptionInstance
        public let profile: StreamProfile
        public var state: StreamState
        public var streamId: UInt32 { subscription.streamId }
    }

    public enum WorkspaceSection: String, CaseIterable, Identifiable {
        case wall, timeline
        public var id: String { rawValue }
    }

    public enum WallLayout: Equatable {
        case grid2x2, singleFocus(CameraId)
    }

    public enum SettingsTab: String, CaseIterable, Identifiable {
        case hub, eufyAuth, preferences, companion
        public var id: String { rawValue }
    }

    public enum EventTimeRange: String, CaseIterable, Identifiable {
        case all, lastHour, today, last7Days
        public var id: String { rawValue }

        fileprivate func sinceMs(now: Date) -> UInt64? {
            let start: Date
            switch self {
            case .all: return nil
            case .lastHour: start = now.addingTimeInterval(-3_600)
            case .today: start = Calendar.current.startOfDay(for: now)
            case .last7Days: start = now.addingTimeInterval(-7 * 86_400)
            }
            return UInt64(start.timeIntervalSince1970 * 1_000)
        }
    }

    public enum SdPlaybackState: Equatable {
        case idle, starting, playing, ended, error(String)
    }

    private enum StreamTarget: Equatable {
        case camera(CameraId)
        case sdPlayback(sessionId: String)
    }

    // MARK: Observable state

    private(set) var mode: Mode = .mockPreview

    var hubURLInput: String
    var bearerTokenInput = ""
    /// Explicit opt-in for plaintext `http://` / `ws://` to a non-loopback hub. Reset whenever the hub changes.
    var allowInsecureRemoteTransport = false
    private(set) var hasStoredToken = false

    private(set) var connectionState: ConnectionState = .disconnected
    private(set) var cameras: [CameraInfo] = []
    private(set) var selectedCameraId: String?
    var mockCodec: MediaCodec { mockCodecOverride ?? presentationCamera?.stream.videoCodec ?? .h264 }
    private(set) var mockCodecOverride: MediaCodec?
    var isMockStreaming: Bool { slotsByCameraId.values.contains(where: \.isMockStreaming) }

    var statusBanner: String?
    private(set) var healthStatus: String?
    private(set) var isCheckingHealth = false
    public private(set) var slotsByCameraId: [CameraId: CameraStreamSlot] = [:]
    public let thumbnailCache = ThumbnailCache()
    public var preferences: WallPreferences {
        didSet {
            preferencesStore.save(preferences)
            if managesGlobalHotkey,
               oldValue.globalHotkeyEnabled != preferences.globalHotkeyEnabled || oldValue.globalHotkey != preferences.globalHotkey {
                applyGlobalHotkeyPreference()
            }
        }
    }
    public var workspaceSection: WorkspaceSection = .wall {
        didSet {
            if oldValue == .timeline, workspaceSection != .timeline { stopSdPlayback() }
        }
    }
    public var wallLayout: WallLayout = .grid2x2
    public private(set) var wallPageIndex = 0
    public var settingsTab: SettingsTab = .hub
    public var highlightedPtzDirection: PtzDirection?
    public private(set) var pipCameraId: CameraId?
    public var isPiPVisible: Bool { pipCameraId != nil }
    public private(set) var quickPeekCameraId: CameraId?
    public var isQuickPeekPresented = false {
        didSet {
            if oldValue, !isQuickPeekPresented { syncCompanionSubscriptions() }
        }
    }
    public private(set) var notificationAuthorizationStatus: NotificationAuthorizationStatus = .notDetermined
    public var globalHotkeyStatusMessage: String?
    public var isGlobalHotkeyRegistered = false
    @ObservationIgnored public var openMainWindowHandler: (() -> Void)?

    public var eventFilterCameraId: CameraId?
    public var eventFilterKind: EventKind?
    public var eventFilterTimeRange: EventTimeRange = .all
    public var eventSearchText = ""
    public var eventOnlyWithRecording = false
    public private(set) var events: [EventRecord] = []
    public private(set) var eventsNextCursor: String?
    public private(set) var isLoadingEvents = false
    public var selectedEventId: String?

    public let sdVideoController: VideoLayerController
    public private(set) var sdDecoderStats = VideoDecoderStats()
    public var sdRecordingsCameraId: CameraId?
    public private(set) var sdRecordings: [SdRecording] = []
    public private(set) var isLoadingRecordings = false
    public var selectedRecordingId: String? {
        didSet {
            if selectedRecordingId != nil { clearSdRecordingsFeedback() }
        }
    }
    public private(set) var sdRecordingsFeedbackMessage: String?
    public private(set) var activeSdPlaybackSession: SdPlaybackSession?
    public private(set) var activePlaybackRecording: SdRecording?
    public private(set) var sdPlaybackState: SdPlaybackState = .idle
    public private(set) var sdPlaybackStartOffsetMs: UInt64 = 0
    public private(set) var sdPlaybackElapsedMs: UInt64 = 0
    public var canSeekSdPlayback: Bool { mode == .mockPreview }

    public private(set) var authState: AuthState = .unconfigured
    public private(set) var bridgeConnected = false
    public private(set) var authUpdatedAtMs: UInt64?
    public private(set) var isRefreshingAuthStatus = false
    public private(set) var isSubmittingAuthChallenge = false
    public private(set) var authFeedbackMessage: String?
    public private(set) var authFeedbackIsError = false

    @ObservationIgnored private lazy var fallbackVideoController = VideoLayerController()
    public var videoController: VideoLayerController { presentationSlot?.videoController ?? fallbackVideoController }
    public var activeStream: ActiveStream? { presentationSlot?.activeStream }
    public var decoderStats: VideoDecoderStats { presentationSlot?.decoderStats ?? VideoDecoderStats() }

    // MARK: Internals

    private struct EarlyFrameBuffer {
        var annexBCache = AnnexBParameterSetCache()
        var coveredAnnexBCache = AnnexBParameterSetCache()
        var latestStandaloneParamSets: [MediaFrame] = []
        var framesParamSets: [MediaFrame] = []
        var coveredParamSets: [MediaFrame] = []
        var lastWasPicture = false
        var frames: [MediaFrame] = []
        var overflowed = false
    }

    private struct EarlyPlaybackBuffer {
        var frames: [MediaFrame] = []
        var payloadBytes = 0

        mutating func append(_ frame: MediaFrame) {
            let bytes = payloadBytes + frame.payload.count
            guard frame.header.flags.isEndOfStream || (frames.count < 120 && bytes <= 32 * 1024 * 1024) else { return }
            frames.append(frame)
            payloadBytes = bytes
        }
    }

    @MainActor
    private final class LiveEventRouting {
        var teardown: AsyncStream<HubEvent>.Continuation?
    }

    @ObservationIgnored private let tokenStore: any TokenStore
    @ObservationIgnored private let settingsStore: HubEndpointSettingsStore
    @ObservationIgnored private let preferencesStore: WallPreferencesStore
    @ObservationIgnored private let notificationDeliverer: any AlertNotificationDelivering
    @ObservationIgnored private let notificationCoordinator: AlertNotificationCoordinator
    @ObservationIgnored private var notificationAuthorizationTask: Task<Void, Never>?
    @ObservationIgnored private let globalHotkeyManager: GlobalHotkeyManager
    @ObservationIgnored private var managesGlobalHotkey = false
    @ObservationIgnored private let autoStartWallOnConnect: Bool
    @ObservationIgnored private let exclusiveSingleSelection: Bool
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void
    @ObservationIgnored private let transportFactory: (Bool) -> any WebSocketTransport
    @ObservationIgnored public var restClientFactory: ((HubEndpoint, any TokenStore, Bool) -> HubRESTClient)?
    @ObservationIgnored var batteryTimerTick: Duration = .seconds(1)
    @ObservationIgnored var batteryWakeStartupTimeoutSecs: UInt32 = 20
    @ObservationIgnored var playbackDisconnectStopTimeout: Duration = .seconds(2)
    @ObservationIgnored var playbackDisconnectPendingStartTimeout: Duration = .seconds(16)
    @ObservationIgnored package var playbackProgressInterval: Duration = .milliseconds(100)
    @ObservationIgnored public private(set) var restClient: HubRESTClient?
    @ObservationIgnored private var manager: HubConnectionManager?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var liveEventRouting: LiveEventRouting?
    @ObservationIgnored private var mediaTask: Task<Void, Never>?
    @ObservationIgnored private var mediaStartupTask: Task<Bool, Never>?
    @ObservationIgnored private var mediaFactoryRevision = 0
    @ObservationIgnored private var openedMediaFactoryRevision = 0
    @ObservationIgnored private var lastLiveSelectionOp: Task<Void, Never>?
    @ObservationIgnored private var ignoredUnsubscribeRequestIds: Set<String> = []
    @ObservationIgnored private var selectionGeneration = 0
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var isAutoWallSession = false
    @ObservationIgnored private var pendingSubscribeRequestIdByCameraId: [CameraId: String] = [:]
    @ObservationIgnored private var lastStreamOpByCameraId: [CameraId: Task<Void, Never>] = [:]
    @ObservationIgnored private var subscriptionTarget: [StreamSubscriptionInstance: StreamTarget] = [:]
    @ObservationIgnored private var pendingFramesBySubscription: [StreamSubscriptionInstance: EarlyFrameBuffer] = [:]
    @ObservationIgnored private var queuedStaleUnsubscribes: Set<StreamSubscriptionInstance> = []
    @ObservationIgnored private(set) var deferredUnsubscribesByCameraId: [CameraId: [StreamSubscriptionInstance]] = [:]
    @ObservationIgnored var makeLiveMediaFrameStream: @MainActor (HubConnectionManager) async -> AsyncStream<ScopedMediaFrame> = {
        await $0.makeScopedMediaFrameStream(maxBufferedFrames: 120, finishOnDisconnect: true)
    } {
        didSet { mediaFactoryRevision += 1 }
    }
    @ObservationIgnored private var lastEndpointAccount: String?
    @ObservationIgnored private var mockStreams: [CameraId: MockStream] = [:]
    @ObservationIgnored private var batteryTasks: [CameraId: Task<Void, Never>] = [:]
    @ObservationIgnored private var batteryTimeouts: [CameraId: UInt32] = [:]
    @ObservationIgnored private var snapshotTasks: [CameraId: Task<Void, Never>] = [:]
    @ObservationIgnored private var pendingSnapshotFetchByCameraId: Set<CameraId> = []
    @ObservationIgnored private var pendingPtzRequests: [String: CameraId] = [:]
    @ObservationIgnored private var ptzHighlightTask: Task<Void, Never>?
    @ObservationIgnored private var eventsTask: Task<Void, Never>?
    @ObservationIgnored private var eventsQuery = EventQuery()
    @ObservationIgnored private var eventsDuringReload: [EventRecord]?
    @ObservationIgnored private var recentBatteryWakeEventIds: [String] = []
    @ObservationIgnored private var recordingsTask: Task<Void, Never>?
    @ObservationIgnored private var authStatusTask: Task<Void, Never>?
    @ObservationIgnored private var authChallengeTask: Task<Void, Never>?
    @ObservationIgnored private var mockPlayback: MockStream?
    @ObservationIgnored private var playbackOp: Task<Void, Never>?
    @ObservationIgnored private var pendingPlaybackRequestId: String?
    @ObservationIgnored private var sentPlaybackStartRequests: Set<String> = []
    @ObservationIgnored private var supersededPlaybackStart = false
    @ObservationIgnored private var queuedPlaybackStart: SdPlaybackStartRequest?
    @ObservationIgnored private var stoppingPlaybackSessions: [String: SdPlaybackSession] = [:]
    @ObservationIgnored private var playbackControlEOS: StreamSubscriptionInstance?
    @ObservationIgnored private var playbackGeneration: UInt64 = 0
    @ObservationIgnored private var playbackEndGeneration: UInt64?
    @ObservationIgnored private var completedPlaybackMediaDurationMs: UInt64?
    @ObservationIgnored private var earlyPlaybackFrames: [StreamSubscriptionInstance: EarlyPlaybackBuffer] = [:]
    @ObservationIgnored private let playbackProgressTask = OSAllocatedUnfairLock<Task<Void, Never>?>(initialState: nil)
    @ObservationIgnored private var authoritativeAuthTimestamp: UInt64?
    @ObservationIgnored private var healthTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    private struct MockStream {
        let id: UUID
        let player: MockVideoStreamPlayer
        let task: Task<Void, Never>

        func cancel() {
            task.cancel()
            Task { await player.stop() }
        }
    }

    public convenience init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        settingsStore: HubEndpointSettingsStore = HubEndpointSettingsStore(),
        preferencesStore: WallPreferencesStore = WallPreferencesStore(),
        autoStartWallOnConnect: Bool = true,
        exclusiveSingleSelection: Bool = false,
        notificationDeliverer: any AlertNotificationDelivering = SystemAlertNotificationCenter(),
        now: @escaping @Sendable () -> Date = Date.init,
        globalHotkeyManager: GlobalHotkeyManager = GlobalHotkeyManager(),
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) },
        transportFactory: @escaping (Bool) -> any WebSocketTransport = {
            URLSessionWebSocketTransport(allowInsecureRemoteTransport: $0)
        }
    ) {
        self.init(
            tokenStore: tokenStore, settingsStore: settingsStore, preferencesStore: preferencesStore,
            autoStartWallOnConnect: autoStartWallOnConnect, exclusiveSingleSelection: exclusiveSingleSelection,
            sleep: sleep, sdVideoController: VideoLayerController(timingMode: .timedPresentation, timedCompletionSleep: sleep),
            notificationDeliverer: notificationDeliverer, now: now, globalHotkeyManager: globalHotkeyManager,
            transportFactory: transportFactory
        )
    }

    init(
        tokenStore: any TokenStore,
        settingsStore: HubEndpointSettingsStore,
        preferencesStore: WallPreferencesStore,
        autoStartWallOnConnect: Bool,
        exclusiveSingleSelection: Bool,
        sleep: @escaping @Sendable (Duration) async throws -> Void,
        sdVideoController: VideoLayerController,
        notificationDeliverer: any AlertNotificationDelivering = SystemAlertNotificationCenter(),
        now: @escaping @Sendable () -> Date = Date.init,
        globalHotkeyManager: GlobalHotkeyManager = GlobalHotkeyManager(),
        transportFactory: @escaping (Bool) -> any WebSocketTransport
    ) {
        self.tokenStore = tokenStore
        self.settingsStore = settingsStore
        self.preferencesStore = preferencesStore
        self.notificationDeliverer = notificationDeliverer
        self.notificationCoordinator = AlertNotificationCoordinator(deliverer: notificationDeliverer, now: now)
        self.globalHotkeyManager = globalHotkeyManager
        self.preferences = preferencesStore.load()
        self.autoStartWallOnConnect = autoStartWallOnConnect
        self.exclusiveSingleSelection = exclusiveSingleSelection
        self.sleep = sleep
        self.sdVideoController = sdVideoController
        self.transportFactory = transportFactory
        let initialInput = settingsStore.loadLastEndpoint()?.displayString ?? ""
        self.hubURLInput = initialInput
        self.lastEndpointAccount = (try? HubEndpoint.parse(initialInput))?.keychainAccount
        self.cameras = MockCatalog.cameras
        for camera in cameras { _ = slot(for: camera.id) }
        sdVideoController.onStatsUpdate = { [weak self] stats in
            self?.sdDecoderStats = stats
        }
        sdVideoController.onTimedPlaybackCompleted = { [weak self] in
            self?.completeTimedPlaybackIfActive()
        }
        sdVideoController.onTimedPlaybackFailed = { [weak self] message in
            self?.failTimedPlaybackIfActive(message)
        }
        notificationDeliverer.onAction = { [weak self] payload in self?.handleNotificationAction(payload) }
        notificationDeliverer.registerCategories()
        refreshNotificationAuthorizationStatus()
        if Bundle.main.bundleURL.pathExtension == "app" {
            applyGlobalHotkeyPreference()
        }
        refreshStoredTokenState()
    }

    deinit {
        playbackProgressTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    // Preserve trailing-closure transport calls from before the injectable clock was added.
    public convenience init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        settingsStore: HubEndpointSettingsStore = HubEndpointSettingsStore(),
        preferencesStore: WallPreferencesStore = WallPreferencesStore(),
        autoStartWallOnConnect: Bool = true,
        exclusiveSingleSelection: Bool = false,
        notificationDeliverer: any AlertNotificationDelivering = SystemAlertNotificationCenter(),
        now: @escaping @Sendable () -> Date = Date.init,
        globalHotkeyManager: GlobalHotkeyManager = GlobalHotkeyManager(),
        transportFactory: @escaping (Bool) -> any WebSocketTransport
    ) {
        self.init(
            tokenStore: tokenStore, settingsStore: settingsStore, preferencesStore: preferencesStore,
            autoStartWallOnConnect: autoStartWallOnConnect, exclusiveSingleSelection: exclusiveSingleSelection,
            notificationDeliverer: notificationDeliverer, now: now, globalHotkeyManager: globalHotkeyManager,
            sleep: { try await Task.sleep(for: $0) }, transportFactory: transportFactory
        )
    }

    // MARK: Derived state

    public var focusedCameraId: CameraId? {
        if case let .singleFocus(cameraId) = wallLayout { return cameraId }
        return nil
    }

    private var presentationCameraId: CameraId? { focusedCameraId ?? selectedCameraId ?? cameras.first?.id }
    private var presentationCamera: CameraInfo? { cameras.first { $0.id == presentationCameraId } }
    private var presentationSlot: CameraStreamSlot? {
        // A SwiftUI read should not mutate the observable slot dictionary.
        presentationCameraId.flatMap { slotsByCameraId[$0] }
    }

    public func slot(for cameraId: CameraId) -> CameraStreamSlot {
        if let existing = slotsByCameraId[cameraId] { return existing }
        let profile = cameras.first { $0.id == cameraId }?.preferredProfile ?? .rtsp
        let slot = CameraStreamSlot(cameraId: cameraId, desiredProfile: profile, isMockPreview: mode == .mockPreview)
        slotsByCameraId[cameraId] = slot
        return slot
    }

    public func updatePreferences(_ preferences: WallPreferences) {
        self.preferences = preferences
    }

    private var wallCameras: [CameraInfo] { cameras.filter(\.enabled) }
    public var wallPageCount: Int { max(1, (wallCameras.count + 3) / 4) }
    public var visibleWallCameras: [CameraInfo] {
        Array(wallCameras.dropFirst(wallPageIndex * 4).prefix(4))
    }

    public var cameraStatusOverview: CameraStatusOverview {
        let enabledCameras = wallCameras
        var live = 0, sleeping = 0, waking = 0, offline = 0, idle = 0
        for camera in enabledCameras {
            switch streamState(for: camera) {
            case .live: live += 1
            case .waking, .connecting, .reconnecting: waking += 1
            case .offline: offline += 1
            case .idle:
                if mode == .liveHub, camera.stream.state == .offline { offline += 1 }
                else if camera.isBatterySolar { sleeping += 1 }
                else { idle += 1 }
            }
        }
        return CameraStatusOverview(
            totalCount: enabledCameras.count, liveCount: live, sleepingCount: sleeping, wakingCount: waking,
            offlineCount: offline, idleCount: idle, requiresAuthAttention: requiresAuthAttention,
            mode: mode, connectionState: connectionState
        )
    }

    var selectedCamera: CameraInfo? {
        cameras.first { $0.id == selectedCameraId }
    }

    var parsedEndpoint: HubEndpoint? {
        try? HubEndpoint.parse(hubURLInput)
    }

    /// Validation message for a non-empty, unparsable hub address.
    var hubURLValidationMessage: String? {
        let trimmed = hubURLInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return nil }
        do {
            _ = try HubEndpoint.parse(trimmed)
            return nil
        } catch {
            return error.localizedDescription
        }
    }

    /// `false` when the address is a remote plaintext hub and the user has not opted in.
    var isTransportAllowed: Bool {
        guard let endpoint = parsedEndpoint else { return true }
        return !endpoint.isInsecureRemote || allowInsecureRemoteTransport
    }

    /// `true` when the address parses and its transport is permitted.
    var canAttemptConnection: Bool {
        parsedEndpoint != nil && isTransportAllowed
    }

    var isLiveConnectionActive: Bool {
        switch connectionState {
        case .connecting, .connected, .reconnecting: true
        case .disconnected, .failed: false
        }
    }

    var isStreaming: Bool {
        switch mode {
        case .mockPreview: isMockStreaming
        case .liveHub: activeStream != nil
        }
    }

    var statusLabel: String {
        switch mode {
        case .mockPreview:
            return isMockStreaming ? "Mock stream running" : "Mock stream stopped"
        case .liveHub:
            switch connectionState {
            case .disconnected: return "Disconnected"
            case .connecting: return "Connecting…"
            case let .connected(hubVersion, _): return "Connected · hub \(hubVersion)"
            case let .reconnecting(attempt, _): return "Reconnecting (attempt \(attempt))…"
            case .failed: return "Connection failed"
            }
        }
    }

    var statusTone: StatusTone {
        switch mode {
        case .mockPreview:
            return isMockStreaming ? .ok : .neutral
        case .liveHub:
            switch connectionState {
            case .disconnected: return .neutral
            case .connecting, .reconnecting: return .warning
            case .connected: return .ok
            case .failed: return .error
            }
        }
    }

    /// Stream state to show for a camera, with confirmed subscriptions taking precedence over telemetry.
    func streamState(for camera: CameraInfo) -> StreamState {
        let slot = slotsByCameraId[camera.id]
        if slot?.isMockStreaming == true { return .live }
        if let active = slot?.activeStream { return active.state }
        if camera.powerMode == .batterySolar {
            return slot?.isBatteryAwake == true ? .waking : .idle
        }
        if mode == .mockPreview { return .idle }
        return camera.stream.state
    }

    // MARK: Mode and wall navigation

    func setMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        stopEverything()
        recentBatteryWakeEventIds.removeAll()
        mode = newMode
        selectedCameraId = nil
        wallLayout = .grid2x2
        wallPageIndex = 0
        workspaceSection = .wall
        statusBanner = nil
        cameras = newMode == .mockPreview ? MockCatalog.cameras : []
        for camera in cameras { _ = slot(for: camera.id) }
        connectionState = .disconnected
    }

    func selectCamera(_ cameraId: CameraId?) {
        guard cameraId != selectedCameraId else { return }
        let previousId = selectedCameraId
        selectedCameraId = cameraId
        guard mode == .liveHub, let manager else {
            if let camera = selectedCamera, camera.powerMode == .wired, !isMockStreaming {
                startMockWall()
            }
            return
        }
        if exclusiveSingleSelection || !autoStartWallOnConnect {
            if isAutoWallSession {
                isAutoWallSession = false
                for camera in cameras where camera.powerMode == .wired {
                    stopLiveCamera(camera.id, manager: manager)
                }
            }
            beginLiveSelection(from: previousId, to: cameraId, manager: manager)
        }
    }

    public func enterSingleFocus(_ cameraId: CameraId) {
        guard let index = wallCameras.firstIndex(where: { $0.id == cameraId }) else { return }
        wallLayout = .singleFocus(cameraId)
        selectCamera(cameraId)
        setWallPage(index / 4)
    }

    public func exitSingleFocus() {
        wallLayout = .grid2x2
    }

    public func toggleSingleFocus(_ cameraId: CameraId) {
        if focusedCameraId == cameraId { exitSingleFocus() } else { enterSingleFocus(cameraId) }
    }

    public func focusNextCamera() { moveFocus(by: 1) }
    public func focusPreviousCamera() { moveFocus(by: -1) }

    private func moveFocus(by offset: Int) {
        let cameras = wallCameras
        guard !cameras.isEmpty else { return }
        let current = cameras.firstIndex { $0.id == presentationCameraId } ?? 0
        enterSingleFocus(cameras[(current + offset + cameras.count) % cameras.count].id)
    }

    public func setWallPage(_ index: Int) {
        let page = min(max(index, 0), wallPageCount - 1)
        guard page != wallPageIndex else { return }
        wallPageIndex = page
        if let focusedCameraId, !visibleWallCameras.contains(where: { $0.id == focusedCameraId }) {
            exitSingleFocus()
        }
        if let manager, mediaTask != nil, isAutoWallSession {
            syncWallSubscriptions(manager: manager)
        }
    }

    private func syncWallSubscriptions(manager: HubConnectionManager) {
        var requiredWiredCameraIds = Set(visibleWallCameras.filter { $0.powerMode == .wired }.map(\.id))
        if let pip = enabledCamera(pipCameraId), pip.powerMode == .wired { requiredWiredCameraIds.insert(pip.id) }
        if isQuickPeekPresented, let peek = enabledCamera(quickPeekCameraId), peek.powerMode == .wired {
            requiredWiredCameraIds.insert(peek.id)
        }
        let wired = cameras.filter { $0.powerMode == .wired }
        for camera in wired where !requiredWiredCameraIds.contains(camera.id) {
            stopLiveCamera(camera.id, manager: manager)
        }
        for camera in wired where requiredWiredCameraIds.contains(camera.id) {
            subscribeCamera(camera.id, profile: slot(for: camera.id).desiredProfile, manager: manager)
        }
    }

    // MARK: Companion surfaces

    public func openPiP(_ cameraId: CameraId) {
        guard let camera = enabledCamera(cameraId) else { return }
        pipCameraId = cameraId
        ensureCompanionStream(for: camera)
    }

    public func closePiP() {
        guard pipCameraId != nil else { return }
        pipCameraId = nil
        syncCompanionSubscriptions()
    }

    public func togglePiP(cameraId: CameraId? = nil) {
        if let pipCameraId, cameraId == nil || cameraId == pipCameraId {
            closePiP()
        } else if let target = cameraId ?? enabledCamera(presentationCameraId)?.id ?? wallCameras.first?.id {
            openPiP(target)
        }
    }

    public func openQuickPeek(_ cameraId: CameraId? = nil) {
        let target = cameraId ?? quickPeekCameraId ?? enabledCamera(presentationCameraId)?.id ?? wallCameras.first?.id
        let camera = enabledCamera(target)
        quickPeekCameraId = camera?.id
        isQuickPeekPresented = true
        if let camera {
            ensureCompanionStream(for: camera)
        } else {
            syncCompanionSubscriptions()
        }
    }

    public func endQuickPeek() {
        isQuickPeekPresented = false
    }

    public func peekCameraLive(_ cameraId: CameraId) {
        guard let camera = enabledCamera(cameraId) else { return }
        openQuickPeek(cameraId)
        if camera.isBatterySolar, slotsByCameraId[cameraId]?.isBatteryAwake != true {
            wakeBatteryCamera(cameraId, reason: .manualClick)
        }
    }

    private func enabledCamera(_ cameraId: CameraId?) -> CameraInfo? {
        guard let cameraId else { return nil }
        return cameras.first { $0.id == cameraId && $0.enabled }
    }

    private func ensureCompanionStream(for camera: CameraInfo) {
        if mode == .mockPreview, camera.powerMode == .wired, mockStreams[camera.id] == nil {
            startMockStream(for: camera)
        }
        syncCompanionSubscriptions()
    }

    private func syncCompanionSubscriptions() {
        if let manager, isAutoWallSession, mediaTask != nil {
            syncWallSubscriptions(manager: manager)
        }
    }

    private func reconcileCompanionCameras() {
        if let pipCameraId, enabledCamera(pipCameraId) == nil { self.pipCameraId = nil }
        if let quickPeekCameraId, enabledCamera(quickPeekCameraId) == nil {
            self.quickPeekCameraId = nil
            endQuickPeek()
        }
    }

    public func applyGlobalHotkeyPreference() {
        managesGlobalHotkey = true
        globalHotkeyManager.apply(enabled: preferences.globalHotkeyEnabled, shortcut: preferences.globalHotkey) { [weak self] in
            guard let self else { return }
            if self.isQuickPeekPresented { self.endQuickPeek() } else { self.openQuickPeek() }
        }
        isGlobalHotkeyRegistered = globalHotkeyManager.isRegistered
        globalHotkeyStatusMessage = globalHotkeyManager.lastError
    }

    /// The legacy selection lane serializes a departure before the next selected camera can subscribe.
    private func beginLiveSelection(from previousId: CameraId?, to cameraId: CameraId?, manager: HubConnectionManager) {
        selectionGeneration += 1
        let selection = selectionGeneration
        if pendingPlaybackRequestId == nil { pendingFramesBySubscription.removeAll() }
        var releases: [(CameraId, StreamSubscriptionInstance)] = []
        if let previousId {
            pendingSubscribeRequestIdByCameraId[previousId] = nil
            if let active = detachCameraSubscription(previousId) {
                releases.append((previousId, active.subscription))
            }
        }
        for id in deferredUnsubscribesByCameraId.keys.filter({ $0 != cameraId }) {
            let deferred = deferredUnsubscribesByCameraId.removeValue(forKey: id) ?? []
            releases.append(contentsOf: deferred.map { (id, $0) })
        }
        let requestId = "sel-\(selection)"
        if let cameraId { pendingSubscribeRequestIdByCameraId[cameraId] = requestId }

        enqueueSelectionOperation { model in
            let session = model.sessionGeneration
            for (id, subscription) in releases {
                guard model.isCurrentSession(session) else { return }
                await model.unsubscribe(id, subscription: subscription, manager: manager)
            }
            guard let cameraId, model.isCurrentSession(session),
                  model.selectionGeneration == selection else { return }
            guard await model.mediaStartupTask?.value == true, model.isCurrentSession(session),
                  model.selectionGeneration == selection else { return }
            // If the injection seam changes, let the next selection open that replacement source.
            if model.openedMediaFactoryRevision != model.mediaFactoryRevision {
                guard await model.openSharedMediaStream(manager: manager, session: session, selection: selection) else {
                    return
                }
            }
            await model.sendCameraSubscribe(cameraId, requestId: requestId, manager: manager)
        }
    }

    @discardableResult
    private func openSharedMediaStream(
        manager: HubConnectionManager, session: Int, selection: Int? = nil
    ) async -> Bool {
        let revision = mediaFactoryRevision
        let frames = await makeLiveMediaFrameStream(manager)
        guard isCurrentSession(session), selection == nil || selection == selectionGeneration else { return false }
        openedMediaFactoryRevision = revision
        mediaTask?.cancel()
        mediaTask = Task { [weak self] in
            for await frame in frames {
                guard let self, self.isCurrentSession(session) else { return }
                self.renderLiveFrame(frame)
            }
        }
        return true
    }

    // MARK: Mock wall

    func startMockPreview() { startMockWall() }
    func stopMockPreview() { stopMockWall() }

    public func startMockWall() {
        if mode != .mockPreview { setMode(.mockPreview) }
        statusBanner = nil
        if selectedCameraId == nil { selectedCameraId = wallCameras.first?.id }
        for camera in wallCameras where camera.powerMode == .wired {
            if mockStreams[camera.id] == nil { startMockStream(for: camera) }
        }
        for camera in wallCameras where camera.powerMode == .batterySolar {
            if slot(for: camera.id).cachedSnapshotData == nil { updateMockSnapshot(camera) }
        }
        loadEvents()
    }

    public func stopMockWall() {
        for cameraId in Array(mockStreams.keys) { stopMockStream(for: cameraId) }
        for cameraId in Array(batteryTasks.keys) { clearBatteryWake(cameraId) }
    }

    func setMockCodec(_ codec: MediaCodec) {
        guard codec.isVideo, codec != mockCodecOverride else { return }
        mockCodecOverride = codec
        guard mode == .mockPreview else { return }
        for camera in cameras where mockStreams[camera.id] != nil { startMockStream(for: camera) }
    }

    private func startMockStream(for camera: CameraInfo) {
        stopMockStream(for: camera.id)
        let slot = slot(for: camera.id)
        let id = UUID()
        let player = MockVideoStreamPlayer(
            cameraId: camera.id,
            streamId: camera.stream.streamId ?? 4,
            codec: mockCodecOverride ?? camera.stream.videoCodec ?? .h264
        )
        slot.isMockStreaming = true
        let task = Task { [weak self, weak slot] in
            let failure: (any Error)?
            do {
                let packets = try await player.start()
                for await packet in packets {
                    guard let self, let slot, !Task.isCancelled, self.mockStreams[camera.id]?.id == id else { return }
                    if let frame = try? MediaFrame.decode(packet) { self.renderCameraFrame(frame, on: slot) }
                }
                failure = await player.lastError
            } catch {
                failure = error
            }
            guard let self, !Task.isCancelled, self.mockStreams[camera.id]?.id == id else { return }
            self.stopMockStream(for: camera.id)
            if camera.powerMode == .batterySolar { self.clearBatteryWake(camera.id) }
            if let failure { self.statusBanner = "Mock preview could not play: \(failure.localizedDescription)" }
        }
        mockStreams[camera.id] = MockStream(id: id, player: player, task: task)
    }

    private func stopMockStream(for cameraId: CameraId) {
        mockStreams.removeValue(forKey: cameraId)?.cancel()
        slotsByCameraId[cameraId]?.isMockStreaming = false
        slotsByCameraId[cameraId]?.resetVideo()
    }

    // MARK: Live hub

    /// Parses the hub address, stores any typed token, and starts connecting.
    /// - Returns: `false` (with ``statusBanner`` set) when the address or token store is unusable.
    @discardableResult
    func connect() -> Bool {
        let endpoint: HubEndpoint
        do {
            endpoint = try HubEndpoint.parse(hubURLInput)
        } catch {
            statusBanner = error.localizedDescription
            return false
        }
        if endpoint.isInsecureRemote, !allowInsecureRemoteTransport {
            statusBanner = HubClientError.insecureTransportNotAllowed.localizedDescription
            return false
        }
        do {
            try persistTokenInput(for: endpoint)
            bearerTokenInput = ""
        } catch {
            statusBanner = "Could not save the token: \(error.localizedDescription)"
            return false
        }

        if mode != .liveHub { setMode(.liveHub) }
        stopLiveConnection()
        settingsStore.save(endpoint)
        hubURLInput = endpoint.displayString
        statusBanner = nil
        refreshStoredTokenState()

        let manager = HubConnectionManager(
            endpoint: endpoint,
            tokenStore: tokenStore,
            transport: transportFactory(allowInsecureRemoteTransport),
            configuration: HubConnectionConfiguration(allowInsecureRemoteTransport: allowInsecureRemoteTransport)
        )
        self.manager = manager
        restClient = makeRESTClient(endpoint: endpoint, tokenStore: tokenStore)
        connectionState = .connecting
        generation += 1
        let currentGeneration = generation
        let routing = LiveEventRouting()
        liveEventRouting = routing

        eventTask = Task { [weak self] in
            // Keep the control stream across reconnects.
            let events = await manager.makeEventStream(includeMediaFrames: false)
            // A torn-down or superseded startup must never reopen a socket.
            guard !Task.isCancelled, self?.generation == currentGeneration else {
                await manager.disconnect()
                return
            }
            await manager.connect()
            for await event in events {
                if let teardown = routing.teardown {
                    teardown.yield(event)
                    continue
                }
                guard let self, self.generation == currentGeneration else { return }
                self.handle(event, manager: manager)
            }
            routing.teardown?.finish()
        }
        return true
    }

    func disconnect() {
        stopMockWall()
        stopLiveConnection()
        connectionState = .disconnected
        if mode == .mockPreview { for camera in cameras { _ = slot(for: camera.id) } }
    }

    func testHubHealth() {
        let endpoint: HubEndpoint
        do {
            endpoint = try HubEndpoint.parse(hubURLInput)
        } catch {
            healthStatus = error.localizedDescription
            return
        }
        if endpoint.isInsecureRemote, !allowInsecureRemoteTransport {
            healthStatus = HubClientError.insecureTransportNotAllowed.localizedDescription
            return
        }

        // A typed token is used for this check without being persisted.
        let typed = bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        let store: any TokenStore = typed.isEmpty
            ? tokenStore
            : InMemoryTokenStore(tokens: [endpoint.keychainAccount: typed])
        let client = makeRESTClient(endpoint: endpoint, tokenStore: store)

        healthTask?.cancel()
        healthStatus = "Checking \(endpoint.displayString)…"
        isCheckingHealth = true
        healthTask = Task { [weak self] in
            let result: String
            do {
                let health = try await client.health()
                result = "Hub \(health.status) · version \(health.version) · protocol \(health.protocolVersion)"
            } catch is CancellationError {
                return
            } catch {
                result = "Health check failed: \(error.localizedDescription)"
            }
            guard let self, !Task.isCancelled else { return }
            self.healthStatus = result
            self.isCheckingHealth = false
        }
    }

    func handle(_ event: HubEvent, manager: HubConnectionManager) {
        switch event {
        case let .stateChanged(state):
            connectionState = state
            switch state {
            case .connected:
                break
            case .disconnected, .connecting, .reconnecting:
                resetLiveSession()
            case let .failed(message):
                statusBanner = message
                resetLiveSession()
            }
        case let .serverEnvelope(envelope, subscription):
            handle(envelope.message, requestId: envelope.requestId, subscription: subscription, manager: manager)
        case let .mediaFrame(frame, subscription):
            // Media normally arrives on the dedicated bounded stream; apply the same gate if it shows up here.
            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        case let .streamEnded(_, subscription):
            removePendingUnsubscribe(subscription)
            if case .sdPlayback = subscriptionTarget[subscription] {
                playbackControlEOS = subscription
                return
            }
            pendingFramesBySubscription.removeValue(forKey: subscription)
            endSubscription(subscription)
        case let .nonFatalWarning(message):
            statusBanner = message
        }
    }

    /// Buffers startup media until the corresponding control message binds the subscription instance.
    func renderLiveFrame(_ scoped: ScopedMediaFrame) {
        let frame = scoped.frame
        let subscription = scoped.subscription
        if let target = subscriptionTarget[subscription] {
            switch target {
            case let .camera(cameraId):
                if let slot = slotsByCameraId[cameraId] { renderCameraFrame(frame, on: slot) }
                if frame.header.flags.isEndOfStream { endSubscription(subscription) }
            case .sdPlayback:
                if frame.header.flags.isEndOfStream {
                    subscriptionTarget[subscription] = nil
                    if playbackControlEOS == subscription { playbackControlEOS = nil }
                    finishPlaybackMedia(frame, durationMs: activePlaybackRecording?.durationMs)
                } else {
                    renderPlaybackFrame(frame)
                }
            }
            return
        }
        guard !pendingSubscribeRequestIdByCameraId.isEmpty || pendingPlaybackRequestId != nil else { return }
        // Media delivery can run ahead of its start acknowledgement on the control stream.
        // Keep the initial SD frames in arrival order alongside the live GOP recovery buffer.
        if pendingPlaybackRequestId != nil, !supersededPlaybackStart {
            let bufferCount = max(5, pendingSubscribeRequestIdByCameraId.count + 1)
            if earlyPlaybackFrames[subscription] == nil, earlyPlaybackFrames.count >= bufferCount,
               let oldest = earlyPlaybackFrames.keys.min(by: { $0.sequence < $1.sequence }) {
                earlyPlaybackFrames[oldest] = nil
            }
            earlyPlaybackFrames[subscription, default: EarlyPlaybackBuffer()].append(frame)
        }
        guard !pendingSubscribeRequestIdByCameraId.isEmpty else { return }
        let streamId = subscription.streamId
        let pendingCount = pendingSubscribeRequestIdByCameraId.count + (pendingPlaybackRequestId == nil ? 0 : 1)
        if pendingFramesBySubscription[subscription] == nil, pendingFramesBySubscription.count >= max(4, pendingCount),
           let oldest = pendingFramesBySubscription.keys.min(by: { $0.sequence < $1.sequence }) {
            pendingFramesBySubscription.removeValue(forKey: oldest)
        }
        let flags = frame.header.flags
        if flags.isEndOfStream {
            pendingFramesBySubscription[subscription] = EarlyFrameBuffer(frames: [frame])
            return
        }

        var buffer = pendingFramesBySubscription[subscription] ?? EarlyFrameBuffer()
        let canAppend = !buffer.overflowed && buffer.frames.count < 8
        let needsRecoveryPrefix = canAppend ? buffer.frames.isEmpty : flags.isKeyframe
        var clearsCacheOnAdmit = false
        var recoveryParamSets: [MediaFrame] = []
        let codec = frame.header.codec
        if codec.isVideo {
            let inspection = AnnexBInspection.inspect(frame.payload, codec: codec)
            if inspection.hasStartCodes {
                let priorAnnexBCache = buffer.annexBCache
                buffer.latestStandaloneParamSets = []
                buffer.coveredParamSets = []
                buffer.annexBCache.merge(inspection, codec: codec, ptsUs: frame.header.ptsUs)
                buffer.lastWasPicture = inspection.containsPictureNAL || flags.isKeyframe
                let isStandaloneParamSet = !buffer.lastWasPicture && inspection.parameterSetPayload != nil
                if needsRecoveryPrefix, !inspection.hasCompleteParameterSets, !isStandaloneParamSet,
                   let recovery = priorAnnexBCache.makeRecoveryFrame(streamId: streamId, codec: codec, omitting: inspection) {
                    recoveryParamSets = [recovery]
                }
            } else if flags.isParamSet && !flags.isKeyframe {
                buffer.annexBCache.clear()
                buffer.coveredAnnexBCache.clear()
                if buffer.lastWasPicture {
                    buffer.latestStandaloneParamSets = [frame]
                } else {
                    buffer.latestStandaloneParamSets.append(frame)
                    if buffer.latestStandaloneParamSets.count > 3 {
                        buffer.latestStandaloneParamSets.removeFirst()
                    }
                }
                buffer.lastWasPicture = false
            } else {
                buffer.lastWasPicture = true
                clearsCacheOnAdmit = flags.isParamSet && flags.isKeyframe
                if needsRecoveryPrefix && !clearsCacheOnAdmit {
                    recoveryParamSets = buffer.latestStandaloneParamSets
                }
            }
        }
        if canAppend || flags.isKeyframe {
            if clearsCacheOnAdmit {
                buffer.annexBCache.clear()
                buffer.coveredAnnexBCache.clear()
                buffer.latestStandaloneParamSets = []
            }
            if needsRecoveryPrefix { buffer.framesParamSets = recoveryParamSets }
            if canAppend {
                buffer.frames.append(frame)
            } else {
                buffer.frames = [Self.markingDiscontinuity(frame)]
                buffer.overflowed = false
            }
            buffer.coveredAnnexBCache = buffer.annexBCache
            buffer.coveredParamSets = buffer.latestStandaloneParamSets
        } else {
            buffer.overflowed = true
        }
        pendingFramesBySubscription[subscription] = buffer
    }

    private static func markingDiscontinuity(_ frame: MediaFrame) -> MediaFrame {
        guard !frame.header.flags.isDiscontinuity,
              let rebuilt = try? MediaFrame(
                  streamId: frame.header.streamId,
                  codec: frame.header.codec,
                  flags: frame.header.flags.union(.discontinuity),
                  ptsUs: frame.header.ptsUs,
                  payload: frame.payload
              ) else { return frame }
        return rebuilt
    }

    private func handle(
        _ message: WsServerMessage,
        requestId: String?,
        subscription: StreamSubscriptionInstance?,
        manager: HubConnectionManager
    ) {
        switch message {
        case let .hello(_, _, helloCameras, auth):
            handleHello(cameras: helloCameras, auth: auth, manager: manager)
        case let .cameraUpdated(camera):
            if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
                cameras[index] = camera
            } else {
                cameras.append(camera)
                _ = slot(for: camera.id)
            }
            updateActiveStreamState(camera.stream.state, cameraId: camera.id, streamId: camera.stream.streamId)
            if !camera.enabled, slotsByCameraId[camera.id]?.isBatteryAwake == true {
                sleepBatteryCamera(camera.id)
            }
            reconcileCompanionCameras()
            setWallPage(wallPageIndex)
            if isAutoWallSession, mediaTask != nil {
                syncWallSubscriptions(manager: manager)
            }
        case let .streamTelemetryUpdated(cameraId, telemetry):
            updateCamera(cameraId, telemetry: telemetry)
            updateActiveStreamState(telemetry.state, cameraId: cameraId, streamId: telemetry.streamId)
        case let .streamSubscribed(cameraId, streamId, profile, state):
            guard let subscription else { return }
            guard let requestId, pendingSubscribeRequestIdByCameraId[cameraId] == requestId else {
                handleStaleCameraSubscription(cameraId, subscription: subscription, manager: manager)
                return
            }
            pendingSubscribeRequestIdByCameraId[cameraId] = nil
            let slot = slot(for: cameraId)
            if let previous = slot.activeStream, previous.subscription != subscription {
                subscriptionTarget[previous.subscription] = nil
                slot.resetVideo(removingDisplayedImage: false)
                if previous.streamId != streamId {
                    deferUnsubscribe(previous.subscription, for: cameraId)
                }
            }
            slot.activeStream = ActiveStream(cameraId: cameraId, subscription: subscription, profile: profile, state: state)
            slot.desiredProfile = profile
            subscriptionTarget[subscription] = .camera(cameraId)
            earlyPlaybackFrames[subscription] = nil
            releaseDeferredSubscriptions(cameraId: cameraId, supersededStreamId: streamId, manager: manager)
            statusBanner = nil
            replayEarlyFrames(subscription, slot: slot)
        case let .streamUnsubscribed(cameraId, _):
            let wasIgnored = requestId.map { ignoredUnsubscribeRequestIds.remove($0) != nil } ?? false
            guard let subscription else { return }
            removePendingUnsubscribe(subscription, cameraId: cameraId)
            pendingFramesBySubscription.removeValue(forKey: subscription)
            if !wasIgnored, subscriptionTarget[subscription] == .camera(cameraId) {
                endSubscription(subscription)
            }
        case let .snapshotUpdated(snapshot):
            updateCamera(snapshot.cameraId, snapshotAtMs: snapshot.capturedAtMs)
            fetchCachedSnapshot(for: snapshot.cameraId)
        case let .eventReceived(event):
            receiveEvent(event)
        case let .ptzResult(result):
            if let requestId { pendingPtzRequests[requestId] = nil }
            applyPtzResult(result)
        case let .sdPlaybackStarted(session):
            guard let subscription else { return }
            handlePlaybackStarted(session, requestId: requestId, subscription: subscription, manager: manager)
        case let .sdPlaybackStopped(cameraId, sessionId, _):
            handlePlaybackStopped(cameraId: cameraId, sessionId: sessionId, requestId: requestId, manager: manager)
        case let .authStateChanged(auth, bridgeConnected, updatedAtMs):
            applyAuthState(auth, bridgeConnected: bridgeConnected, updatedAtMs: updatedAtMs)
        case let .error(error):
            if let requestId, ignoredUnsubscribeRequestIds.remove(requestId) != nil { return }
            if let requestId, let cameraId = pendingPtzRequests.removeValue(forKey: requestId) {
                setPtzFeedback(cameraId, accepted: false, message: error.message)
                return
            }
            if let requestId, failPlaybackOperation(requestId: requestId, message: error.message, manager: manager) {
                return
            }
            failPendingSubscribe(requestId: requestId, manager: manager)
            statusBanner = error.message
        case .pong:
            break
        }
    }

    private func handleHello(cameras helloCameras: [CameraInfo], auth: AuthState, manager: HubConnectionManager) {
        resetLiveSession()
        cameras = helloCameras
        reconcileCompanionCameras()
        authState = auth
        authUpdatedAtMs = Self.nowMs()
        let cameraIds = Set(cameras.map(\.id))
        slotsByCameraId = slotsByCameraId.filter { cameraIds.contains($0.key) }
        for camera in cameras { _ = slot(for: camera.id) }
        setWallPage(wallPageIndex)
        if let selectedCameraId, !cameraIds.contains(selectedCameraId) { self.selectedCameraId = nil }
        if let focusedCameraId, !cameraIds.contains(focusedCameraId) { exitSingleFocus() }

        let session = sessionGeneration
        let startup = Task { [weak self] in
            guard let self, self.isCurrentSession(session) else { return false }
            return await self.openSharedMediaStream(manager: manager, session: session)
        }
        mediaStartupTask = startup
        isAutoWallSession = autoStartWallOnConnect && !(exclusiveSingleSelection && selectedCameraId != nil)
        if !isAutoWallSession, let selectedCameraId {
            beginLiveSelection(from: nil, to: selectedCameraId, manager: manager)
        }
        Task { [weak self] in
            guard await startup.value, let self, self.isCurrentSession(session) else { return }
            _ = try? await manager.subscribeEvents(cameraIds: [])
            guard self.isCurrentSession(session), self.isAutoWallSession else { return }
            self.syncWallSubscriptions(manager: manager)
            for camera in self.cameras where camera.enabled && camera.powerMode == .batterySolar {
                self.fetchCachedSnapshot(for: camera.id)
            }
            self.refreshAuthStatus()
            self.loadEvents(reset: true)
        }
    }

    private func updateCamera(_ cameraId: CameraId, telemetry: StreamTelemetry? = nil, snapshotAtMs: UInt64? = nil) {
        guard let index = cameras.firstIndex(where: { $0.id == cameraId }) else { return }
        let camera = cameras[index]
        let latestSnapshot = snapshotAtMs.map { max($0, camera.lastSnapshotAtMs ?? 0) } ?? camera.lastSnapshotAtMs
        cameras[index] = CameraInfo(
            id: camera.id, name: camera.name, model: camera.model, powerMode: camera.powerMode,
            capabilities: camera.capabilities, preferredProfile: camera.preferredProfile,
            stream: telemetry ?? camera.stream, batterySolar: camera.batterySolar, lastSnapshotAtMs: latestSnapshot,
            idleSleepTimeoutSecs: camera.idleSleepTimeoutSecs, enabled: camera.enabled
        )
    }

    private func updateActiveStreamState(_ state: StreamState, cameraId: CameraId, streamId: UInt32?) {
        guard let slot = slotsByCameraId[cameraId], var active = slot.activeStream,
              streamId == nil || streamId == active.streamId else { return }
        active.state = state
        slot.activeStream = active
    }

    private func replayEarlyFrames(_ subscription: StreamSubscriptionInstance, slot: CameraStreamSlot) {
        let early = pendingFramesBySubscription.removeValue(forKey: subscription)
        discardUnclaimedFrames()
        guard let early else { return }
        for frame in early.framesParamSets + early.frames {
            guard subscriptionTarget[subscription] != nil else { return }
            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        }
        guard subscriptionTarget[subscription] != nil else { return }
        if early.annexBCache != early.coveredAnnexBCache,
           let codec = early.annexBCache.codec,
           let recovery = early.annexBCache.makeRecoveryFrame(streamId: subscription.streamId, codec: codec) {
            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: recovery))
        } else if early.latestStandaloneParamSets != early.coveredParamSets {
            for paramSet in early.latestStandaloneParamSets where !early.frames.contains(paramSet) {
                renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: paramSet))
            }
        }
        if early.overflowed { slot.requestKeyframeRecovery() }
    }

    private func discardUnclaimedFrames() {
        if pendingSubscribeRequestIdByCameraId.isEmpty, pendingPlaybackRequestId == nil {
            pendingFramesBySubscription.removeAll()
        }
    }

    private func endSubscription(_ subscription: StreamSubscriptionInstance) {
        switch subscriptionTarget.removeValue(forKey: subscription) {
        case let .camera(cameraId):
            guard let slot = slotsByCameraId[cameraId], slot.activeStream?.subscription == subscription else { return }
            let reconnecting = slot.activeStream?.state == .reconnecting
            slot.activeStream = nil
            slot.resetVideo()
            if slot.isBatteryAwake, !reconnecting {
                clearBatteryWake(cameraId)
                fetchCachedSnapshot(for: cameraId)
            }
        case .sdPlayback, nil:
            break
        }
    }

    private func detachCameraSubscription(_ cameraId: CameraId) -> ActiveStream? {
        guard let slot = slotsByCameraId[cameraId], let active = slot.activeStream else { return nil }
        subscriptionTarget[active.subscription] = nil
        slot.activeStream = nil
        slot.resetVideo()
        return active
    }

    private func handleStaleCameraSubscription(
        _ cameraId: CameraId, subscription: StreamSubscriptionInstance, manager: HubConnectionManager
    ) {
        pendingFramesBySubscription.removeValue(forKey: subscription)
        earlyPlaybackFrames[subscription] = nil
        if pendingSubscribeRequestIdByCameraId[cameraId] != nil {
            // Its replacement may reuse the stream ID. Wait for its confirmation before releasing this instance.
            deferUnsubscribe(subscription, for: cameraId)
            return
        }
        guard slotsByCameraId[cameraId]?.activeStream?.streamId != subscription.streamId,
              queuedStaleUnsubscribes.insert(subscription).inserted else { return }
        enqueueStreamOperation(for: cameraId) { model in
            guard model.queuedStaleUnsubscribes.remove(subscription) != nil else { return }
            if model.pendingSubscribeRequestIdByCameraId[cameraId] != nil {
                model.deferUnsubscribe(subscription, for: cameraId)
                return
            }
            guard model.slotsByCameraId[cameraId]?.activeStream?.streamId != subscription.streamId else { return }
            await model.unsubscribe(cameraId, subscription: subscription, manager: manager)
        }
    }

    private func deferUnsubscribe(_ subscription: StreamSubscriptionInstance, for cameraId: CameraId) {
        if !deferredUnsubscribesByCameraId[cameraId, default: []].contains(subscription) {
            deferredUnsubscribesByCameraId[cameraId, default: []].append(subscription)
        }
    }

    private func removePendingUnsubscribe(_ subscription: StreamSubscriptionInstance, cameraId: CameraId? = nil) {
        queuedStaleUnsubscribes.remove(subscription)
        let cameraIds = cameraId.map { [$0] } ?? Array(deferredUnsubscribesByCameraId.keys)
        for cameraId in cameraIds {
            deferredUnsubscribesByCameraId[cameraId]?.removeAll { $0 == subscription }
            if deferredUnsubscribesByCameraId[cameraId]?.isEmpty == true {
                deferredUnsubscribesByCameraId.removeValue(forKey: cameraId)
            }
        }
    }

    private func releaseDeferredSubscriptions(
        cameraId: CameraId, supersededStreamId: UInt32? = nil, manager: HubConnectionManager
    ) {
        let subscriptions = deferredUnsubscribesByCameraId.removeValue(forKey: cameraId) ?? []
        let releases = subscriptions.filter { $0.streamId != supersededStreamId }
        guard !releases.isEmpty else { return }
        enqueueStreamOperation(for: cameraId) { model in
            let session = model.sessionGeneration
            for subscription in releases {
                guard model.isCurrentSession(session) else { return }
                guard model.slotsByCameraId[cameraId]?.activeStream?.subscription != subscription else { continue }
                await model.unsubscribe(cameraId, subscription: subscription, manager: manager)
            }
        }
    }

    private func subscribeCamera(
        _ cameraId: CameraId, profile: StreamProfile, idleTimeoutSecs: UInt32? = nil,
        replacingActive: Bool = false, manager: HubConnectionManager
    ) {
        guard replacingActive || slotsByCameraId[cameraId]?.activeStream == nil,
              pendingSubscribeRequestIdByCameraId[cameraId] == nil else { return }
        let requestId = "camera-\(UUID())"
        pendingSubscribeRequestIdByCameraId[cameraId] = requestId
        enqueueStreamOperation(for: cameraId) { model in
            await model.sendCameraSubscribe(
                cameraId, profile: profile, idleTimeoutSecs: idleTimeoutSecs, requestId: requestId, manager: manager
            )
        }
    }

    private func sendCameraSubscribe(
        _ cameraId: CameraId, profile: StreamProfile? = nil, idleTimeoutSecs: UInt32? = nil,
        requestId: String, manager: HubConnectionManager
    ) async {
        guard await mediaStartupTask?.value == true, !Task.isCancelled else { return }
        guard pendingSubscribeRequestIdByCameraId[cameraId] == requestId else { return }
        do {
            try await manager.subscribeStream(
                cameraId: cameraId, profile: profile, idleTimeoutSecs: idleTimeoutSecs, requestId: requestId
            )
        } catch {
            guard !Task.isCancelled, pendingSubscribeRequestIdByCameraId[cameraId] == requestId else { return }
            failPendingSubscribe(requestId: requestId, manager: manager)
            statusBanner = "Could not start the stream: \(error.localizedDescription)"
        }
    }

    private func failPendingSubscribe(requestId: String?, manager: HubConnectionManager) {
        guard let requestId, let cameraId = pendingSubscribeRequestIdByCameraId.first(where: { $0.value == requestId })?.key
        else { return }
        pendingSubscribeRequestIdByCameraId[cameraId] = nil
        discardUnclaimedFrames()
        releaseDeferredSubscriptions(cameraId: cameraId, manager: manager)
        if let slot = slotsByCameraId[cameraId] {
            if slot.isBatteryAwake { clearBatteryWake(cameraId) }
            if let profile = slot.activeStream?.profile {
                slot.desiredProfile = profile
            } else if cameras.first(where: { $0.id == cameraId })?.powerMode == .wired {
                slot.desiredProfile = .rtsp
            }
        }
    }

    private func stopLiveCamera(_ cameraId: CameraId, manager: HubConnectionManager) {
        pendingSubscribeRequestIdByCameraId[cameraId] = nil
        discardUnclaimedFrames()
        if let active = detachCameraSubscription(cameraId) {
            enqueueStreamOperation(for: cameraId) { model in
                await model.unsubscribe(cameraId, subscription: active.subscription, manager: manager)
            }
        }
        releaseDeferredSubscriptions(cameraId: cameraId, manager: manager)
    }

    private func unsubscribe(
        _ cameraId: CameraId, subscription: StreamSubscriptionInstance, manager: HubConnectionManager
    ) async {
        let requestId = "unsub-\(UUID())"
        ignoredUnsubscribeRequestIds.insert(requestId)
        _ = try? await manager.unsubscribeStream(
            cameraId: cameraId, streamId: subscription.streamId,
            requestId: requestId, expectedSubscription: subscription
        )
    }

    private func enqueueSelectionOperation(_ run: @escaping @MainActor (WatchWallAppModel) async -> Void) {
        lastLiveSelectionOp = makeStreamOperation(after: lastLiveSelectionOp, run: run)
    }

    private func enqueueStreamOperation(
        for cameraId: CameraId, _ run: @escaping @MainActor (WatchWallAppModel) async -> Void
    ) {
        if exclusiveSingleSelection || !autoStartWallOnConnect {
            enqueueSelectionOperation(run)
        } else {
            lastStreamOpByCameraId[cameraId] = makeStreamOperation(after: lastStreamOpByCameraId[cameraId], run: run)
        }
    }

    private func makeStreamOperation(
        after prior: Task<Void, Never>?, run: @escaping @MainActor (WatchWallAppModel) async -> Void
    ) -> Task<Void, Never> {
        let session = sessionGeneration
        return Task { [weak self] in
            await prior?.value
            guard let self, self.isCurrentSession(session) else { return }
            await run(self)
        }
    }

    private func isCurrentSession(_ session: Int) -> Bool {
        !Task.isCancelled && sessionGeneration == session
    }

    private func makeRESTClient(endpoint: HubEndpoint, tokenStore: any TokenStore) -> HubRESTClient {
        restClientFactory?(endpoint, tokenStore, allowInsecureRemoteTransport) ?? HubRESTClient(
            endpoint: endpoint, tokenStore: tokenStore, allowInsecureRemoteTransport: allowInsecureRemoteTransport
        )
    }

    /// Drops socket-scoped operations after a close or a new handshake.
    private func resetLiveSession() {
        sessionGeneration += 1
        selectionGeneration += 1
        isAutoWallSession = false
        mediaStartupTask?.cancel()
        mediaStartupTask = nil
        mediaTask?.cancel()
        mediaTask = nil
        lastLiveSelectionOp?.cancel()
        lastLiveSelectionOp = nil
        for task in lastStreamOpByCameraId.values { task.cancel() }
        lastStreamOpByCameraId.removeAll()
        pendingSubscribeRequestIdByCameraId.removeAll()
        pendingFramesBySubscription.removeAll()
        subscriptionTarget.removeAll()
        queuedStaleUnsubscribes.removeAll()
        deferredUnsubscribesByCameraId.removeAll()
        ignoredUnsubscribeRequestIds.removeAll()
        pendingPtzRequests.removeAll()
        ptzHighlightTask?.cancel()
        ptzHighlightTask = nil
        highlightedPtzDirection = nil
        for cameraId in Array(batteryTasks.keys) { clearBatteryWake(cameraId) }
        for task in snapshotTasks.values { task.cancel() }
        snapshotTasks.removeAll()
        pendingSnapshotFetchByCameraId.removeAll()
        for slot in slotsByCameraId.values {
            slot.activeStream = nil
            slot.isRefreshingSnapshot = false
            slot.resetVideo()
        }
        cancelPlaybackOperations()
        eventsTask?.cancel()
        eventsTask = nil
        isLoadingEvents = false
        eventsDuringReload = nil
        recordingsTask?.cancel()
        recordingsTask = nil
        isLoadingRecordings = false
        authStatusTask?.cancel()
        authStatusTask = nil
        authChallengeTask?.cancel()
        authChallengeTask = nil
        isRefreshingAuthStatus = false
        isSubmittingAuthChallenge = false
        bridgeConnected = false
        authoritativeAuthTimestamp = nil
    }

    private func stopLiveConnection() {
        let manager = self.manager
        let client = restClient
        let eventTask = self.eventTask
        let pendingStartRequestIds = sentPlaybackStartRequests
        var playbacks = Array(stoppingPlaybackSessions.values)
        if let activeSdPlaybackSession, !playbacks.contains(where: { $0.sessionId == activeSdPlaybackSession.sessionId }) {
            playbacks.append(activeSdPlaybackSession)
        }
        if let manager, let liveEventRouting, !playbacks.isEmpty || !pendingStartRequestIds.isEmpty {
            // Hand off the existing subscription so replies queued during disconnect still reach teardown.
            let (events, continuation) = AsyncStream<HubEvent>.makeStream()
            liveEventRouting.teardown = continuation
            // With a start still in flight, allow the bridge's 15-second startup budget plus slack.
            let drainTimeout = pendingStartRequestIds.isEmpty
                ? playbackDisconnectStopTimeout : playbackDisconnectPendingStartTimeout
            Task {
                await withTaskGroup(of: Void.self) { group in
                    group.addTask { [sleep] in try? await sleep(drainTimeout) }
                    group.addTask { [playbacks] in
                        await Self.drainPlaybackDisconnect(
                            events: events, manager: manager, client: client, playbacks: playbacks,
                            pendingStartRequestIds: pendingStartRequestIds
                        )
                    }
                    await group.next()
                    group.cancelAll()
                    // Close before joining the drain, since a stop send may still be suspended.
                    await manager.disconnect()
                    eventTask?.cancel()
                    continuation.finish()
                }
            }
        } else {
            eventTask?.cancel()
            if let manager { Task { await manager.disconnect() } }
        }
        generation += 1
        self.eventTask = nil
        liveEventRouting = nil
        resetLiveSession()
        notificationCoordinator.resetSessionState()
        pipCameraId = nil
        quickPeekCameraId = nil
        endQuickPeek()
        self.manager = nil
        restClient = nil
        slotsByCameraId.removeAll()
        thumbnailCache.clear()
        events.removeAll()
        recentBatteryWakeEventIds.removeAll()
        eventsNextCursor = nil
        selectedEventId = nil
        sdRecordings.removeAll()
        sdRecordingsCameraId = nil
        selectedRecordingId = nil
        clearSdRecordingsFeedback()
        eventFilterCameraId = nil
        authState = .unconfigured
        authUpdatedAtMs = nil
        authFeedbackMessage = nil
        authFeedbackIsError = false
    }

    private nonisolated static func drainPlaybackDisconnect(
        events: AsyncStream<HubEvent>, manager: HubConnectionManager, client: HubRESTClient?,
        playbacks: [SdPlaybackSession], pendingStartRequestIds: Set<String>
    ) async {
        guard case .connected = await manager.connectionState() else { return }
        var pendingStarts = pendingStartRequestIds
        var stopRequests: [String: SdPlaybackSession] = [:]
        for playback in playbacks {
            if let requestId = await sendDisconnectPlaybackStop(playback, manager: manager, client: client) {
                stopRequests[requestId] = playback
            }
        }
        var iterator = events.makeAsyncIterator()
        while !pendingStarts.isEmpty || !stopRequests.isEmpty {
            guard !Task.isCancelled, let event = await iterator.next() else { return }
            switch event {
            case .stateChanged(let state):
                guard case .connected = state else { return }
            case .serverEnvelope(let envelope, _):
                switch envelope.message {
                case .sdPlaybackStarted(let session):
                    if let requestId = envelope.requestId, pendingStarts.remove(requestId) != nil,
                       let stopId = await sendDisconnectPlaybackStop(session, manager: manager, client: client) {
                        stopRequests[stopId] = session
                    }
                case .sdPlaybackStopped(let cameraId, let sessionId, _):
                    if let requestId = stopRequests.first(where: {
                        $0.value.cameraId == cameraId && $0.value.sessionId == sessionId
                    })?.key {
                        stopRequests[requestId] = nil
                    }
                case .error:
                    if let requestId = envelope.requestId {
                        pendingStarts.remove(requestId)
                        stopRequests[requestId] = nil
                    }
                default:
                    break
                }
            default:
                break
            }
        }
    }

    private nonisolated static func sendDisconnectPlaybackStop(
        _ session: SdPlaybackSession, manager: HubConnectionManager, client: HubRESTClient?
    ) async -> String? {
        guard !Task.isCancelled else { return nil }
        let request = SdPlaybackStopRequest(cameraId: session.cameraId, sessionId: session.sessionId)
        do {
            return try await manager.stopSdPlayback(request)
        } catch {
            if !Task.isCancelled { try? await client?.stopPlayback(request) }
            return nil
        }
    }

    private func stopEverything() {
        stopMockWall()
        stopLiveConnection()
        healthTask?.cancel()
        healthTask = nil
        isCheckingHealth = false
    }

    // MARK: Battery cameras and snapshots

    public func effectiveBatteryIdleTimeoutSecs(for camera: CameraInfo) -> UInt32 {
        camera.idleSleepTimeoutSecs ?? preferences.defaultBatteryIdleTimeoutSecs
    }

    public func wakeBatteryCamera(
        _ cameraId: CameraId, reason: BatteryWakeReason = .manualClick, idleTimeoutSecs: UInt32? = nil
    ) {
        guard let camera = cameras.first(where: { $0.id == cameraId }),
              camera.enabled, camera.powerMode == .batterySolar else { return }
        if mode == .liveHub {
            guard case .connected = connectionState, manager != nil else { return }
        }
        let slot = slot(for: cameraId)
        let timeout = idleTimeoutSecs ?? effectiveBatteryIdleTimeoutSecs(for: camera)
        if slot.isBatteryAwake {
            extendBatteryWake(cameraId)
            return
        }
        slot.isBatteryAwake = true
        slot.batteryWakeReason = reason
        batteryTimeouts[cameraId] = timeout
        let startupTimeout = batteryWakeStartupTimeoutSecs
        batteryTasks[cameraId] = Task { [weak self, sleep] in
            do { try await sleep(.seconds(startupTimeout)) } catch { return }
            guard let self, !Task.isCancelled else { return }
            self.sleepBatteryCamera(cameraId)
            self.statusBanner = "Could not wake \(camera.name) in time."
        }
        if mode == .mockPreview {
            if !slot.isMockStreaming { startMockStream(for: camera) }
        } else if let manager {
            subscribeCamera(cameraId, profile: slot.desiredProfile, idleTimeoutSecs: timeout, manager: manager)
        }
    }

    public func extendBatteryWake(_ cameraId: CameraId) {
        guard let slot = slotsByCameraId[cameraId], slot.isBatteryAwake,
              let camera = cameras.first(where: { $0.id == cameraId }) else { return }
        let timeout = effectiveBatteryIdleTimeoutSecs(for: camera)
        batteryTimeouts[cameraId] = timeout
        if slot.batterySleepDeadline != nil {
            startBatteryCountdown(for: slot, timeout: timeout)
        }
    }

    private func renderCameraFrame(_ frame: MediaFrame, on slot: CameraStreamSlot) {
        slot.enqueue(frame: frame)
        if slot.isBatteryAwake, slot.batterySleepDeadline == nil, slot.decoderStats.framesDecoded > 0,
           let timeout = batteryTimeouts[slot.cameraId] {
            startBatteryCountdown(for: slot, timeout: timeout)
        }
    }

    public func sleepBatteryCamera(_ cameraId: CameraId) {
        guard cameras.contains(where: { $0.id == cameraId && $0.powerMode == .batterySolar }) else { return }
        clearBatteryWake(cameraId)
        if mode == .mockPreview {
            stopMockStream(for: cameraId)
        } else {
            if let manager { stopLiveCamera(cameraId, manager: manager) }
            slotsByCameraId[cameraId]?.resetVideo()
            fetchCachedSnapshot(for: cameraId)
        }
    }

    private func startBatteryCountdown(for slot: CameraStreamSlot, timeout: UInt32) {
        let cameraId = slot.cameraId
        batteryTasks[cameraId]?.cancel()
        batteryTimeouts[cameraId] = timeout
        slot.batteryRemainingSleepSeconds = Int(timeout)
        slot.batterySleepDeadline = Date.now.addingTimeInterval(TimeInterval(timeout))
        let tick = batteryTimerTick
        batteryTasks[cameraId] = Task { [weak self, weak slot, sleep] in
            for elapsed in 0..<timeout {
                do { try await sleep(tick) } catch { return }
                guard !Task.isCancelled, let slot else { return }
                slot.batteryRemainingSleepSeconds = Int(timeout - elapsed - 1)
            }
            guard !Task.isCancelled else { return }
            self?.sleepBatteryCamera(cameraId)
        }
    }

    private func clearBatteryWake(_ cameraId: CameraId) {
        batteryTasks.removeValue(forKey: cameraId)?.cancel()
        batteryTimeouts[cameraId] = nil
        guard let slot = slotsByCameraId[cameraId] else { return }
        slot.isBatteryAwake = false
        slot.batteryRemainingSleepSeconds = nil
        slot.batterySleepDeadline = nil
        slot.batteryWakeReason = nil
    }

    public func refreshCameraSnapshot(_ cameraId: CameraId) {
        requestSnapshot(cameraId, refresh: true)
    }

    public func fetchCachedSnapshot(for cameraId: CameraId) {
        requestSnapshot(cameraId, refresh: false)
    }

    private func requestSnapshot(_ cameraId: CameraId, refresh: Bool) {
        guard let camera = cameras.first(where: { $0.id == cameraId }) else { return }
        let slot = slot(for: cameraId)
        if mode == .mockPreview {
            if refresh || slot.cachedSnapshotData == nil { updateMockSnapshot(camera) }
            return
        }
        guard let client = restClient else { return }
        if slot.isRefreshingSnapshot {
            if !refresh { pendingSnapshotFetchByCameraId.insert(cameraId) }
            return
        }
        snapshotTasks[cameraId]?.cancel()
        slot.isRefreshingSnapshot = refresh
        snapshotTasks[cameraId] = Task { [weak self, weak slot] in
            defer {
                if !Task.isCancelled {
                    self?.snapshotTasks[cameraId] = nil
                    slot?.isRefreshingSnapshot = false
                    if let self, self.pendingSnapshotFetchByCameraId.remove(cameraId) != nil {
                        self.fetchCachedSnapshot(for: cameraId)
                    }
                }
            }
            do {
                if refresh {
                    let result = try await client.refreshSnapshot(cameraId: cameraId)
                    guard !Task.isCancelled else { return }
                    self?.updateCamera(cameraId, snapshotAtMs: result.snapshot.capturedAtMs)
                }
                let capturedAtMs = self?.cameras.first { $0.id == cameraId }?.lastSnapshotAtMs
                let data = try await client.fetchSnapshot(cameraId: cameraId)
                guard !Task.isCancelled, let slot else { return }
                slot.cachedSnapshotData = data
                slot.cachedSnapshotCapturedAtMs = capturedAtMs
            } catch {
                if refresh, !Task.isCancelled {
                    self?.statusBanner = "Could not refresh the snapshot: \(error.localizedDescription)"
                }
            }
        }
    }

    private func updateMockSnapshot(_ camera: CameraInfo) {
        let capturedAt = Self.nowMs()
        let slot = slot(for: camera.id)
        slot.cachedSnapshotData = MockCatalog.makeSyntheticSnapshotJPEG(cameraName: camera.name)
        slot.cachedSnapshotCapturedAtMs = capturedAt
        updateCamera(camera.id, snapshotAtMs: capturedAt)
    }

    // MARK: PTZ and zoom

    public func supportsHdZoom(for camera: CameraInfo) -> Bool {
        camera.enabled && camera.powerMode == .wired && camera.hasCapability(.p2p) && camera.hasCapability(.rtsp)
    }

    public func isPtzInteractive(for camera: CameraInfo) -> Bool {
        camera.enabled && camera.hasCapability(.ptz)
            && (!camera.isBatterySolar || slotsByCameraId[camera.id]?.isBatteryAwake == true)
    }

    public func sendPtz(_ command: PtzCommand, for cameraId: CameraId) {
        guard let camera = cameras.first(where: { $0.id == cameraId }) else { return }
        guard isPtzInteractive(for: camera) else {
            let message = if !camera.enabled {
                "This camera is disabled."
            } else if !camera.hasCapability(.ptz) {
                "This camera does not support PTZ."
            } else {
                "Wake camera to use PTZ."
            }
            setPtzFeedback(cameraId, accepted: false, message: message)
            return
        }
        let command: PtzCommand = if case let .step(direction, duration, speed) = command {
            .step(
                direction: direction, durationMs: min(max(duration ?? preferences.ptzStepDurationMs, 50), 2_000),
                speed: min(max(speed ?? preferences.ptzSpeed, 1), 3)
            )
        } else {
            command
        }
        if case let .step(direction, _, _) = command {
            highlightedPtzDirection = direction
            ptzHighlightTask?.cancel()
            ptzHighlightTask = Task { [weak self] in
                do { try await Task.sleep(for: .milliseconds(180)) } catch { return }
                guard !Task.isCancelled else { return }
                self?.highlightedPtzDirection = nil
            }
        }
        if mode == .mockPreview {
            performMockPtz(command, on: slot(for: cameraId))
            return
        }
        let requestId = "ptz-\(UUID())"
        let session = sessionGeneration
        pendingPtzRequests[requestId] = cameraId
        Task { [weak self] in
            guard let self, self.isCurrentSession(session) else { return }
            do {
                if let manager = self.manager, case .connected = self.connectionState {
                    do {
                        try await manager.sendPtz(cameraId: cameraId, command: command, requestId: requestId)
                        return
                    } catch HubConnectionError.notConnected {
                        // The socket closed before it could send. Use the same hub over REST.
                    }
                }
                guard self.isCurrentSession(session) else { return }
                guard let client = self.restClient else { throw HubConnectionError.notConnected }
                let result = try await client.sendPtz(PtzCommandRequest(cameraId: cameraId, command: command))
                guard self.isCurrentSession(session) else { return }
                self.pendingPtzRequests[requestId] = nil
                self.applyPtzResult(result)
            } catch {
                guard self.isCurrentSession(session) else { return }
                self.pendingPtzRequests[requestId] = nil
                self.setPtzFeedback(cameraId, accepted: false, message: error.localizedDescription)
            }
        }
    }

    private func performMockPtz(_ command: PtzCommand, on slot: CameraStreamSlot) {
        let message: String
        switch command {
        case let .step(direction, duration, speed):
            let degrees = Double(duration ?? preferences.ptzStepDurationMs)
                * Double(speed ?? preferences.ptzSpeed) / 50
            switch direction {
            case .up: slot.mockTiltDegrees += degrees
            case .down: slot.mockTiltDegrees -= degrees
            case .left: slot.mockPanDegrees -= degrees
            case .right: slot.mockPanDegrees += degrees
            }
            slot.isMockSweeping = false
            slot.mockActivePresetId = nil
            message = "Moved \(direction.rawValue)."
        case .stop:
            slot.isMockSweeping = false
            message = "PTZ stopped."
        case let .preset(presetId):
            slot.isMockSweeping = false
            slot.mockActivePresetId = presetId
            message = "Preset \(preferences.presetLabelsByCamera[slot.cameraId]?[presetId] ?? presetId) selected."
        case .sweep360:
            slot.isMockSweeping = true
            slot.mockActivePresetId = nil
            message = "Sweep started."
        case .calibrate:
            slot.isMockSweeping = false
            slot.mockActivePresetId = nil
            slot.mockPanDegrees = 0
            slot.mockTiltDegrees = 0
            message = "PTZ calibrated."
        }
        setPtzFeedback(slot.cameraId, accepted: true, message: message)
    }

    private func applyPtzResult(_ result: PtzCommandResponse) {
        setPtzFeedback(
            result.cameraId, accepted: result.accepted,
            message: result.message ?? (result.accepted ? "PTZ command accepted." : "PTZ command rejected.")
        )
    }

    private func setPtzFeedback(_ cameraId: CameraId, accepted: Bool, message: String) {
        slotsByCameraId[cameraId]?.lastPtzFeedback = PtzFeedback(accepted: accepted, message: message)
    }

    public func toggleHdZoom(for cameraId: CameraId) {
        guard let camera = cameras.first(where: { $0.id == cameraId }), supportsHdZoom(for: camera),
              pendingSubscribeRequestIdByCameraId[cameraId] == nil else { return }
        let slot = slot(for: cameraId)
        let previousProfile = slot.activeStream?.profile ?? slot.desiredProfile
        slot.desiredProfile = previousProfile == .p2pHd ? .rtsp : .p2pHd
        if mode == .mockPreview, slot.isMockStreaming {
            startMockStream(for: camera)
        } else if let manager, case .connected = connectionState,
                  slot.activeStream != nil
                  || (isAutoWallSession && visibleWallCameras.contains(camera))
                  || ((exclusiveSingleSelection || !autoStartWallOnConnect) && selectedCameraId == cameraId) {
            subscribeCamera(cameraId, profile: slot.desiredProfile, replacingActive: true, manager: manager)
        }
    }

    public func setDigitalZoom(_ scale: CGFloat, for cameraId: CameraId) {
        let slot = slot(for: cameraId)
        slot.digitalZoomScale = scale
        if slot.digitalZoomScale == 1 { slot.resetDigitalZoom() }
    }

    public func resetDigitalZoom(for cameraId: CameraId) {
        slot(for: cameraId).resetDigitalZoom()
    }

    // MARK: Camera notifications

    public func refreshNotificationAuthorizationStatus() {
        updateNotificationAuthorization(request: false)
    }

    public func requestNotificationAuthorization() {
        updateNotificationAuthorization(request: true)
    }

    private func updateNotificationAuthorization(request: Bool) {
        notificationAuthorizationTask?.cancel()
        guard notificationDeliverer.isSupportedInCurrentProcess else {
            notificationAuthorizationStatus = .unavailableUnbundled
            return
        }
        notificationAuthorizationTask = Task { [weak self, notificationDeliverer] in
            let status = request ? await notificationDeliverer.requestAuthorization() : await notificationDeliverer.authorizationStatus()
            guard let self, !Task.isCancelled else { return }
            self.notificationAuthorizationStatus = status
            self.notificationAuthorizationTask = nil
        }
    }

    public func sendTestNotification() {
        guard notificationDeliverer.isSupportedInCurrentProcess,
              let camera = enabledCamera(presentationCameraId) ?? wallCameras.first else { return }
        let preferences = preferences
        let fetchSnapshot = notificationSnapshotFetcher(cameraId: camera.id, cameraName: camera.name, subtitle: "TEST ALERT")
        let session = sessionGeneration
        Task { [weak self, notificationCoordinator] in
            let snapshot = preferences.notificationIncludeSnapshots
                ? await notificationCoordinator.snapshotBeforeTimeout(fetchSnapshot) : nil
            guard let self, self.isCurrentSession(session) else { return }
            do {
                try await notificationCoordinator.sendTestNotification(camera: camera, snapshotData: snapshot, preferences: preferences)
            } catch {
                self.statusBanner = "Could not deliver the test alert. Check WatchWall’s macOS notification permissions."
            }
        }
    }

    public func handleNotificationAction(_ payload: NotificationRoutePayload) {
        if payload.action == .openPiP {
            openPiP(payload.cameraId)
            return
        }
        openMainWindowHandler?()
        if payload.action == .openEvent || (payload.action == .defaultOpen && payload.recordingId?.isEmpty == false) {
            let event = events.first { $0.id == payload.eventId } ?? EventRecord(
                id: payload.eventId, cameraId: payload.cameraId, kind: payload.kind,
                occurredAtMs: payload.occurredAtMs, recordingId: payload.recordingId
            )
            openEventInTimeline(event)
        } else {
            workspaceSection = .wall
            enterSingleFocus(payload.cameraId)
            if payload.action == .openCamera, enabledCamera(payload.cameraId)?.isBatterySolar == true,
               slotsByCameraId[payload.cameraId]?.isBatteryAwake != true {
                wakeBatteryCamera(payload.cameraId, reason: .manualClick)
            }
        }
    }

    private func notificationSnapshotFetcher(
        cameraId: CameraId, cameraName: String, subtitle: String, thumbnailPath: String? = nil
    ) -> @Sendable () async -> Data? {
        if mode == .mockPreview {
            return { MockCatalog.makeSyntheticSnapshotJPEG(cameraName: cameraName, subtitle: subtitle) }
        }
        let client = restClient
        let cachedSnapshot = slotsByCameraId[cameraId]?.cachedSnapshotData
        return {
            if let thumbnailPath, let image = try? await client?.fetchRelativeImage(path: thumbnailPath),
               AlertNotificationRequest.imageFileExtension(for: image) != nil { return image }
            if let cachedSnapshot, AlertNotificationRequest.imageFileExtension(for: cachedSnapshot) != nil { return cachedSnapshot }
            return try? await client?.fetchSnapshot(cameraId: cameraId)
        }
    }

    private func notifyAboutNewEvent(_ event: EventRecord) {
        guard notificationDeliverer.isSupportedInCurrentProcess else { return }
        let cameraName = cameras.first { $0.id == event.cameraId }?.name ?? "Camera"
        let preferences = preferences
        let fetchSnapshot = notificationSnapshotFetcher(
            cameraId: event.cameraId, cameraName: cameraName, subtitle: event.kind.rawValue.uppercased(),
            thumbnailPath: event.thumbnailUrl
        )
        let session = sessionGeneration
        Task { [weak self, notificationCoordinator] in
            guard self?.isCurrentSession(session) == true else { return }
            await notificationCoordinator.notify(event: event, cameraName: cameraName, preferences: preferences, fetchSnapshot: fetchSnapshot)
        }
    }

    // MARK: Events and recordings

    private static func nowMs() -> UInt64 {
        UInt64(Date.now.timeIntervalSince1970 * 1_000)
    }

    public var filteredEvents: [EventRecord] {
        let since = eventFilterTimeRange.sinceMs(now: .now)
        let search = eventSearchText.trimmingCharacters(in: .whitespacesAndNewlines)
        let names = Dictionary(cameras.map { ($0.id, $0.name) }, uniquingKeysWith: { first, _ in first })
        return events.filter { event in
            guard eventFilterCameraId == nil || event.cameraId == eventFilterCameraId,
                  eventFilterKind == nil || event.kind == eventFilterKind,
                  since.map({ event.occurredAtMs >= $0 }) ?? true,
                  !eventOnlyWithRecording || event.recordingId != nil else { return false }
            guard !search.isEmpty else { return true }
            let fields = [event.label, names[event.cameraId], event.cameraId, event.kind.rawValue,
                          event.kind.rawValue.replacingOccurrences(of: "_", with: " "), event.recordingId, event.id]
            return fields.compactMap { $0 }.contains { $0.localizedStandardContains(search) }
        }
    }

    public func loadEvents(reset: Bool = true) {
        if mode == .mockPreview {
            guard reset else { return }
            let samples = MockCatalog.makeSampleEvents(nowMs: Self.nowMs())
            let sampleIds = Set(samples.map(\.id))
            events = mergedEvents(events.filter { !sampleIds.contains($0.id) }, with: samples)
            eventsNextCursor = nil
            for event in samples { loadMockEventThumbnail(event) }
            return
        }
        guard let client = restClient, reset || (!isLoadingEvents && eventsNextCursor != nil) else { return }
        if reset {
            eventsTask?.cancel()
            eventsDuringReload = []
            eventsQuery = EventQuery(
                cameraId: eventFilterCameraId, kind: eventFilterKind,
                sinceMs: eventFilterTimeRange.sinceMs(now: .now), limit: 50
            )
            eventsNextCursor = nil
        }
        let query = EventQuery(
            cameraId: eventsQuery.cameraId, kind: eventsQuery.kind, sinceMs: eventsQuery.sinceMs,
            limit: eventsQuery.limit, cursor: eventsNextCursor
        )
        isLoadingEvents = true
        eventsTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isLoadingEvents = false
                    self?.eventsTask = nil
                    self?.eventsDuringReload = nil
                }
            }
            do {
                let response = try await client.listEvents(query)
                guard let self, !Task.isCancelled else { return }
                let existing = reset ? (self.eventsDuringReload ?? []) : self.events
                self.events = self.mergedEvents(existing, with: response.events)
                self.eventsNextCursor = response.nextCursor
            } catch {
                if !Task.isCancelled { self?.statusBanner = "Could not load events: \(error.localizedDescription)" }
            }
        }
    }

    public func loadMoreEvents() { loadEvents(reset: false) }

    public func simulateBatteryMotionEvent(kind: EventKind = .person) {
        guard mode == .mockPreview else { return }
        let id = UUID().uuidString
        let event = EventRecord(
            id: id, cameraId: "cam-porch-solar", kind: kind, occurredAtMs: Self.nowMs(),
            thumbnailUrl: "/mock/thumbnails/\(id)"
        )
        loadMockEventThumbnail(event)
        receiveEvent(event)
    }

    private func receiveEvent(_ event: EventRecord) {
        if var reloadBuffer = eventsDuringReload {
            if let existing = reloadBuffer.firstIndex(where: { $0.id == event.id }) {
                reloadBuffer[existing] = event
            } else {
                reloadBuffer.insert(event, at: 0)
            }
            eventsDuringReload = reloadBuffer
        }
        if let index = events.firstIndex(where: { $0.id == event.id }) {
            let timestampChanged = events[index].occurredAtMs != event.occurredAtMs
            events[index] = event
            if timestampChanged {
                events.sort { $0.occurredAtMs > $1.occurredAtMs }
            }
            return
        }
        events.insert(event, at: 0)
        if events.count > 1, events[0].occurredAtMs < events[1].occurredAtMs {
            events.sort { $0.occurredAtMs > $1.occurredAtMs }
        }
        notifyAboutNewEvent(event)
        guard !recentBatteryWakeEventIds.contains(event.id) else { return }
        guard preferences.autoWakeBatteryOnMotion,
              [.motion, .person, .pet, .vehicle, .ring].contains(event.kind),
              cameras.contains(where: { $0.id == event.cameraId && $0.powerMode == .batterySolar && $0.enabled })
        else { return }
        recentBatteryWakeEventIds.append(event.id)
        if recentBatteryWakeEventIds.count > 128 {
            recentBatteryWakeEventIds.removeFirst(recentBatteryWakeEventIds.count - 128)
        }
        if slotsByCameraId[event.cameraId]?.isBatteryAwake == true {
            extendBatteryWake(event.cameraId)
        } else {
            wakeBatteryCamera(event.cameraId, reason: .motionEvent(event.kind, occurredAtMs: event.occurredAtMs))
        }
    }

    private func mergedEvents(_ existing: [EventRecord], with incoming: [EventRecord]) -> [EventRecord] {
        var seen: Set<String> = []
        return (existing + incoming).filter { seen.insert($0.id).inserted }
            .sorted { $0.occurredAtMs > $1.occurredAtMs }
    }

    private func loadMockEventThumbnail(_ event: EventRecord) {
        guard let key = event.thumbnailUrl else { return }
        let name = cameras.first { $0.id == event.cameraId }?.name ?? event.cameraId
        thumbnailCache.loadMockThumbnail(key: key, cameraName: name, subtitle: event.kind.rawValue.uppercased())
    }

    public func loadThumbnail(path: String, cameraId: CameraId, subtitle: String = "EVENT") async {
        if mode == .mockPreview {
            let name = cameras.first { $0.id == cameraId }?.name ?? cameraId
            thumbnailCache.loadMockThumbnail(key: path, cameraName: name, subtitle: subtitle)
        } else if let client = restClient {
            await thumbnailCache.loadRelativeImage(path: path, client: client)
        }
    }

    public func clearSdRecordingsFeedback() {
        sdRecordingsFeedbackMessage = nil
    }

    public func loadRecordings(
        for cameraId: CameraId, fromMs: UInt64? = nil, toMs: UInt64? = nil, selecting recordingId: String? = nil
    ) {
        clearSdRecordingsFeedback()
        if sdRecordingsCameraId != cameraId {
            stopSdPlayback()
            sdRecordings = []
            selectedRecordingId = nil
        }
        sdRecordingsCameraId = cameraId
        recordingsTask?.cancel()
        recordingsTask = nil
        isLoadingRecordings = false
        if mode == .mockPreview {
            applyRecordings(MockCatalog.makeSampleRecordings(for: cameraId, nowMs: Self.nowMs()), selecting: recordingId)
            return
        }
        guard let client = restClient else {
            sdRecordingsFeedbackMessage = "Connect to the hub to load recordings."
            return
        }
        isLoadingRecordings = true
        recordingsTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isLoadingRecordings = false
                    self?.recordingsTask = nil
                }
            }
            do {
                let result = try await client.listRecordings(
                    SdRecordingListRequest(cameraId: cameraId, fromMs: fromMs, toMs: toMs)
                )
                guard let self, !Task.isCancelled, self.sdRecordingsCameraId == cameraId else { return }
                self.applyRecordings(result.recordings, selecting: recordingId)
            } catch {
                if !Task.isCancelled {
                    self?.sdRecordingsFeedbackMessage = "Could not load recordings: \(error.localizedDescription)"
                }
            }
        }
    }

    private func applyRecordings(_ recordings: [SdRecording], selecting recordingId: String?) {
        sdRecordings = recordings
        let selection = recordingId ?? selectedRecordingId
        selectedRecordingId = recordings.first { $0.recordingId == selection }?.recordingId
        if recordingId != nil, selectedRecordingId == nil {
            sdRecordingsFeedbackMessage = "No SD clip found for this event."
        }
    }

    public func openEventInTimeline(_ event: EventRecord) {
        workspaceSection = .timeline
        selectedEventId = event.id
        selectedRecordingId = nil
        let paddingMs: UInt64 = 600_000
        let fromMs = max(event.occurredAtMs, paddingMs) - paddingMs
        let eventEnd = event.occurredAtMs + min(max(event.durationMs ?? 0, 60_000), UInt64.max - event.occurredAtMs)
        let toMs = eventEnd + min(paddingMs, UInt64.max - eventEnd)
        loadRecordings(for: event.cameraId, fromMs: fromMs, toMs: toMs, selecting: event.recordingId)
    }

    public func openCameraTimeline(_ cameraId: CameraId) {
        workspaceSection = .timeline
        selectedEventId = nil
        eventFilterCameraId = cameraId
        loadRecordings(for: cameraId)
    }

    // MARK: SD playback

    public func startSdPlayback(recording: SdRecording, startOffsetMs: UInt64 = 0) {
        stopSdPlayback()
        let offset = canSeekSdPlayback ? min(startOffsetMs, recording.durationMs) : 0
        activePlaybackRecording = recording
        selectedRecordingId = recording.recordingId
        sdPlaybackStartOffsetMs = offset
        sdPlaybackElapsedMs = offset
        sdPlaybackState = .starting
        if mode == .mockPreview {
            startMockPlayback(recording, offset: offset)
            return
        }
        guard let manager, case .connected = connectionState else {
            sdPlaybackState = .error("Connect to the hub to start playback.")
            return
        }
        queuedPlaybackStart = SdPlaybackStartRequest(
            cameraId: recording.cameraId, recordingId: recording.recordingId, startOffsetMs: offset,
            storagePath: recording.storagePath
        )
        sendQueuedPlaybackStart(manager: manager)
    }

    private func sendQueuedPlaybackStart(manager: HubConnectionManager) {
        guard queuedPlaybackStart != nil, pendingPlaybackRequestId == nil,
              stoppingPlaybackSessions.isEmpty, activeSdPlaybackSession == nil else { return }
        playbackOp = makeStreamOperation(after: playbackOp) { model in
            let session = model.sessionGeneration
            guard await model.mediaStartupTask?.value == true, !Task.isCancelled,
                  model.isCurrentSession(session), let request = model.queuedPlaybackStart,
                  model.pendingPlaybackRequestId == nil, model.stoppingPlaybackSessions.isEmpty,
                  model.activeSdPlaybackSession == nil else { return }
            let requestId = "playback-\(UUID())"
            model.queuedPlaybackStart = nil
            model.pendingPlaybackRequestId = requestId
            // A reply can arrive before the transport's send call returns.
            model.sentPlaybackStartRequests.insert(requestId)
            do {
                try await manager.startSdPlayback(request, requestId: requestId)
            } catch {
                guard model.isCurrentSession(session) else { return }
                _ = model.failPlaybackOperation(requestId: requestId, message: error.localizedDescription, manager: manager)
            }
        }
    }

    public func seekSdPlayback(toOffsetMs offset: UInt64) {
        guard let recording = activePlaybackRecording ?? sdRecordings.first(where: { $0.recordingId == selectedRecordingId })
        else { return }
        startSdPlayback(recording: recording, startOffsetMs: offset)
    }

    public func stopSdPlayback() {
        queuedPlaybackStart = nil
        supersededPlaybackStart = pendingPlaybackRequestId != nil
        earlyPlaybackFrames.removeAll()
        playbackControlEOS = nil
        if let session = activeSdPlaybackSession, let manager, mode == .liveHub {
            subscriptionTarget = subscriptionTarget.filter { $0.value != .sdPlayback(sessionId: session.sessionId) }
            sendPlaybackStop(for: session, manager: manager)
        } else {
            activeSdPlaybackSession = nil
        }
        resetPlaybackPresentation()
        discardUnclaimedFrames()
    }

    private func resetPlaybackPresentation() {
        stopPlaybackProgressPolling()
        invalidatePlaybackCompletion()
        mockPlayback?.cancel()
        mockPlayback = nil
        activePlaybackRecording = nil
        sdPlaybackState = .idle
        sdPlaybackStartOffsetMs = 0
        sdPlaybackElapsedMs = 0
    }

    private func invalidatePlaybackCompletion() {
        stopPlaybackProgressPolling()
        playbackGeneration &+= 1
        playbackEndGeneration = nil
        completedPlaybackMediaDurationMs = nil
        sdVideoController.flushAndReset()
    }

    private func cancelPlaybackOperations() {
        playbackOp?.cancel()
        playbackOp = nil
        pendingPlaybackRequestId = nil
        sentPlaybackStartRequests.removeAll()
        supersededPlaybackStart = false
        queuedPlaybackStart = nil
        activeSdPlaybackSession = nil
        stoppingPlaybackSessions.removeAll()
        playbackControlEOS = nil
        earlyPlaybackFrames.removeAll()
        resetPlaybackPresentation()
    }

    private func sendPlaybackStop(for session: SdPlaybackSession, manager: HubConnectionManager) {
        guard !stoppingPlaybackSessions.values.contains(where: { $0.sessionId == session.sessionId }) else { return }
        let requestId = "stop-playback-\(UUID())"
        stoppingPlaybackSessions[requestId] = session
        let request = SdPlaybackStopRequest(cameraId: session.cameraId, sessionId: session.sessionId)
        playbackOp = makeStreamOperation(after: playbackOp) { model in
            let session = model.sessionGeneration
            guard model.stoppingPlaybackSessions[requestId] != nil else { return }
            do {
                try await manager.stopSdPlayback(request, requestId: requestId)
            } catch {
                guard model.isCurrentSession(session) else { return }
                _ = model.failPlaybackOperation(requestId: requestId, message: error.localizedDescription, manager: manager)
            }
        }
    }

    private func failPlaybackOperation(requestId: String, message: String, manager: HubConnectionManager) -> Bool {
        if requestId == pendingPlaybackRequestId {
            sentPlaybackStartRequests.remove(requestId)
            pendingPlaybackRequestId = nil
            earlyPlaybackFrames.removeAll()
            discardUnclaimedFrames()
            if supersededPlaybackStart {
                supersededPlaybackStart = false
                sendQueuedPlaybackStart(manager: manager)
            } else {
                invalidatePlaybackCompletion()
                sdPlaybackState = .error(message)
            }
            return true
        }
        if let session = stoppingPlaybackSessions.removeValue(forKey: requestId) {
            // Keep the session available for another stop attempt or connection teardown.
            activeSdPlaybackSession = session
            queuedPlaybackStart = nil
            invalidatePlaybackCompletion()
            sdPlaybackState = .error(message)
            return true
        }
        return false
    }

    private func handlePlaybackStarted(
        _ session: SdPlaybackSession, requestId: String?, subscription: StreamSubscriptionInstance,
        manager: HubConnectionManager
    ) {
        guard let requestId, requestId == pendingPlaybackRequestId else { return }
        sentPlaybackStartRequests.remove(requestId)
        pendingPlaybackRequestId = nil
        let frames = earlyPlaybackFrames[subscription]?.frames ?? []
        earlyPlaybackFrames.removeAll()
        pendingFramesBySubscription[subscription] = nil
        discardUnclaimedFrames()
        if supersededPlaybackStart {
            supersededPlaybackStart = false
            sendPlaybackStop(for: session, manager: manager)
            return
        }
        activeSdPlaybackSession = session
        sdPlaybackState = .playing
        startPlaybackProgressPolling()
        subscriptionTarget[subscription] = .sdPlayback(sessionId: session.sessionId)
        for frame in frames {
            guard subscriptionTarget[subscription] != nil else { break }
            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        }
    }

    private func handlePlaybackStopped(
        cameraId: CameraId, sessionId: String, requestId: String?, manager: HubConnectionManager
    ) {
        if let requestId, let stopped = stoppingPlaybackSessions[requestId],
           stopped.sessionId == sessionId, stopped.cameraId == cameraId {
            stoppingPlaybackSessions[requestId] = nil
            if activeSdPlaybackSession?.sessionId == sessionId { activeSdPlaybackSession = nil }
            sendQueuedPlaybackStart(manager: manager)
            return
        }
        guard let session = activeSdPlaybackSession, session.sessionId == sessionId, session.cameraId == cameraId,
              !stoppingPlaybackSessions.values.contains(where: { $0.sessionId == sessionId }) else { return }
        // Control can overtake the media queue. Its EOS already has a marker on the way.
        guard playbackControlEOS == nil else { return }
        if let subscription = subscriptionTarget.first(where: { $0.value == .sdPlayback(sessionId: sessionId) })?.key {
            subscriptionTarget[subscription] = nil
        }
        let eos = MediaFrame.endOfStream(
            streamId: session.streamId, codec: sdDecoderStats.codec ?? .h264, ptsUs: sdDecoderStats.lastPtsUs ?? 0
        )
        finishPlaybackMedia(eos)
    }

    private func startMockPlayback(_ recording: SdRecording, offset: UInt64) {
        let id = UUID()
        let expectedGeneration = playbackGeneration
        let streamId: UInt32 = 100
        let remainingMs = recording.durationMs - offset
        let maxFrames = (remainingMs / 1_000) * 15 + ((remainingMs % 1_000) * 15 + 999) / 1_000
        let player = MockVideoStreamPlayer(
            cameraId: recording.cameraId, streamId: streamId, fps: 15, codec: .h264, maxFrames: maxFrames
        )
        let task = Task { [weak self] in
            let failure: (any Error)?
            var endFrame: MediaFrame?
            do {
                let packets = try await player.start()
                guard self?.playbackGeneration == expectedGeneration, !Task.isCancelled else { return }
                self?.activeSdPlaybackSession = SdPlaybackSession(
                    sessionId: id.uuidString, cameraId: recording.cameraId, recordingId: recording.recordingId,
                    streamId: streamId, startedAtMs: Self.nowMs()
                )
                self?.sdPlaybackState = .playing
                self?.startPlaybackProgressPolling()
                for await packet in packets {
                    guard let self, self.playbackGeneration == expectedGeneration, !Task.isCancelled else { return }
                    let frame = try MediaFrame.decode(packet)
                    if frame.header.flags.isEndOfStream {
                        endFrame = frame
                    } else {
                        self.renderPlaybackFrame(frame)
                    }
                }
                failure = await player.lastError
            } catch {
                failure = error
            }
            guard let self, self.playbackGeneration == expectedGeneration, !Task.isCancelled else { return }
            self.mockPlayback = nil
            if let failure {
                self.activeSdPlaybackSession = nil
                self.invalidatePlaybackCompletion()
                self.sdPlaybackState = .error(failure.localizedDescription)
            } else {
                let eos = endFrame ?? .endOfStream(streamId: streamId, codec: .h264, ptsUs: 0)
                self.finishPlaybackMedia(eos, durationMs: recording.durationMs)
            }
        }
        mockPlayback = MockStream(id: id, player: player, task: task)
    }

    private func applySdPlaybackElapsed(_ elapsed: UInt64) {
        let duration = activePlaybackRecording?.durationMs ?? UInt64.max
        let remaining = duration >= sdPlaybackStartOffsetMs ? duration - sdPlaybackStartOffsetMs : 0
        let next = sdPlaybackStartOffsetMs + min(elapsed, remaining)
        if sdPlaybackElapsedMs != next { sdPlaybackElapsedMs = next }
    }

    public func refreshSdPlaybackElapsed() {
        guard sdPlaybackState == .playing || sdPlaybackState == .starting,
              let elapsed = sdVideoController.timedPresentationElapsedMs else { return }
        applySdPlaybackElapsed(elapsed)
    }

    private func startPlaybackProgressPolling() {
        let expectedGeneration = playbackGeneration
        let interval = playbackProgressInterval
        let nextTask = Task { [weak self] in
            while !Task.isCancelled {
                // Use Task.sleep directly (not injected test clock `self.sleep`) so deterministic
                // completion-timer tests observing `PlaybackTestClock.pendingDurations` remain isolated.
                try? await Task.sleep(for: interval)
                guard !Task.isCancelled, let self,
                      self.playbackGeneration == expectedGeneration,
                      self.sdPlaybackState == .playing || self.sdPlaybackState == .starting
                else { return }
                self.refreshSdPlaybackElapsed()
            }
        }
        playbackProgressTask.withLock { task in
            task?.cancel()
            task = nextTask
        }
    }

    private func stopPlaybackProgressPolling() {
        playbackProgressTask.withLock { task in
            task?.cancel()
            task = nil
        }
    }

    private func renderPlaybackFrame(_ frame: MediaFrame) {
        sdVideoController.enqueue(frame: frame)
        refreshSdPlaybackElapsed()
    }

    private func finishPlaybackMedia(_ frame: MediaFrame, durationMs: UInt64? = nil) {
        activeSdPlaybackSession = nil
        playbackEndGeneration = playbackGeneration
        completedPlaybackMediaDurationMs = durationMs
        sdVideoController.enqueue(frame: frame)
    }

    private func completeTimedPlaybackIfActive() {
        guard playbackEndGeneration == playbackGeneration,
              sdPlaybackState == .playing || sdPlaybackState == .starting else { return }
        stopPlaybackProgressPolling()
        playbackEndGeneration = nil
        if let completedPlaybackMediaDurationMs {
            sdPlaybackElapsedMs = completedPlaybackMediaDurationMs
        } else if let elapsed = sdVideoController.timedPresentationElapsedMs
            ?? sdVideoController.lastTimedPresentationElapsedMs {
            applySdPlaybackElapsed(elapsed)
        }
        completedPlaybackMediaDurationMs = nil
        sdPlaybackState = .ended
    }

    private func failTimedPlaybackIfActive(_ message: String) {
        guard sdPlaybackState == .playing || sdPlaybackState == .starting else { return }
        stopPlaybackProgressPolling()
        if let elapsed = sdVideoController.timedPresentationElapsedMs
            ?? sdVideoController.lastTimedPresentationElapsedMs {
            applySdPlaybackElapsed(elapsed)
        }
        if let session = activeSdPlaybackSession, let manager, mode == .liveHub {
            subscriptionTarget = subscriptionTarget.filter { $0.value != .sdPlayback(sessionId: session.sessionId) }
            sendPlaybackStop(for: session, manager: manager)
        }
        activeSdPlaybackSession = nil
        mockPlayback?.cancel()
        mockPlayback = nil
        playbackControlEOS = nil
        playbackEndGeneration = nil
        completedPlaybackMediaDurationMs = nil
        sdPlaybackState = .error(message)
    }

    // MARK: Eufy authentication

    public var requiresAuthAttention: Bool {
        switch authState {
        case .captchaRequired, .twoFactorRequired, .failed: true
        case .unconfigured, .connecting, .authenticated: false
        }
    }

    public func refreshAuthStatus() {
        if mode == .mockPreview {
            authUpdatedAtMs = Self.nowMs()
            return
        }
        guard let client = restClient, !isRefreshingAuthStatus, !isSubmittingAuthChallenge else { return }
        isRefreshingAuthStatus = true
        authStatusTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isRefreshingAuthStatus = false
                    self?.authStatusTask = nil
                }
            }
            do {
                let status = try await client.authStatus()
                guard !Task.isCancelled else { return }
                self?.applyAuthState(status.auth, bridgeConnected: status.bridgeConnected, updatedAtMs: status.updatedAtMs)
            } catch {
                guard !Task.isCancelled else { return }
                self?.setAuthFeedback("Could not refresh Eufy authentication status.", isError: true)
            }
        }
    }

    public func simulateMockAuthState(_ state: AuthState) {
        guard mode == .mockPreview else { return }
        authState = state
        switch state {
        case .unconfigured, .connecting: bridgeConnected = false
        default: bridgeConnected = true
        }
        authUpdatedAtMs = Self.nowMs()
        authFeedbackMessage = nil
        authFeedbackIsError = false
    }

    public func submitCaptcha(challengeId: String, answer: String) {
        let answer = answer.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !answer.isEmpty else { return }
        submitAuthChallenge(.captcha(challengeId: challengeId, answer: answer))
    }

    public func submitTwoFactor(challengeId: String, code: String) {
        let code = code.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !code.isEmpty else { return }
        submitAuthChallenge(.twoFactor(challengeId: challengeId, code: code))
    }

    private func submitAuthChallenge(_ submission: AuthChallengeSubmission) {
        guard !isSubmittingAuthChallenge else { return }
        if mode == .mockPreview {
            submitMockAuthChallenge(submission)
            return
        }
        guard let client = restClient else { return }
        authStatusTask?.cancel()
        authStatusTask = nil
        isRefreshingAuthStatus = false
        isSubmittingAuthChallenge = true
        authFeedbackMessage = nil
        authFeedbackIsError = false
        let previousStatusTimestamp = authoritativeAuthTimestamp
        authChallengeTask = Task { [weak self] in
            defer {
                if !Task.isCancelled {
                    self?.isSubmittingAuthChallenge = false
                    self?.authChallengeTask = nil
                }
            }
            do {
                let response = try await client.submitAuthChallenge(submission)
                guard let self, !Task.isCancelled else { return }
                if self.authoritativeAuthTimestamp == previousStatusTimestamp {
                    self.authState = response.auth
                    self.authUpdatedAtMs = Self.nowMs()
                }
                self.setAuthFeedback(
                    response.accepted ? "Challenge accepted." : "Challenge rejected.", isError: !response.accepted
                )
            } catch {
                guard !Task.isCancelled else { return }
                self?.setAuthFeedback("Could not submit the Eufy authentication challenge.", isError: true)
            }
        }
    }

    private func submitMockAuthChallenge(_ submission: AuthChallengeSubmission) {
        let accepted: Bool
        switch (authState, submission) {
        case let (.captchaRequired(challenge), .captcha(id, answer)):
            accepted = id == challenge.challengeId && answer.uppercased() == "W4TCH"
        case let (.twoFactorRequired(challenge), .twoFactor(id, code)):
            accepted = id == challenge.challengeId && code == "123456"
        default:
            accepted = false
        }
        if accepted { simulateMockAuthState(.authenticated(authenticatedAtMs: Self.nowMs())) }
        setAuthFeedback(accepted ? "Challenge accepted." : "Challenge rejected.", isError: !accepted)
    }

    private func applyAuthState(_ state: AuthState, bridgeConnected: Bool, updatedAtMs: UInt64) {
        guard updatedAtMs >= (authoritativeAuthTimestamp ?? 0) else { return }
        authoritativeAuthTimestamp = updatedAtMs
        authState = state
        self.bridgeConnected = bridgeConnected
        authUpdatedAtMs = updatedAtMs
    }

    private func setAuthFeedback(_ message: String, isError: Bool) {
        authFeedbackMessage = message
        authFeedbackIsError = isError
    }

    // MARK: Keychain

    /// Re-evaluates per-hub state after the address changed. Drafts typed for one hub (token, health result,
    /// plaintext opt-in) never carry over to a different hub.
    func refreshStoredTokenState() {
        let account = parsedEndpoint?.keychainAccount
        if account != lastEndpointAccount {
            bearerTokenInput = ""
            healthStatus = nil
            healthTask?.cancel()
            healthTask = nil
            isCheckingHealth = false
            allowInsecureRemoteTransport = false
            lastEndpointAccount = account
        }
        guard let endpoint = parsedEndpoint else {
            hasStoredToken = false
            return
        }
        let token = (try? tokenStore.loadToken(for: endpoint.keychainAccount)) ?? nil
        hasStoredToken = token.map { !$0.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty } ?? false
    }

    /// Clears secrets and transient results typed or fetched in the connection sheet.
    func clearSensitiveDrafts() {
        bearerTokenInput = ""
        allowInsecureRemoteTransport = false
        healthStatus = nil
        healthTask?.cancel()
        healthTask = nil
        isCheckingHealth = false
    }

    /// Copies the stored token into the secure field so it can be reviewed or replaced.
    func loadStoredToken() {
        guard let endpoint = requireEndpoint() else { return }
        do {
            if let token = try tokenStore.loadToken(for: endpoint.keychainAccount) {
                bearerTokenInput = token
                hasStoredToken = true
            } else {
                hasStoredToken = false
                statusBanner = "No token is stored for this hub."
            }
        } catch {
            statusBanner = "Could not read the stored token: \(error.localizedDescription)"
        }
    }

    func saveToken() {
        guard let endpoint = requireEndpoint() else { return }
        do {
            try persistTokenInput(for: endpoint)
            bearerTokenInput = ""
            refreshStoredTokenState()
            statusBanner = hasStoredToken ? "Token saved to the Keychain." : "Enter a token to save."
        } catch {
            statusBanner = "Could not save the token: \(error.localizedDescription)"
        }
    }

    func deleteToken() {
        guard let endpoint = requireEndpoint() else { return }
        do {
            try tokenStore.deleteToken(for: endpoint.keychainAccount)
            bearerTokenInput = ""
            hasStoredToken = false
            statusBanner = "Token removed from the Keychain."
        } catch {
            statusBanner = "Could not delete the token: \(error.localizedDescription)"
        }
    }

    private func requireEndpoint() -> HubEndpoint? {
        do {
            return try HubEndpoint.parse(hubURLInput)
        } catch {
            statusBanner = error.localizedDescription
            return nil
        }
    }

    /// Saves a non-empty typed token for `endpoint`; an empty field leaves the stored token untouched.
    private func persistTokenInput(for endpoint: HubEndpoint) throws {
        let trimmed = bearerTokenInput.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !trimmed.isEmpty else { return }
        try tokenStore.saveToken(trimmed, for: endpoint.keychainAccount)
    }
}
