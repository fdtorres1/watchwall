//! REST and WebSocket API contracts between the hub and its clients.
use crate::{
    AuthChallengeSubmission, AuthState, CameraId, CameraInfo, EventRecord, PtzCommandResponse,
    SdPlaybackSession, SdPlaybackStartRequest, SdPlaybackStopRequest, SnapshotMetadata,
    StreamProfile, StreamState, StreamTelemetry,
};
use serde::{Deserialize, Serialize};

/// Default loopback bind address of the WatchWall hub.
pub const DEFAULT_HUB_BIND_ADDR: &str = "127.0.0.1:8791";

/// Machine-readable API error category.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ApiErrorCode {
    /// Caller is not authorized.
    Unauthorized,
    /// Requested resource does not exist.
    NotFound,
    /// Request was malformed or invalid.
    InvalidRequest,
    /// Request conflicts with current state.
    Conflict,
    /// Camera lacks the requested capability.
    UnsupportedCapability,
    /// The bridge is not connected.
    BridgeUnavailable,
    /// The camera is offline.
    CameraOffline,
    /// Operation timed out.
    Timeout,
    /// Internal hub error.
    Internal,
    /// Unrecognized error code.
    #[serde(other)]
    Unknown,
}

/// Error payload returned by REST and WebSocket APIs.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct ApiError {
    /// Error category.
    pub code: ApiErrorCode,
    /// Human-readable message.
    pub message: String,
    /// Optional extra detail.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub details: Option<String>,
}

impl ApiError {
    /// Construct an error without details.
    pub fn new(code: ApiErrorCode, message: impl Into<String>) -> Self {
        Self {
            code,
            message: message.into(),
            details: None,
        }
    }

    /// Attach extra detail to the error.
    pub fn with_details(mut self, details: impl Into<String>) -> Self {
        self.details = Some(details.into());
        self
    }
}

/// Response listing known cameras.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct CameraListResponse {
    /// Known cameras.
    #[serde(default)]
    pub cameras: Vec<CameraInfo>,
}

/// Request to start a stream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct StreamStartRequest {
    /// Target camera.
    pub camera_id: CameraId,
    /// Preferred stream profile.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub profile: Option<StreamProfile>,
    /// Idle timeout in seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_timeout_secs: Option<u32>,
}

/// Response to a stream start request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct StreamStartResponse {
    /// Target camera.
    pub camera_id: CameraId,
    /// Assigned stream identifier.
    pub stream_id: u32,
    /// Selected stream profile.
    pub profile: StreamProfile,
    /// Current stream state.
    pub state: StreamState,
}

/// Request to stop a stream.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct StreamStopRequest {
    /// Target camera.
    pub camera_id: CameraId,
    /// Specific stream to stop, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_id: Option<u32>,
}

/// Response to a stream stop request.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct StreamStopResponse {
    /// Target camera.
    pub camera_id: CameraId,
    /// Whether the upstream stream was stopped.
    pub stopped: bool,
    /// Viewers still attached.
    pub active_viewers: u32,
}

/// Response to a snapshot refresh.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SnapshotRefreshResponse {
    /// Metadata of the refreshed snapshot.
    pub snapshot: SnapshotMetadata,
}

/// Client-to-hub WebSocket envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct WsClientEnvelope {
    /// Wire protocol version.
    #[serde(default = "crate::default_protocol_version")]
    pub protocol_version: u32,
    /// Optional correlation id echoed in responses.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// Message body.
    pub message: WsClientMessage,
}

impl WsClientEnvelope {
    /// Wrap a message using the current protocol version.
    pub fn new(request_id: Option<String>, message: WsClientMessage) -> Self {
        Self {
            protocol_version: crate::PROTOCOL_VERSION,
            request_id,
            message,
        }
    }
}

/// Messages a client sends to the hub over WebSocket.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum WsClientMessage {
    /// Keepalive ping.
    Ping {
        /// Client timestamp in milliseconds.
        timestamp_ms: u64,
    },
    /// Subscribe to a camera stream.
    SubscribeStream {
        /// Target camera.
        camera_id: CameraId,
        /// Preferred stream profile.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        profile: Option<StreamProfile>,
        /// Idle timeout in seconds.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        idle_timeout_secs: Option<u32>,
    },
    /// Unsubscribe from a camera stream.
    UnsubscribeStream {
        /// Target camera.
        camera_id: CameraId,
        /// Specific stream, if any.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        stream_id: Option<u32>,
    },
    /// Subscribe to events; empty means all cameras.
    SubscribeEvents {
        /// Cameras to filter on.
        #[serde(default)]
        camera_ids: Vec<CameraId>,
    },
    /// Stop receiving events.
    UnsubscribeEvents,
    /// Send a PTZ command.
    PtzCommand {
        /// Target camera.
        camera_id: CameraId,
        /// PTZ operation.
        command: crate::events::PtzCommand,
    },
    /// Start SD card playback.
    StartSdPlayback {
        /// Playback request.
        request: SdPlaybackStartRequest,
    },
    /// Stop SD card playback.
    StopSdPlayback {
        /// Stop request.
        request: SdPlaybackStopRequest,
    },
    /// Submit an authentication challenge answer.
    SubmitAuthChallenge {
        /// Challenge submission.
        submission: AuthChallengeSubmission,
    },
}

/// Hub-to-client WebSocket envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct WsServerEnvelope {
    /// Wire protocol version.
    #[serde(default = "crate::default_protocol_version")]
    pub protocol_version: u32,
    /// Correlation id of the originating request, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// Message body.
    pub message: WsServerMessage,
}

impl WsServerEnvelope {
    /// Wrap a message using the current protocol version.
    pub fn new(request_id: Option<String>, message: WsServerMessage) -> Self {
        Self {
            protocol_version: crate::PROTOCOL_VERSION,
            request_id,
            message,
        }
    }
}

/// Messages the hub sends to a client over WebSocket.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum WsServerMessage {
    /// Initial greeting with current state.
    Hello {
        /// Hub version string.
        hub_version: String,
        /// Hub wire protocol version.
        protocol_version: u32,
        /// Known cameras.
        #[serde(default)]
        cameras: Vec<CameraInfo>,
        /// Current authentication state.
        auth: AuthState,
    },
    /// Reply to a ping.
    Pong {
        /// Echoed client timestamp in milliseconds.
        timestamp_ms: u64,
        /// Hub time in milliseconds.
        server_time_ms: u64,
    },
    /// Stream subscription confirmed.
    StreamSubscribed {
        /// Target camera.
        camera_id: CameraId,
        /// Assigned stream identifier.
        stream_id: u32,
        /// Selected profile.
        profile: StreamProfile,
        /// Current stream state.
        state: StreamState,
    },
    /// Stream subscription ended.
    StreamUnsubscribed {
        /// Target camera.
        camera_id: CameraId,
        /// Stream identifier.
        stream_id: u32,
    },
    /// Camera inventory entry changed.
    CameraUpdated {
        /// Updated camera.
        camera: CameraInfo,
    },
    /// Stream telemetry changed.
    StreamTelemetryUpdated {
        /// Target camera.
        camera_id: CameraId,
        /// Latest telemetry.
        telemetry: StreamTelemetry,
    },
    /// A snapshot was refreshed.
    SnapshotUpdated {
        /// Snapshot metadata.
        snapshot: SnapshotMetadata,
    },
    /// A camera event arrived.
    EventReceived {
        /// Event record.
        event: EventRecord,
    },
    /// Result of a PTZ command.
    PtzResult {
        /// PTZ result.
        result: PtzCommandResponse,
    },
    /// SD playback started.
    SdPlaybackStarted {
        /// Playback session.
        session: SdPlaybackSession,
    },
    /// SD playback stopped.
    SdPlaybackStopped {
        /// Target camera.
        camera_id: CameraId,
        /// Playback session identifier.
        session_id: String,
        /// Stream identifier.
        stream_id: u32,
    },
    /// Authentication state changed.
    AuthStateChanged {
        /// New authentication state.
        auth: AuthState,
        /// Whether the bridge is connected.
        #[serde(default)]
        bridge_connected: bool,
        /// Update time in milliseconds.
        updated_at_ms: u64,
    },
    /// An error occurred.
    Error {
        /// Error payload.
        error: ApiError,
    },
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{
        CameraCapability, EventKind, PowerMode, PtzCommand, PtzDirection, PROTOCOL_VERSION,
    };
    use serde::de::DeserializeOwned;
    use std::fmt::Debug;

    fn round_trip<T: Serialize + DeserializeOwned + PartialEq + Debug>(value: &T) {
        let encoded = serde_json::to_string(value).expect("serialize");
        let decoded: T = serde_json::from_str(&encoded).expect("deserialize");
        assert_eq!(&decoded, value);
    }

    fn telemetry() -> StreamTelemetry {
        StreamTelemetry {
            state: StreamState::Live,
            active_profile: Some(StreamProfile::P2P),
            stream_id: Some(7),
            video_codec: None,
            audio_codec: None,
            width: Some(1920),
            height: Some(1080),
            fps: Some(15.0),
            bitrate_kbps: Some(2048),
            last_frame_age_ms: Some(40),
            viewer_count: 1,
            updated_at_ms: Some(1_700_000_000_000),
        }
    }

    fn camera() -> CameraInfo {
        CameraInfo {
            id: "cam-living-room".to_string(),
            name: "Living Room".to_string(),
            model: None,
            power_mode: PowerMode::Wired,
            capabilities: vec![CameraCapability::Rtsp, CameraCapability::Ptz],
            preferred_profile: StreamProfile::Rtsp,
            stream: telemetry(),
            battery_solar: None,
            last_snapshot_at_ms: None,
            idle_sleep_timeout_secs: None,
            enabled: true,
        }
    }

    fn snapshot() -> SnapshotMetadata {
        SnapshotMetadata {
            camera_id: "cam-porch-solar".to_string(),
            captured_at_ms: 1_700_000_000_000,
            content_type: "image/jpeg".to_string(),
            byte_len: 1024,
            width: Some(640),
            height: Some(360),
            etag: None,
        }
    }

    fn event() -> EventRecord {
        EventRecord {
            id: "evt-1".to_string(),
            camera_id: "cam-porch-solar".to_string(),
            kind: EventKind::Motion,
            occurred_at_ms: 1_700_000_000_000,
            duration_ms: None,
            label: None,
            confidence: Some(0.5),
            thumbnail_url: None,
            recording_id: None,
            acknowledged: false,
        }
    }

    fn auth() -> AuthState {
        AuthState::Authenticated {
            session_expires_at_ms: None,
            authenticated_at_ms: Some(1),
        }
    }

    fn playback_session() -> SdPlaybackSession {
        SdPlaybackSession {
            session_id: "sess-1".to_string(),
            camera_id: "cam-living-room".to_string(),
            recording_id: "rec-1".to_string(),
            stream_id: 9,
            started_at_ms: 1,
        }
    }

    #[test]
    fn rest_dtos_round_trip() {
        round_trip(&ApiError::new(ApiErrorCode::NotFound, "missing").with_details("cam-x"));
        round_trip(&ApiError::new(ApiErrorCode::Internal, "boom"));
        round_trip(&CameraListResponse {
            cameras: vec![camera()],
        });
        round_trip(&StreamStartRequest {
            camera_id: "cam-living-room".to_string(),
            profile: Some(StreamProfile::P2PHd),
            idle_timeout_secs: Some(30),
        });
        round_trip(&StreamStartRequest {
            camera_id: "cam-living-room".to_string(),
            profile: None,
            idle_timeout_secs: None,
        });
        round_trip(&StreamStartResponse {
            camera_id: "cam-living-room".to_string(),
            stream_id: 1,
            profile: StreamProfile::Rtsp,
            state: StreamState::Connecting,
        });
        round_trip(&StreamStopRequest {
            camera_id: "cam-living-room".to_string(),
            stream_id: Some(1),
        });
        round_trip(&StreamStopResponse {
            camera_id: "cam-living-room".to_string(),
            stopped: true,
            active_viewers: 2,
        });
        round_trip(&SnapshotRefreshResponse {
            snapshot: snapshot(),
        });
    }

    #[test]
    fn ws_client_messages_round_trip() {
        let messages = vec![
            WsClientMessage::Ping { timestamp_ms: 5 },
            WsClientMessage::SubscribeStream {
                camera_id: "cam-living-room".to_string(),
                profile: Some(StreamProfile::P2P),
                idle_timeout_secs: Some(20),
            },
            WsClientMessage::UnsubscribeStream {
                camera_id: "cam-living-room".to_string(),
                stream_id: Some(3),
            },
            WsClientMessage::SubscribeEvents {
                camera_ids: vec!["cam-porch-solar".to_string()],
            },
            WsClientMessage::UnsubscribeEvents,
            WsClientMessage::PtzCommand {
                camera_id: "cam-living-room".to_string(),
                command: PtzCommand::Step {
                    direction: PtzDirection::Left,
                    duration_ms: Some(200),
                    speed: None,
                },
            },
            WsClientMessage::StartSdPlayback {
                request: SdPlaybackStartRequest {
                    camera_id: "cam-living-room".to_string(),
                    recording_id: "rec-1".to_string(),
                    start_offset_ms: None,
                    storage_path: None,
                },
            },
            WsClientMessage::StopSdPlayback {
                request: SdPlaybackStopRequest {
                    camera_id: "cam-living-room".to_string(),
                    session_id: "sess-1".to_string(),
                },
            },
            WsClientMessage::SubmitAuthChallenge {
                submission: AuthChallengeSubmission::TwoFactor {
                    challenge_id: "ch-1".to_string(),
                    code: "123456".to_string(),
                },
            },
        ];
        assert_eq!(messages.len(), 9);
        for message in messages {
            round_trip(&WsClientEnvelope::new(
                Some("req-1".to_string()),
                message.clone(),
            ));
            round_trip(&WsClientEnvelope::new(None, message));
        }
    }

    #[test]
    fn ws_server_messages_round_trip() {
        let messages = vec![
            WsServerMessage::Hello {
                hub_version: "0.1.0".to_string(),
                protocol_version: PROTOCOL_VERSION,
                cameras: vec![camera()],
                auth: auth(),
            },
            WsServerMessage::Pong {
                timestamp_ms: 1,
                server_time_ms: 2,
            },
            WsServerMessage::StreamSubscribed {
                camera_id: "cam-living-room".to_string(),
                stream_id: 1,
                profile: StreamProfile::Rtsp,
                state: StreamState::Live,
            },
            WsServerMessage::StreamUnsubscribed {
                camera_id: "cam-living-room".to_string(),
                stream_id: 1,
            },
            WsServerMessage::CameraUpdated { camera: camera() },
            WsServerMessage::StreamTelemetryUpdated {
                camera_id: "cam-living-room".to_string(),
                telemetry: telemetry(),
            },
            WsServerMessage::SnapshotUpdated {
                snapshot: snapshot(),
            },
            WsServerMessage::EventReceived { event: event() },
            WsServerMessage::PtzResult {
                result: PtzCommandResponse {
                    camera_id: "cam-living-room".to_string(),
                    accepted: true,
                    message: None,
                },
            },
            WsServerMessage::SdPlaybackStarted {
                session: playback_session(),
            },
            WsServerMessage::SdPlaybackStopped {
                camera_id: "cam-living-room".to_string(),
                session_id: "sess-1".to_string(),
                stream_id: 9,
            },
            WsServerMessage::AuthStateChanged {
                auth: auth(),
                bridge_connected: true,
                updated_at_ms: 10,
            },
            WsServerMessage::Error {
                error: ApiError::new(ApiErrorCode::BridgeUnavailable, "bridge down"),
            },
        ];
        assert_eq!(messages.len(), 13);
        for message in messages {
            round_trip(&WsServerEnvelope::new(
                Some("req-2".to_string()),
                message.clone(),
            ));
            round_trip(&WsServerEnvelope::new(None, message));
        }
    }

    #[test]
    fn omitted_protocol_version_defaults() {
        let client: WsClientEnvelope =
            serde_json::from_str(r#"{"message":{"type":"unsubscribe_events"}}"#)
                .expect("client envelope");
        assert_eq!(client.protocol_version, PROTOCOL_VERSION);
        assert_eq!(client.request_id, None);
        let server: WsServerEnvelope = serde_json::from_str(
            r#"{"message":{"type":"pong","timestamp_ms":1,"server_time_ms":2}}"#,
        )
        .expect("server envelope");
        assert_eq!(server.protocol_version, PROTOCOL_VERSION);
    }

    #[test]
    fn unknown_api_error_code_falls_back() {
        let code: ApiErrorCode = serde_json::from_str(r#""brand_new_code""#).expect("code");
        assert_eq!(code, ApiErrorCode::Unknown);
        let error: ApiError =
            serde_json::from_str(r#"{"code":"nope","message":"m","extra":1}"#).expect("error");
        assert_eq!(error.code, ApiErrorCode::Unknown);
        assert_eq!(error.details, None);
    }
}
