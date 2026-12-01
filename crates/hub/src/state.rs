use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use tokio::sync::{broadcast, RwLock};
use watchwall_protocol::{
    AuthChallengeResponse, AuthChallengeSubmission, AuthState, AuthStatusResponse,
    CameraCapability, CameraId, CameraInfo, EventKind, EventRecord, PowerMode, PtzCommand,
    PtzCommandResponse, SdPlaybackSession, SdPlaybackStartRequest, SdPlaybackStopRequest,
    SdRecordingListRequest, SdRecordingListResponse, SnapshotMetadata, StreamTelemetry,
    WsServerMessage,
};

use crate::config::HubConfig;
use crate::error::HubError;
use crate::media::MediaHub;
use crate::mock::{
    default_mock_cameras, synthetic_jpeg, SyntheticPublisherHandle, SyntheticStreamConfig,
    SyntheticStreamPublisher,
};
use crate::now_unix_ms;
use crate::store::HubStore;

const CONTROL_BUS_CAPACITY: usize = 256;

/// Boxed future helper for object-safe async backend methods on MSRV 1.82.
pub type BoxFuture<'a, T> = Pin<Box<dyn Future<Output = T> + Send + 'a>>;

/// Backend abstraction for operations delegated to an upstream camera bridge (Issue #5).
pub trait CameraBackend: Send + Sync {
    /// Request an on-demand fresh snapshot for `camera`.
    fn refresh_snapshot<'a>(
        &'a self,
        camera: &'a CameraInfo,
    ) -> BoxFuture<'a, Result<(SnapshotMetadata, Vec<u8>), HubError>>;

    /// Forward a PTZ command to `camera`.
    fn send_ptz<'a>(
        &'a self,
        camera: &'a CameraInfo,
        command: PtzCommand,
    ) -> BoxFuture<'a, Result<PtzCommandResponse, HubError>>;

    /// List SD card recordings for `camera`.
    fn list_sd_recordings<'a>(
        &'a self,
        camera: &'a CameraInfo,
        req: SdRecordingListRequest,
    ) -> BoxFuture<'a, Result<SdRecordingListResponse, HubError>>;

    /// Start SD card playback for `camera`.
    fn start_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        req: SdPlaybackStartRequest,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>>;

    /// Stop an active SD card playback session for `camera`.
    fn stop_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<(), HubError>>;

    /// Submit a CAPTCHA or 2FA challenge response to the upstream bridge.
    fn submit_auth_challenge(
        &self,
        submission: AuthChallengeSubmission,
    ) -> BoxFuture<'_, Result<AuthChallengeResponse, HubError>>;
}

/// Default backend when no Node Eufy sidecar bridge is attached.
#[derive(Debug, Default, Clone, Copy)]
pub struct UnbridgedBackend;

impl UnbridgedBackend {
    fn unavailable() -> HubError {
        HubError::BridgeUnavailable("eufy sidecar bridge is not connected".to_string())
    }
}

impl CameraBackend for UnbridgedBackend {
    fn refresh_snapshot<'a>(
        &'a self,
        _camera: &'a CameraInfo,
    ) -> BoxFuture<'a, Result<(SnapshotMetadata, Vec<u8>), HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn send_ptz<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _command: PtzCommand,
    ) -> BoxFuture<'a, Result<PtzCommandResponse, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn list_sd_recordings<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdRecordingListRequest,
    ) -> BoxFuture<'a, Result<SdRecordingListResponse, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn start_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStartRequest,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn stop_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn submit_auth_challenge(
        &self,
        _submission: AuthChallengeSubmission,
    ) -> BoxFuture<'_, Result<AuthChallengeResponse, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }
}

/// Synthetic backend used in `--mock-streams` mode and tests.
#[derive(Debug, Default, Clone, Copy)]
pub struct MockCameraBackend;

impl CameraBackend for MockCameraBackend {
    fn refresh_snapshot<'a>(
        &'a self,
        camera: &'a CameraInfo,
    ) -> BoxFuture<'a, Result<(SnapshotMetadata, Vec<u8>), HubError>> {
        Box::pin(async move {
            let captured_at_ms = now_unix_ms();
            let bytes = synthetic_jpeg(&format!("mock-{}-{captured_at_ms}", camera.id));
            let metadata = SnapshotMetadata {
                camera_id: camera.id.clone(),
                captured_at_ms,
                content_type: "image/jpeg".to_string(),
                byte_len: bytes.len() as u64,
                width: Some(640),
                height: Some(360),
                etag: None,
            };
            Ok((metadata, bytes))
        })
    }

    fn send_ptz<'a>(
        &'a self,
        camera: &'a CameraInfo,
        _command: PtzCommand,
    ) -> BoxFuture<'a, Result<PtzCommandResponse, HubError>> {
        Box::pin(async move {
            if !camera.has_capability(CameraCapability::Ptz) {
                return Err(HubError::UnsupportedCapability(format!(
                    "camera {} does not support ptz",
                    camera.id
                )));
            }
            Ok(PtzCommandResponse {
                camera_id: camera.id.clone(),
                accepted: true,
                message: Some("mock ptz accepted".to_string()),
            })
        })
    }

    fn list_sd_recordings<'a>(
        &'a self,
        camera: &'a CameraInfo,
        _req: SdRecordingListRequest,
    ) -> BoxFuture<'a, Result<SdRecordingListResponse, HubError>> {
        Box::pin(async move {
            if !camera.has_capability(CameraCapability::SdPlayback) {
                return Err(HubError::UnsupportedCapability(format!(
                    "camera {} does not support sd_playback",
                    camera.id
                )));
            }
            Ok(SdRecordingListResponse {
                camera_id: camera.id.clone(),
                recordings: Vec::new(),
            })
        })
    }

    fn start_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStartRequest,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>> {
        Box::pin(async { Err(UnbridgedBackend::unavailable()) })
    }

    fn stop_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Err(UnbridgedBackend::unavailable()) })
    }

    fn submit_auth_challenge(
        &self,
        _submission: AuthChallengeSubmission,
    ) -> BoxFuture<'_, Result<AuthChallengeResponse, HubError>> {
        Box::pin(async { Err(UnbridgedBackend::unavailable()) })
    }
}

/// Broadcast notification routed to subscribed WebSocket clients.
#[derive(Debug, Clone)]
pub struct BroadcastNotice {
    /// Target camera identifier if camera-scoped; `None` for global notices (e.g. auth state).
    pub camera_id: Option<CameraId>,
    /// Server WebSocket message to forward.
    pub message: WsServerMessage,
}

/// Broadcast bus for control/event pushes to connected WebSocket clients.
#[derive(Clone)]
pub struct ControlBus {
    tx: broadcast::Sender<BroadcastNotice>,
}

impl Default for ControlBus {
    fn default() -> Self {
        Self::new()
    }
}

impl ControlBus {
    /// Construct a new broadcast bus.
    pub fn new() -> Self {
        let (tx, _) = broadcast::channel(CONTROL_BUS_CAPACITY);
        Self { tx }
    }

    /// Publish a notice to all active WebSocket listeners (no-op if none exist).
    pub fn publish(&self, camera_id: Option<CameraId>, message: WsServerMessage) {
        let _ = self.tx.send(BroadcastNotice { camera_id, message });
    }

    /// Subscribe to broadcast notices.
    pub fn subscribe(&self) -> broadcast::Receiver<BroadcastNotice> {
        self.tx.subscribe()
    }
}

/// Shared application state passed to Axum HTTP and WebSocket handlers.
pub struct AppState {
    /// Validated runtime configuration.
    pub config: HubConfig,
    /// Persistent SQLite store for cameras, snapshots, and events.
    pub store: HubStore,
    /// In-memory GOP cache and multi-subscriber media fan-out hub.
    pub media: MediaHub,
    /// Broadcast bus for control/event messages.
    pub bus: ControlBus,
    /// Upstream camera/bridge backend.
    pub backend: Arc<dyn CameraBackend>,
    auth_status: RwLock<AuthStatusResponse>,
}

impl AppState {
    /// Build application state with the default [`UnbridgedBackend`].
    pub fn new(config: HubConfig, store: HubStore) -> Self {
        Self::with_backend(config, store, Arc::new(UnbridgedBackend))
    }

    /// Build application state with an explicit [`CameraBackend`].
    pub fn with_backend(
        config: HubConfig,
        store: HubStore,
        backend: Arc<dyn CameraBackend>,
    ) -> Self {
        let media = MediaHub::new(&config);
        let initial_auth = AuthStatusResponse {
            auth: AuthState::Unconfigured,
            bridge_connected: false,
            updated_at_ms: now_unix_ms(),
        };
        Self {
            config,
            store,
            media,
            bus: ControlBus::new(),
            backend,
            auth_status: RwLock::new(initial_auth),
        }
    }

    /// List all known cameras, merging live in-memory stream telemetry.
    pub async fn list_cameras(&self) -> Result<Vec<CameraInfo>, HubError> {
        let mut cameras = self.store.list_cameras().await?;
        for camera in &mut cameras {
            if let Some(telemetry) = self.media.telemetry(&camera.id) {
                camera.stream = telemetry;
            }
        }
        Ok(cameras)
    }

    /// Fetch one camera by id, merging live in-memory stream telemetry.
    pub async fn get_camera(&self, camera_id: &str) -> Result<Option<CameraInfo>, HubError> {
        let Some(mut camera) = self.store.get_camera(camera_id).await? else {
            return Ok(None);
        };
        if let Some(telemetry) = self.media.telemetry(&camera.id) {
            camera.stream = telemetry;
        }
        Ok(Some(camera))
    }

    /// Fetch one camera by id or return `HubError::NotFound`.
    pub async fn require_camera(&self, camera_id: &str) -> Result<CameraInfo, HubError> {
        self.get_camera(camera_id)
            .await?
            .ok_or_else(|| HubError::NotFound(format!("camera {camera_id} not found")))
    }

    /// Upsert a camera in SQLite and broadcast `CameraUpdated`.
    pub async fn register_camera(&self, camera: CameraInfo) -> Result<CameraInfo, HubError> {
        let mut stored = self.store.upsert_camera(camera).await?;
        if let Some(telemetry) = self.media.telemetry(&stored.id) {
            stored.stream = telemetry;
        }
        self.bus.publish(
            Some(stored.id.clone()),
            WsServerMessage::CameraUpdated {
                camera: stored.clone(),
            },
        );
        Ok(stored)
    }

    /// Broadcasts stream telemetry to WebSocket listeners for the camera.
    pub fn broadcast_stream_telemetry(&self, camera_id: &str, telemetry: StreamTelemetry) {
        self.bus.publish(
            Some(camera_id.to_owned()),
            WsServerMessage::StreamTelemetryUpdated {
                camera_id: camera_id.to_owned(),
                telemetry,
            },
        );
    }

    /// Persist a snapshot in SQLite and broadcast `SnapshotUpdated`.
    pub async fn record_snapshot(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
    ) -> Result<SnapshotMetadata, HubError> {
        let stored = self.store.put_snapshot(metadata, image_bytes).await?;
        self.bus.publish(
            Some(stored.camera_id.clone()),
            WsServerMessage::SnapshotUpdated {
                snapshot: stored.clone(),
            },
        );
        Ok(stored)
    }

    /// Persist an event record in SQLite and broadcast `EventReceived`.
    pub async fn record_event(&self, event: EventRecord) -> Result<EventRecord, HubError> {
        let stored = self.store.insert_event(event).await?;
        self.bus.publish(
            Some(stored.camera_id.clone()),
            WsServerMessage::EventReceived {
                event: stored.clone(),
            },
        );
        Ok(stored)
    }

    /// Current authentication status.
    pub async fn auth_status(&self) -> AuthStatusResponse {
        self.auth_status.read().await.clone()
    }

    /// Update authentication status and broadcast `AuthStateChanged`.
    pub async fn set_auth_status(
        &self,
        auth: AuthState,
        bridge_connected: bool,
    ) -> AuthStatusResponse {
        let updated_at_ms = now_unix_ms();
        let next = AuthStatusResponse {
            auth: auth.clone(),
            bridge_connected,
            updated_at_ms,
        };
        *self.auth_status.write().await = next.clone();
        self.bus.publish(
            None,
            WsServerMessage::AuthStateChanged {
                auth,
                bridge_connected,
                updated_at_ms,
            },
        );
        next
    }

    /// Seed synthetic cameras, initial snapshots, sample events, and live mock publishers.
    pub async fn seed_mock_data(&self) -> Result<Vec<SyntheticPublisherHandle>, HubError> {
        let base_ts = now_unix_ms();
        let mut publishers = Vec::new();
        for camera in default_mock_cameras() {
            let camera = self.register_camera(camera).await?;
            if self
                .store
                .get_snapshot_metadata(&camera.id)
                .await?
                .is_none()
            {
                let bytes = synthetic_jpeg(&format!("initial-{}", camera.id));
                let meta = SnapshotMetadata {
                    camera_id: camera.id.clone(),
                    captured_at_ms: base_ts,
                    content_type: "image/jpeg".to_string(),
                    byte_len: bytes.len() as u64,
                    width: Some(640),
                    height: Some(360),
                    etag: None,
                };
                let _ = self.record_snapshot(meta, bytes).await?;
            }
            if camera.power_mode == PowerMode::Wired {
                publishers.push(SyntheticStreamPublisher::spawn(
                    self.media.clone(),
                    SyntheticStreamConfig::for_camera(camera.id),
                ));
            }
        }

        let sample_events = [
            EventRecord {
                id: "evt-mock-1".to_string(),
                camera_id: "cam-living-room".to_string(),
                kind: EventKind::Motion,
                occurred_at_ms: base_ts.saturating_sub(60_000),
                duration_ms: Some(12_000),
                label: Some("Motion detected".to_string()),
                confidence: Some(0.91),
                thumbnail_url: Some("/api/v1/cameras/cam-living-room/snapshot".to_string()),
                recording_id: None,
                acknowledged: false,
            },
            EventRecord {
                id: "evt-mock-2".to_string(),
                camera_id: "cam-porch-solar".to_string(),
                kind: EventKind::Person,
                occurred_at_ms: base_ts.saturating_sub(30_000),
                duration_ms: Some(8_000),
                label: Some("Person detected".to_string()),
                confidence: Some(0.96),
                thumbnail_url: Some("/api/v1/cameras/cam-porch-solar/snapshot".to_string()),
                recording_id: None,
                acknowledged: false,
            },
        ];
        for event in sample_events {
            let _ = self.record_event(event).await?;
        }

        Ok(publishers)
    }
}
