public enum ApiErrorCode: String, Codable, Sendable, Hashable {
    case unauthorized
    case notFound = "not_found"
    case invalidRequest = "invalid_request"
    case conflict
    case unsupportedCapability = "unsupported_capability"
    case bridgeUnavailable = "bridge_unavailable"
    case cameraOffline = "camera_offline"
    case timeout
    case internalError = "internal"
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

public struct ApiError: Codable, Sendable, Hashable {
    public let code: ApiErrorCode
    public let message: String
    public let details: String?

    private enum CodingKeys: String, CodingKey {
        case code
        case message
        case details
    }

    public init(code: ApiErrorCode, message: String, details: String? = nil) {
        self.code = code
        self.message = message
        self.details = details
    }

    public func withDetails(_ details: String) -> Self {
        Self(code: code, message: message, details: details)
    }
}

public struct CameraListResponse: Codable, Sendable, Hashable {
    public let cameras: [CameraInfo]

    private enum CodingKeys: String, CodingKey {
        case cameras
    }

    public init(cameras: [CameraInfo] = []) {
        self.cameras = cameras
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cameras = try values.decodeDefaultIfMissing([CameraInfo].self, forKey: .cameras, default: [])
    }
}

public struct StreamStartRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let profile: StreamProfile?
    public let idleTimeoutSecs: UInt32?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case profile
        case idleTimeoutSecs = "idle_timeout_secs"
    }

    public init(cameraId: CameraId, profile: StreamProfile? = nil, idleTimeoutSecs: UInt32? = nil) {
        self.cameraId = cameraId
        self.profile = profile
        self.idleTimeoutSecs = idleTimeoutSecs
    }
}

public struct StreamStartResponse: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let streamId: UInt32
    public let profile: StreamProfile
    public let state: StreamState

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case streamId = "stream_id"
        case profile
        case state
    }

    public init(cameraId: CameraId, streamId: UInt32, profile: StreamProfile, state: StreamState) {
        self.cameraId = cameraId
        self.streamId = streamId
        self.profile = profile
        self.state = state
    }
}

public struct StreamStopRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let streamId: UInt32?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case streamId = "stream_id"
    }

    public init(cameraId: CameraId, streamId: UInt32? = nil) {
        self.cameraId = cameraId
        self.streamId = streamId
    }
}

public struct StreamStopResponse: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let stopped: Bool
    public let activeViewers: UInt32

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case stopped
        case activeViewers = "active_viewers"
    }

    public init(cameraId: CameraId, stopped: Bool, activeViewers: UInt32) {
        self.cameraId = cameraId
        self.stopped = stopped
        self.activeViewers = activeViewers
    }
}

public struct SnapshotRefreshResponse: Codable, Sendable, Hashable {
    public let snapshot: SnapshotMetadata

    private enum CodingKeys: String, CodingKey {
        case snapshot
    }

    public init(snapshot: SnapshotMetadata) {
        self.snapshot = snapshot
    }
}

public struct WsClientEnvelope: Codable, Sendable, Hashable {
    public let protocolVersion: UInt32
    public let requestId: String?
    public let message: WsClientMessage

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case message
    }

    public init(
        protocolVersion: UInt32 = WatchWallProtocol.version,
        requestId: String? = nil,
        message: WsClientMessage
    ) {
        self.protocolVersion = protocolVersion
        self.requestId = requestId
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try values.decodeDefaultIfMissing(
            UInt32.self, forKey: .protocolVersion, default: WatchWallProtocol.version
        )
        requestId = try values.decodeIfPresent(String.self, forKey: .requestId)
        message = try values.decode(WsClientMessage.self, forKey: .message)
    }
}

public enum WsClientMessage: Codable, Sendable, Hashable {
    case ping(timestampMs: UInt64)
    case subscribeStream(cameraId: CameraId, profile: StreamProfile? = nil, idleTimeoutSecs: UInt32? = nil)
    case unsubscribeStream(cameraId: CameraId, streamId: UInt32? = nil)
    case subscribeEvents(cameraIds: [CameraId] = [])
    case unsubscribeEvents
    case ptzCommand(cameraId: CameraId, command: PtzCommand)
    case startSdPlayback(request: SdPlaybackStartRequest)
    case stopSdPlayback(request: SdPlaybackStopRequest)
    case submitAuthChallenge(submission: AuthChallengeSubmission)

    private enum CodingKeys: String, CodingKey {
        case type
        case timestampMs = "timestamp_ms"
        case cameraId = "camera_id"
        case profile
        case idleTimeoutSecs = "idle_timeout_secs"
        case streamId = "stream_id"
        case cameraIds = "camera_ids"
        case command
        case request
        case submission
    }

    private enum MessageType: String, Codable {
        case ping
        case subscribeStream = "subscribe_stream"
        case unsubscribeStream = "unsubscribe_stream"
        case subscribeEvents = "subscribe_events"
        case unsubscribeEvents = "unsubscribe_events"
        case ptzCommand = "ptz_command"
        case startSdPlayback = "start_sd_playback"
        case stopSdPlayback = "stop_sd_playback"
        case submitAuthChallenge = "submit_auth_challenge"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(MessageType.self, forKey: .type) {
        case .ping:
            self = .ping(timestampMs: try values.decode(UInt64.self, forKey: .timestampMs))
        case .subscribeStream:
            self = .subscribeStream(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                profile: try values.decodeIfPresent(StreamProfile.self, forKey: .profile),
                idleTimeoutSecs: try values.decodeIfPresent(UInt32.self, forKey: .idleTimeoutSecs)
            )
        case .unsubscribeStream:
            self = .unsubscribeStream(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                streamId: try values.decodeIfPresent(UInt32.self, forKey: .streamId)
            )
        case .subscribeEvents:
            self = .subscribeEvents(
                cameraIds: try values.decodeDefaultIfMissing([CameraId].self, forKey: .cameraIds, default: [])
            )
        case .unsubscribeEvents:
            self = .unsubscribeEvents
        case .ptzCommand:
            self = .ptzCommand(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                command: try values.decode(PtzCommand.self, forKey: .command)
            )
        case .startSdPlayback:
            self = .startSdPlayback(
                request: try values.decode(SdPlaybackStartRequest.self, forKey: .request)
            )
        case .stopSdPlayback:
            self = .stopSdPlayback(request: try values.decode(SdPlaybackStopRequest.self, forKey: .request))
        case .submitAuthChallenge:
            self = .submitAuthChallenge(
                submission: try values.decode(AuthChallengeSubmission.self, forKey: .submission)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .ping(timestampMs):
            try values.encode(MessageType.ping, forKey: .type)
            try values.encode(timestampMs, forKey: .timestampMs)
        case let .subscribeStream(cameraId, profile, idleTimeoutSecs):
            try values.encode(MessageType.subscribeStream, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encodeIfPresent(profile, forKey: .profile)
            try values.encodeIfPresent(idleTimeoutSecs, forKey: .idleTimeoutSecs)
        case let .unsubscribeStream(cameraId, streamId):
            try values.encode(MessageType.unsubscribeStream, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encodeIfPresent(streamId, forKey: .streamId)
        case let .subscribeEvents(cameraIds):
            try values.encode(MessageType.subscribeEvents, forKey: .type)
            try values.encode(cameraIds, forKey: .cameraIds)
        case .unsubscribeEvents:
            try values.encode(MessageType.unsubscribeEvents, forKey: .type)
        case let .ptzCommand(cameraId, command):
            try values.encode(MessageType.ptzCommand, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encode(command, forKey: .command)
        case let .startSdPlayback(request):
            try values.encode(MessageType.startSdPlayback, forKey: .type)
            try values.encode(request, forKey: .request)
        case let .stopSdPlayback(request):
            try values.encode(MessageType.stopSdPlayback, forKey: .type)
            try values.encode(request, forKey: .request)
        case let .submitAuthChallenge(submission):
            try values.encode(MessageType.submitAuthChallenge, forKey: .type)
            try values.encode(submission, forKey: .submission)
        }
    }
}

public struct WsServerEnvelope: Codable, Sendable, Hashable {
    public let protocolVersion: UInt32
    public let requestId: String?
    public let message: WsServerMessage

    private enum CodingKeys: String, CodingKey {
        case protocolVersion = "protocol_version"
        case requestId = "request_id"
        case message
    }

    public init(
        protocolVersion: UInt32 = WatchWallProtocol.version,
        requestId: String? = nil,
        message: WsServerMessage
    ) {
        self.protocolVersion = protocolVersion
        self.requestId = requestId
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        protocolVersion = try values.decodeDefaultIfMissing(
            UInt32.self, forKey: .protocolVersion, default: WatchWallProtocol.version
        )
        requestId = try values.decodeIfPresent(String.self, forKey: .requestId)
        message = try values.decode(WsServerMessage.self, forKey: .message)
    }
}

public enum WsServerMessage: Codable, Sendable, Hashable {
    case hello(hubVersion: String, protocolVersion: UInt32, cameras: [CameraInfo] = [], auth: AuthState)
    case pong(timestampMs: UInt64, serverTimeMs: UInt64)
    case streamSubscribed(cameraId: CameraId, streamId: UInt32, profile: StreamProfile, state: StreamState)
    case streamUnsubscribed(cameraId: CameraId, streamId: UInt32)
    case cameraUpdated(camera: CameraInfo)
    case streamTelemetryUpdated(cameraId: CameraId, telemetry: StreamTelemetry)
    case snapshotUpdated(snapshot: SnapshotMetadata)
    case eventReceived(event: EventRecord)
    case ptzResult(result: PtzCommandResponse)
    case sdPlaybackStarted(session: SdPlaybackSession)
    case sdPlaybackStopped(cameraId: CameraId, sessionId: String, streamId: UInt32)
    case authStateChanged(auth: AuthState, bridgeConnected: Bool = false, updatedAtMs: UInt64)
    case error(error: ApiError)

    private enum CodingKeys: String, CodingKey {
        case type
        case hubVersion = "hub_version"
        case protocolVersion = "protocol_version"
        case cameras
        case auth
        case timestampMs = "timestamp_ms"
        case serverTimeMs = "server_time_ms"
        case cameraId = "camera_id"
        case streamId = "stream_id"
        case profile
        case state
        case camera
        case telemetry
        case snapshot
        case event
        case result
        case session
        case sessionId = "session_id"
        case bridgeConnected = "bridge_connected"
        case updatedAtMs = "updated_at_ms"
        case error
    }

    private enum MessageType: String, Codable {
        case hello
        case pong
        case streamSubscribed = "stream_subscribed"
        case streamUnsubscribed = "stream_unsubscribed"
        case cameraUpdated = "camera_updated"
        case streamTelemetryUpdated = "stream_telemetry_updated"
        case snapshotUpdated = "snapshot_updated"
        case eventReceived = "event_received"
        case ptzResult = "ptz_result"
        case sdPlaybackStarted = "sd_playback_started"
        case sdPlaybackStopped = "sd_playback_stopped"
        case authStateChanged = "auth_state_changed"
        case error
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(MessageType.self, forKey: .type) {
        case .hello:
            self = .hello(
                hubVersion: try values.decode(String.self, forKey: .hubVersion),
                protocolVersion: try values.decode(UInt32.self, forKey: .protocolVersion),
                cameras: try values.decodeDefaultIfMissing([CameraInfo].self, forKey: .cameras, default: []),
                auth: try values.decode(AuthState.self, forKey: .auth)
            )
        case .pong:
            self = .pong(
                timestampMs: try values.decode(UInt64.self, forKey: .timestampMs),
                serverTimeMs: try values.decode(UInt64.self, forKey: .serverTimeMs)
            )
        case .streamSubscribed:
            self = .streamSubscribed(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                streamId: try values.decode(UInt32.self, forKey: .streamId),
                profile: try values.decode(StreamProfile.self, forKey: .profile),
                state: try values.decode(StreamState.self, forKey: .state)
            )
        case .streamUnsubscribed:
            self = .streamUnsubscribed(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                streamId: try values.decode(UInt32.self, forKey: .streamId)
            )
        case .cameraUpdated:
            self = .cameraUpdated(camera: try values.decode(CameraInfo.self, forKey: .camera))
        case .streamTelemetryUpdated:
            self = .streamTelemetryUpdated(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                telemetry: try values.decode(StreamTelemetry.self, forKey: .telemetry)
            )
        case .snapshotUpdated:
            self = .snapshotUpdated(snapshot: try values.decode(SnapshotMetadata.self, forKey: .snapshot))
        case .eventReceived:
            self = .eventReceived(event: try values.decode(EventRecord.self, forKey: .event))
        case .ptzResult:
            self = .ptzResult(result: try values.decode(PtzCommandResponse.self, forKey: .result))
        case .sdPlaybackStarted:
            self = .sdPlaybackStarted(session: try values.decode(SdPlaybackSession.self, forKey: .session))
        case .sdPlaybackStopped:
            self = .sdPlaybackStopped(
                cameraId: try values.decode(CameraId.self, forKey: .cameraId),
                sessionId: try values.decode(String.self, forKey: .sessionId),
                streamId: try values.decode(UInt32.self, forKey: .streamId)
            )
        case .authStateChanged:
            self = .authStateChanged(
                auth: try values.decode(AuthState.self, forKey: .auth),
                bridgeConnected: try values.decodeDefaultIfMissing(Bool.self, forKey: .bridgeConnected, default: false),
                updatedAtMs: try values.decode(UInt64.self, forKey: .updatedAtMs)
            )
        case .error:
            self = .error(error: try values.decode(ApiError.self, forKey: .error))
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .hello(hubVersion, protocolVersion, cameras, auth):
            try values.encode(MessageType.hello, forKey: .type)
            try values.encode(hubVersion, forKey: .hubVersion)
            try values.encode(protocolVersion, forKey: .protocolVersion)
            try values.encode(cameras, forKey: .cameras)
            try values.encode(auth, forKey: .auth)
        case let .pong(timestampMs, serverTimeMs):
            try values.encode(MessageType.pong, forKey: .type)
            try values.encode(timestampMs, forKey: .timestampMs)
            try values.encode(serverTimeMs, forKey: .serverTimeMs)
        case let .streamSubscribed(cameraId, streamId, profile, state):
            try values.encode(MessageType.streamSubscribed, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encode(streamId, forKey: .streamId)
            try values.encode(profile, forKey: .profile)
            try values.encode(state, forKey: .state)
        case let .streamUnsubscribed(cameraId, streamId):
            try values.encode(MessageType.streamUnsubscribed, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encode(streamId, forKey: .streamId)
        case let .cameraUpdated(camera):
            try values.encode(MessageType.cameraUpdated, forKey: .type)
            try values.encode(camera, forKey: .camera)
        case let .streamTelemetryUpdated(cameraId, telemetry):
            try values.encode(MessageType.streamTelemetryUpdated, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encode(telemetry, forKey: .telemetry)
        case let .snapshotUpdated(snapshot):
            try values.encode(MessageType.snapshotUpdated, forKey: .type)
            try values.encode(snapshot, forKey: .snapshot)
        case let .eventReceived(event):
            try values.encode(MessageType.eventReceived, forKey: .type)
            try values.encode(event, forKey: .event)
        case let .ptzResult(result):
            try values.encode(MessageType.ptzResult, forKey: .type)
            try values.encode(result, forKey: .result)
        case let .sdPlaybackStarted(session):
            try values.encode(MessageType.sdPlaybackStarted, forKey: .type)
            try values.encode(session, forKey: .session)
        case let .sdPlaybackStopped(cameraId, sessionId, streamId):
            try values.encode(MessageType.sdPlaybackStopped, forKey: .type)
            try values.encode(cameraId, forKey: .cameraId)
            try values.encode(sessionId, forKey: .sessionId)
            try values.encode(streamId, forKey: .streamId)
        case let .authStateChanged(auth, bridgeConnected, updatedAtMs):
            try values.encode(MessageType.authStateChanged, forKey: .type)
            try values.encode(auth, forKey: .auth)
            try values.encode(bridgeConnected, forKey: .bridgeConnected)
            try values.encode(updatedAtMs, forKey: .updatedAtMs)
        case let .error(error):
            try values.encode(MessageType.error, forKey: .type)
            try values.encode(error, forKey: .error)
        }
    }
}
