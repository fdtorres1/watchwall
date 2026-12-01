import Foundation
import os
import WatchWallProtocol

// MARK: - Transport seam

/// One live WebSocket. Abstracted so tests can drive the connection manager without a network.
public protocol WebSocketSessionTask: Sendable {
    func resume()
    func send(_ message: URLSessionWebSocketTask.Message) async throws
    func receive() async throws -> URLSessionWebSocketTask.Message
    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?)
    /// HTTP status of the upgrade response, once known (used to detect rejected bearer tokens).
    var upgradeStatusCode: Int? { get }
    /// `true` once the upgrade was redirected somewhere the transport policy forbids (plaintext downgrade, remote
    /// plaintext without opt-in, or an unparsable target). The connection must then fail without reconnecting.
    var didBlockInsecureRedirect: Bool { get }
}

extension WebSocketSessionTask {
    public var upgradeStatusCode: Int? { nil }
    public var didBlockInsecureRedirect: Bool { false }
}

public protocol WebSocketTransport: Sendable {
    func makeTask(for request: URLRequest) -> any WebSocketSessionTask
}

/// `URLSessionWebSocketTask`-backed transport.
public struct URLSessionWebSocketTransport: WebSocketTransport {
    private let session: URLSession
    /// Whether an upgrade redirect to a remote plaintext hub is tolerated. Off by default.
    public let allowInsecureRemoteTransport: Bool

    public init(
        configuration: URLSessionConfiguration = HubRESTClient.makeDefaultConfiguration(),
        allowInsecureRemoteTransport: Bool = false
    ) {
        self.session = URLSession(configuration: configuration)
        self.allowInsecureRemoteTransport = allowInsecureRemoteTransport
    }

    public init(session: URLSession, allowInsecureRemoteTransport: Bool = false) {
        self.session = session
        self.allowInsecureRemoteTransport = allowInsecureRemoteTransport
    }

    public func makeTask(for request: URLRequest) -> any WebSocketSessionTask {
        let task = session.webSocketTask(with: request)
        // The default (1 MiB) would reject large keyframes; allow the protocol maximum plus header.
        task.maximumMessageSize = Int(WatchWallBinaryProtocol.maxPayloadBytes) + WatchWallBinaryProtocol.headerLength + 1024
        // `URLSessionTask.delegate` is weak, so the wrapper below owns the delegate for the task's lifetime.
        let redirectDelegate = HubRedirectPolicyDelegate(
            allowInsecureRemoteTransport: allowInsecureRemoteTransport,
            originalURL: request.url?.deletingLastPathComponent()
        )
        task.delegate = redirectDelegate
        return URLSessionWebSocketSessionTask(task: task, redirectDelegate: redirectDelegate)
    }
}

final class URLSessionWebSocketSessionTask: WebSocketSessionTask {
    private let task: URLSessionWebSocketTask
    private let redirectDelegate: HubRedirectPolicyDelegate

    init(task: URLSessionWebSocketTask, redirectDelegate: HubRedirectPolicyDelegate) {
        self.task = task
        self.redirectDelegate = redirectDelegate
    }

    func resume() { task.resume() }

    func send(_ message: URLSessionWebSocketTask.Message) async throws {
        try await task.send(message)
    }

    func receive() async throws -> URLSessionWebSocketTask.Message {
        try await task.receive()
    }

    func cancel(closeCode: URLSessionWebSocketTask.CloseCode, reason: Data?) {
        task.cancel(with: closeCode, reason: reason)
    }

    var upgradeStatusCode: Int? {
        (task.response as? HTTPURLResponse)?.statusCode
    }

    var didBlockInsecureRedirect: Bool { redirectDelegate.didBlockInsecureRedirect }
}

// MARK: - Public model

public enum ConnectionState: Sendable, Equatable {
    case disconnected
    case connecting
    case connected(hubVersion: String, auth: AuthState)
    case reconnecting(attempt: Int, lastError: String?)
    case failed(String)
}

/// Identifies one server-confirmed stream lifecycle on a ``HubConnectionManager``, distinguishing
/// consecutive subscriptions that reuse the same numeric `stream_id`.
public struct StreamSubscriptionInstance: Sendable, Hashable {
    public let streamId: UInt32
    public let sequence: UInt64

    public init(streamId: UInt32, sequence: UInt64) {
        self.streamId = streamId
        self.sequence = sequence
    }
}

/// One decoded media frame paired with the ``StreamSubscriptionInstance`` that produced it.
public struct ScopedMediaFrame: Sendable, Equatable {
    public let subscription: StreamSubscriptionInstance
    public let frame: MediaFrame

    public init(subscription: StreamSubscriptionInstance, frame: MediaFrame) {
        self.subscription = subscription
        self.frame = frame
    }
}

public enum HubEvent: Sendable {
    case stateChanged(ConnectionState)
    case serverEnvelope(WsServerEnvelope, subscription: StreamSubscriptionInstance? = nil)
    case mediaFrame(MediaFrame, subscription: StreamSubscriptionInstance)
    /// A subscribed stream delivered its `END_OF_STREAM` frame and was removed from the active set.
    ///
    /// Emitted on the reliable control stream so consumers can observe the transition after the media queue is purged.
    case streamEnded(streamId: UInt32, subscription: StreamSubscriptionInstance)
    /// A recoverable problem (malformed frame, undecodable server message). The socket stays open.
    case nonFatalWarning(String)
}

public struct HubConnectionMetrics: Sendable, Equatable {
    public var receivedServerMessages = 0
    public var undecodableServerMessages = 0
    /// Binary messages that decoded to a valid ``MediaFrame`` (delivered or dropped).
    public var receivedMediaFrames = 0
    public var deliveredMediaFrames = 0
    /// Valid frames discarded because their `stream_id` is not currently subscribed.
    public var droppedUnsubscribedFrames = 0
    /// Frames withheld from a media stream subscriber because its queue was full, or because they were
    /// deltas that cannot decode after earlier frames were lost.
    public var droppedBackpressureFrames = 0
    /// Binary messages that failed ``MediaFrame/decode(_:)``.
    public var malformedFrames = 0
    public var sentMessages = 0
    public var pingsSent = 0
    public var reconnectAttempts = 0

    public init() {}
}

public struct HubConnectionConfiguration: Sendable, Equatable {
    /// Interval between application-level `ping` messages. `.zero` disables keepalive.
    public var keepaliveInterval: Duration
    public var autoReconnect: Bool
    public var initialBackoff: Duration
    public var maxBackoff: Duration
    public var backoffMultiplier: Double
    /// `nil` retries forever.
    public var maxReconnectAttempts: Int?
    /// How long the hub may take to send `hello` after the socket opens before the attempt is treated as a
    /// lost connection. `.zero` disables the deadline.
    public var handshakeTimeout: Duration
    /// Opt in to plaintext `ws://` for a non-loopback hub (private VPN/LAN). Off by default: the upgrade
    /// request, including the bearer token, is never sent to a remote `http://` hub unless this is `true`.
    public var allowInsecureRemoteTransport: Bool

    public init(
        keepaliveInterval: Duration = .seconds(25),
        autoReconnect: Bool = true,
        initialBackoff: Duration = .seconds(1),
        maxBackoff: Duration = .seconds(30),
        backoffMultiplier: Double = 2,
        maxReconnectAttempts: Int? = nil,
        handshakeTimeout: Duration = .seconds(10),
        allowInsecureRemoteTransport: Bool = false
    ) {
        self.keepaliveInterval = keepaliveInterval
        self.autoReconnect = autoReconnect
        self.initialBackoff = initialBackoff
        self.maxBackoff = maxBackoff
        self.backoffMultiplier = backoffMultiplier
        self.maxReconnectAttempts = maxReconnectAttempts
        self.handshakeTimeout = handshakeTimeout
        self.allowInsecureRemoteTransport = allowInsecureRemoteTransport
    }

    /// Exponential backoff: `initial * multiplier^(attempt - 1)`, capped at `maxBackoff`. Attempts start at 1.
    public func backoffDelay(forAttempt attempt: Int) -> Duration {
        func seconds(_ duration: Duration) -> Double {
            Double(duration.components.seconds) + Double(duration.components.attoseconds) / 1e18
        }
        let exponent = Double(max(attempt, 1) - 1)
        let raw = seconds(initialBackoff) * pow(max(backoffMultiplier, 1), exponent)
        let capped = min(raw, seconds(maxBackoff))
        return .seconds(max(capped, 0))
    }
}

public enum HubConnectionError: Error, Sendable, Equatable {
    case notConnected
    case encodingFailed
}

// MARK: - Media queue

private final class MediaFrameQueue: Sendable {
    private struct Entry: Sendable {
        var prefix: [ScopedMediaFrame]
        let frame: ScopedMediaFrame

        var byteCount: Int { prefix.reduce(Self.byteCount(of: frame)) { $0 + Self.byteCount(of: $1) } }

        static func byteCount(of frame: ScopedMediaFrame) -> Int {
            WatchWallBinaryProtocol.headerLength + frame.frame.payload.count
        }
    }

    private struct State: Sendable {
        var entries: [Entry] = []
        var bufferedBytes = 0
        var overflowedStreams: Set<StreamSubscriptionInstance> = []
        var finished = false
        var waiter: CheckedContinuation<ScopedMediaFrame?, Never>?
        var onTermination: (@Sendable () -> Void)?

        mutating func popFirst() -> ScopedMediaFrame? {
            guard !entries.isEmpty else { return nil }
            let frame = entries[0].prefix.isEmpty ? entries.removeFirst().frame : entries[0].prefix.removeFirst()
            bufferedBytes -= Entry.byteCount(of: frame)
            return frame
        }

        mutating func purgeAll() {
            entries.removeAll()
            bufferedBytes = 0
            overflowedStreams.removeAll()
        }
    }

    private let capacity: Int
    private let maxBufferedBytes: Int
    private let lock: OSAllocatedUnfairLock<State>

    init(
        maxBufferedFrames: Int,
        maxBufferedBytes: Int,
        onTermination: @escaping @Sendable () -> Void
    ) {
        capacity = max(maxBufferedFrames, 1)
        self.maxBufferedBytes = max(maxBufferedBytes, 0)
        lock = OSAllocatedUnfairLock(initialState: State(onTermination: onTermination))
    }

    deinit { finish(discardBuffered: true) }

    var hasWaitingReader: Bool { lock.withLock { $0.waiter != nil } }

    func enqueue(_ scoped: ScopedMediaFrame, standaloneParamSets: [ScopedMediaFrame]) -> Int {
        let subscription = scoped.subscription
        let flags = scoped.frame.header.flags
        let (dropped, waiter, readyFrame) = lock.withLock { state
            -> (Int, CheckedContinuation<ScopedMediaFrame?, Never>?, ScopedMediaFrame?) in
            guard !state.finished else { return (0, nil, nil) }

            let recovering = state.overflowedStreams.contains(subscription)
            if recovering, !flags.isKeyframe, !flags.isEndOfStream { return (1, nil, nil) }
            // Playback EOS is a terminal marker that follows every accepted frame even when the queue is full.
            guard flags.isEndOfStream || state.entries.count < capacity else {
                state.overflowedStreams.insert(subscription)
                return (1, nil, nil)
            }

            var entry = Entry(prefix: [], frame: scoped)
            if recovering, !flags.isEndOfStream {
                let prefix = standaloneParamSets.map(Self.markingDiscontinuity)
                entry = Entry(prefix: prefix, frame: Self.markingDiscontinuity(scoped))
            }
            let entryBytes = entry.byteCount
            guard flags.isEndOfStream || state.entries.isEmpty || entryBytes <= maxBufferedBytes - state.bufferedBytes else {
                state.overflowedStreams.insert(subscription)
                return (1, nil, nil)
            }
            state.overflowedStreams.remove(subscription)

            guard let waiter = state.waiter else {
                state.entries.append(entry)
                state.bufferedBytes += entryBytes
                return (0, nil, nil)
            }
            state.waiter = nil
            guard !entry.prefix.isEmpty else { return (0, waiter, entry.frame) }

            // Keep the rest of the recovery in one slot while waking an already waiting consumer.
            let first = entry.prefix.removeFirst()
            state.entries.insert(entry, at: 0)
            state.bufferedBytes += entryBytes - Entry.byteCount(of: first)
            return (0, waiter, first)
        }
        waiter?.resume(returning: readyFrame)
        return dropped
    }

    func purge(subscription: StreamSubscriptionInstance) {
        lock.withLock { state in
            state.entries.removeAll { $0.frame.subscription == subscription }
            state.bufferedBytes = state.entries.reduce(0) { $0 + $1.byteCount }
            state.overflowedStreams.remove(subscription)
        }
    }

    func purgeAll() {
        lock.withLock { $0.purgeAll() }
    }

    func finish(discardBuffered: Bool) {
        let (waiter, onTermination) = lock.withLock { state in
            state.finished = true
            if discardBuffered { state.purgeAll() }
            let pending = (state.waiter, state.onTermination)
            state.waiter = nil
            state.onTermination = nil
            return pending
        }
        waiter?.resume(returning: nil)
        onTermination?()
    }

    func next() async -> ScopedMediaFrame? {
        await withTaskCancellationHandler {
            if Task.isCancelled {
                finish(discardBuffered: true)
                return nil
            }

            let (frame, finished) = lock.withLock { state in (state.popFirst(), state.finished) }
            if frame != nil || finished { return frame }

            return await withCheckedContinuation { continuation in
                let (frame, resumeNow) = lock.withLock { state -> (ScopedMediaFrame?, Bool) in
                    if Task.isCancelled { return (nil, true) }
                    if let frame = state.popFirst() { return (frame, true) }
                    if state.finished { return (nil, true) }
                    precondition(state.waiter == nil, "Concurrent iteration of a media stream is unsupported")
                    state.waiter = continuation
                    return (nil, false)
                }
                if resumeNow { continuation.resume(returning: frame) }
            }
        } onCancel: {
            finish(discardBuffered: true)
        }
    }

    private static func markingDiscontinuity(_ scoped: ScopedMediaFrame) -> ScopedMediaFrame {
        let frame = scoped.frame
        guard !frame.header.flags.isDiscontinuity,
              let rebuilt = try? MediaFrame(
                  streamId: frame.header.streamId,
                  codec: frame.header.codec,
                  flags: frame.header.flags.union(.discontinuity),
                  ptsUs: frame.header.ptsUs,
                  payload: frame.payload
              ) else { return scoped }
        return ScopedMediaFrame(subscription: scoped.subscription, frame: rebuilt)
    }
}

// MARK: - Manager

/// Owns the single multiplexed `/ws` connection: handshake, keepalive, reconnect, stream-subscription tracking,
/// and routing of JSON envelopes and binary media frames to subscribers of ``makeEventStream(includeMediaFrames:bufferingPolicy:)``
/// and ``makeScopedMediaFrameStream(maxBufferedFrames:finishOnDisconnect:)``.
public actor HubConnectionManager {
    private struct ActiveSubscription {
        let instance: StreamSubscriptionInstance
        let cameraId: CameraId
        let isPlayback: Bool
    }

    private var endpoint: HubEndpoint
    private let tokenStore: any TokenStore
    private let transport: any WebSocketTransport
    private let configuration: HubConnectionConfiguration
    private let restSession: URLSession?

    private var state: ConnectionState = .disconnected
    private var nextSubscriptionSequence: UInt64 = 0
    private var activeSubscriptionsByStreamId: [UInt32: ActiveSubscription] = [:]
    private var activeSdPlaybackBySessionId: [String: (cameraId: CameraId, subscription: StreamSubscriptionInstance)] = [:]
    private var eagerlyUnsubscribedByRequestId: [String: StreamSubscriptionInstance?] = [:]
    private var counters = HubConnectionMetrics()
    private var subscribers: [UUID: EventSubscriber] = [:]
    private var mediaSubscribers: [UUID: MediaSubscriber] = [:]
    private var annexBParamSetCacheByStreamId: [UInt32: AnnexBParameterSetCache] = [:]
    /// Latest opaque parameter-set group per stream, replayed ahead of a recovery keyframe.
    private var standaloneParamSetsByStreamId: [UInt32: [MediaFrame]] = [:]
    private var lastFrameWasPictureByStreamId: [UInt32: Bool] = [:]

    private var socket: (any WebSocketSessionTask)?
    private var generation = 0
    private var wantsConnection = false
    private var reconnectAttempt = 0
    private var receiveTask: Task<Void, Never>?
    private var pingTask: Task<Void, Never>?
    private var reconnectTask: Task<Void, Never>?
    private var handshakeTask: Task<Void, Never>?
    /// `true` once a valid `hello` arrived on the current socket. Gates sends, media, and other server messages.
    private var handshakeCompleted = false
    private var requestCounter = 0

    private struct EventSubscriber {
        let continuation: AsyncStream<HubEvent>.Continuation
        let includeMediaFrames: Bool
    }

    private struct MediaSubscriber {
        // The stream owns its queue so releasing an unconsumed stream also unregisters the subscriber.
        weak var queue: MediaFrameQueue?
        /// When `true`, the stream is finished (and this subscriber removed) as soon as the connection is torn down.
        let finishOnDisconnect: Bool
    }

    /// Reads only `protocol_version`, so a future-version envelope is rejected even if its `message` is a shape
    /// ``WsServerMessage`` cannot decode.
    private struct EnvelopeVersionProbe: Decodable {
        let protocolVersion: UInt32

        private enum CodingKeys: String, CodingKey {
            case protocolVersion = "protocol_version"
        }

        init(from decoder: Decoder) throws {
            let container = try decoder.container(keyedBy: CodingKeys.self)
            if container.contains(.protocolVersion) {
                protocolVersion = try container.decode(UInt32.self, forKey: .protocolVersion)
            } else {
                protocolVersion = WatchWallProtocol.version
            }
        }
    }

    private static let insecureTransportMessage =
        "Plaintext HTTP/WS is disabled for remote hubs. Use https:// or explicitly allow plaintext for a private VPN/Tailscale link."

    public init(
        endpoint: HubEndpoint = .localhostDefault,
        tokenStore: any TokenStore = KeychainTokenStore(),
        transport: (any WebSocketTransport)? = nil,
        configuration: HubConnectionConfiguration = HubConnectionConfiguration(),
        restSession: URLSession? = nil
    ) {
        self.endpoint = endpoint
        self.tokenStore = tokenStore
        self.transport = transport ?? URLSessionWebSocketTransport(
            allowInsecureRemoteTransport: configuration.allowInsecureRemoteTransport
        )
        self.configuration = configuration
        self.restSession = restSession
    }

    // MARK: Configuration & token management

    /// Selects the hub to talk to. If the endpoint changes while a connection is active it is torn down
    /// (call ``connect()`` again). `bearerToken`: `nil` leaves the stored token untouched, an empty string
    /// deletes it, anything else is saved to the ``TokenStore`` for the endpoint.
    public func configure(endpoint newEndpoint: HubEndpoint, bearerToken: String? = nil) throws {
        if newEndpoint != endpoint, wantsConnection || socket != nil || reconnectTask != nil {
            tearDown(closeCode: .goingAway)
            wantsConnection = false
            reconnectAttempt = 0
            setState(.disconnected)
        }
        endpoint = newEndpoint
        if let bearerToken {
            let trimmed = bearerToken.trimmingCharacters(in: .whitespacesAndNewlines)
            if trimmed.isEmpty {
                try tokenStore.deleteToken(for: newEndpoint.keychainAccount)
            } else {
                try tokenStore.saveToken(trimmed, for: newEndpoint.keychainAccount)
            }
        }
    }

    public func currentEndpoint() -> HubEndpoint { endpoint }

    public func loadStoredToken(for target: HubEndpoint? = nil) throws -> String? {
        try tokenStore.loadToken(for: (target ?? endpoint).keychainAccount)
    }

    public func saveToken(_ token: String, for target: HubEndpoint? = nil) throws {
        try tokenStore.saveToken(token, for: (target ?? endpoint).keychainAccount)
    }

    public func deleteToken(for target: HubEndpoint? = nil) throws {
        try tokenStore.deleteToken(for: (target ?? endpoint).keychainAccount)
    }

    public func restClient() -> HubRESTClient {
        HubRESTClient(
            endpoint: endpoint,
            tokenStore: tokenStore,
            session: restSession,
            allowInsecureRemoteTransport: configuration.allowInsecureRemoteTransport
        )
    }

    // MARK: Observation

    public func connectionState() -> ConnectionState { state }
    public func metrics() -> HubConnectionMetrics { counters }
    public func activeStreamIds() -> Set<UInt32> { Set(activeSubscriptionsByStreamId.keys) }

    // Lets tests synchronize with a suspended media reader before delivering a frame.
    var hasWaitingMediaReader: Bool {
        mediaSubscribers.values.contains { $0.queue?.hasWaitingReader == true }
    }

    /// A new independent stream of events. It first yields the current ``ConnectionState``.
    ///
    /// By default media frames flow through the same stream, so consumers must drain it promptly. Pass
    /// `includeMediaFrames: false` and read video from ``makeScopedMediaFrameStream(maxBufferedFrames:finishOnDisconnect:)``; the
    /// control stream then stays small and can safely stay `.unbounded` so state changes and server envelopes are
    /// never dropped. Use a bounded `bufferingPolicy` only if dropping control messages under load is acceptable.
    public func makeEventStream(
        includeMediaFrames: Bool = true,
        bufferingPolicy: AsyncStream<HubEvent>.Continuation.BufferingPolicy = .unbounded
    ) -> AsyncStream<HubEvent> {
        let (stream, continuation) = AsyncStream.makeStream(of: HubEvent.self, bufferingPolicy: bufferingPolicy)
        let id = UUID()
        subscribers[id] = EventSubscriber(continuation: continuation, includeMediaFrames: includeMediaFrames)
        continuation.onTermination = { [weak self] _ in
            Task { await self?.removeSubscriber(id) }
        }
        continuation.yield(.stateChanged(state))
        return stream
    }

    /// A new independent stream of decoded media frames for currently subscribed streams.
    ///
    /// Buffers up to `maxBufferedFrames` entries and 32 MiB, with room for at least one entry.
    /// A recovery keyframe and its standalone parameter sets occupy one entry and are delivered as separate frames.
    ///
    /// When the queue is full the *new* frame is dropped (the queue keeps its oldest, still-decodable frames), and
    /// that stream is marked overflowed: delta frames are then discarded until the next keyframe. The keyframe is
    /// preceded by the stream's latest standalone parameter sets when needed. Each recovery frame carries
    /// ``FrameFlags/discontinuity`` so the consumer flushes and resynchronizes. Drops are counted in
    /// ``HubConnectionMetrics/droppedBackpressureFrames``.
    /// Live end-of-stream markers purge the subscription's buffered frames. Playback end-of-stream markers
    /// follow the buffered frames, even when the queue is full. Both are reported on the control stream.
    ///
    /// Socket teardown discards buffered frames. Set `finishOnDisconnect` to also finish the stream on teardown.
    public func makeMediaFrameStream(
        maxBufferedFrames: Int = 60,
        finishOnDisconnect: Bool = false
    ) -> AsyncStream<MediaFrame> {
        let queue = makeMediaFrameQueue(maxBufferedFrames: maxBufferedFrames, finishOnDisconnect: finishOnDisconnect)
        // A consumer already cancelled when it calls next() can skip the unfolding closure.
        return AsyncStream(unfolding: { await queue.next()?.frame }, onCancel: { queue.finish(discardBuffered: true) })
    }

    /// Like ``makeMediaFrameStream(maxBufferedFrames:finishOnDisconnect:)``, with the subscription instance attached
    /// to every frame so consumers can match it with control events delivered on another stream.
    public func makeScopedMediaFrameStream(
        maxBufferedFrames: Int = 60,
        finishOnDisconnect: Bool = false
    ) -> AsyncStream<ScopedMediaFrame> {
        let queue = makeMediaFrameQueue(maxBufferedFrames: maxBufferedFrames, finishOnDisconnect: finishOnDisconnect)
        return AsyncStream(unfolding: { await queue.next() }, onCancel: { queue.finish(discardBuffered: true) })
    }

    private func makeMediaFrameQueue(
        maxBufferedFrames: Int,
        maxBufferedBytes: Int = 32 * 1024 * 1024,
        finishOnDisconnect: Bool
    ) -> MediaFrameQueue {
        let id = UUID()
        let queue = MediaFrameQueue(maxBufferedFrames: maxBufferedFrames, maxBufferedBytes: maxBufferedBytes) { [weak self] in
            Task { await self?.removeMediaSubscriber(id) }
        }
        mediaSubscribers[id] = MediaSubscriber(queue: queue, finishOnDisconnect: finishOnDisconnect)
        return queue
    }

    private func removeSubscriber(_ id: UUID) {
        subscribers[id] = nil
    }

    private func removeMediaSubscriber(_ id: UUID) {
        mediaSubscribers[id] = nil
    }

    private func forgetAllMediaState() {
        annexBParamSetCacheByStreamId.removeAll()
        standaloneParamSetsByStreamId.removeAll()
        lastFrameWasPictureByStreamId.removeAll()
        for (id, subscriber) in mediaSubscribers {
            if subscriber.finishOnDisconnect {
                subscriber.queue?.finish(discardBuffered: true)
                mediaSubscribers[id] = nil
            } else {
                subscriber.queue?.purgeAll()
            }
        }
    }

    // MARK: Connection lifecycle

    /// Starts connecting (no-op if already connecting, connected, or waiting to reconnect).
    /// Progress is reported through ``HubEvent/stateChanged(_:)``.
    public func connect() {
        guard socket == nil, reconnectTask == nil else { return }
        wantsConnection = true
        reconnectAttempt = 0
        openConnection()
    }

    public func disconnect() {
        wantsConnection = false
        reconnectAttempt = 0
        tearDown(closeCode: .goingAway)
        setState(.disconnected)
    }

    private func openConnection() {
        // First: refuse plaintext to a remote hub before touching the token store or the transport.
        if endpoint.isInsecureRemote, !configuration.allowInsecureRemoteTransport {
            wantsConnection = false
            setState(.failed(Self.insecureTransportMessage))
            return
        }

        generation += 1
        let currentGeneration = generation
        activeSubscriptionsByStreamId.removeAll()
        activeSdPlaybackBySessionId.removeAll()
        handshakeCompleted = false
        handshakeTask?.cancel()
        handshakeTask = nil

        if case .reconnecting = state {} else {
            setState(.connecting)
        }

        let request: URLRequest
        do {
            request = try makeUpgradeRequest()
        } catch {
            wantsConnection = false
            setState(.failed("The stored bearer token could not be read."))
            return
        }

        let task = transport.makeTask(for: request)
        socket = task
        task.resume()
        receiveTask = Task { [weak self] in
            await self?.receiveLoop(task: task, generation: currentGeneration)
        }
        startHandshakeDeadline(generation: currentGeneration)
    }

    private func startHandshakeDeadline(generation deadlineGeneration: Int) {
        let timeout = configuration.handshakeTimeout
        guard timeout > .zero else { return }
        handshakeTask = Task { [weak self] in
            do {
                try await Task.sleep(for: timeout)
            } catch {
                return
            }
            await self?.handshakeDeadlineFired(generation: deadlineGeneration)
        }
    }

    private func handshakeDeadlineFired(generation deadlineGeneration: Int) {
        guard deadlineGeneration == generation, !handshakeCompleted, let socket else { return }
        handleConnectionLoss(
            message: "The hub did not complete the WebSocket handshake (no hello) in time.",
            upgradeStatus: socket.upgradeStatusCode,
            blockedInsecureRedirect: socket.didBlockInsecureRedirect
        )
    }

    private func makeUpgradeRequest() throws -> URLRequest {
        var request = URLRequest(url: endpoint.webSocketURL)
        if let stored = try tokenStore.loadToken(for: endpoint.keychainAccount) {
            let token = stored.trimmingCharacters(in: .whitespacesAndNewlines)
            if !token.isEmpty {
                request.setValue("Bearer \(token)", forHTTPHeaderField: "Authorization")
            }
        }
        return request
    }

    /// Cancels the socket and all timers and invalidates in-flight callbacks (via `generation`).
    private func tearDown(closeCode: URLSessionWebSocketTask.CloseCode) {
        generation += 1
        receiveTask?.cancel()
        receiveTask = nil
        pingTask?.cancel()
        pingTask = nil
        handshakeTask?.cancel()
        handshakeTask = nil
        handshakeCompleted = false
        reconnectTask?.cancel()
        reconnectTask = nil
        socket?.cancel(closeCode: closeCode, reason: nil)
        socket = nil
        activeSubscriptionsByStreamId.removeAll()
        activeSdPlaybackBySessionId.removeAll()
        eagerlyUnsubscribedByRequestId.removeAll()
        forgetAllMediaState()
    }

    // MARK: Receive loop

    private func receiveLoop(task: any WebSocketSessionTask, generation loopGeneration: Int) async {
        while !Task.isCancelled {
            do {
                let message = try await task.receive()
                guard loopGeneration == generation else { return }
                handleIncoming(message)
            } catch {
                guard loopGeneration == generation else { return }
                handleConnectionLoss(
                    message: (error as? URLError)?.localizedDescription ?? "The connection was lost.",
                    upgradeStatus: task.upgradeStatusCode,
                    blockedInsecureRedirect: task.didBlockInsecureRedirect
                )
                return
            }
        }
    }

    private func handleIncoming(_ message: URLSessionWebSocketTask.Message) {
        switch message {
        case let .string(text):
            handleText(text)
        case let .data(data):
            handleBinary(data)
        @unknown default:
            counters.undecodableServerMessages += 1
            emit(.nonFatalWarning("Skipped a WebSocket message of unknown kind."))
        }
    }

    private func handleText(_ text: String) {
        let data = Data(text.utf8)
        let decoder = WatchWallJSON.makeDecoder()

        // Every envelope, before or after `hello`, must speak our protocol version. Check it first, from the outer
        // envelope alone: a newer hub may send message shapes this build cannot decode, and that must still fail the
        // connection as a version mismatch rather than be skipped as an undecodable warning.
        let probe: EnvelopeVersionProbe
        do {
            probe = try decoder.decode(EnvelopeVersionProbe.self, from: data)
        } catch {
            counters.undecodableServerMessages += 1
            let tag = Self.peekMessageType(in: data).map { " of type \"\($0)\"" } ?? ""
            emit(.nonFatalWarning("Skipped undecodable server message\(tag)."))
            return
        }
        guard probe.protocolVersion == WatchWallProtocol.version else {
            failForProtocolMismatch(hubProtocolVersion: probe.protocolVersion)
            return
        }

        let envelope: WsServerEnvelope
        do {
            envelope = try decoder.decode(WsServerEnvelope.self, from: data)
        } catch {
            counters.undecodableServerMessages += 1
            let tag = Self.peekMessageType(in: data).map { " of type \"\($0)\"" } ?? ""
            emit(.nonFatalWarning("Skipped undecodable server message\(tag)."))
            return
        }
        counters.receivedServerMessages += 1

        guard handshakeCompleted else {
            handlePreHandshake(envelope)
            return
        }

        let subscription: StreamSubscriptionInstance?
        switch envelope.message {
        case let .hello(hubVersion, protocolVersion, _, auth):
            guard protocolVersion == WatchWallProtocol.version else {
                failForProtocolMismatch(hubProtocolVersion: protocolVersion)
                return
            }
            setState(.connected(hubVersion: hubVersion, auth: auth))
            subscription = nil
        case let .streamSubscribed(cameraId, streamId, _, _):
            subscription = beginSubscription(cameraId: cameraId, streamId: streamId, isPlayback: false)
        case let .streamUnsubscribed(cameraId, streamId):
            if let requestId = envelope.requestId,
               let eager = eagerlyUnsubscribedByRequestId.removeValue(forKey: requestId) {
                subscription = eager
            } else {
                subscription = endSubscription(cameraId: cameraId, streamId: streamId)
            }
        case let .sdPlaybackStarted(session):
            let instance = beginSubscription(cameraId: session.cameraId, streamId: session.streamId, isPlayback: true)
            activeSdPlaybackBySessionId[session.sessionId] = (session.cameraId, instance)
            subscription = instance
        case let .sdPlaybackStopped(cameraId, sessionId, streamId):
            if let tracked = activeSdPlaybackBySessionId.removeValue(forKey: sessionId),
               tracked.cameraId == cameraId,
               streamId == 0 || streamId == tracked.subscription.streamId,
               activeSubscriptionsByStreamId[tracked.subscription.streamId]?.instance == tracked.subscription {
                subscription = endSubscription(cameraId: cameraId, streamId: tracked.subscription.streamId)
            } else {
                subscription = nil
            }
        case let .authStateChanged(auth, _, _):
            if case let .connected(hubVersion, _) = state {
                setState(.connected(hubVersion: hubVersion, auth: auth))
            }
            subscription = nil
        default:
            subscription = nil
        }
        emit(.serverEnvelope(envelope, subscription: subscription))
    }

    private func beginSubscription(cameraId: CameraId, streamId: UInt32, isPlayback: Bool) -> StreamSubscriptionInstance {
        if let previous = activeSubscriptionsByStreamId[streamId] {
            _ = endSubscription(cameraId: previous.cameraId, streamId: streamId)
        }
        nextSubscriptionSequence += 1
        let instance = StreamSubscriptionInstance(streamId: streamId, sequence: nextSubscriptionSequence)
        activeSubscriptionsByStreamId[streamId] = ActiveSubscription(instance: instance, cameraId: cameraId, isPlayback: isPlayback)
        return instance
    }

    private func endSubscription(cameraId: CameraId, streamId: UInt32, discardBuffered: Bool = true) -> StreamSubscriptionInstance? {
        guard let active = activeSubscriptionsByStreamId[streamId], active.cameraId == cameraId else { return nil }
        activeSubscriptionsByStreamId[streamId] = nil
        activeSdPlaybackBySessionId = activeSdPlaybackBySessionId.filter { $0.value.subscription != active.instance }
        annexBParamSetCacheByStreamId[streamId] = nil
        standaloneParamSetsByStreamId[streamId] = nil
        lastFrameWasPictureByStreamId[streamId] = nil
        if discardBuffered {
            for subscriber in mediaSubscribers.values {
                subscriber.queue?.purge(subscription: active.instance)
            }
        }
        return active.instance
    }

    /// Only `hello` (success) or `error` (surfaced, handshake still pending) are valid before the handshake
    /// completes. Anything else is a protocol violation and must not touch subscription state or reach consumers.
    private func handlePreHandshake(_ envelope: WsServerEnvelope) {
        switch envelope.message {
        case let .hello(hubVersion, protocolVersion, _, auth):
            guard protocolVersion == WatchWallProtocol.version else {
                failForProtocolMismatch(hubProtocolVersion: protocolVersion)
                return
            }
            handshakeTask?.cancel()
            handshakeTask = nil
            handshakeCompleted = true
            reconnectAttempt = 0
            setState(.connected(hubVersion: hubVersion, auth: auth))
            startKeepalive()
            emit(.serverEnvelope(envelope))
        case .error:
            emit(.serverEnvelope(envelope))
        default:
            failForProtocolViolation("The hub sent a message before completing the hello handshake.")
        }
    }

    private func handleBinary(_ data: Data) {
        guard handshakeCompleted else {
            counters.droppedUnsubscribedFrames += 1
            emit(.nonFatalWarning("Dropped a media frame received before the hello handshake."))
            return
        }
        let frame: MediaFrame
        do {
            frame = try MediaFrame.decode(data)
        } catch {
            counters.malformedFrames += 1
            emit(.nonFatalWarning("Skipped malformed media frame (\(error))."))
            return
        }
        counters.receivedMediaFrames += 1
        let streamId = frame.header.streamId
        guard let active = activeSubscriptionsByStreamId[streamId] else {
            counters.droppedUnsubscribedFrames += 1
            return
        }
        let subscription = active.instance
        counters.deliveredMediaFrames += 1
        let flags = frame.header.flags
        if flags.isEndOfStream {
            _ = endSubscription(cameraId: active.cameraId, streamId: streamId, discardBuffered: !active.isPlayback)
            emit(.streamEnded(streamId: streamId, subscription: subscription))
            emit(.mediaFrame(frame, subscription: subscription))
            if active.isPlayback {
                // Ignore any EOS payload so a terminal marker cannot bypass the payload budget with media bytes.
                let marker = frame.payload.isEmpty
                    ? frame
                    : MediaFrame.endOfStream(streamId: streamId, codec: frame.header.codec, ptsUs: frame.header.ptsUs)
                let scoped = ScopedMediaFrame(subscription: subscription, frame: marker)
                for subscriber in mediaSubscribers.values {
                    _ = subscriber.queue?.enqueue(scoped, standaloneParamSets: [])
                }
            }
            return
        }
        var clearsCacheOnAdmit = false
        var recoveryParamSets: [MediaFrame] = []
        let codec = frame.header.codec
        if codec.isVideo {
            let inspection = AnnexBInspection.inspect(frame.payload, codec: codec)
            if inspection.hasStartCodes {
                standaloneParamSetsByStreamId[streamId] = nil
                let priorAnnexBCache = annexBParamSetCacheByStreamId[streamId]
                annexBParamSetCacheByStreamId[streamId, default: AnnexBParameterSetCache()]
                    .merge(inspection, codec: codec, ptsUs: frame.header.ptsUs)
                lastFrameWasPictureByStreamId[streamId] = inspection.containsPictureNAL || flags.isKeyframe
                if flags.isKeyframe, !inspection.hasCompleteParameterSets,
                   let recovery = priorAnnexBCache?.makeRecoveryFrame(streamId: streamId, codec: codec, omitting: inspection) {
                    recoveryParamSets = [recovery]
                }
            } else if flags.isParamSet && !flags.isKeyframe {
                annexBParamSetCacheByStreamId[streamId] = nil
                if lastFrameWasPictureByStreamId[streamId] == true {
                    standaloneParamSetsByStreamId[streamId] = [frame]
                } else {
                    var paramSets = standaloneParamSetsByStreamId[streamId, default: []]
                    paramSets.append(frame)
                    if paramSets.count > 3 { paramSets.removeFirst() }
                    standaloneParamSetsByStreamId[streamId] = paramSets
                }
                lastFrameWasPictureByStreamId[streamId] = false
            } else {
                lastFrameWasPictureByStreamId[streamId] = true
                clearsCacheOnAdmit = flags.isParamSet && flags.isKeyframe
                if flags.isKeyframe && !flags.isParamSet {
                    recoveryParamSets = standaloneParamSetsByStreamId[streamId] ?? []
                }
            }
        }
        emit(.mediaFrame(frame, subscription: subscription))
        let scoped = ScopedMediaFrame(subscription: subscription, frame: frame)
        let scopedParamSets = recoveryParamSets.map { ScopedMediaFrame(subscription: subscription, frame: $0) }
        var dropped = 0
        for subscriber in mediaSubscribers.values {
            if let queue = subscriber.queue {
                dropped += queue.enqueue(scoped, standaloneParamSets: scopedParamSets)
            }
        }
        counters.droppedBackpressureFrames += dropped
        if clearsCacheOnAdmit && dropped == 0 {
            annexBParamSetCacheByStreamId[streamId] = nil
            standaloneParamSetsByStreamId[streamId] = nil
        }
    }

    private func failForProtocolMismatch(hubProtocolVersion: UInt32) {
        wantsConnection = false
        tearDown(closeCode: .protocolError)
        setState(.failed(
            "The hub speaks protocol version \(hubProtocolVersion); this app supports \(WatchWallProtocol.version)."
        ))
    }

    private func failForProtocolViolation(_ message: String) {
        wantsConnection = false
        tearDown(closeCode: .protocolError)
        setState(.failed(message))
    }

    private func handleConnectionLoss(message: String, upgradeStatus: Int?, blockedInsecureRedirect: Bool) {
        tearDown(closeCode: .goingAway)

        // A refused redirect is a policy failure, not a flaky network: retrying would hit the same redirect.
        if blockedInsecureRedirect {
            wantsConnection = false
            setState(.failed(HubClientError.insecureTransportNotAllowed.localizedDescription))
            return
        }

        if upgradeStatus == 401 || upgradeStatus == 403 {
            wantsConnection = false
            setState(.failed("The hub rejected the bearer token (HTTP \(upgradeStatus ?? 401))."))
            return
        }

        let attempt = reconnectAttempt + 1
        let exhausted = configuration.maxReconnectAttempts.map { attempt > $0 } ?? false
        guard wantsConnection, configuration.autoReconnect, !exhausted else {
            wantsConnection = false
            setState(.failed(message))
            return
        }

        reconnectAttempt = attempt
        counters.reconnectAttempts += 1
        setState(.reconnecting(attempt: attempt, lastError: message))

        let delay = configuration.backoffDelay(forAttempt: attempt)
        let scheduledGeneration = generation
        reconnectTask = Task { [weak self] in
            do {
                try await Task.sleep(for: delay)
            } catch {
                return
            }
            await self?.reconnectTimerFired(scheduledGeneration: scheduledGeneration)
        }
    }

    private func reconnectTimerFired(scheduledGeneration: Int) {
        guard wantsConnection, scheduledGeneration == generation else { return }
        reconnectTask = nil
        openConnection()
    }

    // MARK: Keepalive

    private func startKeepalive() {
        pingTask?.cancel()
        pingTask = nil
        let interval = configuration.keepaliveInterval
        guard interval > .zero else { return }
        let keepaliveGeneration = generation
        pingTask = Task { [weak self] in
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: interval)
                } catch {
                    return
                }
                guard let self else { return }
                guard await self.sendKeepalive(generation: keepaliveGeneration) else { return }
            }
        }
    }

    private func sendKeepalive(generation pingGeneration: Int) async -> Bool {
        guard pingGeneration == generation, let socket else { return false }
        let timestampMs = UInt64(max(Date().timeIntervalSince1970, 0) * 1000)
        guard let text = try? Self.encode(.ping(timestampMs: timestampMs), requestId: nil) else { return true }
        // A failed send is surfaced by the receive loop; nothing to do here.
        if (try? await socket.send(.string(text))) != nil {
            counters.sentMessages += 1
            counters.pingsSent += 1
        }
        return true
    }

    // MARK: Sending

    public func send(_ message: WsClientMessage, requestId: String? = nil) async throws {
        guard let socket, handshakeCompleted else { throw HubConnectionError.notConnected }
        let text = try Self.encode(message, requestId: requestId)
        try await socket.send(.string(text))
        counters.sentMessages += 1
    }

    /// Returns the request id used (echoed by the hub on its direct reply).
    ///
    /// Pass `requestId` to choose the id yourself, e.g. to record it before suspending on the send so the hub's
    /// reply can never be matched against a stale value.
    @discardableResult
    public func subscribeStream(
        cameraId: CameraId,
        profile: StreamProfile? = nil,
        idleTimeoutSecs: UInt32? = nil,
        requestId: String? = nil
    ) async throws -> String {
        let effectiveRequestId = requestId ?? nextRequestId()
        try await send(
            .subscribeStream(cameraId: cameraId, profile: profile, idleTimeoutSecs: idleTimeoutSecs),
            requestId: effectiveRequestId
        )
        return effectiveRequestId
    }

    /// When supplied, `expectedSubscription` must still be active for `cameraId` before sending.
    @discardableResult
    public func unsubscribeStream(
        cameraId: CameraId,
        streamId: UInt32? = nil,
        requestId: String? = nil,
        expectedSubscription: StreamSubscriptionInstance? = nil
    ) async throws -> String {
        if let expectedSubscription {
            guard streamId == nil || streamId == expectedSubscription.streamId,
                  let active = activeSubscriptionsByStreamId[expectedSubscription.streamId],
                  active.instance == expectedSubscription,
                  active.cameraId == cameraId else {
                return requestId ?? nextRequestId()
            }
        }
        guard socket != nil, handshakeCompleted else { throw HubConnectionError.notConnected }
        let effectiveRequestId = requestId ?? nextRequestId()
        let streamId = streamId ?? expectedSubscription?.streamId
        // Drop late frames immediately; the actor may be re-entered while the send is suspended, and the hub's
        // `stream_unsubscribed` acknowledgement can arrive well after the last frame we still want to deliver.
        if let streamId {
            let removed = endSubscription(cameraId: cameraId, streamId: streamId)
            // Preserve the request entry even if there was no active subscription to remove.
            eagerlyUnsubscribedByRequestId.updateValue(removed, forKey: effectiveRequestId)
        }
        try await send(.unsubscribeStream(cameraId: cameraId, streamId: streamId), requestId: effectiveRequestId)
        return effectiveRequestId
    }

    @discardableResult
    public func subscribeEvents(cameraIds: [CameraId] = []) async throws -> String {
        let requestId = nextRequestId()
        try await send(.subscribeEvents(cameraIds: cameraIds), requestId: requestId)
        return requestId
    }

    @discardableResult
    public func unsubscribeEvents() async throws -> String {
        let requestId = nextRequestId()
        try await send(.unsubscribeEvents, requestId: requestId)
        return requestId
    }

    @discardableResult
    public func sendPtz(cameraId: CameraId, command: PtzCommand, requestId: String? = nil) async throws -> String {
        let effectiveRequestId = requestId ?? nextRequestId()
        try await send(.ptzCommand(cameraId: cameraId, command: command), requestId: effectiveRequestId)
        return effectiveRequestId
    }

    @discardableResult
    public func startSdPlayback(_ request: SdPlaybackStartRequest, requestId: String? = nil) async throws -> String {
        let effectiveRequestId = requestId ?? nextRequestId()
        try await send(.startSdPlayback(request: request), requestId: effectiveRequestId)
        return effectiveRequestId
    }

    @discardableResult
    public func stopSdPlayback(_ request: SdPlaybackStopRequest, requestId: String? = nil) async throws -> String {
        let effectiveRequestId = requestId ?? nextRequestId()
        try await send(.stopSdPlayback(request: request), requestId: effectiveRequestId)
        return effectiveRequestId
    }

    @discardableResult
    public func submitAuthChallenge(
        _ submission: AuthChallengeSubmission, requestId: String? = nil
    ) async throws -> String {
        let effectiveRequestId = requestId ?? nextRequestId()
        try await send(.submitAuthChallenge(submission: submission), requestId: effectiveRequestId)
        return effectiveRequestId
    }

    private func nextRequestId() -> String {
        requestCounter += 1
        return "req-\(requestCounter)"
    }

    private static func encode(_ message: WsClientMessage, requestId: String?) throws -> String {
        let envelope = WsClientEnvelope(requestId: requestId, message: message)
        guard let data = try? WatchWallJSON.makeEncoder().encode(envelope),
              let text = String(data: data, encoding: .utf8) else {
            throw HubConnectionError.encodingFailed
        }
        return text
    }

    // MARK: Helpers

    private func setState(_ newState: ConnectionState) {
        guard newState != state else { return }
        state = newState
        emit(.stateChanged(newState))
    }

    private func emit(_ event: HubEvent) {
        let isMediaFrame: Bool
        if case .mediaFrame = event { isMediaFrame = true } else { isMediaFrame = false }
        for subscriber in subscribers.values where subscriber.includeMediaFrames || !isMediaFrame {
            subscriber.continuation.yield(event)
        }
    }

    /// Best-effort extraction of `message.type` for diagnostics (truncated; never the whole body).
    private static func peekMessageType(in data: Data) -> String? {
        guard let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
              let message = object["message"] as? [String: Any],
              let type = message["type"] as? String else { return nil }
        return String(type.prefix(64))
    }
}
