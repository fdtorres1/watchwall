//! Hub-Bridge loopback IPC contracts.
use crate::{
    AuthChallengeSubmission, AuthState, BatterySolarTelemetry, CameraCapability, CameraId,
    EventRecord, MediaCodec, PowerMode, PtzCommandResponse, SdPlaybackSession,
    SdPlaybackStartRequest, SdRecordingListRequest, SdRecordingListResponse, SnapshotMetadata,
    StreamProfile,
};
use serde::{Deserialize, Serialize};

/// Default loopback host the bridge IPC listens on.
pub const DEFAULT_BRIDGE_IPC_HOST: &str = "127.0.0.1";
/// Default loopback port the bridge IPC listens on.
pub const DEFAULT_BRIDGE_IPC_PORT: u16 = 8792;
/// Default WebSocket path of the bridge IPC endpoint.
pub const DEFAULT_BRIDGE_IPC_PATH: &str = "/ipc";

/// Machine-readable bridge error category.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum BridgeErrorCode {
    /// Bridge is not authenticated with the vendor.
    NotAuthenticated,
    /// An authentication challenge must be answered.
    ChallengeRequired,
    /// Camera is unknown to the bridge.
    CameraNotFound,
    /// Operation is unsupported for this camera.
    UnsupportedOperation,
    /// Camera is already streaming elsewhere.
    StreamBusy,
    /// Operation timed out.
    Timeout,
    /// Upstream vendor service failed.
    UpstreamError,
    /// Internal bridge error.
    Internal,
    /// Unrecognized error code.
    #[serde(other)]
    Unknown,
}

/// Error payload sent by the bridge.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct BridgeError {
    /// Error category.
    pub code: BridgeErrorCode,
    /// Human-readable message.
    pub message: String,
    /// Whether retrying may succeed.
    #[serde(default)]
    pub retryable: bool,
}

impl BridgeError {
    /// Construct a bridge error.
    pub fn new(code: BridgeErrorCode, message: impl Into<String>, retryable: bool) -> Self {
        Self {
            code,
            message: message.into(),
            retryable,
        }
    }
}

/// Camera description reported by the bridge.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct BridgeCameraDescriptor {
    /// Camera identifier.
    pub id: CameraId,
    /// Display name.
    pub name: String,
    /// Hardware model.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Power source.
    pub power_mode: PowerMode,
    /// Supported capabilities.
    #[serde(default)]
    pub capabilities: Vec<CameraCapability>,
    /// Battery and solar telemetry, if applicable.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub battery_solar: Option<BatterySolarTelemetry>,
    /// Whether the camera is online.
    #[serde(default)]
    pub online: bool,
}

/// Hub-to-bridge IPC envelope.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct HubToBridgeEnvelope {
    /// Wire protocol version.
    #[serde(default = "crate::default_protocol_version")]
    pub protocol_version: u32,
    /// Optional correlation id echoed in responses.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// Message body.
    pub message: HubToBridgeMessage,
}

impl HubToBridgeEnvelope {
    /// Wrap a message using the current protocol version.
    pub fn new(request_id: Option<String>, message: HubToBridgeMessage) -> Self {
        Self {
            protocol_version: crate::PROTOCOL_VERSION,
            request_id,
            message,
        }
    }
}

/// Messages the hub sends to the bridge.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum HubToBridgeMessage {
    /// Keepalive ping.
    Ping {
        /// Hub timestamp in milliseconds.
        timestamp_ms: u64,
    },
    /// Request current authentication status.
    GetAuthStatus,
    /// Forward an authentication challenge answer.
    SubmitAuthChallenge {
        /// Challenge submission.
        submission: AuthChallengeSubmission,
    },
    /// Request the camera list.
    ListCameras,
    /// Capture a fresh snapshot.
    RefreshSnapshot {
        /// Target camera.
        camera_id: CameraId,
    },
    /// Start a P2P stream.
    StartP2pStream {
        /// Target camera.
        camera_id: CameraId,
        /// Hub-assigned stream identifier.
        stream_id: u32,
        /// Requested profile.
        profile: StreamProfile,
        /// Idle timeout in seconds.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        idle_timeout_secs: Option<u32>,
    },
    /// Stop a P2P stream.
    StopP2pStream {
        /// Target camera.
        camera_id: CameraId,
        /// Stream identifier.
        stream_id: u32,
    },
    /// Send a PTZ command.
    PtzCommand {
        /// Target camera.
        camera_id: CameraId,
        /// PTZ operation.
        command: crate::events::PtzCommand,
    },
    /// List SD card recordings.
    ListSdRecordings {
        /// Listing request.
        request: SdRecordingListRequest,
    },
    /// Start SD card playback.
    StartSdPlayback {
        /// Hub-assigned stream identifier.
        stream_id: u32,
        /// Playback request.
        request: SdPlaybackStartRequest,
    },
    /// Stop SD card playback.
    StopSdPlayback {
        /// Target camera.
        camera_id: CameraId,
        /// Playback session identifier.
        session_id: String,
        /// Stream identifier.
        stream_id: u32,
    },
    /// Ask the bridge to shut down.
    Shutdown,
}

/// Bridge-to-hub IPC envelope.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct BridgeToHubEnvelope {
    /// Wire protocol version.
    #[serde(default = "crate::default_protocol_version")]
    pub protocol_version: u32,
    /// Correlation id of the originating request, if any.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub request_id: Option<String>,
    /// Message body.
    pub message: BridgeToHubMessage,
}

impl BridgeToHubEnvelope {
    /// Wrap a message using the current protocol version.
    pub fn new(request_id: Option<String>, message: BridgeToHubMessage) -> Self {
        Self {
            protocol_version: crate::PROTOCOL_VERSION,
            request_id,
            message,
        }
    }
}

/// Messages the bridge sends to the hub.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(tag = "type", rename_all = "snake_case")]
pub enum BridgeToHubMessage {
    /// Bridge is ready.
    Ready {
        /// Bridge version string.
        bridge_version: String,
        /// Bridge wire protocol version.
        protocol_version: u32,
        /// Current authentication state.
        auth: AuthState,
        /// Known cameras.
        #[serde(default)]
        cameras: Vec<BridgeCameraDescriptor>,
    },
    /// Reply to a ping.
    Pong {
        /// Echoed hub timestamp in milliseconds.
        timestamp_ms: u64,
        /// Bridge time in milliseconds.
        bridge_time_ms: u64,
    },
    /// Authentication state changed.
    AuthStateChanged {
        /// New authentication state.
        auth: AuthState,
        /// Update time in milliseconds.
        updated_at_ms: u64,
    },
    /// Camera list reply.
    CameraList {
        /// Known cameras.
        #[serde(default)]
        cameras: Vec<BridgeCameraDescriptor>,
    },
    /// A camera's state changed.
    CameraStateUpdated {
        /// Updated camera.
        camera: BridgeCameraDescriptor,
    },
    /// A snapshot was captured.
    SnapshotCaptured {
        /// Snapshot metadata.
        metadata: SnapshotMetadata,
        /// Base64-encoded image bytes.
        image_base64: String,
    },
    /// A P2P stream started.
    P2pStreamStarted {
        /// Target camera.
        camera_id: CameraId,
        /// Stream identifier.
        stream_id: u32,
        /// Active profile.
        profile: StreamProfile,
        /// Video codec, if known.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        video_codec: Option<MediaCodec>,
        /// Audio codec, if known.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        audio_codec: Option<MediaCodec>,
    },
    /// A P2P stream stopped.
    P2pStreamStopped {
        /// Target camera.
        camera_id: CameraId,
        /// Stream identifier.
        stream_id: u32,
        /// Reason for stopping.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// A camera event was pushed.
    PushEvent {
        /// Event record.
        event: EventRecord,
        /// Base64-encoded thumbnail bytes.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thumbnail_base64: Option<String>,
        /// Thumbnail MIME type.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        thumbnail_mime_type: Option<String>,
    },
    /// Result of a PTZ command.
    PtzResult {
        /// PTZ result.
        result: PtzCommandResponse,
    },
    /// SD recording listing reply.
    SdRecordingList {
        /// Listing response.
        response: SdRecordingListResponse,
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
        /// Reason for stopping.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        reason: Option<String>,
    },
    /// An error occurred.
    Error {
        /// Error payload.
        error: BridgeError,
    },
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::{ChargingStatus, EventKind, PtzCommand, SdRecording, PROTOCOL_VERSION};
    use serde::de::DeserializeOwned;
    use std::fmt::Debug;

    fn round_trip<T: Serialize + DeserializeOwned + PartialEq + Debug>(value: &T) {
        let encoded = serde_json::to_string(value).expect("serialize");
        let decoded: T = serde_json::from_str(&encoded).expect("deserialize");
        assert_eq!(&decoded, value);
    }

    fn descriptor() -> BridgeCameraDescriptor {
        BridgeCameraDescriptor {
            id: "cam-porch-solar".to_string(),
            name: "Porch".to_string(),
            model: Some("Synthetic Model".to_string()),
            power_mode: PowerMode::BatterySolar,
            capabilities: vec![CameraCapability::P2P, CameraCapability::SdPlayback],
            battery_solar: Some(BatterySolarTelemetry {
                battery_percent: Some(80),
                charging_status: Some(ChargingStatus::SolarCharging),
                solar_panel_connected: Some(true),
                solar_charging_mw: None,
                temperature_c: None,
                wifi_rssi_dbm: Some(-60),
                updated_at_ms: None,
            }),
            online: true,
        }
    }

    fn snapshot() -> SnapshotMetadata {
        SnapshotMetadata {
            camera_id: "cam-porch-solar".to_string(),
            captured_at_ms: 1_700_000_000_000,
            content_type: "image/jpeg".to_string(),
            byte_len: 4,
            width: None,
            height: None,
            etag: None,
        }
    }

    fn event() -> EventRecord {
        EventRecord {
            id: "evt-1".to_string(),
            camera_id: "cam-porch-solar".to_string(),
            kind: EventKind::Person,
            occurred_at_ms: 1_700_000_000_000,
            duration_ms: None,
            label: None,
            confidence: Some(0.25),
            thumbnail_url: None,
            recording_id: None,
            acknowledged: false,
        }
    }

    fn start_request() -> SdPlaybackStartRequest {
        SdPlaybackStartRequest {
            camera_id: "cam-living-room".to_string(),
            recording_id: "rec-1".to_string(),
            start_offset_ms: Some(1000),
            storage_path: None,
        }
    }

    fn auth() -> AuthState {
        AuthState::Authenticated {
            session_expires_at_ms: None,
            authenticated_at_ms: None,
        }
    }

    fn session() -> SdPlaybackSession {
        SdPlaybackSession {
            session_id: "sess-1".to_string(),
            camera_id: "cam-living-room".to_string(),
            recording_id: "rec-1".to_string(),
            stream_id: 4,
            started_at_ms: 1,
        }
    }

    #[test]
    fn descriptor_round_trips() {
        round_trip(&descriptor());
        let minimal: BridgeCameraDescriptor =
            serde_json::from_str(r#"{"id":"cam-living-room","name":"n","power_mode":"wired"}"#)
                .expect("minimal descriptor");
        assert!(!minimal.online);
        assert!(minimal.capabilities.is_empty());
    }

    #[test]
    fn hub_to_bridge_messages_round_trip() {
        let messages = vec![
            HubToBridgeMessage::Ping { timestamp_ms: 1 },
            HubToBridgeMessage::GetAuthStatus,
            HubToBridgeMessage::SubmitAuthChallenge {
                submission: AuthChallengeSubmission::Captcha {
                    challenge_id: "ch-1".to_string(),
                    answer: "abcd".to_string(),
                },
            },
            HubToBridgeMessage::ListCameras,
            HubToBridgeMessage::RefreshSnapshot {
                camera_id: "cam-porch-solar".to_string(),
            },
            HubToBridgeMessage::StartP2pStream {
                camera_id: "cam-porch-solar".to_string(),
                stream_id: 2,
                profile: StreamProfile::P2PHd,
                idle_timeout_secs: Some(60),
            },
            HubToBridgeMessage::StopP2pStream {
                camera_id: "cam-porch-solar".to_string(),
                stream_id: 2,
            },
            HubToBridgeMessage::PtzCommand {
                camera_id: "cam-living-room".to_string(),
                command: PtzCommand::Stop,
            },
            HubToBridgeMessage::ListSdRecordings {
                request: SdRecordingListRequest {
                    camera_id: "cam-living-room".to_string(),
                    from_ms: Some(1),
                    to_ms: None,
                    limit: Some(10),
                },
            },
            HubToBridgeMessage::StartSdPlayback {
                stream_id: 4,
                request: start_request(),
            },
            HubToBridgeMessage::StopSdPlayback {
                camera_id: "cam-living-room".to_string(),
                session_id: "sess-1".to_string(),
                stream_id: 4,
            },
            HubToBridgeMessage::Shutdown,
        ];
        assert_eq!(messages.len(), 12);
        for message in messages {
            round_trip(&HubToBridgeEnvelope::new(
                Some("req-1".to_string()),
                message.clone(),
            ));
            round_trip(&HubToBridgeEnvelope::new(None, message));
        }
    }

    #[test]
    fn bridge_to_hub_messages_round_trip() {
        let messages = vec![
            BridgeToHubMessage::Ready {
                bridge_version: "0.1.0".to_string(),
                protocol_version: PROTOCOL_VERSION,
                auth: auth(),
                cameras: vec![descriptor()],
            },
            BridgeToHubMessage::Pong {
                timestamp_ms: 1,
                bridge_time_ms: 2,
            },
            BridgeToHubMessage::AuthStateChanged {
                auth: AuthState::Connecting,
                updated_at_ms: 3,
            },
            BridgeToHubMessage::CameraList {
                cameras: vec![descriptor()],
            },
            BridgeToHubMessage::CameraStateUpdated {
                camera: descriptor(),
            },
            BridgeToHubMessage::SnapshotCaptured {
                metadata: snapshot(),
                image_base64: "AAECAw==".to_string(),
            },
            BridgeToHubMessage::P2pStreamStarted {
                camera_id: "cam-porch-solar".to_string(),
                stream_id: 2,
                profile: StreamProfile::P2P,
                video_codec: Some(MediaCodec::H264),
                audio_codec: Some(MediaCodec::Aac),
            },
            BridgeToHubMessage::P2pStreamStopped {
                camera_id: "cam-porch-solar".to_string(),
                stream_id: 2,
                reason: Some("idle".to_string()),
            },
            BridgeToHubMessage::PushEvent {
                event: event(),
                thumbnail_base64: Some("AAEC".to_string()),
                thumbnail_mime_type: Some("image/jpeg".to_string()),
            },
            BridgeToHubMessage::PtzResult {
                result: PtzCommandResponse {
                    camera_id: "cam-living-room".to_string(),
                    accepted: true,
                    message: None,
                },
            },
            BridgeToHubMessage::SdRecordingList {
                response: SdRecordingListResponse {
                    camera_id: "cam-living-room".to_string(),
                    recordings: Vec::<SdRecording>::new(),
                },
            },
            BridgeToHubMessage::SdPlaybackStarted { session: session() },
            BridgeToHubMessage::SdPlaybackStopped {
                camera_id: "cam-living-room".to_string(),
                session_id: "sess-1".to_string(),
                stream_id: 4,
                reason: None,
            },
            BridgeToHubMessage::Error {
                error: BridgeError::new(BridgeErrorCode::StreamBusy, "busy", true),
            },
        ];
        assert_eq!(messages.len(), 14);
        for message in messages {
            round_trip(&BridgeToHubEnvelope::new(
                Some("req-2".to_string()),
                message.clone(),
            ));
            round_trip(&BridgeToHubEnvelope::new(None, message));
        }
    }

    #[test]
    fn omitted_protocol_version_defaults() {
        let hub: HubToBridgeEnvelope =
            serde_json::from_str(r#"{"message":{"type":"shutdown"}}"#).expect("hub envelope");
        assert_eq!(hub.protocol_version, PROTOCOL_VERSION);
        assert_eq!(hub.request_id, None);
        let bridge: BridgeToHubEnvelope = serde_json::from_str(
            r#"{"message":{"type":"pong","timestamp_ms":1,"bridge_time_ms":2}}"#,
        )
        .expect("bridge envelope");
        assert_eq!(bridge.protocol_version, PROTOCOL_VERSION);
    }

    #[test]
    fn unknown_bridge_error_code_falls_back() {
        let code: BridgeErrorCode = serde_json::from_str(r#""mystery""#).expect("code");
        assert_eq!(code, BridgeErrorCode::Unknown);
        let error: BridgeError =
            serde_json::from_str(r#"{"code":"mystery","message":"m"}"#).expect("error");
        assert_eq!(error.code, BridgeErrorCode::Unknown);
        assert!(!error.retryable);
    }
}
