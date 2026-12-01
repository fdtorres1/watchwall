use std::collections::{HashMap, HashSet};
use std::future::pending;
use std::path::PathBuf;
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::{Arc, Mutex, Weak};
use std::time::Duration;

use base64::engine::general_purpose::STANDARD;
use base64::Engine;
use tokio::net::{lookup_host, TcpListener};
use tokio::sync::{mpsc, oneshot, watch};
use tokio::task::JoinHandle;
use tokio::time::{interval_at, sleep, timeout, Instant, MissedTickBehavior};
use watchwall_protocol::{
    AuthChallengeResponse, AuthChallengeSubmission, AuthState, AuthStatusResponse,
    BridgeCameraDescriptor, BridgeErrorCode, BridgeToHubMessage, CameraCapability, CameraId,
    CameraInfo, EventRecord, HubToBridgeMessage, MediaCodec, MediaFrameRef, PowerMode, PtzCommand,
    PtzCommandResponse, SdPlaybackSession, SdPlaybackStartRequest, SdPlaybackStopRequest,
    SdRecordingListRequest, SdRecordingListResponse, SnapshotMetadata, StreamProfile, StreamState,
    StreamTelemetry, WsServerMessage,
};

use crate::config::BridgeSupervisorConfig;
use crate::error::HubError;
use crate::media::{IdleRelease, MediaHub, StreamRouteKind, ViewerCountChange};
use crate::now_unix_ms;
use crate::rtsp::ExponentialBackoff;
use crate::state::{AppState, BoxFuture, CameraBackend};

use super::client::{
    map_bridge_error, validate_loopback_ipc_url, IpcClient, IpcSession, ParsedBridgeEndpoint,
    ReadyPayload, UnsolicitedMessage,
};
use super::lock;
use super::process::BridgeProcess;

const MAX_SNAPSHOT_BYTES: usize = 16 * 1024 * 1024;
const MAX_THUMBNAIL_BYTES: usize = 8 * 1024 * 1024;
const TELEMETRY_INTERVAL: Duration = Duration::from_secs(2);
const RECENT_P2P_STOP_WINDOW: Duration = Duration::from_secs(5);
const P2P_START_RETRY_DELAYS_MS: [u64; 5] = [25, 50, 100, 200, 400];

type P2pKey = (CameraId, bool);
type P2pStartResult = Result<StreamState, HubError>;

enum P2pEntry {
    Starting {
        stream_id: u32,
        profile: StreamProfile,
        idle_timeout: Duration,
        tx: watch::Sender<Option<P2pStartResult>>,
    },
    Active {
        stream_id: u32,
        profile: StreamProfile,
        idle_timeout: Duration,
        video_codec: Option<MediaCodec>,
        idle_timer: Option<JoinHandle<()>>,
    },
    Stopping {
        stream_id: u32,
        tx: watch::Sender<Option<Result<(), HubError>>>,
    },
}

impl P2pEntry {
    fn stream_id(&self) -> u32 {
        match self {
            Self::Starting { stream_id, .. }
            | Self::Active { stream_id, .. }
            | Self::Stopping { stream_id, .. } => *stream_id,
        }
    }

    fn finish(self, error: HubError) -> MediaCodec {
        match self {
            Self::Starting { tx, .. } => {
                tx.send_replace(Some(Err(error)));
                MediaCodec::H264
            }
            Self::Active {
                video_codec,
                idle_timer,
                ..
            } => {
                if let Some(timer) = idle_timer {
                    timer.abort();
                }
                video_codec.unwrap_or(MediaCodec::H264)
            }
            Self::Stopping { tx, .. } => {
                tx.send_replace(Some(Err(error)));
                MediaCodec::H264
            }
        }
    }
}

#[derive(Clone)]
struct ActivePlaybackSession {
    camera_id: CameraId,
    session_id: String,
    stream_id: u32,
    ws_owned: bool,
    had_viewer: bool,
    stopping: bool,
    retired_by_unsolicited: Arc<AtomicBool>,
}

impl ActivePlaybackSession {
    fn new(session: &SdPlaybackSession, ws_owned: bool) -> Self {
        Self {
            camera_id: session.camera_id.clone(),
            session_id: session.session_id.clone(),
            stream_id: session.stream_id,
            ws_owned,
            had_viewer: ws_owned,
            stopping: false,
            retired_by_unsolicited: Arc::default(),
        }
    }
}

struct PlaybackStartReply {
    controller: BridgeController,
    session: Option<SdPlaybackSession>,
    armed_cleanup: bool,
}

impl Drop for PlaybackStartReply {
    fn drop(&mut self) {
        if !self.armed_cleanup {
            return;
        }
        if let Some(session) = self.session.take() {
            if let Ok((client, active)) = self.controller.begin_playback_stop(
                &session.camera_id,
                &session.session_id,
                Some(session.stream_id),
            ) {
                self.controller.stop_playback_task(client, active, true);
            }
        }
    }
}

struct ConnectionState {
    client: Option<Arc<IpcClient>>,
    frame_session: Arc<()>,
    unsolicited_done_rx: watch::Receiver<u64>,
    p2p: HashMap<P2pKey, P2pEntry>,
    recent_p2p_stops: HashMap<CameraId, Instant>,
    playback_sessions: HashMap<String, ActivePlaybackSession>,
    early_ended_playbacks: HashMap<u32, (CameraId, String)>,
    bridge_streams: HashSet<u32>,
}

impl Default for ConnectionState {
    fn default() -> Self {
        Self {
            client: None,
            frame_session: Arc::default(),
            unsolicited_done_rx: watch::channel(0).1,
            p2p: HashMap::new(),
            recent_p2p_stops: HashMap::new(),
            playback_sessions: HashMap::new(),
            early_ended_playbacks: HashMap::new(),
            bridge_streams: HashSet::new(),
        }
    }
}

impl ConnectionState {
    fn attach(&mut self, client: Arc<IpcClient>, frame_session: Arc<()>) -> watch::Sender<u64> {
        let (unsolicited_done_tx, unsolicited_done_rx) = watch::channel(0);
        self.client = Some(client);
        self.frame_session = frame_session;
        self.unsolicited_done_rx = unsolicited_done_rx;
        unsolicited_done_tx
    }

    fn is_current(&self, client: &Arc<IpcClient>) -> bool {
        self.client
            .as_ref()
            .is_some_and(|current| Arc::ptr_eq(current, client))
    }

    fn record_p2p_stop(&mut self, camera_id: CameraId) {
        self.recent_p2p_stops
            .retain(|_, stopped| stopped.elapsed() < RECENT_P2P_STOP_WINDOW);
        self.recent_p2p_stops.insert(camera_id, Instant::now());
    }
}

struct BridgeControllerInner {
    config: BridgeSupervisorConfig,
    media: MediaHub,
    app_state: Mutex<Option<Weak<AppState>>>,
    connection: Mutex<ConnectionState>,
    auth_gate: tokio::sync::Mutex<Option<(Weak<IpcClient>, u64)>>,
    camera_gate: tokio::sync::Mutex<HashMap<CameraId, u64>>,
}

/// Camera backend backed by the current supervised bridge connection.
#[derive(Clone)]
pub struct BridgeController(Arc<BridgeControllerInner>);

impl BridgeController {
    pub(crate) fn new(config: BridgeSupervisorConfig, media: MediaHub) -> Self {
        Self(Arc::new(BridgeControllerInner {
            config,
            media,
            app_state: Mutex::new(None),
            connection: Mutex::default(),
            auth_gate: tokio::sync::Mutex::default(),
            camera_gate: tokio::sync::Mutex::new(HashMap::new()),
        }))
    }

    fn app_state(&self) -> Option<Arc<AppState>> {
        lock(&self.0.app_state).as_ref().and_then(Weak::upgrade)
    }

    fn client(&self) -> Result<Arc<IpcClient>, HubError> {
        lock(&self.0.connection)
            .client
            .clone()
            .ok_or_else(bridge_unavailable)
    }

    async fn request(&self, message: HubToBridgeMessage) -> Result<BridgeToHubMessage, HubError> {
        self.client()?
            .request(message, self.0.config.request_timeout)
            .await
            .map_err(sanitize_bridge_error)
    }

    async fn apply_auth_state(
        &self,
        client: &Arc<IpcClient>,
        seq: u64,
        auth: AuthState,
        resync_on_authenticated: bool,
    ) -> Result<AuthStatusResponse, HubError> {
        let mut watermark = self.0.auth_gate.lock().await;
        let state = self.app_state().ok_or_else(bridge_unavailable)?;
        let client_ref = Arc::downgrade(client);
        if !lock(&self.0.connection).is_current(client)
            || watermark.as_ref().is_some_and(|(previous, last_seq)| {
                previous.ptr_eq(&client_ref) && seq <= *last_seq
            })
        {
            return Ok(state.auth_status().await);
        }
        let resync = resync_on_authenticated && matches!(auth, AuthState::Authenticated { .. });
        *watermark = Some((client_ref, seq));
        let status = state.set_auth_status(auth, true).await;
        if resync {
            self.sync_cameras_in_background(Arc::clone(client));
        }
        Ok(status)
    }

    pub(crate) fn p2p_stream(&self, camera_id: &str, is_aux: bool) -> Option<(u32, StreamProfile)> {
        let connection = lock(&self.0.connection);
        match connection.p2p.get(&(camera_id.to_owned(), is_aux))? {
            P2pEntry::Starting {
                stream_id, profile, ..
            }
            | P2pEntry::Active {
                stream_id, profile, ..
            } => Some((*stream_id, *profile)),
            P2pEntry::Stopping { .. } => None,
        }
    }

    pub(crate) fn p2p_stream_id(&self, camera_id: &str, is_aux: bool) -> Option<u32> {
        self.p2p_stream(camera_id, is_aux)
            .map(|(stream_id, _)| stream_id)
    }

    pub(crate) fn playback_session_id(&self, stream_id: u32) -> Option<String> {
        lock(&self.0.connection)
            .playback_sessions
            .values()
            .find(|session| session.stream_id == stream_id)
            .map(|session| session.session_id.clone())
    }

    async fn start_p2p(
        &self,
        camera: &CameraInfo,
        stream_id: u32,
        profile: StreamProfile,
        idle_timeout_secs: Option<u32>,
        is_aux: bool,
    ) -> P2pStartResult {
        let idle_timeout = idle_timeout_secs
            .or(camera.idle_sleep_timeout_secs)
            .map(|seconds| Duration::from_secs(u64::from(seconds)))
            .unwrap_or(if camera.is_battery_solar() {
                self.0.config.default_battery_idle_timeout
            } else {
                self.0.config.wired_p2p_idle_timeout
            });
        let key = (camera.id.clone(), is_aux);
        let mut rx = loop {
            let mut stopping = {
                let mut connection = lock(&self.0.connection);
                let client = connection.client.clone().ok_or_else(bridge_unavailable)?;
                let (viewers, viewer_seq) = self
                    .0
                    .media
                    .viewer_state_for_stream(stream_id)
                    .ok_or_else(|| HubError::Conflict("P2P stream already ended".into()))?;
                match connection.p2p.get_mut(&key) {
                    Some(P2pEntry::Stopping { tx, .. }) => tx.subscribe(),
                    Some(entry) if entry.stream_id() != stream_id => {
                        let old_id = entry.stream_id();
                        if self.0.media.viewer_count_for_stream(old_id).is_none() {
                            let entry = connection
                                .p2p
                                .remove(&key)
                                .expect("previous P2P stream was checked");
                            connection.bridge_streams.remove(&old_id);
                            connection.record_p2p_stop(camera.id.clone());
                            entry
                                .finish(HubError::Conflict("bridge stopped the P2P stream".into()));
                            continue;
                        }
                        return Err(HubError::Conflict(
                            "previous P2P stream is still reserved".into(),
                        ));
                    }
                    Some(P2pEntry::Active {
                        idle_timer,
                        idle_timeout: current_timeout,
                        ..
                    }) => {
                        if let Some(timer) = idle_timer.take() {
                            timer.abort();
                        }
                        if idle_timeout_secs.is_some() {
                            *current_timeout = idle_timeout;
                        }
                        if viewers == 0 {
                            *idle_timer =
                                self.spawn_idle_timer(key, stream_id, *current_timeout, viewer_seq);
                        }
                        return Ok(self.p2p_state(stream_id));
                    }
                    Some(P2pEntry::Starting {
                        tx,
                        idle_timeout: current_timeout,
                        ..
                    }) => {
                        if idle_timeout_secs.is_some() {
                            *current_timeout = idle_timeout;
                        }
                        break tx.subscribe();
                    }
                    None => {
                        let (tx, rx) = watch::channel(None);
                        connection.p2p.insert(
                            key.clone(),
                            P2pEntry::Starting {
                                stream_id,
                                profile,
                                idle_timeout,
                                tx: tx.clone(),
                            },
                        );
                        connection.bridge_streams.insert(stream_id);
                        let controller = self.clone();
                        // A canceled HTTP or WS handler must not cancel a shared wake request.
                        tokio::spawn(async move {
                            controller
                                .finish_p2p_start(client, key, stream_id, profile, tx)
                                .await;
                        });
                        break rx;
                    }
                }
            };
            let result = stopping
                .wait_for(Option::is_some)
                .await
                .map_err(|_| bridge_unavailable())?;
            if let Some(Err(err)) = result.as_ref() {
                return Err(err.clone());
            }
        };
        let result = rx
            .wait_for(Option::is_some)
            .await
            .map_err(|_| bridge_unavailable())?;
        result
            .as_ref()
            .cloned()
            .unwrap_or_else(|| Err(bridge_unavailable()))
    }

    async fn finish_p2p_start(
        &self,
        client: Arc<IpcClient>,
        key: P2pKey,
        stream_id: u32,
        profile: StreamProfile,
        tx: watch::Sender<Option<P2pStartResult>>,
    ) {
        let reply = self
            .request_p2p_start(&client, &key, stream_id, profile)
            .await;
        let result = match reply {
            Ok(BridgeToHubMessage::P2pStreamStarted {
                camera_id,
                stream_id: id,
                video_codec,
                audio_codec,
                ..
            }) if camera_id == key.0 && id == stream_id => Ok((video_codec, audio_codec)),
            Ok(_) => Err(unexpected_reply("start P2P stream")),
            Err(err) => Err(sanitize_bridge_error(err)),
        };
        let mut connection = lock(&self.0.connection);
        if !connection.is_current(&client) {
            return;
        }
        let idle_timeout = match connection.p2p.get(&key) {
            Some(P2pEntry::Starting {
                stream_id: id,
                tx: active,
                idle_timeout,
                ..
            }) if *id == stream_id && active.same_channel(&tx) => *idle_timeout,
            Some(P2pEntry::Stopping {
                stream_id: id, tx, ..
            }) if *id == stream_id => {
                self.spawn_p2p_stop(client, key, stream_id, tx.clone());
                return;
            }
            _ if result.is_ok() => {
                // The slot was superseded while the bridge was waking.
                self.spawn_p2p_stop(client, key, stream_id, watch::channel(None).0);
                return;
            }
            _ => return,
        };
        match (result, self.0.media.viewer_state_for_stream(stream_id)) {
            (Ok((video_codec, audio_codec)), Some((viewers, viewer_seq))) => {
                self.0
                    .media
                    .set_stream_codecs(stream_id, video_codec, audio_codec);
                let state = self.p2p_state(stream_id);
                let idle_timer = if viewers == 0 {
                    self.spawn_idle_timer(key.clone(), stream_id, idle_timeout, viewer_seq)
                } else {
                    None
                };
                connection.p2p.insert(
                    key.clone(),
                    P2pEntry::Active {
                        stream_id,
                        profile,
                        idle_timeout,
                        video_codec,
                        idle_timer,
                    },
                );
                tx.send_replace(Some(Ok(state)));
                drop(connection);
                self.broadcast_p2p(&key, stream_id);
            }
            (Ok(_), None) => {
                let (stop_tx, _) = watch::channel(None);
                connection.p2p.insert(
                    key.clone(),
                    P2pEntry::Stopping {
                        stream_id,
                        tx: stop_tx.clone(),
                    },
                );
                self.spawn_p2p_stop(client, key, stream_id, stop_tx);
                tx.send_replace(Some(Err(HubError::Conflict(
                    "P2P stream already ended".into(),
                ))));
            }
            (Err(err), _) => {
                self.0.media.release_idle_stream_by_id(stream_id);
                if matches!(err, HubError::Timeout(_) | HubError::Internal(_)) {
                    // The bridge may still be waking after the request expires.
                    let (stop_tx, _) = watch::channel(None);
                    connection.p2p.insert(
                        key.clone(),
                        P2pEntry::Stopping {
                            stream_id,
                            tx: stop_tx.clone(),
                        },
                    );
                    self.spawn_p2p_stop(client, key, stream_id, stop_tx);
                } else {
                    connection.p2p.remove(&key);
                    connection.bridge_streams.remove(&stream_id);
                }
                tx.send_replace(Some(Err(err)));
            }
        }
    }

    async fn request_p2p_start(
        &self,
        client: &Arc<IpcClient>,
        key: &P2pKey,
        stream_id: u32,
        profile: StreamProfile,
    ) -> Result<BridgeToHubMessage, HubError> {
        let deadline = Instant::now() + self.0.config.request_timeout;
        let mut delays = P2P_START_RETRY_DELAYS_MS.into_iter();
        loop {
            let (_, reply) = client
                .request_raw(
                    HubToBridgeMessage::StartP2pStream {
                        camera_id: key.0.clone(),
                        stream_id,
                        profile,
                        // The hub owns idle timing so the bridge never stops a watched stream.
                        idle_timeout_secs: Some(0),
                    },
                    deadline.saturating_duration_since(Instant::now()),
                )
                .await?;
            let error = match reply {
                Err(error) if error.code == BridgeErrorCode::StreamBusy => error,
                other => return other.map_err(map_bridge_error),
            };
            let can_retry = || {
                let connection = lock(&self.0.connection);
                connection.is_current(client)
                    && !client.is_closed()
                    && matches!(connection.p2p.get(key), Some(P2pEntry::Starting { stream_id: id, .. }) if *id == stream_id)
                    && connection
                        .recent_p2p_stops
                        .get(&key.0)
                        .is_some_and(|stopped| stopped.elapsed() < RECENT_P2P_STOP_WINDOW)
            };
            let Some(delay) = delays
                .next()
                .map(Duration::from_millis)
                .filter(|_| can_retry())
            else {
                return Err(map_bridge_error(error));
            };
            sleep(delay.min(deadline.saturating_duration_since(Instant::now()))).await;
            if Instant::now() >= deadline || !can_retry() {
                return Err(map_bridge_error(error));
            }
        }
    }

    fn p2p_state(&self, stream_id: u32) -> StreamState {
        self.0
            .media
            .stream_telemetry_by_id(stream_id)
            .map_or(StreamState::Connecting, |(_, telemetry)| telemetry.state)
    }

    fn spawn_idle_timer(
        &self,
        key: P2pKey,
        stream_id: u32,
        idle_timeout: Duration,
        expected_viewer_seq: u64,
    ) -> Option<JoinHandle<()>> {
        if idle_timeout.is_zero() {
            return None;
        }
        let controller = self.clone();
        Some(tokio::spawn(async move {
            sleep(idle_timeout).await;
            let _ = controller
                .stop_p2p(
                    key,
                    stream_id,
                    Some((tokio::task::id(), expected_viewer_seq)),
                )
                .await;
        }))
    }

    async fn stop_p2p(
        &self,
        key: P2pKey,
        stream_id: u32,
        timer: Option<(tokio::task::Id, u64)>,
    ) -> Result<(), HubError> {
        let mut stopped = {
            let mut connection = lock(&self.0.connection);
            let Some(entry) = connection
                .p2p
                .get_mut(&key)
                .filter(|entry| entry.stream_id() == stream_id)
            else {
                return Ok(());
            };
            if let P2pEntry::Stopping { .. } = entry {
                return Err(HubError::Conflict("P2P stream is already stopping".into()));
            }
            if let Some((timer_id, expected_viewer_seq)) = timer {
                let P2pEntry::Active {
                    idle_timer,
                    idle_timeout,
                    ..
                } = entry
                else {
                    return Ok(());
                };
                if !idle_timer
                    .as_ref()
                    .is_some_and(|timer| timer.id() == timer_id)
                {
                    return Ok(());
                }
                *idle_timer = None;
                match self
                    .0
                    .media
                    .release_idle_stream_if_unchanged(stream_id, expected_viewer_seq)
                {
                    IdleRelease::Released => {}
                    IdleRelease::ActivityChanged { viewer_seq } => {
                        *idle_timer =
                            self.spawn_idle_timer(key, stream_id, *idle_timeout, viewer_seq);
                        return Ok(());
                    }
                    IdleRelease::HasViewers | IdleRelease::Ended => return Ok(()),
                }
            } else if !self.0.media.release_idle_stream_by_id(stream_id)
                && self.0.media.viewer_count_for_stream(stream_id).is_some()
            {
                return Err(HubError::Conflict("P2P stream still has viewers".into()));
            }
            let client = connection.client.clone().ok_or_else(bridge_unavailable)?;
            let (tx, rx) = watch::channel(None);
            let entry = connection
                .p2p
                .insert(
                    key.clone(),
                    P2pEntry::Stopping {
                        stream_id,
                        tx: tx.clone(),
                    },
                )
                .expect("matching P2P stream was checked");
            let starting = matches!(entry, P2pEntry::Starting { .. });
            entry.finish(HubError::Conflict("P2P stream stopped during wake".into()));
            if !starting {
                self.spawn_p2p_stop(client, key.clone(), stream_id, tx);
            }
            rx
        };
        self.broadcast_p2p(&key, stream_id);
        let result = stopped
            .wait_for(Option::is_some)
            .await
            .map_err(|_| bridge_unavailable())?;
        result
            .as_ref()
            .cloned()
            .unwrap_or_else(|| Err(bridge_unavailable()))
    }

    fn spawn_p2p_stop(
        &self,
        client: Arc<IpcClient>,
        key: P2pKey,
        stream_id: u32,
        tx: watch::Sender<Option<Result<(), HubError>>>,
    ) {
        // Once the route is retired, finish Stop even if its requester disconnects.
        let controller = self.clone();
        tokio::spawn(async move {
            {
                let mut connection = lock(&controller.0.connection);
                if !connection.is_current(&client) {
                    return;
                }
                connection.record_p2p_stop(key.0.clone());
            }
            let result = controller
                .request_p2p_stop(&client, key.0.clone(), stream_id)
                .await;
            let mut connection = lock(&controller.0.connection);
            if !connection.is_current(&client) {
                return;
            }
            connection.record_p2p_stop(key.0.clone());
            if result.is_err() && !client.is_closed() {
                tracing::warn!(
                    "bridge did not confirm P2P stop; reconnecting to release the stream"
                );
                client.force_close();
            }
            if matches!(connection.p2p.get(&key),
                    Some(P2pEntry::Stopping { tx: active, .. }) if active.same_channel(&tx))
            {
                connection.p2p.remove(&key);
                connection.bridge_streams.remove(&stream_id);
                tx.send_replace(Some(result));
            }
        });
    }

    async fn request_p2p_stop(
        &self,
        client: &IpcClient,
        camera_id: CameraId,
        stream_id: u32,
    ) -> Result<(), HubError> {
        match client
            .request(
                HubToBridgeMessage::StopP2pStream {
                    camera_id,
                    stream_id,
                },
                self.0.config.request_timeout,
            )
            .await
        {
            Ok(BridgeToHubMessage::P2pStreamStopped { stream_id: id, .. }) if id == stream_id => {
                Ok(())
            }
            Err(HubError::NotFound(_)) => Ok(()),
            Ok(_) => Err(unexpected_reply("stop P2P stream")),
            Err(err) => Err(sanitize_bridge_error(err)),
        }
    }

    fn handle_viewer_change(&self, change: ViewerCountChange) {
        let Some(stream_id) = change.stream_id else {
            return;
        };
        match change.kind {
            StreamRouteKind::Live { camera_id } => {
                self.update_idle_timer((camera_id, false), stream_id, change.viewer_count)
            }
            StreamRouteKind::AuxP2p { camera_id } => {
                self.update_idle_timer((camera_id, true), stream_id, change.viewer_count)
            }
            StreamRouteKind::SdPlayback { .. } => {
                let mut connection = lock(&self.0.connection);
                let Some(client) = connection.client.clone() else {
                    return;
                };
                let Some(session) = connection
                    .playback_sessions
                    .values_mut()
                    .find(|session| session.stream_id == stream_id)
                else {
                    return;
                };
                session.had_viewer |= change.viewer_count > 0;
                if !session.had_viewer
                    || session.stopping
                    || self.0.media.viewer_count_for_stream(stream_id) != Some(0)
                {
                    return;
                }
                session.stopping = true;
                self.stop_playback_task(client, session.clone(), true);
            }
        }
    }

    fn update_idle_timer(&self, key: P2pKey, stream_id: u32, event_viewer_count: u32) {
        let mut connection = lock(&self.0.connection);
        let Some(P2pEntry::Active {
            stream_id: id,
            idle_timeout,
            idle_timer,
            ..
        }) = connection.p2p.get_mut(&key)
        else {
            return;
        };
        if *id != stream_id {
            return;
        }
        let idle_viewer_seq = self
            .0
            .media
            .viewer_state_for_stream(stream_id)
            .filter(|(viewers, _)| event_viewer_count == 0 && *viewers == 0)
            .map(|(_, viewer_seq)| viewer_seq);
        if event_viewer_count > 0 || idle_viewer_seq.is_some() {
            if let Some(timer) = idle_timer.take() {
                timer.abort();
            }
        }
        if let Some(viewer_seq) = idle_viewer_seq {
            *idle_timer = self.spawn_idle_timer(key, stream_id, *idle_timeout, viewer_seq);
        }
    }

    fn broadcast_p2p(&self, key: &P2pKey, stream_id: u32) {
        if key.1 {
            return;
        }
        let telemetry = self
            .0
            .media
            .stream_telemetry_by_id(stream_id)
            .map(|(_, telemetry)| telemetry);
        let telemetry = telemetry.or_else(|| self.0.media.telemetry(&key.0));
        if let (Some(state), Some(telemetry)) = (self.app_state(), telemetry) {
            state.broadcast_stream_telemetry(&key.0, telemetry);
        }
    }

    fn broadcast_active_telemetry(&self) {
        let streams: Vec<_> = lock(&self.0.connection)
            .p2p
            .iter()
            .filter_map(|(key, entry)| match entry {
                P2pEntry::Active { stream_id, .. } => Some((key.clone(), *stream_id)),
                P2pEntry::Starting { .. } | P2pEntry::Stopping { .. } => None,
            })
            .collect();
        for (key, stream_id) in streams {
            self.broadcast_p2p(&key, stream_id);
        }
    }

    fn on_frame(&self, frame_session: &Arc<()>, frame: MediaFrameRef<'_>) {
        let stream_id = frame.header.stream_id;
        {
            let connection = lock(&self.0.connection);
            if !Arc::ptr_eq(&connection.frame_session, frame_session)
                || !connection.bridge_streams.contains(&stream_id)
            {
                return;
            }
        }
        let before = self.0.media.stream_telemetry_by_id(stream_id);
        match self.0.media.publish_frame_to_stream(
            stream_id,
            frame.header.codec,
            frame.header.flags,
            frame.header.pts_us,
            frame.payload,
        ) {
            Ok(Some(_)) => {}
            Ok(None) => return,
            Err(_) => {
                tracing::warn!("ignoring invalid bridge media frame");
                return;
            }
        }
        let Some((kind, telemetry)) = before else {
            return;
        };
        let key = match kind {
            StreamRouteKind::Live { camera_id } => (camera_id, false),
            StreamRouteKind::AuxP2p { camera_id } => (camera_id, true),
            StreamRouteKind::SdPlayback { .. } => return,
        };
        if frame.header.flags.is_end_of_stream() {
            let mut connection = lock(&self.0.connection);
            if !Arc::ptr_eq(&connection.frame_session, frame_session) {
                return;
            }
            connection.record_p2p_stop(key.0.clone());
            if matches!(connection.p2p.get(&key), Some(entry)
                if entry.stream_id() == stream_id && !matches!(entry, P2pEntry::Stopping { .. }))
            {
                let entry = connection
                    .p2p
                    .remove(&key)
                    .expect("matching P2P stream was checked");
                connection.bridge_streams.remove(&stream_id);
                entry.finish(HubError::Conflict("bridge stopped the P2P stream".into()));
                drop(connection);
                self.broadcast_p2p(&key, stream_id);
            }
        } else if telemetry.stream_id == Some(stream_id) && telemetry.state != StreamState::Live {
            self.broadcast_p2p(&key, stream_id);
        }
    }

    fn p2p_stopped(&self, camera_id: CameraId, stream_id: u32) {
        let mut connection = lock(&self.0.connection);
        connection.record_p2p_stop(camera_id.clone());
        for is_aux in [false, true] {
            let key = (camera_id.clone(), is_aux);
            if let Some(entry) = connection
                .p2p
                .get(&key)
                .filter(|entry| entry.stream_id() == stream_id)
            {
                if matches!(entry, P2pEntry::Stopping { .. }) {
                    // The bridge can emit a notice before it releases its reservation.
                    return;
                }
                let entry = connection
                    .p2p
                    .remove(&key)
                    .expect("matching P2P stream was checked");
                connection.bridge_streams.remove(&stream_id);
                let codec =
                    entry.finish(HubError::Conflict("bridge stopped the P2P stream".into()));
                self.0.media.end_stream_by_id(stream_id, codec, false);
                drop(connection);
                self.broadcast_p2p(&key, stream_id);
                return;
            }
        }
    }

    async fn request_playback_stop(
        &self,
        client: &IpcClient,
        session: &ActivePlaybackSession,
    ) -> Result<u32, HubError> {
        let stream_id = session.stream_id;
        match client
            .request(
                HubToBridgeMessage::StopSdPlayback {
                    camera_id: session.camera_id.clone(),
                    session_id: session.session_id.clone(),
                    stream_id,
                },
                self.0.config.request_timeout,
            )
            .await
            .map_err(sanitize_bridge_error)
        {
            Ok(BridgeToHubMessage::SdPlaybackStopped {
                camera_id,
                session_id,
                stream_id: id,
                ..
            }) if id == stream_id
                && camera_id == session.camera_id
                && session_id == session.session_id =>
            {
                Ok(id)
            }
            Err(HubError::NotFound(_)) => Ok(stream_id),
            Err(err) => Err(err),
            Ok(_) => Err(unexpected_reply("stop SD playback")),
        }
    }

    fn stop_playback_task(
        &self,
        client: Arc<IpcClient>,
        session: ActivePlaybackSession,
        automatic: bool,
    ) -> JoinHandle<Result<u32, HubError>> {
        let controller = self.clone();
        tokio::spawn(async move {
            let result = controller.request_playback_stop(&client, &session).await;
            let mut connection = lock(&controller.0.connection);
            if session.retired_by_unsolicited.load(Ordering::Relaxed) {
                return Ok(session.stream_id);
            }
            if !connection.is_current(&client) {
                return Err(bridge_unavailable());
            }
            let active = connection
                .playback_sessions
                .get_mut(&session.session_id)
                .filter(|active| {
                    Arc::ptr_eq(
                        &active.retired_by_unsolicited,
                        &session.retired_by_unsolicited,
                    )
                });
            let failed = result.is_err();
            if automatic && failed {
                tracing::warn!(
                    "bridge did not confirm automatic SD playback stop; reconnecting to release the stream"
                );
                client.force_close();
            }
            if let Some(active) = active {
                if failed && !automatic {
                    active.stopping = false;
                    let viewers = controller
                        .0
                        .media
                        .viewer_count_for_stream(session.stream_id);
                    if viewers.is_none() {
                        connection.playback_sessions.remove(&session.session_id);
                        connection.bridge_streams.remove(&session.stream_id);
                        drop(connection);
                        controller.broadcast_playback_stopped(&session);
                        return result;
                    }
                    if active.had_viewer && viewers == Some(0) {
                        active.stopping = true;
                        controller.stop_playback_task(Arc::clone(&client), active.clone(), true);
                    }
                    return result;
                }
                connection.playback_sessions.remove(&session.session_id);
                connection.bridge_streams.remove(&session.stream_id);
                controller
                    .0
                    .media
                    .end_stream_by_id(session.stream_id, MediaCodec::H264, failed);
                drop(connection);
                controller.broadcast_playback_stopped(&session);
            }
            result
        })
    }

    async fn start_playback(
        &self,
        client: &Arc<IpcClient>,
        camera_id: CameraId,
        stream_id: u32,
        request: SdPlaybackStartRequest,
        ws_owned: bool,
    ) -> Result<PlaybackStartReply, HubError> {
        {
            let mut connection = lock(&self.0.connection);
            if !connection.is_current(client) {
                return Err(bridge_unavailable());
            }
            connection.bridge_streams.insert(stream_id);
        }
        let reply = client
            .request(
                HubToBridgeMessage::StartSdPlayback { stream_id, request },
                self.0.config.request_timeout,
            )
            .await
            .map_err(sanitize_bridge_error)?;
        let BridgeToHubMessage::SdPlaybackStarted { session } = reply else {
            return Err(unexpected_reply("start SD playback"));
        };
        if session.stream_id != stream_id || session.camera_id != camera_id {
            self.stop_playback_task(
                Arc::clone(client),
                ActivePlaybackSession::new(&session, ws_owned),
                true,
            );
            return Err(unexpected_reply("start SD playback"));
        }
        let active = ActivePlaybackSession::new(&session, ws_owned);
        let mut connection = lock(&self.0.connection);
        if !connection.is_current(client) {
            return Err(bridge_unavailable());
        }
        let early_ended = connection
            .early_ended_playbacks
            .remove(&stream_id)
            .is_some_and(|(camera, id)| camera == camera_id && id == session.session_id)
            || self.0.media.viewer_count_for_stream(stream_id).is_none();
        if early_ended {
            connection.bridge_streams.remove(&stream_id);
            drop(connection);
            self.broadcast_playback_stopped(&active);
        } else {
            connection
                .playback_sessions
                .insert(session.session_id.clone(), active);
        }
        Ok(PlaybackStartReply {
            controller: self.clone(),
            session: Some(session),
            armed_cleanup: !early_ended,
        })
    }

    fn begin_playback_stop(
        &self,
        camera_id: &str,
        session_id: &str,
        stream_id: Option<u32>,
    ) -> Result<(Arc<IpcClient>, ActivePlaybackSession), HubError> {
        let mut connection = lock(&self.0.connection);
        let client = connection.client.clone().ok_or_else(bridge_unavailable)?;
        let session = connection
            .playback_sessions
            .get_mut(session_id)
            .filter(|session| {
                session.camera_id == camera_id && stream_id.is_none_or(|id| id == session.stream_id)
            })
            .ok_or_else(|| HubError::NotFound("SD playback session not found for camera".into()))?;
        if session.stopping {
            return Err(HubError::Conflict("SD playback is already stopping".into()));
        }
        session.stopping = true;
        Ok((client, session.clone()))
    }

    fn playback_stopped(&self, camera_id: CameraId, session_id: String, stream_id: u32) {
        let mut connection = lock(&self.0.connection);
        let session = match connection.playback_sessions.get(&session_id) {
            Some(session) if session.camera_id == camera_id && session.stream_id == stream_id => {
                session.retired_by_unsolicited.store(true, Ordering::Relaxed);
                connection.bridge_streams.remove(&stream_id);
                connection.playback_sessions.remove(&session_id)
            }
            _ if connection.bridge_streams.contains(&stream_id)
                && !connection.p2p.values().any(|entry| entry.stream_id() == stream_id)
                && !connection.playback_sessions.values().any(|session| session.stream_id == stream_id)
                && self.0.media.stream_telemetry_by_id(stream_id).is_none_or(|(kind, _)| {
                    matches!(kind, StreamRouteKind::SdPlayback { camera_id: id, .. } if id == camera_id)
                }) =>
            {
                connection.early_ended_playbacks.insert(stream_id, (camera_id, session_id));
                None
            }
            _ => return,
        };
        self.0
            .media
            .end_stream_by_id(stream_id, MediaCodec::H264, false);
        drop(connection);
        if let Some(session) = session {
            self.broadcast_playback_stopped(&session);
        }
    }

    fn broadcast_playback_stopped(&self, session: &ActivePlaybackSession) {
        if !session.ws_owned {
            if let Some(state) = self.app_state() {
                state.bus.publish(
                    Some(session.camera_id.clone()),
                    WsServerMessage::SdPlaybackStopped {
                        camera_id: session.camera_id.clone(),
                        session_id: session.session_id.clone(),
                        stream_id: session.stream_id,
                    },
                );
            }
        }
    }

    fn disconnect(&self, discontinuity: bool) {
        let mut connection = lock(&self.0.connection);
        connection.client = None;
        connection.recent_p2p_stops.clear();
        connection.early_ended_playbacks.clear();
        let p2p: Vec<_> = connection
            .p2p
            .drain()
            .map(|(key, entry)| {
                let stream_id = entry.stream_id();
                let codec = entry.finish(bridge_unavailable());
                self.0
                    .media
                    .end_stream_by_id(stream_id, codec, discontinuity);
                (key, stream_id)
            })
            .collect();
        for stream_id in connection.bridge_streams.drain() {
            // Also retire playback routes whose start reply has not arrived yet.
            self.0
                .media
                .end_stream_by_id(stream_id, MediaCodec::H264, discontinuity);
        }
        let playback: Vec<_> = connection
            .playback_sessions
            .drain()
            .map(|(_, session)| {
                self.0
                    .media
                    .end_stream_by_id(session.stream_id, MediaCodec::H264, discontinuity);
                session
            })
            .collect();
        drop(connection);
        for (key, stream_id) in p2p {
            self.broadcast_p2p(&key, stream_id);
        }
        for session in playback {
            self.broadcast_playback_stopped(&session);
        }
    }

    fn sync_cameras_in_background(&self, client: Arc<IpcClient>) {
        let controller = self.clone();
        tokio::spawn(async move {
            if controller.sync_cameras(&client).await.is_err() {
                tracing::debug!("bridge inventory sync did not complete");
            }
        });
    }

    async fn sync_cameras(&self, client: &Arc<IpcClient>) -> Result<(), HubError> {
        let (seq, cameras) = self.request_camera_list(client).await?;
        self.apply_camera_updates(client, seq, cameras).await;
        Ok(())
    }

    async fn request_camera_list(
        &self,
        client: &IpcClient,
    ) -> Result<(u64, Vec<BridgeCameraDescriptor>), HubError> {
        let (seq, BridgeToHubMessage::CameraList { cameras }) = client
            .request_sequenced(
                HubToBridgeMessage::ListCameras,
                self.0.config.request_timeout,
            )
            .await?
        else {
            return Err(unexpected_reply("list cameras"));
        };
        Ok((seq, cameras))
    }

    async fn apply_camera_updates(
        &self,
        client: &Arc<IpcClient>,
        seq: u64,
        cameras: Vec<BridgeCameraDescriptor>,
    ) {
        let mut watermarks = self.0.camera_gate.lock().await;
        if !lock(&self.0.connection).is_current(client) {
            return;
        }
        let Some(state) = self.app_state() else {
            return;
        };
        for camera in cameras {
            if watermarks.get(&camera.id).is_some_and(|&seen| seq <= seen) {
                continue;
            }
            let camera_id = camera.id.clone();
            if !lock(&self.0.connection).is_current(client) {
                return;
            }
            match merge_bridge_camera(&state, camera).await {
                Ok(()) => {
                    watermarks.insert(camera_id, seq);
                }
                Err(_) => tracing::warn!("could not merge bridge camera"),
            }
        }
    }
}

impl CameraBackend for BridgeController {
    fn refresh_snapshot<'a>(
        &'a self,
        camera: &'a CameraInfo,
    ) -> BoxFuture<'a, Result<(SnapshotMetadata, Vec<u8>), HubError>> {
        Box::pin(async move {
            let (client, mut unsolicited_done_rx) = {
                let connection = lock(&self.0.connection);
                let client = connection.client.clone().ok_or_else(bridge_unavailable)?;
                (client, connection.unsolicited_done_rx.clone())
            };
            let request_timeout = self.0.config.request_timeout;
            let (barrier, reply) = client
                .request_with_snapshot_barrier(
                    HubToBridgeMessage::RefreshSnapshot {
                        camera_id: camera.id.clone(),
                    },
                    request_timeout,
                )
                .await
                .map_err(sanitize_bridge_error)?;
            let (metadata, bytes) = match reply {
                BridgeToHubMessage::SnapshotCaptured {
                    metadata,
                    image_base64,
                } if metadata.camera_id == camera.id => {
                    (metadata, decode_image(&image_base64, MAX_SNAPSHOT_BYTES)?)
                }
                _ => return Err(unexpected_reply("refresh snapshot")),
            };

            // The API checks the snapshot generation after this call returns.
            // Let earlier pushes finish persisting before it checks that generation.
            if barrier > 0 {
                match timeout(
                    request_timeout,
                    unsolicited_done_rx.wait_for(|&done| done >= barrier),
                )
                .await
                {
                    Ok(Ok(_)) => {}
                    Ok(Err(_)) => return Err(bridge_unavailable()),
                    Err(_) => {
                        return Err(HubError::Timeout(
                            "timed out waiting for queued bridge snapshots".into(),
                        ));
                    }
                }
            }
            Ok((metadata, bytes))
        })
    }

    fn send_ptz<'a>(
        &'a self,
        camera: &'a CameraInfo,
        command: PtzCommand,
    ) -> BoxFuture<'a, Result<PtzCommandResponse, HubError>> {
        Box::pin(async move {
            match self
                .request(HubToBridgeMessage::PtzCommand {
                    camera_id: camera.id.clone(),
                    command,
                })
                .await?
            {
                BridgeToHubMessage::PtzResult { result } => Ok(result),
                _ => Err(unexpected_reply("send PTZ command")),
            }
        })
    }

    fn list_sd_recordings<'a>(
        &'a self,
        _camera: &'a CameraInfo,
        request: SdRecordingListRequest,
    ) -> BoxFuture<'a, Result<SdRecordingListResponse, HubError>> {
        Box::pin(async move {
            match self
                .request(HubToBridgeMessage::ListSdRecordings { request })
                .await?
            {
                BridgeToHubMessage::SdRecordingList { response } => Ok(response),
                _ => Err(unexpected_reply("list SD recordings")),
            }
        })
    }

    fn start_p2p_stream<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        profile: StreamProfile,
        idle_timeout_secs: Option<u32>,
        is_aux: bool,
    ) -> BoxFuture<'a, P2pStartResult> {
        Box::pin(self.start_p2p(camera, stream_id, profile, idle_timeout_secs, is_aux))
    }

    fn stop_p2p_stream<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        is_aux: bool,
    ) -> BoxFuture<'a, Result<(), HubError>> {
        Box::pin(self.stop_p2p((camera.id.clone(), is_aux), stream_id, None))
    }

    fn start_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        stream_id: u32,
        request: SdPlaybackStartRequest,
        ws_owned: bool,
    ) -> BoxFuture<'a, Result<SdPlaybackSession, HubError>> {
        Box::pin(async move {
            let client = self.client()?;
            let camera_id = camera.id.clone();
            let controller = self.clone();
            let (tx, rx) = oneshot::channel();
            // A canceled handler must still receive the bridge's session ID so the
            // abandoned playback can be stopped, even when it never had a viewer.
            tokio::spawn(async move {
                let result = controller
                    .start_playback(&client, camera_id, stream_id, request, ws_owned)
                    .await;
                if result.is_err() {
                    let mut connection = lock(&controller.0.connection);
                    if connection.is_current(&client) {
                        connection.bridge_streams.remove(&stream_id);
                        connection.early_ended_playbacks.remove(&stream_id);
                    }
                    controller.0.media.release_idle_stream_by_id(stream_id);
                }
                let _ = tx.send(result);
            });
            let mut reply = rx.await.map_err(|_| bridge_unavailable())??;
            Ok(reply
                .session
                .take()
                .expect("playback reply includes a session"))
        })
    }

    fn stop_sd_playback<'a>(
        &'a self,
        camera: &'a CameraInfo,
        request: SdPlaybackStopRequest,
    ) -> BoxFuture<'a, Result<u32, HubError>> {
        Box::pin(async move {
            let (client, session) =
                self.begin_playback_stop(&camera.id, &request.session_id, None)?;
            self.stop_playback_task(client, session, false)
                .await
                .map_err(|_| HubError::Internal("SD playback stop task failed".into()))?
        })
    }

    fn submit_auth_challenge(
        &self,
        submission: AuthChallengeSubmission,
    ) -> BoxFuture<'_, Result<AuthChallengeResponse, HubError>> {
        Box::pin(async move {
            let client = self.client()?;
            let (seq, reply) = client
                .request_sequenced(
                    HubToBridgeMessage::SubmitAuthChallenge { submission },
                    self.0.config.request_timeout,
                )
                .await
                .map_err(sanitize_bridge_error)?;
            let BridgeToHubMessage::AuthStateChanged { auth, .. } = reply else {
                return Err(unexpected_reply("submit auth challenge"));
            };
            let applied = self.apply_auth_state(&client, seq, auth, true).await?;
            Ok(AuthChallengeResponse {
                accepted: true,
                auth: applied.auth,
                message: None,
            })
        })
    }
}

fn bridge_unavailable() -> HubError {
    HubError::BridgeUnavailable("eufy sidecar bridge is not connected".into())
}

fn unexpected_reply(operation: &str) -> HubError {
    HubError::Internal(format!("unexpected bridge reply for {operation}"))
}

fn sanitize_bridge_error(err: HubError) -> HubError {
    match err {
        HubError::Internal(_) => HubError::Internal("bridge reported an internal error".into()),
        err => err,
    }
}

fn decode_image(encoded: &str, max_bytes: usize) -> Result<Vec<u8>, HubError> {
    let invalid =
        || HubError::BridgeUnavailable("bridge returned an invalid or oversized image".into());
    if encoded.len() > max_bytes.div_ceil(3) * 4 {
        return Err(invalid());
    }
    let mut bytes = Vec::new();
    STANDARD
        .decode_vec(encoded, &mut bytes)
        .map_err(|_| invalid())?;
    if bytes.len() > max_bytes {
        return Err(invalid());
    }
    Ok(bytes)
}

fn idle_telemetry() -> StreamTelemetry {
    StreamTelemetry {
        state: StreamState::Idle,
        active_profile: None,
        stream_id: None,
        video_codec: None,
        audio_codec: None,
        width: None,
        height: None,
        fps: None,
        bitrate_kbps: None,
        last_frame_age_ms: None,
        viewer_count: 0,
        updated_at_ms: None,
    }
}

async fn merge_bridge_camera(
    state: &AppState,
    desc: BridgeCameraDescriptor,
) -> Result<(), HubError> {
    let existing = state.store.get_camera(&desc.id).await?;
    let rtsp_config = state
        .config
        .rtsp_cameras
        .iter()
        .find(|camera| camera.id == desc.id);
    let mut capabilities = Vec::new();
    if rtsp_config.is_some()
        || existing.as_ref().is_some_and(|camera| {
            camera.power_mode == PowerMode::Wired && camera.has_capability(CameraCapability::Rtsp)
        })
    {
        capabilities.push(CameraCapability::Rtsp);
    }
    for capability in desc.capabilities {
        if !capabilities.contains(&capability) {
            capabilities.push(capability);
        }
    }
    let previous_profile = existing.as_ref().map(|camera| camera.preferred_profile);
    let preferred_profile = if capabilities.contains(&CameraCapability::Rtsp)
        && (rtsp_config.is_some() || previous_profile == Some(StreamProfile::Rtsp))
    {
        StreamProfile::Rtsp
    } else {
        previous_profile
            .filter(|profile| matches!(profile, StreamProfile::P2P | StreamProfile::P2PHd))
            .unwrap_or(StreamProfile::P2PHd)
    };
    let mut stream = state
        .media
        .telemetry(&desc.id)
        .or_else(|| {
            existing
                .as_ref()
                .map(|camera| camera.stream.clone())
                .filter(|stream| matches!(stream.state, StreamState::Idle | StreamState::Offline))
        })
        .unwrap_or_else(idle_telemetry);
    if rtsp_config.is_none() && !state.media.has_persistent_ingest(&desc.id) {
        let next_state = match (desc.online, stream.state) {
            (false, StreamState::Idle) => Some(StreamState::Offline),
            (true, StreamState::Offline) => Some(StreamState::Idle),
            _ => None,
        };
        if let Some(next_state) = next_state {
            stream = state.media.set_stream_state(&desc.id, None, next_state);
            state.broadcast_stream_telemetry(&desc.id, stream.clone());
        }
    }
    state
        .register_camera(CameraInfo {
            id: desc.id,
            name: desc.name,
            model: desc.model,
            power_mode: desc.power_mode,
            capabilities,
            preferred_profile,
            stream,
            battery_solar: desc.battery_solar,
            enabled: existing.as_ref().is_none_or(|camera| camera.enabled),
            last_snapshot_at_ms: existing
                .as_ref()
                .and_then(|camera| camera.last_snapshot_at_ms),
            idle_sleep_timeout_secs: existing
                .as_ref()
                .and_then(|camera| camera.idle_sleep_timeout_secs),
        })
        .await?;
    Ok(())
}

async fn record_push_event(
    state: &AppState,
    mut event: EventRecord,
    thumbnail_base64: Option<String>,
    thumbnail_mime_type: Option<String>,
) -> Result<(), HubError> {
    let thumbnail = thumbnail_base64
        .filter(|encoded| !encoded.is_empty())
        .and_then(
            |encoded| match decode_image(&encoded, MAX_THUMBNAIL_BYTES) {
                Ok(bytes) => Some(bytes),
                Err(_) => {
                    tracing::warn!("ignoring invalid or oversized bridge event thumbnail");
                    None
                }
            },
        );
    // The snapshot endpoint serves the latest camera image, which can change.
    event.thumbnail_url = None;
    if let Some(bytes) = thumbnail {
        if state.store.get_camera(&event.camera_id).await?.is_some() {
            let metadata = SnapshotMetadata {
                camera_id: event.camera_id.clone(),
                captured_at_ms: event.occurred_at_ms,
                content_type: thumbnail_mime_type.unwrap_or_else(|| "image/jpeg".into()),
                byte_len: bytes.len() as u64,
                width: None,
                height: None,
                etag: None,
            };
            let _ = state.record_snapshot_if_newer(metadata, bytes).await?;
        }
    }
    state.record_event(event).await?;
    Ok(())
}

/// Handle to the bridge process and its reconnecting IPC supervisor.
pub struct BridgeSupervisor {
    shutdown_tx: watch::Sender<bool>,
    join: Option<JoinHandle<()>>,
}

impl BridgeSupervisor {
    /// Validate the bridge configuration and start supervision in the background.
    pub fn spawn(state: Arc<AppState>) -> Result<Self, HubError> {
        let config = &state.config.bridge;
        config
            .validate()
            .map_err(|err| HubError::InvalidRequest(err.to_string()))?;
        let controller = state
            .bridge_controller()
            .cloned()
            .ok_or_else(|| HubError::InvalidRequest("no bridge controller configured".into()))?;
        let endpoint =
            validate_loopback_ipc_url(&config.ipc_url).map_err(HubError::InvalidRequest)?;
        let mut app_state = lock(&controller.0.app_state);
        if app_state.is_some() {
            return Err(HubError::Conflict(
                "bridge supervisor is already running".into(),
            ));
        }
        *app_state = Some(Arc::downgrade(&state));
        drop(app_state);

        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let viewer_rx = state.media.subscribe_viewer_changes();
        let data_dir = state.config.data_dir.clone();
        let join = tokio::spawn(run_supervisor(
            controller,
            endpoint,
            data_dir,
            shutdown_rx,
            viewer_rx,
        ));
        Ok(Self {
            shutdown_tx,
            join: Some(join),
        })
    }

    /// Request shutdown without waiting for it to finish.
    pub fn cancel(&self) {
        self.shutdown_tx.send_replace(true);
    }

    /// Stop supervision, shut down IPC, and reap a managed process.
    pub async fn shutdown(mut self) {
        self.cancel();
        if let Some(join) = self.join.take() {
            if let Err(err) = join.await {
                tracing::warn!(error = %err, "bridge supervisor task failed");
            }
        }
    }
}

impl Drop for BridgeSupervisor {
    fn drop(&mut self) {
        self.cancel();
    }
}

async fn run_supervisor(
    controller: BridgeController,
    endpoint: ParsedBridgeEndpoint,
    data_dir: PathBuf,
    mut shutdown_rx: watch::Receiver<bool>,
    mut viewer_rx: mpsc::UnboundedReceiver<ViewerCountChange>,
) {
    let config = &controller.0.config;
    let mut backoff = ExponentialBackoff::new(config.initial_backoff, config.max_backoff);
    while !*shutdown_rx.borrow() {
        let (mut child, attempt_endpoint) = if config.spawn {
            let attempt_endpoint = endpoint.for_managed_spawn();
            if !loopback_port_available(&attempt_endpoint).await {
                tracing::warn!("bridge IPC port is already in use; retrying");
                if wait_to_retry(&mut shutdown_rx, &mut viewer_rx, backoff.next_delay()).await {
                    break;
                }
                continue;
            }
            match BridgeProcess::spawn(config, &attempt_endpoint, &data_dir) {
                Ok(process) => (Some(process), attempt_endpoint),
                Err(_) => {
                    tracing::warn!("could not start bridge sidecar; retrying");
                    if wait_to_retry(&mut shutdown_rx, &mut viewer_rx, backoff.next_delay()).await {
                        break;
                    }
                    continue;
                }
            }
        } else {
            (None, endpoint.clone())
        };

        let startup_budget = if config.spawn {
            config.startup_timeout
        } else {
            config.connect_timeout
        };
        let expected_child_pid = child.as_ref().and_then(BridgeProcess::pid);
        let frame_controller = controller.clone();
        let frame_session = Arc::new(());
        let on_frame: Arc<dyn Fn(MediaFrameRef<'_>) + Send + Sync> = {
            let frame_session = Arc::clone(&frame_session);
            Arc::new(move |frame| frame_controller.on_frame(&frame_session, frame))
        };
        let connected = tokio::select! {
            biased;
            _ = wait_shutdown(&mut shutdown_rx) => None,
            _ = wait_for_child(&mut child) => None,
            connected = connect_with_retry(&attempt_endpoint, config.connect_timeout, startup_budget, on_frame, expected_child_pid) => connected,
        };
        if let Some((session, ready)) = connected {
            let client = Arc::new(session.client);
            let unsolicited_done_tx =
                lock(&controller.0.connection).attach(Arc::clone(&client), frame_session);
            let _ = controller
                .apply_auth_state(&client, 0, ready.auth, false)
                .await;
            controller
                .apply_camera_updates(&client, 0, ready.cameras)
                .await;
            let graceful = run_session(
                &controller,
                &client,
                (session.unsolicited_rx, unsolicited_done_tx),
                &mut viewer_rx,
                &mut shutdown_rx,
                &mut child,
                &mut backoff,
            )
            .await;
            if !graceful {
                client.force_close();
            }
            {
                let mut watermark = controller.0.auth_gate.lock().await;
                controller.disconnect(!graceful);
                *watermark = None;
                // Drain any camera merge already in progress before publishing the disconnect.
                controller.0.camera_gate.lock().await.clear();
                if let Some(state) = controller.app_state() {
                    let auth = match state.auth_status().await.auth {
                        AuthState::Authenticated { .. }
                        | AuthState::CaptchaRequired { .. }
                        | AuthState::TwoFactorRequired { .. }
                            if !graceful =>
                        {
                            AuthState::Connecting
                        }
                        auth => auth,
                    };
                    state.set_auth_status(auth, false).await;
                }
            }
            if graceful {
                let _ = timeout(config.shutdown_timeout, async {
                    if child.is_some() {
                        let _ = client
                            .send_fire_and_forget(HubToBridgeMessage::Shutdown)
                            .await;
                    }
                    client.close().await;
                })
                .await;
                client.force_close();
            }
            if let Some(mut child) = child.take() {
                if graceful {
                    let _ = timeout(config.shutdown_timeout, child.wait()).await;
                }
                child.terminate(config.shutdown_timeout).await;
            }
            if graceful {
                break;
            }
            tracing::warn!("bridge IPC disconnected; reconnecting");
        } else {
            if let Some(mut child) = child.take() {
                child.terminate(config.shutdown_timeout).await;
            }
            if *shutdown_rx.borrow() {
                break;
            }
            tracing::warn!("bridge did not become ready; retrying");
        }

        if wait_to_retry(&mut shutdown_rx, &mut viewer_rx, backoff.next_delay()).await {
            break;
        }
    }
    *lock(&controller.0.app_state) = None;
}

async fn loopback_port_available(endpoint: &ParsedBridgeEndpoint) -> bool {
    let Ok(addresses) = lookup_host((endpoint.host.as_str(), endpoint.port)).await else {
        return false;
    };
    let mut resolved = false;
    for addr in addresses {
        if !addr.ip().is_loopback() || TcpListener::bind(addr).await.is_err() {
            return false;
        }
        resolved = true;
    }
    resolved
}

async fn wait_shutdown(shutdown_rx: &mut watch::Receiver<bool>) {
    let _ = shutdown_rx.wait_for(|shutdown| *shutdown).await;
}

async fn wait_for_child(child: &mut Option<BridgeProcess>) {
    match child {
        Some(child) => {
            let _ = child.wait().await;
        }
        None => pending().await,
    }
}

async fn wait_to_retry(
    shutdown_rx: &mut watch::Receiver<bool>,
    viewer_rx: &mut mpsc::UnboundedReceiver<ViewerCountChange>,
    delay: Duration,
) -> bool {
    let delay = sleep(delay);
    tokio::pin!(delay);
    loop {
        tokio::select! {
            _ = wait_shutdown(shutdown_rx) => return true,
            _ = &mut delay => return false,
            Some(_) = viewer_rx.recv() => {},
        }
    }
}

async fn connect_with_retry(
    endpoint: &ParsedBridgeEndpoint,
    attempt_timeout: Duration,
    startup_budget: Duration,
    on_frame: Arc<dyn Fn(MediaFrameRef<'_>) + Send + Sync>,
    expected_child_pid: Option<u32>,
) -> Option<(IpcSession, ReadyPayload)> {
    timeout(startup_budget, async {
        let mut delay = Duration::from_millis(50);
        loop {
            if let Ok(connected) = IpcClient::connect(
                endpoint,
                attempt_timeout,
                Arc::clone(&on_frame),
                expected_child_pid,
            )
            .await
            {
                return connected;
            }
            sleep(delay).await;
            delay = (delay * 2).min(Duration::from_millis(250));
        }
    })
    .await
    .ok()
}

async fn run_session(
    controller: &BridgeController,
    client: &Arc<IpcClient>,
    (mut unsolicited_rx, unsolicited_done_tx): (
        mpsc::Receiver<UnsolicitedMessage>,
        watch::Sender<u64>,
    ),
    viewer_rx: &mut mpsc::UnboundedReceiver<ViewerCountChange>,
    shutdown_rx: &mut watch::Receiver<bool>,
    child: &mut Option<BridgeProcess>,
    backoff: &mut ExponentialBackoff,
) -> bool {
    let config = &controller.0.config;
    let initial_auth =
        client.request_sequenced(HubToBridgeMessage::GetAuthStatus, config.request_timeout);
    tokio::pin!(initial_auth);
    let mut auth_synced = None;
    let mut inventory = None;
    let mut setup_verified = false;
    let mut verified = false;
    let stable_session = sleep(config.heartbeat_interval);
    tokio::pin!(stable_session);
    let mut heartbeat_tick = interval_at(
        Instant::now() + config.heartbeat_interval,
        config.heartbeat_interval,
    );
    heartbeat_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut telemetry_tick = interval_at(Instant::now() + TELEMETRY_INTERVAL, TELEMETRY_INTERVAL);
    telemetry_tick.set_missed_tick_behavior(MissedTickBehavior::Skip);
    let mut heartbeat = None;
    loop {
        tokio::select! {
            _ = wait_shutdown(shutdown_rx) => return true,
            _ = wait_for_child(child) => return false,
            reply = &mut initial_auth, if auth_synced.is_none() => {
                // Apply auth in the branch body. The selected future must not retain the
                // auth gate while another branch may need it for an unsolicited update.
                auth_synced = Some(match reply {
                    Ok((seq, BridgeToHubMessage::AuthStateChanged { auth, .. })) => {
                        controller.apply_auth_state(client, seq, auth, false).await.is_ok()
                    }
                    _ => {
                        tracing::debug!("bridge auth status sync did not complete");
                        false
                    }
                });
                inventory = Some(Box::pin(controller.request_camera_list(client)));
            }
            result = async { inventory.as_mut().expect("inventory was checked").await }, if inventory.is_some() => {
                inventory = None;
                if let Ok((seq, cameras)) = result {
                    // Apply inventory in the branch body so the polled future cannot
                    // hold the camera gate when handling an unsolicited update.
                    controller.apply_camera_updates(client, seq, cameras).await;
                    if auth_synced == Some(true) {
                        setup_verified = true;
                        stable_session.as_mut().reset(Instant::now() + config.heartbeat_interval);
                    }
                } else {
                    tracing::debug!("bridge inventory sync did not complete");
                }
            }
            _ = &mut stable_session, if setup_verified && !verified => {
                if client.is_closed() {
                    return false;
                }
                backoff.reset();
                verified = true;
            }
            _ = heartbeat_tick.tick(), if heartbeat.is_none() => {
                heartbeat = Some(Box::pin(ping(client, config.heartbeat_timeout)));
            }
            healthy = async { heartbeat.as_mut().expect("heartbeat was checked").await }, if heartbeat.is_some() => {
                if !healthy {
                    tracing::warn!("bridge heartbeat failed");
                    return false;
                }
                backoff.reset();
                verified = true;
                heartbeat = None;
            }
            _ = telemetry_tick.tick() => controller.broadcast_active_telemetry(),
            message = unsolicited_rx.recv() => {
                let Some(message) = message else { return false };
                let seq = message.seq;
                let result = handle_unsolicited(controller, client, message).await;
                unsolicited_done_tx.send_replace(seq);
                if result.is_err() {
                    tracing::warn!("could not persist bridge update");
                }
            }
            Some(change) = viewer_rx.recv() => controller.handle_viewer_change(change),
        }
    }
}

async fn ping(client: &IpcClient, deadline: Duration) -> bool {
    let timestamp_ms = now_unix_ms();
    matches!(timeout(deadline, client.request(HubToBridgeMessage::Ping { timestamp_ms }, deadline)).await,
        Ok(Ok(BridgeToHubMessage::Pong { timestamp_ms: echoed, .. })) if echoed == timestamp_ms)
}

async fn handle_unsolicited(
    controller: &BridgeController,
    client: &Arc<IpcClient>,
    UnsolicitedMessage {
        seq,
        correlated,
        message,
    }: UnsolicitedMessage,
) -> Result<(), HubError> {
    let Some(state) = controller.app_state() else {
        return Ok(());
    };
    match message {
        BridgeToHubMessage::CameraList { cameras } => {
            controller.apply_camera_updates(client, seq, cameras).await
        }
        BridgeToHubMessage::CameraStateUpdated { camera } => {
            controller
                .apply_camera_updates(client, seq, vec![camera])
                .await
        }
        BridgeToHubMessage::AuthStateChanged { auth, .. } => {
            controller.apply_auth_state(client, seq, auth, true).await?;
        }
        BridgeToHubMessage::PushEvent {
            event,
            thumbnail_base64,
            thumbnail_mime_type,
        } => {
            record_push_event(&state, event, thumbnail_base64, thumbnail_mime_type).await?;
        }
        // Only the original refresh caller can verify the snapshot generation.
        BridgeToHubMessage::SnapshotCaptured { .. } if correlated => {}
        BridgeToHubMessage::SnapshotCaptured {
            metadata,
            image_base64,
        } => {
            let bytes = decode_image(&image_base64, MAX_SNAPSHOT_BYTES)?;
            if state.store.get_camera(&metadata.camera_id).await?.is_some() {
                let _ = state.record_snapshot_if_newer(metadata, bytes).await?;
            }
        }
        BridgeToHubMessage::P2pStreamStopped {
            camera_id,
            stream_id,
            ..
        } => {
            controller.p2p_stopped(camera_id, stream_id);
        }
        BridgeToHubMessage::SdPlaybackStopped {
            camera_id,
            session_id,
            stream_id,
            ..
        } => {
            controller.playback_stopped(camera_id, session_id, stream_id);
        }
        BridgeToHubMessage::SdPlaybackStarted { session } => {
            // The request may have timed out before this correlated reply arrived.
            if controller.playback_session_id(session.stream_id).is_none() {
                controller.stop_playback_task(
                    Arc::clone(client),
                    ActivePlaybackSession::new(&session, false),
                    true,
                );
            }
        }
        _ => {}
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use futures_util::{SinkExt, StreamExt};
    use tokio::net::{TcpListener, TcpStream};
    use tokio_tungstenite::{accept_async, tungstenite::Message, WebSocketStream};
    use watchwall_protocol::{BridgeToHubEnvelope, HubToBridgeEnvelope, PROTOCOL_VERSION};

    use super::*;
    use crate::config::HubConfig;
    use crate::mock::default_mock_cameras;

    type Socket = WebSocketStream<TcpStream>;
    const TEST_TIMEOUT: Duration = Duration::from_secs(5);

    async fn reply(socket: &mut Socket, request_id: Option<String>, message: BridgeToHubMessage) {
        let envelope = BridgeToHubEnvelope::new(request_id, message);
        socket
            .send(Message::Text(
                serde_json::to_string(&envelope).unwrap().into(),
            ))
            .await
            .unwrap();
    }

    async fn request(socket: &mut Socket) -> HubToBridgeEnvelope {
        let message = timeout(TEST_TIMEOUT, socket.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        serde_json::from_str(message.to_text().unwrap()).unwrap()
    }

    async fn session_and_peer() -> (IpcSession, Socket) {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint =
            validate_loopback_ipc_url(&format!("ws://{}/ipc", listener.local_addr().unwrap()))
                .unwrap();
        let peer = async {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = accept_async(stream).await.unwrap();
            reply(
                &mut socket,
                None,
                BridgeToHubMessage::Ready {
                    bridge_version: "test".into(),
                    protocol_version: PROTOCOL_VERSION,
                    auth: AuthState::Unconfigured,
                    cameras: Vec::new(),
                },
            )
            .await;
            socket
        };
        let connect = IpcClient::connect(&endpoint, TEST_TIMEOUT, Arc::new(|_| {}), None);
        let (session, socket) = tokio::join!(connect, peer);
        (session.unwrap().0, socket)
    }

    async fn controller_and_peer() -> (BridgeController, Socket) {
        let (session, socket) = session_and_peer().await;
        let config = HubConfig::default();
        let media = MediaHub::new(&config);
        let controller = BridgeController::new(config.bridge, media);
        lock(&controller.0.connection).client = Some(Arc::new(session.client));
        // Hold the unsolicited receiver so the I/O task can still deliver pushes.
        tokio::spawn(async move {
            let mut rx = session.unsolicited_rx;
            while rx.recv().await.is_some() {}
        });
        (controller, socket)
    }

    #[tokio::test]
    async fn ready_then_crash_increases_backoff_until_a_successful_heartbeat() {
        let config = HubConfig {
            bridge: BridgeSupervisorConfig {
                heartbeat_interval: Duration::from_millis(30),
                ..BridgeSupervisorConfig::default()
            },
            ..HubConfig::default()
        };
        let controller = BridgeController::new(config.bridge.clone(), MediaHub::new(&config));
        let initial = Duration::from_millis(50);
        let mut backoff = ExponentialBackoff::new(initial, initial * 8);
        let (_shutdown_tx, mut shutdown_rx) = watch::channel(false);
        let (_viewer_tx, mut viewer_rx) = mpsc::unbounded_channel();
        let mut child = None;
        for delay in [initial, initial * 2] {
            let (mut session, peer) = session_and_peer().await;
            drop(peer);
            assert!(timeout(TEST_TIMEOUT, session.unsolicited_rx.recv())
                .await
                .unwrap()
                .is_none());
            let client = Arc::new(session.client);
            assert!(
                !run_session(
                    &controller,
                    &client,
                    (session.unsolicited_rx, watch::channel(0).0),
                    &mut viewer_rx,
                    &mut shutdown_rx,
                    &mut child,
                    &mut backoff
                )
                .await
            );
            assert_eq!(backoff.next_delay(), delay);
        }
        let (session, mut peer) = session_and_peer().await;
        let client = Arc::new(session.client);
        let (graceful, ()) = tokio::join!(
            run_session(
                &controller,
                &client,
                (session.unsolicited_rx, watch::channel(0).0),
                &mut viewer_rx,
                &mut shutdown_rx,
                &mut child,
                &mut backoff
            ),
            async move {
                // Leave initial setup incomplete to exercise the heartbeat reset specifically.
                assert_eq!(
                    request(&mut peer).await.message,
                    HubToBridgeMessage::GetAuthStatus
                );
                let ping = request(&mut peer).await;
                let HubToBridgeMessage::Ping { timestamp_ms } = ping.message else {
                    panic!("expected heartbeat");
                };
                reply(
                    &mut peer,
                    ping.request_id,
                    BridgeToHubMessage::Pong {
                        timestamp_ms,
                        bridge_time_ms: 0,
                    },
                )
                .await;
                // The next heartbeat is scheduled only after the preceding Pong is validated.
                assert!(matches!(
                    request(&mut peer).await.message,
                    HubToBridgeMessage::Ping { .. }
                ));
            }
        );
        assert!(!graceful);
        assert_eq!(backoff.next_delay(), initial);
    }

    #[tokio::test]
    async fn auth_watermark_rejects_older_replies_and_updates_from_a_replaced_connection() {
        let (controller, mut peer) = controller_and_peer().await;
        let state = Arc::new(AppState::new(
            HubConfig::default(),
            crate::store::HubStore::open_in_memory().unwrap(),
        ));
        *lock(&controller.0.app_state) = Some(Arc::downgrade(&state));
        let old = controller.client().unwrap();
        let (response, latest) = tokio::join!(
            controller.submit_auth_challenge(AuthChallengeSubmission::Captcha {
                challenge_id: "fixture".into(),
                answer: "fixture-answer".into(),
            }),
            async {
                let challenge = request(&mut peer).await;
                let latest = controller
                    .apply_auth_state(&old, 2, AuthState::Connecting, false)
                    .await
                    .unwrap();
                reply(
                    &mut peer,
                    challenge.request_id,
                    BridgeToHubMessage::AuthStateChanged {
                        auth: AuthState::Unconfigured,
                        updated_at_ms: 0,
                    },
                )
                .await;
                latest
            }
        );
        assert_eq!(response.unwrap().auth, latest.auth);
        assert_eq!(state.auth_status().await, latest);

        let (session, _peer) = session_and_peer().await;
        let current = Arc::new(session.client);
        lock(&controller.0.connection).client = Some(Arc::clone(&current));
        let current_status = controller
            .apply_auth_state(&current, 0, AuthState::Unconfigured, false)
            .await
            .unwrap();
        let stale = controller
            .apply_auth_state(&old, 3, AuthState::Connecting, false)
            .await
            .unwrap();
        assert_eq!(stale, current_status);
        assert_eq!(state.auth_status().await, current_status);
    }

    #[tokio::test]
    async fn shared_p2p_start_survives_first_viewer_canceling_and_stops_after_last_viewer() {
        let (controller, mut peer) = controller_and_peer().await;
        let camera = default_mock_cameras()
            .into_iter()
            .find(CameraInfo::is_battery_solar)
            .unwrap();
        let media = &controller.0.media;
        let mut changes = media.subscribe_viewer_changes();
        let (start, first_viewer) = media.subscribe(&camera.id, StreamProfile::P2PHd, true);
        let stream_id = start.stream_id;
        let first = tokio::spawn({
            let controller = controller.clone();
            let camera = camera.clone();
            async move {
                let _viewer = first_viewer;
                controller
                    .start_p2p(&camera, stream_id, StreamProfile::P2PHd, Some(1), false)
                    .await
            }
        });
        let wake = request(&mut peer).await;
        assert_eq!(
            wake.message,
            HubToBridgeMessage::StartP2pStream {
                camera_id: camera.id.clone(),
                stream_id,
                profile: StreamProfile::P2PHd,
                idle_timeout_secs: Some(0),
            }
        );

        let (second_start, second_viewer) = media.subscribe(&camera.id, StreamProfile::P2PHd, true);
        assert_eq!(second_start.stream_id, stream_id);
        let second = controller.start_p2p(&camera, stream_id, StreamProfile::P2PHd, None, false);
        tokio::pin!(second);
        assert!(futures_util::poll!(&mut second).is_pending());
        first.abort();
        assert!(first.await.unwrap_err().is_cancelled());

        reply(
            &mut peer,
            wake.request_id,
            BridgeToHubMessage::P2pStreamStarted {
                camera_id: camera.id.clone(),
                stream_id,
                profile: StreamProfile::P2PHd,
                video_codec: Some(MediaCodec::H265),
                audio_codec: None,
            },
        )
        .await;
        assert_eq!(
            timeout(TEST_TIMEOUT, second).await.unwrap().unwrap(),
            StreamState::Connecting
        );
        drop(second_viewer);
        while let Ok(change) = changes.try_recv() {
            controller.handle_viewer_change(change);
        }
        let stop = request(&mut peer).await;
        assert_eq!(
            stop.message,
            HubToBridgeMessage::StopP2pStream {
                camera_id: camera.id.clone(),
                stream_id,
            }
        );
        assert_eq!(media.viewer_count_for_stream(stream_id), None);
        reply(
            &mut peer,
            stop.request_id,
            BridgeToHubMessage::P2pStreamStopped {
                camera_id: camera.id.clone(),
                stream_id,
                reason: None,
            },
        )
        .await;
    }

    #[tokio::test]
    async fn idle_timer_rearms_for_viewer_activity_before_notices_are_consumed() {
        let (controller, mut peer) = controller_and_peer().await;
        let camera = default_mock_cameras().into_iter().next().unwrap();
        let media = &controller.0.media;
        let mut changes = media.subscribe_viewer_changes();
        let (start, viewer) = media.subscribe(&camera.id, StreamProfile::P2PHd, true);
        let stream_id = start.stream_id;
        drop(viewer);
        let (_, idle_seq) = media.viewer_state_for_stream(stream_id).unwrap();
        while changes.try_recv().is_ok() {}

        let key = (camera.id.clone(), false);
        let idle_timeout = Duration::from_millis(150);
        let timer =
            controller.spawn_idle_timer(key.clone(), stream_id, Duration::from_millis(1), idle_seq);
        lock(&controller.0.connection).p2p.insert(
            key,
            P2pEntry::Active {
                stream_id,
                profile: StreamProfile::P2PHd,
                idle_timeout,
                video_codec: Some(MediaCodec::H264),
                idle_timer: timer,
            },
        );
        let (reattached, viewer) = media.subscribe(&camera.id, StreamProfile::P2PHd, true);
        assert_eq!(reattached.stream_id, stream_id);
        drop(viewer);
        let detached_at = Instant::now();

        let stop = request(&mut peer).await;
        assert!(detached_at.elapsed() >= idle_timeout);
        assert_eq!(changes.try_recv().unwrap().viewer_count, 1);
        assert_eq!(changes.try_recv().unwrap().viewer_count, 0);
        assert_eq!(
            stop.message,
            HubToBridgeMessage::StopP2pStream {
                camera_id: camera.id.clone(),
                stream_id,
            }
        );
        reply(
            &mut peer,
            stop.request_id,
            BridgeToHubMessage::P2pStreamStopped {
                camera_id: camera.id,
                stream_id,
                reason: None,
            },
        )
        .await;
    }

    #[tokio::test]
    async fn canceled_rest_playback_start_stops_the_abandoned_session() {
        let (controller, mut peer) = controller_and_peer().await;
        let camera = default_mock_cameras().into_iter().next().unwrap();
        let (stream_id, _) = controller.0.media.create_playback_stream(&camera.id, false);
        let session = SdPlaybackSession {
            session_id: "test-session".into(),
            camera_id: camera.id.clone(),
            recording_id: "test-recording".into(),
            stream_id,
            started_at_ms: 1,
        };
        let start = tokio::spawn({
            let controller = controller.clone();
            let request = SdPlaybackStartRequest {
                camera_id: camera.id.clone(),
                recording_id: session.recording_id.clone(),
                start_offset_ms: None,
                storage_path: None,
            };
            async move {
                controller
                    .start_sd_playback(&camera, stream_id, request, false)
                    .await
            }
        });
        let start_request = request(&mut peer).await;
        assert!(
            matches!(start_request.message, HubToBridgeMessage::StartSdPlayback { stream_id: id, .. } if id == stream_id)
        );
        start.abort();
        assert!(start.await.unwrap_err().is_cancelled());
        reply(
            &mut peer,
            start_request.request_id,
            BridgeToHubMessage::SdPlaybackStarted {
                session: session.clone(),
            },
        )
        .await;
        let stop = request(&mut peer).await;
        assert_eq!(
            stop.message,
            HubToBridgeMessage::StopSdPlayback {
                camera_id: session.camera_id.clone(),
                session_id: session.session_id.clone(),
                stream_id,
            }
        );
        assert_eq!(
            controller.playback_session_id(stream_id).as_deref(),
            Some("test-session")
        );
        assert_eq!(
            controller.0.media.viewer_count_for_stream(stream_id),
            Some(0)
        );
        reply(
            &mut peer,
            stop.request_id,
            BridgeToHubMessage::SdPlaybackStopped {
                camera_id: session.camera_id,
                session_id: session.session_id,
                stream_id,
                reason: None,
            },
        )
        .await;
        timeout(TEST_TIMEOUT, async {
            while controller.playback_session_id(stream_id).is_some() {
                tokio::task::yield_now().await;
            }
        })
        .await
        .unwrap();
        assert!(controller
            .0
            .media
            .viewer_count_for_stream(stream_id)
            .is_none());
    }
}
