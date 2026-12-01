import Foundation

extension KeyedDecodingContainer {
    func decodeDefaultIfMissing<T: Decodable>(
        _ type: T.Type,
        forKey key: Key,
        default defaultValue: @autoclosure () -> T
    ) throws -> T {
        guard contains(key) else { return defaultValue() }
        return try decode(type, forKey: key)
    }
}

public typealias CameraId = String

public enum WatchWallProtocol: Sendable, Hashable {
    public static let version: UInt32 = 1
    public static let defaultHubHost = "127.0.0.1"
    public static let defaultHubPort: UInt16 = 8791
}

public enum WatchWallJSON: Sendable, Hashable {
    public static func makeDecoder() -> JSONDecoder { JSONDecoder() }
    public static func makeEncoder() -> JSONEncoder { JSONEncoder() }
}

public struct HealthResponse: Codable, Sendable, Hashable {
    public let status: String
    public let version: String
    public let protocolVersion: UInt32

    private enum CodingKeys: String, CodingKey {
        case status
        case version
        case protocolVersion = "protocol_version"
    }

    public init(status: String, version: String, protocolVersion: UInt32) {
        self.status = status
        self.version = version
        self.protocolVersion = protocolVersion
    }

    public static func ok(version: String) -> Self {
        Self(status: "ok", version: version, protocolVersion: WatchWallProtocol.version)
    }
}

public enum PowerMode: String, Codable, Sendable, Hashable {
    case wired
    case batterySolar = "battery_solar"
}

public enum CameraCapability: String, Codable, Sendable, Hashable {
    case rtsp
    case p2p
    case ptz
    case talkback
    case sdPlayback = "sd_playback"
}

public enum StreamProfile: String, Codable, Sendable, Hashable {
    case rtsp
    case p2p
    case p2pHd = "p2p_hd"
    case sdPlayback = "sd_playback"
}

public enum StreamState: String, Codable, Sendable, Hashable {
    case idle
    case waking
    case connecting
    case live
    case reconnecting
    case offline
}

public struct StreamTelemetry: Codable, Sendable, Hashable {
    public let state: StreamState
    public let activeProfile: StreamProfile?
    public let streamId: UInt32?
    public let videoCodec: MediaCodec?
    public let audioCodec: MediaCodec?
    public let width: UInt32?
    public let height: UInt32?
    public let fps: Float?
    public let bitrateKbps: UInt32?
    public let lastFrameAgeMs: UInt64?
    public let viewerCount: UInt32
    public let updatedAtMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case state
        case activeProfile = "active_profile"
        case streamId = "stream_id"
        case videoCodec = "video_codec"
        case audioCodec = "audio_codec"
        case width
        case height
        case fps
        case bitrateKbps = "bitrate_kbps"
        case lastFrameAgeMs = "last_frame_age_ms"
        case viewerCount = "viewer_count"
        case updatedAtMs = "updated_at_ms"
    }

    public init(
        state: StreamState,
        activeProfile: StreamProfile? = nil,
        streamId: UInt32? = nil,
        videoCodec: MediaCodec? = nil,
        audioCodec: MediaCodec? = nil,
        width: UInt32? = nil,
        height: UInt32? = nil,
        fps: Float? = nil,
        bitrateKbps: UInt32? = nil,
        lastFrameAgeMs: UInt64? = nil,
        viewerCount: UInt32 = 0,
        updatedAtMs: UInt64? = nil
    ) {
        self.state = state
        self.activeProfile = activeProfile
        self.streamId = streamId
        self.videoCodec = videoCodec
        self.audioCodec = audioCodec
        self.width = width
        self.height = height
        self.fps = fps
        self.bitrateKbps = bitrateKbps
        self.lastFrameAgeMs = lastFrameAgeMs
        self.viewerCount = viewerCount
        self.updatedAtMs = updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        state = try values.decode(StreamState.self, forKey: .state)
        activeProfile = try values.decodeIfPresent(StreamProfile.self, forKey: .activeProfile)
        streamId = try values.decodeIfPresent(UInt32.self, forKey: .streamId)
        videoCodec = try values.decodeIfPresent(MediaCodec.self, forKey: .videoCodec)
        audioCodec = try values.decodeIfPresent(MediaCodec.self, forKey: .audioCodec)
        width = try values.decodeIfPresent(UInt32.self, forKey: .width)
        height = try values.decodeIfPresent(UInt32.self, forKey: .height)
        fps = try values.decodeIfPresent(Float.self, forKey: .fps)
        bitrateKbps = try values.decodeIfPresent(UInt32.self, forKey: .bitrateKbps)
        lastFrameAgeMs = try values.decodeIfPresent(UInt64.self, forKey: .lastFrameAgeMs)
        viewerCount = try values.decodeDefaultIfMissing(UInt32.self, forKey: .viewerCount, default: 0)
        updatedAtMs = try values.decodeIfPresent(UInt64.self, forKey: .updatedAtMs)
    }
}

public enum ChargingStatus: String, Codable, Sendable, Hashable {
    case notCharging = "not_charging"
    case charging
    case solarCharging = "solar_charging"
    case full
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

public struct BatterySolarTelemetry: Codable, Sendable, Hashable {
    public let batteryPercent: UInt8?
    public let chargingStatus: ChargingStatus?
    public let solarPanelConnected: Bool?
    public let solarChargingMw: UInt32?
    public let temperatureC: Int16?
    public let wifiRssiDbm: Int16?
    public let updatedAtMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case batteryPercent = "battery_percent"
        case chargingStatus = "charging_status"
        case solarPanelConnected = "solar_panel_connected"
        case solarChargingMw = "solar_charging_mw"
        case temperatureC = "temperature_c"
        case wifiRssiDbm = "wifi_rssi_dbm"
        case updatedAtMs = "updated_at_ms"
    }

    public init(
        batteryPercent: UInt8? = nil,
        chargingStatus: ChargingStatus? = nil,
        solarPanelConnected: Bool? = nil,
        solarChargingMw: UInt32? = nil,
        temperatureC: Int16? = nil,
        wifiRssiDbm: Int16? = nil,
        updatedAtMs: UInt64? = nil
    ) {
        self.batteryPercent = batteryPercent
        self.chargingStatus = chargingStatus
        self.solarPanelConnected = solarPanelConnected
        self.solarChargingMw = solarChargingMw
        self.temperatureC = temperatureC
        self.wifiRssiDbm = wifiRssiDbm
        self.updatedAtMs = updatedAtMs
    }
}

public struct SnapshotMetadata: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let capturedAtMs: UInt64
    public let contentType: String
    public let byteLen: UInt64
    public let width: UInt32?
    public let height: UInt32?
    public let etag: String?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case capturedAtMs = "captured_at_ms"
        case contentType = "content_type"
        case byteLen = "byte_len"
        case width
        case height
        case etag
    }

    public init(
        cameraId: CameraId,
        capturedAtMs: UInt64,
        contentType: String,
        byteLen: UInt64,
        width: UInt32? = nil,
        height: UInt32? = nil,
        etag: String? = nil
    ) {
        self.cameraId = cameraId
        self.capturedAtMs = capturedAtMs
        self.contentType = contentType
        self.byteLen = byteLen
        self.width = width
        self.height = height
        self.etag = etag
    }
}

public struct CameraInfo: Codable, Sendable, Hashable {
    public let id: CameraId
    public let name: String
    public let model: String?
    public let powerMode: PowerMode
    public let capabilities: [CameraCapability]
    public let preferredProfile: StreamProfile
    public let stream: StreamTelemetry
    public let batterySolar: BatterySolarTelemetry?
    public let lastSnapshotAtMs: UInt64?
    public let idleSleepTimeoutSecs: UInt32?
    public let enabled: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case name
        case model
        case powerMode = "power_mode"
        case capabilities
        case preferredProfile = "preferred_profile"
        case stream
        case batterySolar = "battery_solar"
        case lastSnapshotAtMs = "last_snapshot_at_ms"
        case idleSleepTimeoutSecs = "idle_sleep_timeout_secs"
        case enabled
    }

    public init(
        id: CameraId,
        name: String,
        model: String? = nil,
        powerMode: PowerMode,
        capabilities: [CameraCapability] = [],
        preferredProfile: StreamProfile,
        stream: StreamTelemetry,
        batterySolar: BatterySolarTelemetry? = nil,
        lastSnapshotAtMs: UInt64? = nil,
        idleSleepTimeoutSecs: UInt32? = nil,
        enabled: Bool = true
    ) {
        self.id = id
        self.name = name
        self.model = model
        self.powerMode = powerMode
        self.capabilities = capabilities
        self.preferredProfile = preferredProfile
        self.stream = stream
        self.batterySolar = batterySolar
        self.lastSnapshotAtMs = lastSnapshotAtMs
        self.idleSleepTimeoutSecs = idleSleepTimeoutSecs
        self.enabled = enabled
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(CameraId.self, forKey: .id)
        name = try values.decode(String.self, forKey: .name)
        model = try values.decodeIfPresent(String.self, forKey: .model)
        powerMode = try values.decode(PowerMode.self, forKey: .powerMode)
        capabilities = try values.decodeDefaultIfMissing([CameraCapability].self, forKey: .capabilities, default: [])
        preferredProfile = try values.decode(StreamProfile.self, forKey: .preferredProfile)
        stream = try values.decode(StreamTelemetry.self, forKey: .stream)
        batterySolar = try values.decodeIfPresent(BatterySolarTelemetry.self, forKey: .batterySolar)
        lastSnapshotAtMs = try values.decodeIfPresent(UInt64.self, forKey: .lastSnapshotAtMs)
        idleSleepTimeoutSecs = try values.decodeIfPresent(UInt32.self, forKey: .idleSleepTimeoutSecs)
        enabled = try values.decodeDefaultIfMissing(Bool.self, forKey: .enabled, default: true)
    }

    public func hasCapability(_ capability: CameraCapability) -> Bool {
        capabilities.contains(capability)
    }

    public var isBatterySolar: Bool { powerMode == .batterySolar }
}

public enum PtzDirection: String, Codable, Sendable, Hashable {
    case up
    case down
    case left
    case right
}

public enum PtzCommand: Codable, Sendable, Hashable {
    case step(direction: PtzDirection, durationMs: UInt32? = nil, speed: UInt8? = nil)
    case stop
    case preset(presetId: String)
    case sweep360
    case calibrate

    private enum CodingKeys: String, CodingKey {
        case action
        case direction
        case durationMs = "duration_ms"
        case speed
        case presetId = "preset_id"
    }

    private enum Action: String, Codable {
        case step
        case stop
        case preset
        case sweep360 = "sweep_360"
        case calibrate
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Action.self, forKey: .action) {
        case .step:
            self = .step(
                direction: try values.decode(PtzDirection.self, forKey: .direction),
                durationMs: try values.decodeIfPresent(UInt32.self, forKey: .durationMs),
                speed: try values.decodeIfPresent(UInt8.self, forKey: .speed)
            )
        case .stop:
            self = .stop
        case .preset:
            self = .preset(presetId: try values.decode(String.self, forKey: .presetId))
        case .sweep360:
            self = .sweep360
        case .calibrate:
            self = .calibrate
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .step(direction, durationMs, speed):
            try values.encode(Action.step, forKey: .action)
            try values.encode(direction, forKey: .direction)
            try values.encodeIfPresent(durationMs, forKey: .durationMs)
            try values.encodeIfPresent(speed, forKey: .speed)
        case .stop:
            try values.encode(Action.stop, forKey: .action)
        case let .preset(presetId):
            try values.encode(Action.preset, forKey: .action)
            try values.encode(presetId, forKey: .presetId)
        case .sweep360:
            try values.encode(Action.sweep360, forKey: .action)
        case .calibrate:
            try values.encode(Action.calibrate, forKey: .action)
        }
    }
}

public enum EventKind: String, Codable, Sendable, Hashable {
    case motion
    case person
    case pet
    case vehicle
    case ring
    case sound
    case crying
    case cameraOffline = "camera_offline"
    case cameraOnline = "camera_online"
    case batteryLow = "battery_low"
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

public struct PtzCommandRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let command: PtzCommand

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case command
    }

    public init(cameraId: CameraId, command: PtzCommand) {
        self.cameraId = cameraId
        self.command = command
    }
}

public struct PtzCommandResponse: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let accepted: Bool
    public let message: String?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case accepted
        case message
    }

    public init(cameraId: CameraId, accepted: Bool = false, message: String? = nil) {
        self.cameraId = cameraId
        self.accepted = accepted
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cameraId = try values.decode(CameraId.self, forKey: .cameraId)
        accepted = try values.decodeDefaultIfMissing(Bool.self, forKey: .accepted, default: false)
        message = try values.decodeIfPresent(String.self, forKey: .message)
    }
}

public struct EventRecord: Codable, Sendable, Hashable {
    public let id: String
    public let cameraId: CameraId
    public let kind: EventKind
    public let occurredAtMs: UInt64
    public let durationMs: UInt64?
    public let label: String?
    public let confidence: Float?
    public let thumbnailUrl: String?
    public let recordingId: String?
    public let acknowledged: Bool

    private enum CodingKeys: String, CodingKey {
        case id
        case cameraId = "camera_id"
        case kind
        case occurredAtMs = "occurred_at_ms"
        case durationMs = "duration_ms"
        case label
        case confidence
        case thumbnailUrl = "thumbnail_url"
        case recordingId = "recording_id"
        case acknowledged
    }

    public init(
        id: String,
        cameraId: CameraId,
        kind: EventKind,
        occurredAtMs: UInt64,
        durationMs: UInt64? = nil,
        label: String? = nil,
        confidence: Float? = nil,
        thumbnailUrl: String? = nil,
        recordingId: String? = nil,
        acknowledged: Bool = false
    ) {
        self.id = id
        self.cameraId = cameraId
        self.kind = kind
        self.occurredAtMs = occurredAtMs
        self.durationMs = durationMs
        self.label = label
        self.confidence = confidence
        self.thumbnailUrl = thumbnailUrl
        self.recordingId = recordingId
        self.acknowledged = acknowledged
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        id = try values.decode(String.self, forKey: .id)
        cameraId = try values.decode(CameraId.self, forKey: .cameraId)
        kind = try values.decode(EventKind.self, forKey: .kind)
        occurredAtMs = try values.decode(UInt64.self, forKey: .occurredAtMs)
        durationMs = try values.decodeIfPresent(UInt64.self, forKey: .durationMs)
        label = try values.decodeIfPresent(String.self, forKey: .label)
        confidence = try values.decodeIfPresent(Float.self, forKey: .confidence)
        thumbnailUrl = try values.decodeIfPresent(String.self, forKey: .thumbnailUrl)
        recordingId = try values.decodeIfPresent(String.self, forKey: .recordingId)
        acknowledged = try values.decodeDefaultIfMissing(Bool.self, forKey: .acknowledged, default: false)
    }
}

public struct EventQuery: Codable, Sendable, Hashable {
    public let cameraId: CameraId?
    public let kind: EventKind?
    public let sinceMs: UInt64?
    public let untilMs: UInt64?
    public let limit: UInt32?
    public let cursor: String?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case kind
        case sinceMs = "since_ms"
        case untilMs = "until_ms"
        case limit
        case cursor
    }

    public init(
        cameraId: CameraId? = nil,
        kind: EventKind? = nil,
        sinceMs: UInt64? = nil,
        untilMs: UInt64? = nil,
        limit: UInt32? = nil,
        cursor: String? = nil
    ) {
        self.cameraId = cameraId
        self.kind = kind
        self.sinceMs = sinceMs
        self.untilMs = untilMs
        self.limit = limit
        self.cursor = cursor
    }
}

public struct EventListResponse: Codable, Sendable, Hashable {
    public let events: [EventRecord]
    public let nextCursor: String?

    private enum CodingKeys: String, CodingKey {
        case events
        case nextCursor = "next_cursor"
    }

    public init(events: [EventRecord] = [], nextCursor: String? = nil) {
        self.events = events
        self.nextCursor = nextCursor
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        events = try values.decodeDefaultIfMissing([EventRecord].self, forKey: .events, default: [])
        nextCursor = try values.decodeIfPresent(String.self, forKey: .nextCursor)
    }
}

public struct SdRecording: Codable, Sendable, Hashable {
    public let recordingId: String
    public let cameraId: CameraId
    public let startTimeMs: UInt64
    public let endTimeMs: UInt64
    public let durationMs: UInt64
    public let triggerKind: EventKind?
    public let thumbnailUrl: String?
    public let sizeBytes: UInt64?
    public let storagePath: String?

    private enum CodingKeys: String, CodingKey {
        case recordingId = "recording_id"
        case cameraId = "camera_id"
        case startTimeMs = "start_time_ms"
        case endTimeMs = "end_time_ms"
        case durationMs = "duration_ms"
        case triggerKind = "trigger_kind"
        case thumbnailUrl = "thumbnail_url"
        case sizeBytes = "size_bytes"
        case storagePath = "storage_path"
    }

    public init(
        recordingId: String,
        cameraId: CameraId,
        startTimeMs: UInt64,
        endTimeMs: UInt64,
        durationMs: UInt64,
        triggerKind: EventKind? = nil,
        thumbnailUrl: String? = nil,
        sizeBytes: UInt64? = nil,
        storagePath: String? = nil
    ) {
        self.recordingId = recordingId
        self.cameraId = cameraId
        self.startTimeMs = startTimeMs
        self.endTimeMs = endTimeMs
        self.durationMs = durationMs
        self.triggerKind = triggerKind
        self.thumbnailUrl = thumbnailUrl
        self.sizeBytes = sizeBytes
        self.storagePath = storagePath
    }
}

public struct SdRecordingListRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let fromMs: UInt64?
    public let toMs: UInt64?
    public let limit: UInt32?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case fromMs = "from_ms"
        case toMs = "to_ms"
        case limit
    }

    public init(cameraId: CameraId, fromMs: UInt64? = nil, toMs: UInt64? = nil, limit: UInt32? = nil) {
        self.cameraId = cameraId
        self.fromMs = fromMs
        self.toMs = toMs
        self.limit = limit
    }
}

public struct SdRecordingListResponse: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let recordings: [SdRecording]

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case recordings
    }

    public init(cameraId: CameraId, recordings: [SdRecording] = []) {
        self.cameraId = cameraId
        self.recordings = recordings
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        cameraId = try values.decode(CameraId.self, forKey: .cameraId)
        recordings = try values.decodeDefaultIfMissing([SdRecording].self, forKey: .recordings, default: [])
    }
}

public struct SdPlaybackStartRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let recordingId: String
    public let startOffsetMs: UInt64?
    public let storagePath: String?

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case recordingId = "recording_id"
        case startOffsetMs = "start_offset_ms"
        case storagePath = "storage_path"
    }

    public init(
        cameraId: CameraId,
        recordingId: String,
        startOffsetMs: UInt64? = nil,
        storagePath: String? = nil
    ) {
        self.cameraId = cameraId
        self.recordingId = recordingId
        self.startOffsetMs = startOffsetMs
        self.storagePath = storagePath
    }
}

public struct SdPlaybackStopRequest: Codable, Sendable, Hashable {
    public let cameraId: CameraId
    public let sessionId: String

    private enum CodingKeys: String, CodingKey {
        case cameraId = "camera_id"
        case sessionId = "session_id"
    }

    public init(cameraId: CameraId, sessionId: String) {
        self.cameraId = cameraId
        self.sessionId = sessionId
    }
}

public struct SdPlaybackSession: Codable, Sendable, Hashable {
    public let sessionId: String
    public let cameraId: CameraId
    public let recordingId: String
    public let streamId: UInt32
    public let startedAtMs: UInt64

    private enum CodingKeys: String, CodingKey {
        case sessionId = "session_id"
        case cameraId = "camera_id"
        case recordingId = "recording_id"
        case streamId = "stream_id"
        case startedAtMs = "started_at_ms"
    }

    public init(
        sessionId: String,
        cameraId: CameraId,
        recordingId: String,
        streamId: UInt32,
        startedAtMs: UInt64
    ) {
        self.sessionId = sessionId
        self.cameraId = cameraId
        self.recordingId = recordingId
        self.streamId = streamId
        self.startedAtMs = startedAtMs
    }
}

public enum TwoFactorMethod: String, Codable, Sendable, Hashable {
    case email
    case sms
    case authenticatorApp = "authenticator_app"
    case unknown

    public init(from decoder: Decoder) throws {
        let rawValue = try decoder.singleValueContainer().decode(String.self)
        self = Self(rawValue: rawValue) ?? .unknown
    }
}

public struct CaptchaChallenge: Codable, Sendable, Hashable {
    public let challengeId: String
    public let imageBase64: String
    public let mimeType: String
    public let expiresAtMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case challengeId = "challenge_id"
        case imageBase64 = "image_base64"
        case mimeType = "mime_type"
        case expiresAtMs = "expires_at_ms"
    }

    public init(challengeId: String, imageBase64: String, mimeType: String, expiresAtMs: UInt64? = nil) {
        self.challengeId = challengeId
        self.imageBase64 = imageBase64
        self.mimeType = mimeType
        self.expiresAtMs = expiresAtMs
    }
}

public struct TwoFactorChallenge: Codable, Sendable, Hashable {
    public let challengeId: String
    public let method: TwoFactorMethod
    public let destinationHint: String?
    public let expiresAtMs: UInt64?

    private enum CodingKeys: String, CodingKey {
        case challengeId = "challenge_id"
        case method
        case destinationHint = "destination_hint"
        case expiresAtMs = "expires_at_ms"
    }

    public init(
        challengeId: String,
        method: TwoFactorMethod,
        destinationHint: String? = nil,
        expiresAtMs: UInt64? = nil
    ) {
        self.challengeId = challengeId
        self.method = method
        self.destinationHint = destinationHint
        self.expiresAtMs = expiresAtMs
    }
}

public enum AuthState: Codable, Sendable, Hashable {
    case unconfigured
    case connecting
    case authenticated(sessionExpiresAtMs: UInt64? = nil, authenticatedAtMs: UInt64? = nil)
    case captchaRequired(challenge: CaptchaChallenge)
    case twoFactorRequired(challenge: TwoFactorChallenge)
    case failed(code: String, message: String, retryable: Bool = false)

    private enum CodingKeys: String, CodingKey {
        case state
        case sessionExpiresAtMs = "session_expires_at_ms"
        case authenticatedAtMs = "authenticated_at_ms"
        case challenge
        case code
        case message
        case retryable
    }

    private enum State: String, Codable {
        case unconfigured
        case connecting
        case authenticated
        case captchaRequired = "captcha_required"
        case twoFactorRequired = "two_factor_required"
        case failed
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(State.self, forKey: .state) {
        case .unconfigured:
            self = .unconfigured
        case .connecting:
            self = .connecting
        case .authenticated:
            self = .authenticated(
                sessionExpiresAtMs: try values.decodeIfPresent(UInt64.self, forKey: .sessionExpiresAtMs),
                authenticatedAtMs: try values.decodeIfPresent(UInt64.self, forKey: .authenticatedAtMs)
            )
        case .captchaRequired:
            self = .captchaRequired(challenge: try values.decode(CaptchaChallenge.self, forKey: .challenge))
        case .twoFactorRequired:
            self = .twoFactorRequired(
                challenge: try values.decode(TwoFactorChallenge.self, forKey: .challenge)
            )
        case .failed:
            self = .failed(
                code: try values.decode(String.self, forKey: .code),
                message: try values.decode(String.self, forKey: .message),
                retryable: try values.decodeDefaultIfMissing(Bool.self, forKey: .retryable, default: false)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case .unconfigured:
            try values.encode(State.unconfigured, forKey: .state)
        case .connecting:
            try values.encode(State.connecting, forKey: .state)
        case let .authenticated(sessionExpiresAtMs, authenticatedAtMs):
            try values.encode(State.authenticated, forKey: .state)
            try values.encodeIfPresent(sessionExpiresAtMs, forKey: .sessionExpiresAtMs)
            try values.encodeIfPresent(authenticatedAtMs, forKey: .authenticatedAtMs)
        case let .captchaRequired(challenge):
            try values.encode(State.captchaRequired, forKey: .state)
            try values.encode(challenge, forKey: .challenge)
        case let .twoFactorRequired(challenge):
            try values.encode(State.twoFactorRequired, forKey: .state)
            try values.encode(challenge, forKey: .challenge)
        case let .failed(code, message, retryable):
            try values.encode(State.failed, forKey: .state)
            try values.encode(code, forKey: .code)
            try values.encode(message, forKey: .message)
            try values.encode(retryable, forKey: .retryable)
        }
    }
}

public struct AuthStatusResponse: Codable, Sendable, Hashable {
    public let auth: AuthState
    public let bridgeConnected: Bool
    public let updatedAtMs: UInt64

    private enum CodingKeys: String, CodingKey {
        case auth
        case bridgeConnected = "bridge_connected"
        case updatedAtMs = "updated_at_ms"
    }

    public init(auth: AuthState, bridgeConnected: Bool = false, updatedAtMs: UInt64) {
        self.auth = auth
        self.bridgeConnected = bridgeConnected
        self.updatedAtMs = updatedAtMs
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        auth = try values.decode(AuthState.self, forKey: .auth)
        bridgeConnected = try values.decodeDefaultIfMissing(Bool.self, forKey: .bridgeConnected, default: false)
        updatedAtMs = try values.decode(UInt64.self, forKey: .updatedAtMs)
    }
}

public enum AuthChallengeSubmission: Codable, Sendable, Hashable, CustomStringConvertible, CustomDebugStringConvertible {
    case captcha(challengeId: String, answer: String)
    case twoFactor(challengeId: String, code: String)

    private enum CodingKeys: String, CodingKey {
        case kind
        case challengeId = "challenge_id"
        case answer
        case code
    }

    private enum Kind: String, Codable {
        case captcha
        case twoFactor = "two_factor"
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        switch try values.decode(Kind.self, forKey: .kind) {
        case .captcha:
            self = .captcha(
                challengeId: try values.decode(String.self, forKey: .challengeId),
                answer: try values.decode(String.self, forKey: .answer)
            )
        case .twoFactor:
            self = .twoFactor(
                challengeId: try values.decode(String.self, forKey: .challengeId),
                code: try values.decode(String.self, forKey: .code)
            )
        }
    }

    public func encode(to encoder: Encoder) throws {
        var values = encoder.container(keyedBy: CodingKeys.self)
        switch self {
        case let .captcha(challengeId, answer):
            try values.encode(Kind.captcha, forKey: .kind)
            try values.encode(challengeId, forKey: .challengeId)
            try values.encode(answer, forKey: .answer)
        case let .twoFactor(challengeId, code):
            try values.encode(Kind.twoFactor, forKey: .kind)
            try values.encode(challengeId, forKey: .challengeId)
            try values.encode(code, forKey: .code)
        }
    }

    public var description: String {
        switch self {
        case let .captcha(challengeId, _):
            "captcha(challengeId: \(challengeId), answer: <redacted>)"
        case let .twoFactor(challengeId, _):
            "twoFactor(challengeId: \(challengeId), code: <redacted>)"
        }
    }

    public var debugDescription: String { description }
}

public struct AuthChallengeResponse: Codable, Sendable, Hashable {
    public let accepted: Bool
    public let auth: AuthState
    public let message: String?

    private enum CodingKeys: String, CodingKey {
        case accepted
        case auth
        case message
    }

    public init(accepted: Bool = false, auth: AuthState, message: String? = nil) {
        self.accepted = accepted
        self.auth = auth
        self.message = message
    }

    public init(from decoder: Decoder) throws {
        let values = try decoder.container(keyedBy: CodingKeys.self)
        accepted = try values.decodeDefaultIfMissing(Bool.self, forKey: .accepted, default: false)
        auth = try values.decode(AuthState.self, forKey: .auth)
        message = try values.decodeIfPresent(String.self, forKey: .message)
    }
}
