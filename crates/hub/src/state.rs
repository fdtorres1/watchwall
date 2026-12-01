use std::collections::HashMap;
use std::future::Future;
use std::pin::Pin;
use std::sync::Arc;

use tokio::sync::{broadcast, Mutex, RwLock};
use watchwall_protocol::{
    AuthChallengeResponse, AuthChallengeSubmission, AuthState, AuthStatusResponse,
    CameraCapability, CameraId, CameraInfo, EventKind, EventRecord, PowerMode, PtzCommand,
    PtzCommandResponse, SdPlaybackSession, SdPlaybackStartRequest, SdPlaybackStopRequest,
    SdRecordingListRequest, SdRecordingListResponse, SnapshotMetadata, StreamProfile,
    StreamStartResponse, StreamState, StreamStopResponse, StreamTelemetry, WsServerMessage,
};

use crate::bridge::manager::BridgeController;
use crate::config::HubConfig;
use crate::error::HubError;
use crate::media::{MediaHub, MediaSubscriber, StreamRouteKind};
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

    /// Start streaming a live P2P feed on the allocated media route.
    fn start_p2p_stream<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        profile: StreamProfile,
        idle_timeout_secs: Option<u32>,
        is_aux: bool,
    ) -> BoxFuture<'a, Result<StreamState, HubError>>;

    /// Stop streaming an unwatched live P2P feed.
    fn stop_p2p_stream<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        is_aux: bool,
    ) -> BoxFuture<'a, Result<(), HubError>>;

    /// Start SD card playback for `camera`.
    fn start_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        req: SdPlaybackStartRequest,
        ws_owned: bool,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>>;

    /// Stop an active SD card playback session for `camera`.
    fn stop_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<u32, HubError>>;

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

    fn start_p2p_stream<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _stream_id: u32,
        _profile: StreamProfile,
        _idle_timeout_secs: Option<u32>,
        _is_aux: bool,
    ) -> BoxFuture<'a, Result<StreamState, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn stop_p2p_stream<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _stream_id: u32,
        _is_aux: bool,
    ) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn start_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _stream_id: u32,
        _req: SdPlaybackStartRequest,
        _ws_owned: bool,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>> {
        Box::pin(async { Err(Self::unavailable()) })
    }

    fn stop_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<u32, HubError>> {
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

    fn start_p2p_stream<'a>(
        &'a self,
        camera: &'a CameraInfo,
        _stream_id: u32,
        _profile: StreamProfile,
        _idle_timeout_secs: Option<u32>,
        _is_aux: bool,
    ) -> BoxFuture<'a, Result<StreamState, HubError>> {
        Box::pin(async move {
            Ok(if camera.is_battery_solar() {
                StreamState::Waking
            } else {
                StreamState::Connecting
            })
        })
    }

    fn stop_p2p_stream<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _stream_id: u32,
        _is_aux: bool,
    ) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(async { Ok(()) })
    }

    fn start_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _stream_id: u32,
        _req: SdPlaybackStartRequest,
        _ws_owned: bool,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>> {
        Box::pin(async { Err(UnbridgedBackend::unavailable()) })
    }

    fn stop_sd_playback<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        _req: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<u32, HubError>> {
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
    bridge_controller: Option<BridgeController>,
    auth_status: RwLock<AuthStatusResponse>,
    snapshot_gate: Arc<Mutex<HashMap<CameraId, u64>>>,
}

impl AppState {
    /// Build application state with the configured bridge backend.
    pub fn new(config: HubConfig, store: HubStore) -> Self {
        let mut state = Self::with_backend(config, store, Arc::new(UnbridgedBackend));
        if state.config.bridge.enabled {
            let controller =
                BridgeController::new(state.config.bridge.clone(), state.media.clone());
            state.backend = Arc::new(controller.clone());
            state.bridge_controller = Some(controller);
        }
        state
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
            bridge_controller: None,
            auth_status: RwLock::new(initial_auth),
            snapshot_gate: Arc::default(),
        }
    }

    pub(crate) fn bridge_controller(&self) -> Option<&BridgeController> {
        self.bridge_controller.as_ref()
    }

    fn has_local_rtsp(&self, camera_id: &str) -> bool {
        self.media.has_persistent_ingest(camera_id)
            || self
                .config
                .rtsp_cameras
                .iter()
                .any(|camera| camera.id == camera_id)
    }

    pub(crate) fn validate_live_profile(
        &self,
        camera_id: &str,
        profile: StreamProfile,
    ) -> Result<(), HubError> {
        if profile == StreamProfile::Rtsp && self.bridge_controller().is_some() {
            if !self.has_local_rtsp(camera_id) {
                return Err(HubError::UnsupportedCapability(format!(
                    "camera {camera_id} has no configured RTSP ingest"
                )));
            }
            if self.media.telemetry(camera_id).is_some_and(|stream| {
                stream.stream_id.is_some() && stream.active_profile.is_some_and(is_p2p)
            }) {
                return Err(HubError::UnsupportedCapability(format!(
                    "camera {camera_id} has an active P2P primary stream"
                )));
            }
        }
        Ok(())
    }

    pub(crate) async fn start_camera_stream(
        &self,
        camera: &CameraInfo,
        profile: StreamProfile,
        idle_timeout_secs: Option<u32>,
    ) -> Result<StreamStartResponse, HubError> {
        if profile == StreamProfile::SdPlayback {
            return Err(HubError::InvalidRequest(
                "start SD playback with a recording ID using the playback endpoint".into(),
            ));
        }
        self.validate_live_profile(&camera.id, profile)?;
        let is_aux = is_p2p(profile) && self.has_local_rtsp(&camera.id);
        let profile = self.current_p2p_profile(camera, profile, is_aux);
        let mut start = if is_aux {
            self.media.ensure_aux_p2p_stream(&camera.id, profile)
        } else {
            self.media
                .ensure_stream(&camera.id, profile, camera.is_battery_solar())
        };
        if let Err(err) = self
            .start_p2p_if_needed(camera, &mut start, idle_timeout_secs, is_aux)
            .await
        {
            self.media.release_idle_stream_by_id(start.stream_id);
            return Err(err);
        }
        Ok(start)
    }

    pub(crate) async fn subscribe_camera_stream(
        &self,
        camera: &CameraInfo,
        profile: StreamProfile,
        idle_timeout_secs: Option<u32>,
    ) -> Result<(StreamStartResponse, MediaSubscriber), HubError> {
        if profile == StreamProfile::SdPlayback {
            let (stream_id, subscriber) = self
                .media
                .subscribe_playback_by_camera(&camera.id)
                .ok_or_else(|| HubError::NotFound("no active SD playback for camera".into()))?;
            return Ok((
                StreamStartResponse {
                    camera_id: camera.id.clone(),
                    stream_id,
                    profile,
                    state: self
                        .media
                        .stream_telemetry_by_id(stream_id)
                        .map_or(StreamState::Connecting, |(_, telemetry)| telemetry.state),
                },
                subscriber,
            ));
        }
        self.validate_live_profile(&camera.id, profile)?;
        let is_aux = is_p2p(profile) && self.has_local_rtsp(&camera.id);
        let profile = self.current_p2p_profile(camera, profile, is_aux);
        let (mut start, subscriber) = if is_aux {
            self.media.subscribe_aux_p2p(&camera.id, profile)
        } else {
            self.media
                .subscribe(&camera.id, profile, camera.is_battery_solar())
        };
        if let Err(err) = self
            .start_p2p_if_needed(camera, &mut start, idle_timeout_secs, is_aux)
            .await
        {
            drop(subscriber);
            self.media.release_idle_stream_by_id(start.stream_id);
            return Err(err);
        }
        Ok((start, subscriber))
    }

    fn current_p2p_profile(
        &self,
        camera: &CameraInfo,
        requested: StreamProfile,
        is_aux: bool,
    ) -> StreamProfile {
        if !is_p2p(requested) {
            return requested;
        }
        self.bridge_controller()
            .and_then(|bridge| bridge.p2p_stream(&camera.id, is_aux))
            .filter(|(id, _)| self.media.viewer_count_for_stream(*id).is_some())
            .map_or(requested, |(_, profile)| profile)
    }

    async fn start_p2p_if_needed(
        &self,
        camera: &CameraInfo,
        start: &mut StreamStartResponse,
        idle_timeout_secs: Option<u32>,
        is_aux: bool,
    ) -> Result<(), HubError> {
        if !is_p2p(start.profile) {
            return Ok(());
        }
        let state = self
            .backend
            .start_p2p_stream(
                camera,
                start.stream_id,
                start.profile,
                idle_timeout_secs,
                is_aux,
            )
            .await?;
        start.profile = self.current_p2p_profile(camera, start.profile, is_aux);
        start.state = self
            .media
            .stream_telemetry_by_id(start.stream_id)
            .filter(|(_, telemetry)| telemetry.state == StreamState::Live)
            .map_or(state, |(_, telemetry)| telemetry.state);
        Ok(())
    }

    pub(crate) async fn stop_camera_stream(
        &self,
        camera: &CameraInfo,
        stream_id: Option<u32>,
    ) -> Result<StreamStopResponse, HubError> {
        let is_persistent = self.media.has_persistent_ingest(&camera.id);
        let aux_id = self
            .bridge_controller()
            .and_then(|bridge| bridge.p2p_stream_id(&camera.id, true));
        if let Some(id) = stream_id.or(aux_id).or_else(|| {
            self.media
                .telemetry(&camera.id)
                .and_then(|telemetry| telemetry.stream_id)
        }) {
            if let Some((kind, telemetry)) = self.media.stream_telemetry_by_id(id) {
                let is_aux = matches!(&kind, StreamRouteKind::AuxP2p { camera_id } if camera_id == &camera.id);
                let is_primary = !is_persistent
                    && matches!(&kind, StreamRouteKind::Live { camera_id } if camera_id == &camera.id);
                if (is_aux || is_primary) && telemetry.active_profile.is_some_and(is_p2p) {
                    let mut active_viewers = telemetry.viewer_count;
                    if active_viewers == 0 {
                        if let Err(err) = self.backend.stop_p2p_stream(camera, id, is_aux).await {
                            active_viewers = self.media.viewer_count_for_stream(id).unwrap_or(0);
                            if !matches!(err, HubError::Conflict(_)) || active_viewers == 0 {
                                return Err(err);
                            }
                        }
                    }
                    let stopped = active_viewers == 0;
                    if stopped {
                        self.media.release_idle_stream_by_id(id);
                    }
                    return Ok(StreamStopResponse {
                        camera_id: camera.id.clone(),
                        stopped,
                        active_viewers,
                    });
                }
            }
        }
        Ok(self.media.stop_stream(&camera.id, stream_id))
    }

    pub(crate) async fn start_sd_playback_session(
        &self,
        camera: &CameraInfo,
        req: SdPlaybackStartRequest,
        attach_subscriber: bool,
    ) -> Result<(SdPlaybackSession, Option<MediaSubscriber>), HubError> {
        let (stream_id, subscriber) = self
            .media
            .create_playback_stream(&camera.id, attach_subscriber);
        match self
            .backend
            .start_sd_playback(camera, stream_id, req, attach_subscriber)
            .await
        {
            Ok(session) => Ok((session, subscriber)),
            Err(err) => {
                drop(subscriber);
                self.media.release_idle_stream_by_id(stream_id);
                Err(err)
            }
        }
    }

    pub(crate) async fn stop_sd_playback_session(
        &self,
        camera: &CameraInfo,
        req: SdPlaybackStopRequest,
    ) -> Result<u32, HubError> {
        self.backend.stop_sd_playback(camera, req).await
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

    /// Read the camera's snapshot generation before starting a refresh.
    pub async fn snapshot_generation(&self, camera_id: &str) -> u64 {
        self.snapshot_gate
            .lock()
            .await
            .get(camera_id)
            .copied()
            .unwrap_or(0)
    }

    /// Persist a snapshot in SQLite and broadcast `SnapshotUpdated`.
    pub async fn record_snapshot(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
    ) -> Result<SnapshotMetadata, HubError> {
        let gate = Arc::clone(&self.snapshot_gate);
        let store = self.store.clone();
        let bus = self.bus.clone();
        // SQLite writes can finish after the caller goes away. Keep the generation
        // and notification in the same task so they still follow the commit.
        tokio::spawn(async move {
            let mut gens = gate.lock().await;
            let stored = store.put_snapshot(metadata, image_bytes).await?;
            Self::snapshot_written(&mut gens, &bus, &stored);
            Ok(stored)
        })
        .await
        .map_err(|_| HubError::Internal("snapshot write task failed".into()))?
    }

    /// Persist and broadcast a snapshot when its capture timestamp is newer.
    pub async fn record_snapshot_if_newer(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
    ) -> Result<Option<SnapshotMetadata>, HubError> {
        let gate = Arc::clone(&self.snapshot_gate);
        let store = self.store.clone();
        let bus = self.bus.clone();
        tokio::spawn(async move {
            let mut gens = gate.lock().await;
            let stored = store.put_snapshot_if_newer(metadata, image_bytes).await?;
            if let Some(snapshot) = &stored {
                Self::snapshot_written(&mut gens, &bus, snapshot);
            }
            Ok(stored)
        })
        .await
        .map_err(|_| HubError::Internal("snapshot write task failed".into()))?
    }

    /// Store the refresh only if no other snapshot was stored while it was in flight.
    pub async fn record_refreshed_snapshot(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
        before_generation: u64,
    ) -> Result<SnapshotMetadata, HubError> {
        let gate = Arc::clone(&self.snapshot_gate);
        let store = self.store.clone();
        let bus = self.bus.clone();
        tokio::spawn(async move {
            let mut gens = gate.lock().await;
            let current_gen = gens.get(&metadata.camera_id).copied().unwrap_or(0);
            if current_gen == before_generation {
                if let Some(stored) = store
                    .put_snapshot_if_newer(metadata.clone(), image_bytes)
                    .await?
                {
                    Self::snapshot_written(&mut gens, &bus, &stored);
                    return Ok(stored);
                }
            }
            Ok(store
                .get_snapshot_metadata(&metadata.camera_id)
                .await?
                .unwrap_or(metadata))
        })
        .await
        .map_err(|_| HubError::Internal("snapshot write task failed".into()))?
    }

    fn snapshot_written(
        gens: &mut HashMap<CameraId, u64>,
        bus: &ControlBus,
        stored: &SnapshotMetadata,
    ) {
        let generation = gens.entry(stored.camera_id.clone()).or_default();
        *generation = generation.wrapping_add(1);
        bus.publish(
            Some(stored.camera_id.clone()),
            WsServerMessage::SnapshotUpdated {
                snapshot: stored.clone(),
            },
        );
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

fn is_p2p(profile: StreamProfile) -> bool {
    matches!(profile, StreamProfile::P2P | StreamProfile::P2PHd)
}

#[cfg(test)]
mod tests {
    use std::time::Duration;

    use super::*;

    #[tokio::test]
    async fn cancelled_snapshot_caller_still_persists_publishes_and_advances_generation() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("snapshots.sqlite");
        let state = AppState::new(HubConfig::default(), HubStore::open(&path).unwrap());
        let camera = default_mock_cameras().into_iter().next().unwrap();
        let camera = state.register_camera(camera).await.unwrap();
        let before_gen = state.snapshot_generation(&camera.id).await;
        let mut notices = state.bus.subscribe();

        // A separate writer holds SQLite open so the snapshot cannot commit until the caller drops.
        let blocker = rusqlite::Connection::open(path).unwrap();
        blocker.execute_batch("BEGIN IMMEDIATE").unwrap();
        let bytes = synthetic_jpeg("fixture-push-snapshot");
        let metadata = SnapshotMetadata {
            camera_id: camera.id.clone(),
            captured_at_ms: 250,
            content_type: "image/jpeg".into(),
            byte_len: bytes.len() as u64,
            width: None,
            height: None,
            etag: None,
        };
        let mut caller = Box::pin(state.record_snapshot_if_newer(metadata.clone(), bytes.clone()));
        assert!(futures_util::poll!(&mut caller).is_pending());
        let deadline = Duration::from_secs(5);
        tokio::time::timeout(deadline, async {
            while state.snapshot_gate.try_lock().is_ok() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .expect("snapshot write did not acquire the gate");
        drop(caller);
        blocker.execute_batch("COMMIT").unwrap();

        let notice = tokio::time::timeout(deadline, notices.recv())
            .await
            .unwrap()
            .unwrap();
        let WsServerMessage::SnapshotUpdated { snapshot } = notice.message else {
            panic!("expected a snapshot update, received {:?}", notice.message);
        };
        assert_eq!(notice.camera_id.as_deref(), Some(camera.id.as_str()));
        assert_eq!(snapshot.captured_at_ms, metadata.captured_at_ms);
        assert_eq!(state.snapshot_generation(&camera.id).await, before_gen + 1);

        let refresh = SnapshotMetadata {
            captured_at_ms: 999,
            ..metadata
        };
        let result = state
            .record_refreshed_snapshot(refresh, synthetic_jpeg("fixture-stale-refresh"), before_gen)
            .await
            .unwrap();
        assert_eq!(result, snapshot);
        assert_eq!(
            state.store.get_snapshot(&camera.id).await.unwrap(),
            Some((snapshot, bytes))
        );
        assert_eq!(state.snapshot_generation(&camera.id).await, before_gen + 1);
        assert!(matches!(
            notices.try_recv(),
            Err(broadcast::error::TryRecvError::Empty)
        ));
    }
}
