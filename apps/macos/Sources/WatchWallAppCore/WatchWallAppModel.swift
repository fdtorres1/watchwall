import Foundation
import Observation
import WatchWallClient
import WatchWallProtocol
import WatchWallVideo

/// Drives the whole app: a synthetic mock preview (default) and the live hub connection.
///
/// Bearer tokens only ever travel between the secure text field, the Keychain, and the hub client.
/// This type never logs or displays them.
@MainActor
@Observable
public final class WatchWallAppModel {
    enum Mode: String, CaseIterable, Identifiable {
        case mockPreview
        case liveHub

        var id: String { rawValue }

        var title: String {
            switch self {
            case .mockPreview: "Mock Preview"
            case .liveHub: "Live Hub"
            }
        }
    }

    enum StatusTone {
        case neutral
        case ok
        case warning
        case error
    }

    /// The stream the hub confirmed for the selected camera.
    struct ActiveStream: Equatable {
        let cameraId: CameraId
        let subscription: StreamSubscriptionInstance
        let profile: StreamProfile
        var state: StreamState
        var streamId: UInt32 { subscription.streamId }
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
    private(set) var activeStream: ActiveStream?
    private(set) var mockCodec: MediaCodec = .h264
    private(set) var isMockStreaming = false

    var statusBanner: String?
    private(set) var healthStatus: String?
    private(set) var isCheckingHealth = false
    private(set) var decoderStats = VideoDecoderStats()

    let videoController = VideoLayerController()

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

    @ObservationIgnored private let tokenStore: any TokenStore
    @ObservationIgnored private let settingsStore: HubEndpointSettingsStore
    @ObservationIgnored private let transportFactory: (Bool) -> any WebSocketTransport
    @ObservationIgnored private var manager: HubConnectionManager?
    @ObservationIgnored private var eventTask: Task<Void, Never>?
    @ObservationIgnored private var mediaTask: Task<Void, Never>?
    @ObservationIgnored private var lastLiveSelectionOp: Task<Void, Never>?
    @ObservationIgnored private var ignoredUnsubscribeRequestIds: Set<String> = []
    @ObservationIgnored private var selectionGeneration = 0
    @ObservationIgnored private var sessionGeneration = 0
    @ObservationIgnored private var pendingSubscribeRequestId: String?
    @ObservationIgnored private var pendingFramesBySubscription: [StreamSubscriptionInstance: EarlyFrameBuffer] = [:]
    @ObservationIgnored private var queuedStaleUnsubscribes: Set<StreamSubscriptionInstance> = []
    @ObservationIgnored private(set) var deferredUnsubscribesByCameraId: [CameraId: [StreamSubscriptionInstance]] = [:]
    @ObservationIgnored var makeLiveMediaFrameStream: @MainActor (HubConnectionManager) async -> AsyncStream<ScopedMediaFrame> = { manager in
        await manager.makeScopedMediaFrameStream(maxBufferedFrames: 30, finishOnDisconnect: true)
    }
    @ObservationIgnored private var lastEndpointAccount: String?
    @ObservationIgnored private var mockTask: Task<Void, Never>?
    @ObservationIgnored private var mockPlayer: MockVideoStreamPlayer?
    @ObservationIgnored private var healthTask: Task<Void, Never>?
    @ObservationIgnored private var generation = 0

    public init(
        tokenStore: any TokenStore = KeychainTokenStore(),
        settingsStore: HubEndpointSettingsStore = HubEndpointSettingsStore(),
        transportFactory: @escaping (Bool) -> any WebSocketTransport = {
            URLSessionWebSocketTransport(allowInsecureRemoteTransport: $0)
        }
    ) {
        self.tokenStore = tokenStore
        self.settingsStore = settingsStore
        self.transportFactory = transportFactory
        let initialInput = settingsStore.loadLastEndpoint()?.displayString ?? ""
        self.hubURLInput = initialInput
        self.lastEndpointAccount = (try? HubEndpoint.parse(initialInput))?.keychainAccount
        self.cameras = MockCatalog.cameras
        videoController.onStatsUpdate = { [weak self] stats in
            self?.decoderStats = stats
        }
        refreshStoredTokenState()
    }

    // MARK: Derived state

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

    /// Stream state to show for a camera: the confirmed active stream reflects its latest telemetry state.
    func streamState(for camera: CameraInfo) -> StreamState {
        if mode == .mockPreview, isMockStreaming, camera.id == selectedCameraId { return .live }
        if let activeStream, activeStream.cameraId == camera.id { return activeStream.state }
        return camera.stream.state
    }

    // MARK: Mode & selection

    func setMode(_ newMode: Mode) {
        guard newMode != mode else { return }
        stopEverything()
        mode = newMode
        selectedCameraId = nil
        activeStream = nil
        statusBanner = nil
        videoController.flushAndReset(removingDisplayedImage: true)
        switch newMode {
        case .mockPreview:
            cameras = MockCatalog.cameras
        case .liveHub:
            cameras = []
            connectionState = .disconnected
        }
    }

    func selectCamera(_ cameraId: String?) {
        guard cameraId != selectedCameraId else { return }
        selectionGeneration += 1
        mediaTask?.cancel()
        mediaTask = nil
        pendingFramesBySubscription.removeAll()
        selectedCameraId = cameraId
        let previousStream = activeStream
        activeStream = nil
        pendingSubscribeRequestId = nil
        videoController.flushAndReset(removingDisplayedImage: true)

        switch mode {
        case .mockPreview:
            if let camera = selectedCamera {
                if let codec = camera.stream.videoCodec, codec.isVideo { mockCodec = codec }
                startMockStream(for: camera)
            } else {
                stopMockStream()
            }
        case .liveHub:
            guard let manager else { return }
            var deferredStreamsToRelease: [(CameraId, StreamSubscriptionInstance)] = []
            for deferredCameraId in deferredUnsubscribesByCameraId.keys.filter({ $0 != cameraId }) {
                let subscriptions = deferredUnsubscribesByCameraId.removeValue(forKey: deferredCameraId) ?? []
                deferredStreamsToRelease.append(contentsOf: subscriptions.map { (deferredCameraId, $0) })
            }
            beginLiveSelection(
                cameraId: cameraId,
                previousStream: previousStream,
                deferredStreamsToRelease: deferredStreamsToRelease,
                manager: manager
            )
        }
    }

    /// Sends unsubscribes in selection order and subscribes only if the selection is still current.
    private func beginLiveSelection(
        cameraId: CameraId?,
        previousStream: ActiveStream?,
        deferredStreamsToRelease: [(CameraId, StreamSubscriptionInstance)] = [],
        manager: HubConnectionManager
    ) {
        let currentConnGeneration = generation
        let currentSessionGeneration = sessionGeneration
        let currentSelectionGeneration = selectionGeneration
        let priorOp = lastLiveSelectionOp
        // Registered synchronously, before any suspension, so the hub's `stream_subscribed` reply can only ever be
        // matched against the id of the subscribe this selection sends (never a stale or not-yet-set value).
        let requestId: String? = cameraId.map { _ in "sel-\(currentSelectionGeneration)" }
        pendingSubscribeRequestId = requestId
        lastLiveSelectionOp = Task { [weak self] in
            await priorOp?.value
            guard !Task.isCancelled, self?.generation == currentConnGeneration,
                  self?.sessionGeneration == currentSessionGeneration else { return }
            if let previousStream, let self {
                let unsubId = "unsub-\(currentSelectionGeneration)"
                self.ignoredUnsubscribeRequestIds.insert(unsubId)
                _ = try? await manager.unsubscribeStream(
                    cameraId: previousStream.cameraId,
                    streamId: previousStream.streamId,
                    requestId: unsubId,
                    expectedSubscription: previousStream.subscription
                )
            }
            for (deferredCameraId, deferredSub) in deferredStreamsToRelease {
                guard let self, !Task.isCancelled, self.generation == currentConnGeneration,
                      self.sessionGeneration == currentSessionGeneration else { return }
                let unsubId = "unsub-deferred-\(currentSelectionGeneration)-\(deferredSub.sequence)"
                self.ignoredUnsubscribeRequestIds.insert(unsubId)
                _ = try? await manager.unsubscribeStream(
                    cameraId: deferredCameraId,
                    streamId: deferredSub.streamId,
                    requestId: unsubId,
                    expectedSubscription: deferredSub
                )
            }
            guard !Task.isCancelled, self?.generation == currentConnGeneration,
                  self?.sessionGeneration == currentSessionGeneration,
                  self?.selectionGeneration == currentSelectionGeneration,
                  let cameraId, let requestId, let makeFrames = self?.makeLiveMediaFrameStream else { return }
            let frames = await makeFrames(manager)
            guard let self, !Task.isCancelled, self.generation == currentConnGeneration,
                  self.sessionGeneration == currentSessionGeneration,
                  self.selectionGeneration == currentSelectionGeneration else { return }
            self.mediaTask?.cancel()
            self.mediaTask = Task { [weak self] in
                for await frame in frames {
                    guard let self, self.generation == currentConnGeneration,
                          self.sessionGeneration == currentSessionGeneration,
                          self.selectionGeneration == currentSelectionGeneration else { return }
                    self.renderLiveFrame(frame)
                }
            }
            await self.subscribe(
                to: cameraId,
                requestId: requestId,
                using: manager,
                selectionGeneration: currentSelectionGeneration
            )
        }
    }

    // MARK: Mock preview

    /// Switches to the mock preview and streams the selected (or first) camera.
    func startMockPreview() {
        if mode != .mockPreview { setMode(.mockPreview) }
        guard let camera = selectedCamera ?? cameras.first else { return }
        statusBanner = nil
        if selectedCameraId == camera.id {
            videoController.flushAndReset()
            startMockStream(for: camera)
        } else {
            selectCamera(camera.id)
        }
    }

    func stopMockPreview() {
        stopMockStream()
        videoController.flushAndReset(removingDisplayedImage: true)
    }

    func setMockCodec(_ codec: MediaCodec) {
        guard codec.isVideo, codec != mockCodec else { return }
        mockCodec = codec
        guard mode == .mockPreview, isMockStreaming, let camera = selectedCamera else { return }
        videoController.flushAndReset()
        startMockStream(for: camera)
    }

    private func startMockStream(for camera: CameraInfo) {
        stopMockStream()
        generation += 1
        let currentGeneration = generation

        let player = MockVideoStreamPlayer(
            cameraId: camera.id,
            streamId: camera.stream.streamId ?? 4,
            codec: mockCodec
        )
        mockPlayer = player
        isMockStreaming = true

        mockTask = Task { [weak self] in
            do {
                let packets = try await player.start()
                for await packet in packets {
                    guard let self, self.generation == currentGeneration else { return }
                    // Exercise the real binary wire parser, exactly like the live hub path.
                    do {
                        let frame = try MediaFrame.decode(packet)
                        self.videoController.enqueue(frame: frame)
                    } catch {
                        self.statusBanner = "Skipped a malformed mock frame."
                    }
                }
                // The packet stream ended on its own (the player stopped or failed mid-stream).
                guard let self, self.generation == currentGeneration else { return }
                self.isMockStreaming = false
                self.videoController.flushAndReset(removingDisplayedImage: true)
                if let error = await player.lastError, self.generation == currentGeneration {
                    self.statusBanner = "Mock preview stopped: \(error.localizedDescription)"
                }
            } catch {
                guard let self, self.generation == currentGeneration else { return }
                self.statusBanner = "Mock preview could not start: \(error.localizedDescription)"
                self.isMockStreaming = false
            }
        }
    }

    private func stopMockStream() {
        generation += 1
        mockTask?.cancel()
        mockTask = nil
        if let player = mockPlayer {
            Task { await player.stop() }
        }
        mockPlayer = nil
        isMockStreaming = false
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
        videoController.flushAndReset(removingDisplayedImage: true)

        let manager = HubConnectionManager(
            endpoint: endpoint,
            tokenStore: tokenStore,
            transport: transportFactory(allowInsecureRemoteTransport),
            configuration: HubConnectionConfiguration(allowInsecureRemoteTransport: allowInsecureRemoteTransport)
        )
        self.manager = manager
        connectionState = .connecting
        generation += 1
        let currentGeneration = generation

        eventTask = Task { [weak self] in
            // Keep the control stream across reconnects. Each live selection creates a fresh media stream.
            let events = await manager.makeEventStream(includeMediaFrames: false)
            // A torn-down or superseded startup must never reopen a socket.
            guard let self, !Task.isCancelled, self.generation == currentGeneration else {
                await manager.disconnect()
                return
            }
            await manager.connect()
            for await event in events {
                guard self.generation == currentGeneration else { return }
                self.handle(event, manager: manager)
            }
        }
        return true
    }

    func disconnect() {
        stopLiveConnection()
        connectionState = .disconnected
        activeStream = nil
        videoController.flushAndReset(removingDisplayedImage: true)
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
        let client = HubRESTClient(
            endpoint: endpoint,
            tokenStore: store,
            allowInsecureRemoteTransport: allowInsecureRemoteTransport
        )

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
                // A lost or restarting socket carries no subscriptions: never keep stale video or a stale stream.
                resetLiveSelectionState()
                videoController.flushAndReset(removingDisplayedImage: true)
            case let .failed(message):
                statusBanner = message
                resetLiveSelectionState()
                videoController.flushAndReset(removingDisplayedImage: true)
            }
        case let .serverEnvelope(envelope, subscription):
            handle(envelope.message, requestId: envelope.requestId, subscription: subscription, manager: manager)
        case let .mediaFrame(frame, subscription):
            // Media normally arrives on the dedicated bounded stream; apply the same gate if it shows up here.
            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: frame))
        case let .streamEnded(_, subscription):
            removePendingUnsubscribe(subscription)
            pendingFramesBySubscription.removeValue(forKey: subscription)
            if activeStream?.subscription == subscription {
                activeStream = nil
                videoController.flushAndReset(removingDisplayedImage: true)
            }
        case let .nonFatalWarning(message):
            statusBanner = message
        }
    }

    /// Renders `frame` only if it belongs to the stream the hub confirmed for the selected camera.
    /// While awaiting `stream_subscribed` for a selected camera, briefly buffers early frames per subscription
    /// so an immediate keyframe arriving across the media stream is not dropped.
    func renderLiveFrame(_ scoped: ScopedMediaFrame) {
        let frame = scoped.frame
        let subscription = scoped.subscription
        if let activeStream {
            guard subscription == activeStream.subscription else { return }
            videoController.enqueue(frame: frame)
            if frame.header.flags.isEndOfStream {
                self.activeStream = nil
            }
            return
        }
        guard selectedCameraId != nil else { return }
        let streamId = subscription.streamId
        if pendingFramesBySubscription[subscription] == nil, pendingFramesBySubscription.count >= 4,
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
        case let .hello(_, _, helloCameras, _):
            cameras = helloCameras
            resetLiveSelectionState()
            ignoredUnsubscribeRequestIds.removeAll()
            videoController.flushAndReset(removingDisplayedImage: true)
            if let selectedCameraId, helloCameras.contains(where: { $0.id == selectedCameraId }) {
                // A fresh socket has no subscriptions, so there is no previous stream to release.
                beginLiveSelection(cameraId: selectedCameraId, previousStream: nil, manager: manager)
            } else {
                selectedCameraId = nil
            }
        case let .cameraUpdated(camera):
            if let index = cameras.firstIndex(where: { $0.id == camera.id }) {
                cameras[index] = camera
            } else {
                cameras.append(camera)
            }
            updateActiveStreamState(camera.stream.state, cameraId: camera.id, streamId: camera.stream.streamId)
        case let .streamTelemetryUpdated(cameraId, telemetry):
            if let index = cameras.firstIndex(where: { $0.id == cameraId }) {
                let existing = cameras[index]
                cameras[index] = CameraInfo(
                    id: existing.id,
                    name: existing.name,
                    model: existing.model,
                    powerMode: existing.powerMode,
                    capabilities: existing.capabilities,
                    preferredProfile: existing.preferredProfile,
                    stream: telemetry,
                    batterySolar: existing.batterySolar,
                    lastSnapshotAtMs: existing.lastSnapshotAtMs,
                    idleSleepTimeoutSecs: existing.idleSleepTimeoutSecs,
                    enabled: existing.enabled
                )
            }
            updateActiveStreamState(telemetry.state, cameraId: cameraId, streamId: telemetry.streamId)
        case let .streamSubscribed(cameraId, streamId, profile, state):
            guard cameraId == selectedCameraId,
                  let expectedId = pendingSubscribeRequestId,
                  requestId == expectedId else {
                guard let subscription else { return }
                pendingFramesBySubscription.removeValue(forKey: subscription)
                if cameraId == selectedCameraId, pendingSubscribeRequestId != nil {
                    // The replacement may reuse this stream ID. Keep the instance until it confirms or we leave.
                    deferUnsubscribe(subscription, for: cameraId)
                    return
                }
                if cameraId == selectedCameraId, activeStream?.cameraId == cameraId, activeStream?.streamId == streamId {
                    return
                }
                guard activeStream?.subscription != subscription,
                      queuedStaleUnsubscribes.insert(subscription).inserted else { return }

                let priorOp = lastLiveSelectionOp
                let currentConnGeneration = generation
                let currentSessionGeneration = sessionGeneration
                lastLiveSelectionOp = Task { [weak self] in
                    await priorOp?.value
                    guard let self, !Task.isCancelled, self.generation == currentConnGeneration,
                          self.sessionGeneration == currentSessionGeneration,
                          self.queuedStaleUnsubscribes.remove(subscription) != nil else { return }
                    if cameraId == self.selectedCameraId, self.pendingSubscribeRequestId != nil {
                        self.deferUnsubscribe(subscription, for: cameraId)
                        return
                    }
                    if cameraId == self.selectedCameraId, self.activeStream?.cameraId == cameraId,
                       self.activeStream?.streamId == streamId {
                        return
                    }
                    guard self.activeStream?.subscription != subscription else { return }
                    let unsubId = "unsub-stale-\(subscription.sequence)"
                    self.ignoredUnsubscribeRequestIds.insert(unsubId)
                    _ = try? await manager.unsubscribeStream(
                        cameraId: cameraId,
                        streamId: streamId,
                        requestId: unsubId,
                        expectedSubscription: subscription
                    )
                }
                return
            }
            guard let subscription else { return }
            pendingSubscribeRequestId = nil
            activeStream = ActiveStream(cameraId: cameraId, subscription: subscription, profile: profile, state: state)
            releaseDeferredSubscriptions(cameraId: cameraId, supersededStreamId: streamId, manager: manager)
            statusBanner = nil
            let early = pendingFramesBySubscription.removeValue(forKey: subscription)
            pendingFramesBySubscription.removeAll()
            if let early {
                for paramSet in early.framesParamSets {
                    renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: paramSet))
                }
                for earlyFrame in early.frames {
                    guard activeStream?.subscription == subscription else { break }
                    renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: earlyFrame))
                }
                if activeStream?.subscription == subscription {
                    if early.annexBCache != early.coveredAnnexBCache,
                       let codec = early.annexBCache.codec,
                       let recovery = early.annexBCache.makeRecoveryFrame(streamId: streamId, codec: codec) {
                        renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: recovery))
                    } else if early.latestStandaloneParamSets != early.coveredParamSets {
                        for paramSet in early.latestStandaloneParamSets where !early.frames.contains(paramSet) {
                            renderLiveFrame(ScopedMediaFrame(subscription: subscription, frame: paramSet))
                        }
                    }
                    if early.overflowed {
                        videoController.requestKeyframeRecovery()
                    }
                }
            }
        case let .streamUnsubscribed(cameraId, _):
            let wasIgnored = requestId.map { ignoredUnsubscribeRequestIds.remove($0) != nil } ?? false
            guard let subscription else { return }
            removePendingUnsubscribe(subscription, cameraId: cameraId)
            pendingFramesBySubscription.removeValue(forKey: subscription)
            if !wasIgnored, activeStream?.subscription == subscription, activeStream?.cameraId == cameraId {
                activeStream = nil
                videoController.flushAndReset(removingDisplayedImage: true)
            }
        case let .error(error):
            failPendingSubscribe(requestId: requestId, manager: manager)
            statusBanner = error.message
        default:
            break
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

    private func updateActiveStreamState(_ state: StreamState, cameraId: CameraId, streamId: UInt32?) {
        guard var active = activeStream, active.cameraId == cameraId,
              streamId == nil || streamId == active.streamId else { return }
        active.state = state
        activeStream = active
    }

    private func releaseDeferredSubscriptions(
        cameraId: CameraId,
        supersededStreamId: UInt32? = nil,
        manager: HubConnectionManager
    ) {
        guard let deferred = deferredUnsubscribesByCameraId.removeValue(forKey: cameraId) else { return }
        let subscriptions = deferred.filter { $0.streamId != supersededStreamId }
        guard !subscriptions.isEmpty else { return }

        let priorOp = lastLiveSelectionOp
        let currentConnGeneration = generation
        let currentSessionGeneration = sessionGeneration
        lastLiveSelectionOp = Task { [weak self] in
            await priorOp?.value
            for subscription in subscriptions {
                guard let self, !Task.isCancelled, self.generation == currentConnGeneration,
                      self.sessionGeneration == currentSessionGeneration else { return }
                guard self.activeStream?.subscription != subscription else { continue }
                let unsubId = "unsub-deferred-\(subscription.sequence)"
                self.ignoredUnsubscribeRequestIds.insert(unsubId)
                _ = try? await manager.unsubscribeStream(
                    cameraId: cameraId,
                    streamId: subscription.streamId,
                    requestId: unsubId,
                    expectedSubscription: subscription
                )
            }
        }
    }

    private func failPendingSubscribe(requestId: String?, manager: HubConnectionManager) {
        guard let requestId, pendingSubscribeRequestId == requestId else { return }
        pendingSubscribeRequestId = nil
        if let selectedCameraId {
            releaseDeferredSubscriptions(cameraId: selectedCameraId, manager: manager)
        }
    }

    private func subscribe(
        to cameraId: CameraId,
        requestId: String,
        using manager: HubConnectionManager,
        selectionGeneration expected: Int
    ) async {
        do {
            // `requestId` is already registered in `pendingSubscribeRequestId`; the hub echoes it on its reply.
            try await manager.subscribeStream(cameraId: cameraId, requestId: requestId)
        } catch {
            guard selectionGeneration == expected else { return }
            failPendingSubscribe(requestId: requestId, manager: manager)
            statusBanner = "Could not start the stream: \(error.localizedDescription)"
        }
    }

    /// Drops the confirmed stream and invalidates pending work for the current socket.
    private func resetLiveSelectionState() {
        sessionGeneration += 1
        selectionGeneration += 1
        mediaTask?.cancel()
        mediaTask = nil
        lastLiveSelectionOp?.cancel()
        lastLiveSelectionOp = nil
        pendingSubscribeRequestId = nil
        pendingFramesBySubscription.removeAll()
        queuedStaleUnsubscribes.removeAll()
        deferredUnsubscribesByCameraId.removeAll()
        activeStream = nil
    }

    private func stopLiveConnection() {
        generation += 1
        eventTask?.cancel()
        eventTask = nil
        resetLiveSelectionState()
        ignoredUnsubscribeRequestIds.removeAll()
        if let manager {
            Task { await manager.disconnect() }
        }
        manager = nil
    }

    private func stopEverything() {
        stopMockStream()
        stopLiveConnection()
        healthTask?.cancel()
        healthTask = nil
        isCheckingHealth = false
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
