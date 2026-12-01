//! In-memory media fan-out hub with a per-camera GOP cache.
//!
//! The hub never blocks a producer: every subscriber owns a bounded channel and frames are
//! delivered with `try_send`. A subscriber whose channel fills up is marked as needing a keyframe
//! resync; it silently skips delta frames until the next video keyframe (preceded by the cached
//! parameter sets) so it never decodes a corrupted GOP. Late joiners are served from the GOP
//! cache (`PARAM_SET` frames followed by the most recent keyframe GOP) without duplicates or gaps.
//!
//! All locks are `std::sync::Mutex` and are only held for short, purely in-memory critical
//! sections; nothing here awaits while a lock is held.
//!
//! # Lock ordering
//!
//! Every lock obeys one strict total order; no code acquires an earlier tier while holding a
//! later one:
//!
//! 1. Outer maps: `cameras`, `aux_p2p`, `playback_streams`. Locked only to look up or insert an
//!    `Arc<Mutex<CameraState>>`, then released *before* locking any `CameraState`.
//! 2. Per-stream state: `Mutex<CameraState>`. Never acquires tier 1 while held.
//! 3. Leaf maps: `stream_routes`, `viewer_listeners`. Never acquire any other lock while held.

use std::collections::{HashMap, VecDeque};
use std::fmt;
use std::sync::atomic::{AtomicU32, AtomicU64, Ordering};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
use std::task::{Context, Poll};
use std::time::{Duration, Instant};

use bytes::Bytes;
use tokio::sync::mpsc::{self, error::TrySendError};
use watchwall_protocol::{
    FrameFlags, MediaCodec, MediaFrameHeader, MediaFrameRef, StreamProfile, StreamStartResponse,
    StreamState, StreamStopResponse, StreamTelemetry,
};

use crate::config::HubConfig;
use crate::error::HubError;

/// Maximum number of split `PARAM_SET` frames retained (e.g. H.265 VPS/SPS/PPS + one spare).
const MAX_PARAM_SET_FRAMES: usize = 4;
/// Window used for fps / bitrate estimates.
const ESTIMATE_WINDOW: Duration = Duration::from_secs(1);

/// One published frame, already encoded as a wire `MediaFrame` packet.
#[derive(Debug, Clone)]
pub struct FanoutFrame {
    /// Per-camera monotonically increasing publish sequence number (starts at `1`).
    pub seq: u64,
    /// Decoded header of `encoded`.
    pub header: MediaFrameHeader,
    /// Complete wire packet (24-byte header + payload), shared cheaply between subscribers.
    pub encoded: Bytes,
}

/// Media hub tuning derived from [`HubConfig`].
#[derive(Debug, Clone, Copy, PartialEq, Eq)]
pub struct MediaHubConfig {
    /// Bounded per-subscriber channel capacity.
    pub subscriber_channel_capacity: usize,
    /// Maximum frames retained in a camera's GOP cache.
    pub max_gop_frames: usize,
    /// Maximum encoded bytes retained in a camera's GOP cache.
    pub max_gop_bytes: usize,
}

impl From<&HubConfig> for MediaHubConfig {
    fn from(config: &HubConfig) -> Self {
        Self {
            subscriber_channel_capacity: config.subscriber_channel_capacity,
            max_gop_frames: config.max_gop_frames,
            max_gop_bytes: config.max_gop_bytes,
        }
    }
}

/// Outcome of a single [`MediaHub::publish_frame`] call.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct PublishReport {
    /// Stream identifier the frame was published on.
    pub stream_id: u32,
    /// Publish sequence number assigned to the frame.
    pub seq: u64,
    /// Subscribers that had the frame queued for delivery.
    pub delivered_subscribers: usize,
    /// Subscribers that did not receive the frame (queue full, awaiting keyframe resync, or
    /// closed). A parameter set held back for a resyncing subscriber is not counted.
    pub dropped_subscribers: usize,
}

/// Point-in-time media metrics for a camera.
#[derive(Debug, Clone, PartialEq, Eq, Default)]
pub struct CameraMediaMetrics {
    /// Active stream identifier, if any.
    pub stream_id: Option<u32>,
    /// Attached subscribers.
    pub viewer_count: u32,
    /// Frames currently held in the GOP cache.
    pub gop_len: usize,
    /// Parameter-set frames currently held.
    pub param_set_len: usize,
    /// Total frames published since the camera was first seen.
    pub published_frames: u64,
    /// Total frames dropped across all subscribers due to backpressure.
    pub total_dropped_frames: u64,
}

/// Which logical stream slot a unified `stream_id` belongs to.
#[derive(Debug, Clone, PartialEq, Eq)]
pub enum StreamRouteKind {
    /// The camera's primary (RTSP / P2P) stream.
    Live {
        /// Camera identifier.
        camera_id: String,
    },
    /// Auxiliary P2P stream, isolated from a persistent RTSP ingest on the same camera.
    AuxP2p {
        /// Camera identifier.
        camera_id: String,
    },
    /// SD card playback stream.
    SdPlayback {
        /// Camera identifier.
        camera_id: String,
        /// Unified stream identifier of this playback.
        stream_id: u32,
    },
}

/// Viewer-count transition on a stream (subscriber attached, detached or pruned as closed).
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ViewerCountChange {
    /// Stream slot the change happened on.
    pub kind: StreamRouteKind,
    /// Stream identifier active on the slot when the change was recorded.
    pub stream_id: Option<u32>,
    /// Active stream profile when the change was recorded.
    pub active_profile: Option<StreamProfile>,
    /// Viewer count after the change.
    pub viewer_count: u32,
}

fn lock<T>(mutex: &Mutex<T>) -> MutexGuard<'_, T> {
    mutex.lock().unwrap_or_else(PoisonError::into_inner)
}

#[derive(Debug)]
struct GopCache {
    param_sets: Vec<FanoutFrame>,
    gop_frames: Vec<FanoutFrame>,
    gop_bytes: usize,
    /// True until a keyframe starts a (non-truncated) GOP; deltas are not cached meanwhile.
    awaiting_keyframe: bool,
    /// Non-parameter-set media seen since the last parameter-set frame.
    media_since_param_set: bool,
}

impl GopCache {
    fn new() -> Self {
        Self {
            param_sets: Vec::new(),
            gop_frames: Vec::new(),
            gop_bytes: 0,
            awaiting_keyframe: true,
            media_since_param_set: false,
        }
    }

    fn clear(&mut self) {
        self.param_sets.clear();
        self.clear_gop();
        self.media_since_param_set = false;
    }

    fn clear_gop(&mut self) {
        self.gop_frames.clear();
        self.gop_bytes = 0;
        self.awaiting_keyframe = true;
    }

    fn start_gop(&mut self, frame: &FanoutFrame, config: &MediaHubConfig) {
        self.clear_gop();
        let len = frame.encoded.len();
        if config.max_gop_frames >= 1 && len <= config.max_gop_bytes {
            self.gop_frames.push(frame.clone());
            self.gop_bytes = len;
            self.awaiting_keyframe = false;
        }
    }

    fn push(&mut self, frame: &FanoutFrame, config: &MediaHubConfig) {
        let flags = frame.header.flags;
        if flags.is_end_of_stream() {
            self.clear();
            return;
        }
        let is_video_keyframe = flags.is_keyframe() && frame.header.codec.is_video();
        if flags.is_param_set() {
            if is_video_keyframe {
                // Combined parameter set + keyframe: keep parameters for later GOPs too, while
                // subscribe() deduplicates against gop_frames[0] so the current GOP replays once.
                self.param_sets.clear();
                self.param_sets.push(frame.clone());
                self.media_since_param_set = true;
                self.start_gop(frame, config);
            } else {
                if flags.is_discontinuity() {
                    self.clear_gop();
                }
                if self.media_since_param_set || self.param_sets.len() >= MAX_PARAM_SET_FRAMES {
                    self.param_sets.clear();
                }
                self.param_sets.push(frame.clone());
                self.media_since_param_set = false;
            }
            return;
        }
        self.media_since_param_set = true;
        if is_video_keyframe {
            self.start_gop(frame, config);
        } else if flags.is_discontinuity() {
            self.clear_gop();
        } else if !self.awaiting_keyframe {
            let len = frame.encoded.len();
            if self.gop_frames.len() < config.max_gop_frames
                && self.gop_bytes.saturating_add(len) <= config.max_gop_bytes
            {
                self.gop_frames.push(frame.clone());
                self.gop_bytes += len;
            } else {
                // Truncated: keep the clean prefix and stop appending until the next keyframe.
                self.awaiting_keyframe = true;
            }
        }
    }
}

#[derive(Debug)]
struct Subscriber {
    tx: mpsc::Sender<FanoutFrame>,
    dropped_frames: Arc<AtomicU64>,
    needs_keyframe_resync: bool,
}

#[derive(Debug)]
struct RateEstimator {
    window_start: Instant,
    video_frames: u32,
    bytes: u64,
    fps: Option<f32>,
    bitrate_kbps: Option<u32>,
}

impl RateEstimator {
    fn new() -> Self {
        Self {
            window_start: Instant::now(),
            video_frames: 0,
            bytes: 0,
            fps: None,
            bitrate_kbps: None,
        }
    }

    fn reset(&mut self) {
        *self = Self::new();
    }

    fn record(&mut self, frame: &FanoutFrame, now: Instant) {
        let flags = frame.header.flags;
        if flags.is_end_of_stream() {
            self.reset();
            return;
        }
        self.bytes += u64::from(frame.header.payload_len);
        if frame.header.codec.is_video() && !flags.is_param_set() {
            self.video_frames += 1;
        }
        let elapsed = now.duration_since(self.window_start);
        if elapsed >= ESTIMATE_WINDOW {
            let secs = elapsed.as_secs_f64();
            self.fps = Some((f64::from(self.video_frames) / secs) as f32);
            self.bitrate_kbps = Some((self.bytes as f64 * 8.0 / 1000.0 / secs) as u32);
            self.window_start = now;
            self.video_frames = 0;
            self.bytes = 0;
        }
    }
}

#[derive(Debug)]
struct CameraState {
    stream_id: Option<u32>,
    state: StreamState,
    active_profile: Option<StreamProfile>,
    video_codec: Option<MediaCodec>,
    audio_codec: Option<MediaCodec>,
    width: Option<u32>,
    height: Option<u32>,
    gop: GopCache,
    subscribers: HashMap<u64, Subscriber>,
    viewer_seq: u64,
    persistent_ingests: u32,
    last_seq: u64,
    /// Highest non-EOS `pts_us` published on the current stream.
    last_pts_us: u64,
    published_frames: u64,
    total_dropped_frames: u64,
    last_frame_at: Option<Instant>,
    updated_at_ms: Option<u64>,
    estimator: RateEstimator,
}

impl CameraState {
    fn new() -> Self {
        Self {
            stream_id: None,
            state: StreamState::Idle,
            active_profile: None,
            video_codec: None,
            audio_codec: None,
            width: None,
            height: None,
            gop: GopCache::new(),
            subscribers: HashMap::new(),
            viewer_seq: 0,
            persistent_ingests: 0,
            last_seq: 0,
            last_pts_us: 0,
            published_frames: 0,
            total_dropped_frames: 0,
            last_frame_at: None,
            updated_at_ms: None,
            estimator: RateEstimator::new(),
        }
    }

    fn telemetry(&self) -> StreamTelemetry {
        let last_frame_age_ms = if matches!(
            self.state,
            StreamState::Live | StreamState::Reconnecting | StreamState::Offline
        ) {
            self.last_frame_at
                .map(|at| u64::try_from(at.elapsed().as_millis()).unwrap_or(u64::MAX))
        } else {
            None
        };
        StreamTelemetry {
            state: self.state,
            active_profile: self.active_profile,
            stream_id: self.stream_id,
            video_codec: self.video_codec,
            audio_codec: self.audio_codec,
            width: self.width,
            height: self.height,
            fps: self.estimator.fps,
            bitrate_kbps: self.estimator.bitrate_kbps,
            last_frame_age_ms,
            viewer_count: self.viewer_count(),
            updated_at_ms: self.updated_at_ms,
        }
    }

    fn viewer_count(&self) -> u32 {
        u32::try_from(self.subscribers.len()).unwrap_or(u32::MAX)
    }

    fn viewer_change(&self, kind: StreamRouteKind) -> ViewerCountChange {
        ViewerCountChange {
            kind,
            stream_id: self.stream_id,
            active_profile: self.active_profile,
            viewer_count: self.viewer_count(),
        }
    }

    /// Returns the stream to `Idle` and forgets the stream id and all cached media.
    fn reset_idle(&mut self) {
        self.stream_id = None;
        self.gop.clear();
        self.state = StreamState::Idle;
        self.last_pts_us = 0;
        self.last_frame_at = None;
        self.width = None;
        self.height = None;
        self.estimator.reset();
    }
}

#[derive(Debug, PartialEq, Eq)]
pub enum IdleRelease {
    Released,
    Ended,
    HasViewers,
    ActivityChanged { viewer_seq: u64 },
}

enum Delivery {
    Delivered,
    Dropped,
    Deferred,
    Closed,
}

fn send(sub: &Subscriber, frame: &FanoutFrame) -> Result<(), TrySendError<FanoutFrame>> {
    if !frame.header.flags.is_end_of_stream() && sub.tx.capacity() <= 1 {
        return Err(if sub.tx.is_closed() {
            TrySendError::Closed(frame.clone())
        } else {
            TrySendError::Full(frame.clone())
        });
    }
    sub.tx.try_send(frame.clone())
}

fn deliver(sub: &mut Subscriber, frame: &FanoutFrame, param_sets: &[FanoutFrame]) -> Delivery {
    let flags = frame.header.flags;
    let is_eos = flags.is_end_of_stream();
    let is_param_set = flags.is_param_set();
    let is_keyframe = flags.is_keyframe() && frame.header.codec.is_video();

    if sub.needs_keyframe_resync && !is_eos {
        if is_keyframe {
            // Replay parameter sets ahead of the keyframe; a combined PARAM_SET|KEYFRAME carries
            // its own parameters. Stay in resync until the full recovery sequence fits.
            let prefix: &[FanoutFrame] = if is_param_set { &[] } else { param_sets };
            let required = prefix.len() + 1;
            if sub.tx.capacity().saturating_sub(1) < required {
                return Delivery::Dropped;
            }
            for param_frame in prefix {
                match send(sub, param_frame) {
                    Ok(()) => {}
                    Err(TrySendError::Closed(_)) => return Delivery::Closed,
                    Err(TrySendError::Full(_)) => return Delivery::Dropped,
                }
            }
            return match send(sub, frame) {
                Ok(()) => {
                    sub.needs_keyframe_resync = false;
                    Delivery::Delivered
                }
                Err(TrySendError::Closed(_)) => Delivery::Closed,
                Err(TrySendError::Full(_)) => Delivery::Dropped,
            };
        }
        // Parameter sets are replayed together with the next keyframe.
        return if is_param_set {
            Delivery::Deferred
        } else {
            Delivery::Dropped
        };
    }

    match send(sub, frame) {
        Ok(()) => Delivery::Delivered,
        Err(TrySendError::Full(_)) => {
            sub.needs_keyframe_resync = true;
            Delivery::Dropped
        }
        Err(TrySendError::Closed(_)) => Delivery::Closed,
    }
}

/// Fans `frame` out to all subscribers of `state`; returns `(delivered, dropped, closed_removed)`.
fn fan_out(state: &mut CameraState, frame: &FanoutFrame) -> (usize, usize, usize) {
    let CameraState {
        subscribers,
        viewer_seq,
        gop,
        total_dropped_frames,
        ..
    } = state;
    let mut delivered = 0;
    let mut dropped = 0;
    let mut dead = Vec::new();
    for (id, sub) in subscribers.iter_mut() {
        match deliver(sub, frame, &gop.param_sets) {
            Delivery::Delivered => delivered += 1,
            Delivery::Deferred => {}
            Delivery::Dropped => {
                dropped += 1;
                sub.dropped_frames.fetch_add(1, Ordering::Relaxed);
                *total_dropped_frames += 1;
            }
            Delivery::Closed => {
                dropped += 1;
                dead.push(*id);
            }
        }
    }
    let closed_removed = dead.len();
    for id in dead {
        subscribers.remove(&id);
        *viewer_seq = viewer_seq.wrapping_add(1);
    }
    (delivered, dropped, closed_removed)
}

/// Keeps a camera's stream active independently of viewer count.
#[derive(Debug)]
pub struct PersistentIngestGuard {
    camera: Arc<Mutex<CameraState>>,
}

impl Drop for PersistentIngestGuard {
    fn drop(&mut self) {
        let mut state = lock(&self.camera);
        state.persistent_ingests = state.persistent_ingests.saturating_sub(1);
    }
}

type CameraRef = Arc<Mutex<CameraState>>;

struct MediaHubInner {
    config: MediaHubConfig,
    next_stream_id: AtomicU32,
    next_subscriber_id: AtomicU64,
    // Tier 1: outer maps (lookup/insert only, never held while locking a `CameraState`).
    cameras: Mutex<HashMap<String, CameraRef>>,
    aux_p2p: Mutex<HashMap<String, CameraRef>>,
    playback_streams: Mutex<HashMap<u32, (String, CameraRef)>>,
    // Tier 3: leaf maps (never acquire another lock while held).
    stream_routes: Mutex<HashMap<u32, (StreamRouteKind, CameraRef)>>,
    viewer_listeners: Mutex<Vec<mpsc::UnboundedSender<ViewerCountChange>>>,
}

/// Parts of a freshly attached subscriber, assembled while the `CameraState` lock is held.
struct Attached {
    subscriber_id: u64,
    rx: mpsc::Receiver<FanoutFrame>,
    replay: VecDeque<FanoutFrame>,
    dropped_frames: Arc<AtomicU64>,
}

impl MediaHubInner {
    fn alloc_stream_id(&self) -> u32 {
        loop {
            let id = self.next_stream_id.fetch_add(1, Ordering::Relaxed);
            if id != 0 {
                return id;
            }
        }
    }

    /// Ensures an active stream id and registers its route; returns the id.
    ///
    /// Called with the `CameraState` lock held (tier 2); only takes the tier-3 `stream_routes`.
    fn ensure_locked(
        &self,
        camera: &CameraRef,
        state: &mut CameraState,
        kind: impl FnOnce() -> StreamRouteKind,
        profile: Option<StreamProfile>,
        is_battery_solar: bool,
    ) -> u32 {
        let stream_id = match state.stream_id {
            Some(id) => id,
            None => {
                if profile.is_some() {
                    state.active_profile = profile;
                }
                let id = self.alloc_stream_id();
                state.stream_id = Some(id);
                lock(&self.stream_routes).insert(id, (kind(), Arc::clone(camera)));
                id
            }
        };
        if state.active_profile.is_none() {
            state.active_profile = profile;
        }
        if state.state == StreamState::Idle {
            state.state = if is_battery_solar {
                StreamState::Waking
            } else {
                StreamState::Connecting
            };
        }
        stream_id
    }

    fn route(&self, stream_id: u32) -> Option<(StreamRouteKind, CameraRef)> {
        lock(&self.stream_routes).get(&stream_id).cloned()
    }

    /// Removes every routing entry for `stream_id`. Must not be called with a `CameraState`
    /// lock held (it takes the tier-1 `playback_streams`).
    fn forget_stream(&self, stream_id: u32) {
        lock(&self.stream_routes).remove(&stream_id);
        lock(&self.playback_streams).remove(&stream_id);
    }

    fn notify_viewer_change(&self, event: ViewerCountChange) {
        lock(&self.viewer_listeners).retain(|tx| tx.send(event.clone()).is_ok());
    }

    /// Registers a new subscriber on `state` and builds its replay queue.
    fn attach_locked(&self, state: &mut CameraState) -> Attached {
        // If the cache cannot hand over a complete GOP (nothing cached, or truncated), live
        // delta frames would continue from a gap: hold them back until the next keyframe.
        let needs_keyframe_resync = state.gop.awaiting_keyframe
            && state.video_codec.is_some()
            && state.state == StreamState::Live;

        let replay: VecDeque<FanoutFrame> =
            if state.gop.gop_frames.is_empty() && needs_keyframe_resync {
                // No GOP is cached yet; resync will deliver parameter sets together with the next keyframe.
                VecDeque::new()
            } else if state
                .gop
                .gop_frames
                .first()
                .is_some_and(|first| first.header.flags.is_param_set())
            {
                state.gop.gop_frames.iter().cloned().collect()
            } else {
                state
                    .gop
                    .param_sets
                    .iter()
                    .chain(state.gop.gop_frames.iter())
                    .cloned()
                    .collect()
            };
        // Keep one slot available for EOS behind any buffered media.
        let capacity = self.config.subscriber_channel_capacity.saturating_add(1);
        let (tx, rx) = mpsc::channel(capacity.min(tokio::sync::Semaphore::MAX_PERMITS));
        let dropped_frames = Arc::new(AtomicU64::new(0));
        let subscriber_id = self.next_subscriber_id.fetch_add(1, Ordering::Relaxed);
        state.subscribers.insert(
            subscriber_id,
            Subscriber {
                tx,
                dropped_frames: Arc::clone(&dropped_frames),
                needs_keyframe_resync,
            },
        );
        state.viewer_seq = state.viewer_seq.wrapping_add(1);
        Attached {
            subscriber_id,
            rx,
            replay,
            dropped_frames,
        }
    }
}

fn start_response(camera_id: &str, state: &CameraState, stream_id: u32) -> StreamStartResponse {
    StreamStartResponse {
        camera_id: camera_id.to_string(),
        stream_id,
        profile: state.active_profile.unwrap_or(StreamProfile::Rtsp),
        state: state.state,
    }
}

/// Cheaply cloneable handle to the shared media hub.
#[derive(Clone)]
pub struct MediaHub {
    inner: Arc<MediaHubInner>,
}

impl fmt::Debug for MediaHub {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MediaHub")
            .field("config", &self.inner.config)
            .finish_non_exhaustive()
    }
}

impl MediaHub {
    /// Creates a hub from a [`MediaHubConfig`] or a [`HubConfig`] reference.
    pub fn new(config: impl Into<MediaHubConfig>) -> Self {
        let mut config = config.into();
        config.subscriber_channel_capacity = config.subscriber_channel_capacity.max(1);
        Self {
            inner: Arc::new(MediaHubInner {
                config,
                next_stream_id: AtomicU32::new(1),
                next_subscriber_id: AtomicU64::new(1),
                cameras: Mutex::new(HashMap::new()),
                aux_p2p: Mutex::new(HashMap::new()),
                playback_streams: Mutex::new(HashMap::new()),
                stream_routes: Mutex::new(HashMap::new()),
                viewer_listeners: Mutex::new(Vec::new()),
            }),
        }
    }

    fn camera(&self, camera_id: &str) -> CameraRef {
        let mut cameras = lock(&self.inner.cameras);
        Arc::clone(
            cameras
                .entry(camera_id.to_string())
                .or_insert_with(|| Arc::new(Mutex::new(CameraState::new()))),
        )
    }

    fn existing_camera(&self, camera_id: &str) -> Option<CameraRef> {
        lock(&self.inner.cameras).get(camera_id).cloned()
    }

    fn aux_camera(&self, camera_id: &str) -> CameraRef {
        let mut aux = lock(&self.inner.aux_p2p);
        Arc::clone(
            aux.entry(camera_id.to_string())
                .or_insert_with(|| Arc::new(Mutex::new(CameraState::new()))),
        )
    }

    fn existing_aux(&self, camera_id: &str) -> Option<CameraRef> {
        lock(&self.inner.aux_p2p).get(camera_id).cloned()
    }

    /// Subscribes to the stream slot `camera` / `kind`, allocating a stream id if needed.
    fn subscribe_slot(
        &self,
        camera: CameraRef,
        camera_id: &str,
        kind: StreamRouteKind,
        profile: StreamProfile,
        is_battery_solar: bool,
    ) -> (StreamStartResponse, MediaSubscriber) {
        let mut state = lock(&camera);
        let stream_id = self.inner.ensure_locked(
            &camera,
            &mut state,
            || kind.clone(),
            Some(profile),
            is_battery_solar,
        );
        let response = start_response(camera_id, &state, stream_id);
        let attached = self.inner.attach_locked(&mut state);
        self.inner
            .notify_viewer_change(state.viewer_change(kind.clone()));
        drop(state);

        let subscriber = self.new_subscriber(camera, camera_id, kind, stream_id, attached);
        (response, subscriber)
    }

    fn new_subscriber(
        &self,
        camera: CameraRef,
        camera_id: &str,
        route_kind: StreamRouteKind,
        stream_id: u32,
        attached: Attached,
    ) -> MediaSubscriber {
        MediaSubscriber {
            camera,
            inner: Arc::clone(&self.inner),
            route_kind,
            camera_id: camera_id.to_string(),
            subscriber_id: attached.subscriber_id,
            stream_id,
            rx: attached.rx,
            replay: attached.replay,
            dropped_frames: attached.dropped_frames,
        }
    }

    /// Allocates or reuses the active stream id for `camera_id`.
    pub fn ensure_stream(
        &self,
        camera_id: &str,
        profile: StreamProfile,
        is_battery_solar: bool,
    ) -> StreamStartResponse {
        let camera = self.camera(camera_id);
        let mut state = lock(&camera);
        let stream_id = self.inner.ensure_locked(
            &camera,
            &mut state,
            || StreamRouteKind::Live {
                camera_id: camera_id.to_string(),
            },
            Some(profile),
            is_battery_solar,
        );
        start_response(camera_id, &state, stream_id)
    }

    /// Allocates or reuses the auxiliary P2P stream id for `camera_id`, independent of the
    /// camera's primary stream (and of any persistent RTSP ingest).
    pub fn ensure_aux_p2p_stream(
        &self,
        camera_id: &str,
        profile: StreamProfile,
    ) -> StreamStartResponse {
        let camera = self.aux_camera(camera_id);
        let mut state = lock(&camera);
        let stream_id = self.inner.ensure_locked(
            &camera,
            &mut state,
            || StreamRouteKind::AuxP2p {
                camera_id: camera_id.to_string(),
            },
            Some(profile),
            false,
        );
        start_response(camera_id, &state, stream_id)
    }

    /// Updates stream health while preserving active subscriptions through reconnects.
    pub fn set_stream_state(
        &self,
        camera_id: &str,
        profile: Option<StreamProfile>,
        new_state: StreamState,
    ) -> StreamTelemetry {
        let camera = self.camera(camera_id);
        let mut state = lock(&camera);
        if let Some(profile) = profile {
            state.active_profile = Some(profile);
        }
        state.state = new_state;
        state.updated_at_ms = Some(crate::now_unix_ms());
        if matches!(
            new_state,
            StreamState::Reconnecting | StreamState::Offline | StreamState::Idle
        ) {
            state.gop.clear();
            state.estimator.reset();
        }
        if new_state == StreamState::Idle {
            state.last_frame_at = None;
            state.last_pts_us = 0;
            state.width = None;
            state.height = None;
        }
        state.telemetry()
    }

    /// Updates the dimensions reported for the active video stream.
    pub fn set_video_dimensions(
        &self,
        camera_id: &str,
        width: Option<u32>,
        height: Option<u32>,
    ) -> StreamTelemetry {
        let camera = self.camera(camera_id);
        let mut state = lock(&camera);
        state.width = width;
        state.height = height;
        state.updated_at_ms = Some(crate::now_unix_ms());
        state.telemetry()
    }

    /// Registers a persistent ingest until the returned guard is dropped.
    pub fn acquire_persistent_ingest(&self, camera_id: &str) -> PersistentIngestGuard {
        let camera = self.camera(camera_id);
        let mut state = lock(&camera);
        state.persistent_ingests = state.persistent_ingests.saturating_add(1);
        drop(state);
        PersistentIngestGuard { camera }
    }

    /// Whether `camera_id` currently has a persistent ingest registered.
    pub fn has_persistent_ingest(&self, camera_id: &str) -> bool {
        self.existing_camera(camera_id)
            .is_some_and(|camera| lock(&camera).persistent_ingests > 0)
    }

    /// Stops an unowned and unwatched stream if the requested ID matches.
    pub fn stop_stream(&self, camera_id: &str, stream_id: Option<u32>) -> StreamStopResponse {
        self.stop_slot(camera_id, self.existing_camera(camera_id), stream_id)
    }

    /// Stops an unwatched auxiliary P2P stream if the requested ID matches.
    pub fn stop_aux_p2p_stream(
        &self,
        camera_id: &str,
        stream_id: Option<u32>,
    ) -> StreamStopResponse {
        self.stop_slot(camera_id, self.existing_aux(camera_id), stream_id)
    }

    fn stop_slot(
        &self,
        camera_id: &str,
        camera: Option<CameraRef>,
        stream_id: Option<u32>,
    ) -> StreamStopResponse {
        let Some(camera) = camera else {
            return StreamStopResponse {
                camera_id: camera_id.to_string(),
                stopped: stream_id.is_none(),
                active_viewers: 0,
            };
        };
        let mut state = lock(&camera);
        let active_viewers = state.viewer_count();
        let mismatch = stream_id.is_some_and(|requested| state.stream_id != Some(requested));
        if active_viewers > 0 || mismatch || state.persistent_ingests > 0 {
            return StreamStopResponse {
                camera_id: camera_id.to_string(),
                stopped: false,
                active_viewers,
            };
        }
        let released = state.stream_id;
        state.reset_idle();
        drop(state);
        if let Some(id) = released {
            self.inner.forget_stream(id);
        }
        StreamStopResponse {
            camera_id: camera_id.to_string(),
            stopped: true,
            active_viewers: 0,
        }
    }

    /// Publishes one frame: encodes once, updates GOP cache + telemetry, and fans out without
    /// ever blocking.
    pub fn publish_frame(
        &self,
        camera_id: &str,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload: &[u8],
    ) -> Result<PublishReport, HubError> {
        let camera = self.camera(camera_id);
        let mut state = lock(&camera);
        let stream_id = self.inner.ensure_locked(
            &camera,
            &mut state,
            || StreamRouteKind::Live {
                camera_id: camera_id.to_string(),
            },
            None,
            false,
        );
        let report = self.publish_locked(&mut state, codec, flags, pts_us, payload, || {
            StreamRouteKind::Live {
                camera_id: camera_id.to_string(),
            }
        })?;
        drop(state);
        if flags.is_end_of_stream() {
            self.inner.forget_stream(stream_id);
        }
        Ok(report)
    }

    /// Publishes one frame on the stream registered under `stream_id` (any slot kind).
    ///
    /// Returns `Ok(None)` if the stream is unknown or has already ended.
    pub fn publish_frame_to_stream(
        &self,
        stream_id: u32,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload: &[u8],
    ) -> Result<Option<PublishReport>, HubError> {
        let Some((kind, camera)) = self.inner.route(stream_id) else {
            return Ok(None);
        };
        let mut state = lock(&camera);
        if state.stream_id != Some(stream_id) {
            drop(state);
            self.inner.forget_stream(stream_id);
            return Ok(None);
        }
        let report = self.publish_locked(&mut state, codec, flags, pts_us, payload, || kind)?;
        drop(state);
        if flags.is_end_of_stream() {
            self.inner.forget_stream(stream_id);
        }
        Ok(Some(report))
    }

    /// Ends the stream registered under `stream_id` with a synthetic `END_OF_STREAM` frame whose
    /// timestamp is just past the last published one. Returns `false` if the stream is unknown
    /// or already ended (so the call is idempotent).
    pub fn end_stream_by_id(&self, stream_id: u32, codec: MediaCodec, discontinuity: bool) -> bool {
        let Some((kind, camera)) = self.inner.route(stream_id) else {
            return false;
        };
        let mut state = lock(&camera);
        if state.stream_id != Some(stream_id) {
            drop(state);
            self.inner.forget_stream(stream_id);
            return false;
        }
        let eos_pts = state.last_pts_us.saturating_add(1);
        let flags = if discontinuity {
            FrameFlags::END_OF_STREAM | FrameFlags::DISCONTINUITY
        } else {
            FrameFlags::END_OF_STREAM
        };
        if self
            .publish_locked(&mut state, codec, flags, eos_pts, &[], || kind)
            .is_err()
        {
            return false;
        }
        drop(state);
        self.inner.forget_stream(stream_id);
        true
    }

    /// Shared publish logic. Viewer notices acquire only the tier-3 listener lock.
    fn publish_locked(
        &self,
        state: &mut CameraState,
        codec: MediaCodec,
        flags: FrameFlags,
        pts_us: u64,
        payload: &[u8],
        kind: impl FnOnce() -> StreamRouteKind,
    ) -> Result<PublishReport, HubError> {
        let stream_id = state
            .stream_id
            .ok_or_else(|| HubError::Internal("media slot has no stream ID".into()))?;
        let frame_ref = MediaFrameRef::new(stream_id, codec, flags, pts_us, payload)
            .map_err(|err| HubError::InvalidRequest(err.to_string()))?;
        let encoded = frame_ref
            .encode()
            .map(Bytes::from)
            .map_err(|err| HubError::InvalidRequest(err.to_string()))?;

        let seq = state.last_seq + 1;
        state.last_seq = seq;
        state.published_frames += 1;
        let frame = FanoutFrame {
            seq,
            header: frame_ref.header,
            encoded,
        };

        state.gop.push(&frame, &self.inner.config);

        let now = Instant::now();
        if flags.is_end_of_stream() {
            state.state = StreamState::Idle;
            state.last_frame_at = None;
            state.last_pts_us = 0;
            state.width = None;
            state.height = None;
        } else {
            state.state = StreamState::Live;
            state.last_pts_us = state.last_pts_us.max(pts_us);
            if codec.is_video() {
                state.video_codec = Some(codec);
                state.last_frame_at = Some(now);
            } else if codec.is_audio() {
                state.audio_codec = Some(codec);
                if state.video_codec.is_none() {
                    state.last_frame_at = Some(now);
                }
            }
        }
        state.estimator.record(&frame, now);
        state.updated_at_ms = Some(crate::now_unix_ms());

        let (delivered_subscribers, dropped_subscribers, closed_removed) = fan_out(state, &frame);
        if flags.is_end_of_stream() {
            state.stream_id = None;
            state.viewer_seq = state
                .viewer_seq
                .wrapping_add(state.subscribers.len() as u64);
            state.subscribers.clear();
        } else if closed_removed > 0 {
            self.inner.notify_viewer_change(state.viewer_change(kind()));
        }
        Ok(PublishReport {
            stream_id,
            seq,
            delivered_subscribers,
            dropped_subscribers,
        })
    }

    /// Records the codecs negotiated for `stream_id` and leaves the `Waking` state.
    ///
    /// `None` leaves the corresponding codec unchanged.
    pub fn set_stream_codecs(
        &self,
        stream_id: u32,
        video_codec: Option<MediaCodec>,
        audio_codec: Option<MediaCodec>,
    ) {
        let Some((_, camera)) = self.inner.route(stream_id) else {
            return;
        };
        let mut state = lock(&camera);
        if state.stream_id != Some(stream_id) {
            return;
        }
        if video_codec.is_some() {
            state.video_codec = video_codec;
        }
        if audio_codec.is_some() {
            state.audio_codec = audio_codec;
        }
        if state.state == StreamState::Waking {
            state.state = StreamState::Connecting;
        }
        state.updated_at_ms = Some(crate::now_unix_ms());
    }

    /// Releases `stream_id` if it has no viewers and no persistent ingest.
    pub fn release_idle_stream_by_id(&self, stream_id: u32) -> bool {
        let Some((_, camera)) = self.inner.route(stream_id) else {
            return false;
        };
        let mut state = lock(&camera);
        if state.stream_id != Some(stream_id)
            || state.viewer_count() != 0
            || state.persistent_ingests != 0
        {
            return false;
        }
        state.reset_idle();
        drop(state);
        self.inner.forget_stream(stream_id);
        true
    }

    /// Releases a stream only if it has remained idle since the timer was armed.
    pub fn release_idle_stream_if_unchanged(
        &self,
        stream_id: u32,
        expected_viewer_seq: u64,
    ) -> IdleRelease {
        let Some((_, camera)) = self.inner.route(stream_id) else {
            return IdleRelease::Ended;
        };
        let mut state = lock(&camera);
        if state.stream_id != Some(stream_id) {
            return IdleRelease::Ended;
        }
        if state.viewer_count() != 0 || state.persistent_ingests != 0 {
            return IdleRelease::HasViewers;
        }
        if state.viewer_seq != expected_viewer_seq {
            return IdleRelease::ActivityChanged {
                viewer_seq: state.viewer_seq,
            };
        }
        state.reset_idle();
        drop(state);
        self.inner.forget_stream(stream_id);
        IdleRelease::Released
    }

    /// Attaches a subscriber; it first receives the cached parameter sets and latest GOP.
    pub fn subscribe(
        &self,
        camera_id: &str,
        profile: StreamProfile,
        is_battery_solar: bool,
    ) -> (StreamStartResponse, MediaSubscriber) {
        self.subscribe_slot(
            self.camera(camera_id),
            camera_id,
            StreamRouteKind::Live {
                camera_id: camera_id.to_string(),
            },
            profile,
            is_battery_solar,
        )
    }

    /// Attaches a subscriber to the camera's auxiliary P2P stream.
    pub fn subscribe_aux_p2p(
        &self,
        camera_id: &str,
        profile: StreamProfile,
    ) -> (StreamStartResponse, MediaSubscriber) {
        self.subscribe_slot(
            self.aux_camera(camera_id),
            camera_id,
            StreamRouteKind::AuxP2p {
                camera_id: camera_id.to_string(),
            },
            profile,
            false,
        )
    }

    /// Allocates a fresh SD playback stream for `camera_id`, optionally attaching a subscriber
    /// before the stream becomes publishable (so no frame can be missed).
    pub fn create_playback_stream(
        &self,
        camera_id: &str,
        attach_subscriber: bool,
    ) -> (u32, Option<MediaSubscriber>) {
        let stream_id = self.inner.alloc_stream_id();
        let kind = StreamRouteKind::SdPlayback {
            camera_id: camera_id.to_string(),
            stream_id,
        };
        let mut state = CameraState::new();
        state.stream_id = Some(stream_id);
        state.active_profile = Some(StreamProfile::SdPlayback);
        state.state = StreamState::Connecting;
        state.updated_at_ms = Some(crate::now_unix_ms());

        let camera: CameraRef = Arc::new(Mutex::new(state));
        // Emit the initial transition before the slot becomes available to other viewers.
        let attached = attach_subscriber.then(|| {
            let mut state = lock(&camera);
            let attached = self.inner.attach_locked(&mut state);
            self.inner
                .notify_viewer_change(state.viewer_change(kind.clone()));
            attached
        });

        lock(&self.inner.playback_streams)
            .insert(stream_id, (camera_id.to_string(), Arc::clone(&camera)));
        lock(&self.inner.stream_routes).insert(stream_id, (kind.clone(), Arc::clone(&camera)));

        let subscriber = attached
            .map(|attached| self.new_subscriber(camera, camera_id, kind, stream_id, attached));
        (stream_id, subscriber)
    }

    /// Attaches a subscriber to the latest active SD playback stream of `camera_id`.
    pub fn subscribe_playback_by_camera(&self, camera_id: &str) -> Option<(u32, MediaSubscriber)> {
        let mut candidates: Vec<(u32, CameraRef)> = lock(&self.inner.playback_streams)
            .iter()
            .filter(|(_, (camera, _))| camera == camera_id)
            .map(|(id, (_, state))| (*id, Arc::clone(state)))
            .collect();
        candidates.sort_by_key(|a| std::cmp::Reverse(a.0));

        for (stream_id, camera) in candidates {
            let mut state = lock(&camera);
            if state.stream_id != Some(stream_id) {
                continue;
            }
            let kind = StreamRouteKind::SdPlayback {
                camera_id: camera_id.to_string(),
                stream_id,
            };
            let attached = self.inner.attach_locked(&mut state);
            self.inner
                .notify_viewer_change(state.viewer_change(kind.clone()));
            drop(state);
            let subscriber = self.new_subscriber(camera, camera_id, kind, stream_id, attached);
            return Some((stream_id, subscriber));
        }
        None
    }

    /// Receives every viewer-count transition. The channel is unbounded so a transition (in
    /// particular a drop to zero viewers) is never lost to lag.
    pub fn subscribe_viewer_changes(&self) -> mpsc::UnboundedReceiver<ViewerCountChange> {
        let (tx, rx) = mpsc::unbounded_channel();
        lock(&self.inner.viewer_listeners).push(tx);
        rx
    }

    /// Viewer count of the stream registered under `stream_id`.
    pub fn viewer_count_for_stream(&self, stream_id: u32) -> Option<u32> {
        self.viewer_state_for_stream(stream_id)
            .map(|(count, _)| count)
    }

    /// Viewer count and attachment/detachment sequence for a stream.
    pub fn viewer_state_for_stream(&self, stream_id: u32) -> Option<(u32, u64)> {
        let (_, camera) = self.inner.route(stream_id)?;
        let state = lock(&camera);
        (state.stream_id == Some(stream_id)).then(|| (state.viewer_count(), state.viewer_seq))
    }

    /// Route kind and telemetry of the stream registered under `stream_id`.
    pub fn stream_telemetry_by_id(
        &self,
        stream_id: u32,
    ) -> Option<(StreamRouteKind, StreamTelemetry)> {
        let (kind, camera) = self.inner.route(stream_id)?;
        let state = lock(&camera);
        (state.stream_id == Some(stream_id)).then(|| (kind, state.telemetry()))
    }

    /// Current stream telemetry, or `None` if the camera has never been seen.
    pub fn telemetry(&self, camera_id: &str) -> Option<StreamTelemetry> {
        let camera = self.existing_camera(camera_id)?;
        let state = lock(&camera);
        Some(state.telemetry())
    }

    /// Media metrics for a camera (defaults if the camera has never been seen).
    pub fn camera_metrics(&self, camera_id: &str) -> CameraMediaMetrics {
        let Some(camera) = self.existing_camera(camera_id) else {
            return CameraMediaMetrics::default();
        };
        let state = lock(&camera);
        CameraMediaMetrics {
            stream_id: state.stream_id,
            viewer_count: state.viewer_count(),
            gop_len: state.gop.gop_frames.len(),
            param_set_len: state.gop.param_sets.len(),
            published_frames: state.published_frames,
            total_dropped_frames: state.total_dropped_frames,
        }
    }
}

/// Receiving end of a hub subscription. Dropping it detaches the viewer immediately.
pub struct MediaSubscriber {
    camera: CameraRef,
    inner: Arc<MediaHubInner>,
    route_kind: StreamRouteKind,
    camera_id: String,
    subscriber_id: u64,
    stream_id: u32,
    rx: mpsc::Receiver<FanoutFrame>,
    replay: VecDeque<FanoutFrame>,
    dropped_frames: Arc<AtomicU64>,
}

impl fmt::Debug for MediaSubscriber {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("MediaSubscriber")
            .field("camera_id", &self.camera_id)
            .field("stream_id", &self.stream_id)
            .field("subscriber_id", &self.subscriber_id)
            .finish_non_exhaustive()
    }
}

impl MediaSubscriber {
    /// Stream identifier this subscriber was attached to.
    pub fn stream_id(&self) -> u32 {
        self.stream_id
    }

    /// Camera identifier this subscriber is attached to.
    pub fn camera_id(&self) -> &str {
        &self.camera_id
    }

    /// Frames dropped for this subscriber due to backpressure.
    pub fn dropped_frames(&self) -> u64 {
        self.dropped_frames.load(Ordering::Relaxed)
    }

    /// Receives the next frame (replay first, then live); `None` once the hub side is gone.
    pub async fn recv(&mut self) -> Option<FanoutFrame> {
        std::future::poll_fn(|cx| self.poll_recv(cx)).await
    }

    /// Poll-based receive, suitable for `Stream` adapters and `select!` loops.
    pub fn poll_recv(&mut self, cx: &mut Context<'_>) -> Poll<Option<FanoutFrame>> {
        if let Some(frame) = self.replay.pop_front() {
            return Poll::Ready(Some(frame));
        }
        self.rx.poll_recv(cx)
    }
}

impl Drop for MediaSubscriber {
    fn drop(&mut self) {
        // Hold the slot lock so later viewer transitions cannot overtake this one.
        let mut state = lock(&self.camera);
        if state.subscribers.remove(&self.subscriber_id).is_some() {
            state.viewer_seq = state.viewer_seq.wrapping_add(1);
            self.inner
                .notify_viewer_change(state.viewer_change(self.route_kind.clone()));
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::mock;
    use tokio::time::timeout;

    const CAM: &str = "cam-living-room";

    fn config(capacity: usize, frames: usize, bytes: usize) -> MediaHubConfig {
        MediaHubConfig {
            subscriber_channel_capacity: capacity,
            max_gop_frames: frames,
            max_gop_bytes: bytes,
        }
    }

    fn big_hub() -> MediaHub {
        MediaHub::new(config(64, 256, 1 << 20))
    }

    fn param(hub: &MediaHub, pts: u64) -> PublishReport {
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::PARAM_SET,
            pts,
            &mock::synthetic_h264_param_set(),
        )
        .unwrap()
    }

    fn key(hub: &MediaHub, pts: u64, len: usize) -> PublishReport {
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::KEYFRAME,
            pts,
            &mock::synthetic_h264_keyframe(pts, len),
        )
        .unwrap()
    }

    fn delta(hub: &MediaHub, pts: u64, len: usize) -> PublishReport {
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::NONE,
            pts,
            &mock::synthetic_h264_delta(pts, len),
        )
        .unwrap()
    }

    async fn next(sub: &mut MediaSubscriber) -> FanoutFrame {
        timeout(Duration::from_secs(1), sub.recv())
            .await
            .expect("frame within 1s")
            .expect("channel open")
    }

    async fn take(sub: &mut MediaSubscriber, n: usize) -> Vec<FanoutFrame> {
        let mut out = Vec::new();
        for _ in 0..n {
            out.push(next(sub).await);
        }
        out
    }

    async fn assert_idle(sub: &mut MediaSubscriber) {
        assert!(
            timeout(Duration::from_millis(20), sub.recv())
                .await
                .is_err(),
            "expected no further frames"
        );
    }

    fn pts(frames: &[FanoutFrame]) -> Vec<u64> {
        frames.iter().map(|f| f.header.pts_us).collect()
    }

    #[test]
    fn frame_age_tracks_video_when_present_and_audio_otherwise() {
        let hub = big_hub();
        let audio_only = "audio-only";
        let aac = |camera_id, pts| {
            hub.publish_frame(camera_id, MediaCodec::Aac, FrameFlags::NONE, pts, &[0])
                .unwrap();
        };
        key(&hub, 1, 64);
        aac(audio_only, 1);
        let pause = Duration::from_millis(15);
        std::thread::sleep(pause);

        aac(CAM, 2);
        let telemetry = hub.telemetry(CAM).unwrap();
        assert_eq!(telemetry.audio_codec, Some(MediaCodec::Aac));
        assert!(telemetry.last_frame_age_ms.unwrap() >= pause.as_millis() as u64);

        let before_refresh = Instant::now();
        delta(&hub, 3, 64);
        aac(audio_only, 2);
        for camera_id in [CAM, audio_only] {
            let telemetry = hub.telemetry(camera_id).unwrap();
            let age_ms = telemetry.last_frame_age_ms.unwrap();
            assert!(age_ms <= before_refresh.elapsed().as_millis() as u64);
        }
        assert_eq!(hub.telemetry(audio_only).unwrap().video_codec, None);
    }

    #[tokio::test]
    async fn stream_health_changes_preserve_subscriber_and_clear_gop() {
        let hub = big_hub();
        let connecting =
            hub.set_stream_state(CAM, Some(StreamProfile::Rtsp), StreamState::Connecting);
        assert_eq!(connecting.state, StreamState::Connecting);
        assert_eq!(connecting.active_profile, Some(StreamProfile::Rtsp));
        assert_eq!(connecting.stream_id, None);
        assert!(connecting.updated_at_ms.is_some());
        let (start, mut subscriber) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        param(&hub, 1);
        key(&hub, 2, 64);
        assert_eq!(pts(&take(&mut subscriber, 2).await), [1, 2]);
        assert_eq!(hub.camera_metrics(CAM).gop_len, 1);
        hub.set_video_dimensions(CAM, Some(1920), Some(1080));

        for state in [StreamState::Reconnecting, StreamState::Offline] {
            let telemetry = hub.set_stream_state(CAM, None, state);
            assert_eq!(telemetry.state, state);
            assert_eq!(telemetry.stream_id, Some(start.stream_id));
            assert_eq!(telemetry.active_profile, Some(StreamProfile::Rtsp));
            assert_eq!(telemetry.viewer_count, 1);
            assert!(telemetry.last_frame_age_ms.is_some());
            assert_eq!(
                (telemetry.width, telemetry.height),
                (Some(1920), Some(1080))
            );
            assert_eq!((telemetry.fps, telemetry.bitrate_kbps), (None, None));
            let metrics = hub.camera_metrics(CAM);
            assert_eq!((metrics.param_set_len, metrics.gop_len), (0, 0));
        }

        let (late_start, mut late) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(late_start.stream_id, start.stream_id);
        assert_idle(&mut late).await;
        let flags = FrameFlags::DISCONTINUITY | FrameFlags::PARAM_SET;
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            flags,
            3,
            &mock::synthetic_h264_param_set(),
        )
        .unwrap();
        key(&hub, 4, 64);
        for sub in [&mut subscriber, &mut late] {
            let resumed = take(sub, 2).await;
            assert_eq!(pts(&resumed), [3, 4]);
            assert_eq!(resumed[0].header.flags, flags);
        }
        assert_eq!(hub.telemetry(CAM).unwrap().state, StreamState::Live);

        let idle = hub.set_stream_state(CAM, None, StreamState::Idle);
        assert_eq!(idle.state, StreamState::Idle);
        assert_eq!(idle.last_frame_age_ms, None);
        assert_eq!((idle.width, idle.height), (None, None));
        assert_eq!(hub.camera_metrics(CAM).gop_len, 0);
    }

    #[test]
    fn persistent_ingest_prevents_stream_stop_without_viewers() {
        let hub = big_hub();
        let ingest = hub.acquire_persistent_ingest(CAM);
        let stream = hub.ensure_stream(CAM, StreamProfile::Rtsp, false);
        key(&hub, 1, 64);

        let stop = hub.stop_stream(CAM, Some(stream.stream_id));
        assert!(!stop.stopped);
        assert_eq!(stop.active_viewers, 0);
        let telemetry = hub.telemetry(CAM).unwrap();
        assert_eq!(telemetry.stream_id, Some(stream.stream_id));
        assert_eq!(telemetry.state, StreamState::Live);
        assert_eq!(hub.camera_metrics(CAM).gop_len, 1);

        drop(ingest);
        assert!(hub.stop_stream(CAM, Some(stream.stream_id)).stopped);
        let telemetry = hub.telemetry(CAM).unwrap();
        assert_eq!(telemetry.stream_id, None);
        assert_eq!(telemetry.state, StreamState::Idle);
    }

    #[test]
    fn stream_dimensions_are_reported_and_cleared_on_stop_or_eos() {
        let hub = big_hub();
        let stream = hub.ensure_stream(CAM, StreamProfile::Rtsp, false);
        let dimensions = hub.set_video_dimensions(CAM, Some(1280), None);
        assert_eq!((dimensions.width, dimensions.height), (Some(1280), None));
        assert!(dimensions.updated_at_ms.is_some());
        let dimensions = hub.set_video_dimensions(CAM, Some(1280), Some(720));
        assert_eq!(
            (dimensions.width, dimensions.height),
            (Some(1280), Some(720))
        );
        assert!(hub.stop_stream(CAM, Some(stream.stream_id)).stopped);
        let telemetry = hub.telemetry(CAM).unwrap();
        assert_eq!((telemetry.width, telemetry.height), (None, None));

        hub.set_video_dimensions(CAM, Some(640), Some(480));
        key(&hub, 1, 64);
        hub.publish_frame(CAM, MediaCodec::H264, FrameFlags::END_OF_STREAM, 2, &[])
            .unwrap();
        let telemetry = hub.telemetry(CAM).unwrap();
        assert_eq!(telemetry.state, StreamState::Idle);
        assert_eq!((telemetry.width, telemetry.height), (None, None));
    }

    #[tokio::test]
    async fn gop_replay_h264_latest_idr_only_within_200ms() {
        let hub = big_hub();
        delta(&hub, 1, 64); // orphan pre-IDR delta
        param(&hub, 2);
        key(&hub, 3, 128);
        delta(&hub, 4, 64);
        delta(&hub, 5, 64);
        key(&hub, 6, 128);
        delta(&hub, 7, 64);
        delta(&hub, 8, 64);
        hub.publish_frame(
            CAM,
            MediaCodec::Aac,
            FrameFlags::NONE,
            9,
            &mock::synthetic_aac_frame(9),
        )
        .unwrap();

        let started = Instant::now();
        let (resp, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let got = take(&mut sub, 5).await;
        assert!(started.elapsed() < Duration::from_millis(200));
        assert_eq!(resp.state, StreamState::Live);
        assert_eq!(pts(&got), vec![2, 6, 7, 8, 9]);
        assert!(got[0].header.flags.is_param_set());
        assert!(got[1].header.flags.is_keyframe());
        assert_idle(&mut sub).await;
        let metrics = hub.camera_metrics(CAM);
        assert_eq!((metrics.param_set_len, metrics.gop_len), (1, 4));
    }

    #[tokio::test]
    async fn gop_replay_h265_split_param_sets() {
        let hub = big_hub();
        for (pts, nal) in [(1u64, 0x40u8), (2, 0x42), (3, 0x44)] {
            hub.publish_frame(
                CAM,
                MediaCodec::H265,
                FrameFlags::PARAM_SET,
                pts,
                &[0, 0, 0, 1, nal, 1, 0xAA],
            )
            .unwrap();
        }
        hub.publish_frame(
            CAM,
            MediaCodec::H265,
            FrameFlags::KEYFRAME,
            4,
            &mock::synthetic_h265_keyframe(4, 96),
        )
        .unwrap();
        hub.publish_frame(
            CAM,
            MediaCodec::H265,
            FrameFlags::NONE,
            5,
            &mock::synthetic_h265_delta(5, 96),
        )
        .unwrap();
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let got = take(&mut sub, 5).await;
        assert_eq!(pts(&got), vec![1, 2, 3, 4, 5]);
        assert_idle(&mut sub).await;
    }

    #[tokio::test]
    async fn param_sets_reset_when_new_set_follows_media() {
        let hub = big_hub();
        param(&hub, 1);
        key(&hub, 2, 64);
        param(&hub, 3);
        key(&hub, 4, 64);
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut sub, 2).await), vec![3, 4]);
        assert_idle(&mut sub).await;
    }

    #[tokio::test]
    async fn combined_param_set_keyframe_is_replayed_once() {
        let hub = big_hub();
        param(&hub, 1);
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::PARAM_SET | FrameFlags::KEYFRAME,
            2,
            &mock::synthetic_h264_keyframe(2, 64),
        )
        .unwrap();
        delta(&hub, 3, 64);
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut sub, 2).await), vec![2, 3]);
        assert_idle(&mut sub).await;
        assert_eq!(hub.camera_metrics(CAM).param_set_len, 1);

        // An ordinary follow-up keyframe still replays the preserved parameter set first.
        key(&hub, 4, 64);
        delta(&hub, 5, 64);
        let (_, mut sub2) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut sub2, 3).await), vec![2, 4, 5]);
        assert_idle(&mut sub2).await;
    }

    #[tokio::test]
    async fn discontinuity_with_param_set_invalidates_prior_gop() {
        let hub = big_hub();
        param(&hub, 1);
        key(&hub, 2, 64);
        delta(&hub, 3, 64);
        assert_eq!(hub.camera_metrics(CAM).gop_len, 2);

        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::DISCONTINUITY | FrameFlags::PARAM_SET,
            4,
            &mock::synthetic_h264_param_set(),
        )
        .unwrap();
        let metrics = hub.camera_metrics(CAM);
        assert_eq!((metrics.param_set_len, metrics.gop_len), (1, 0));

        // A subscriber joining before the post-discontinuity keyframe waits for that keyframe
        // and receives the new parameter set together with it, never the pre-discontinuity GOP.
        let (_, mut late) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        delta(&hub, 5, 64);
        assert_idle(&mut late).await;

        key(&hub, 6, 64);
        let resumed = take(&mut late, 2).await;
        assert_eq!(pts(&resumed), vec![4, 6]);
        assert!(resumed[0].header.flags.is_param_set());
        assert!(resumed[1].header.flags.is_keyframe());
        assert_idle(&mut late).await;
    }

    #[tokio::test]
    async fn resync_waits_for_capacity_for_param_sets_and_keyframe() {
        let hub = MediaHub::new(config(3, 256, 1 << 20));
        let (_, mut stalled) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        param(&hub, 1);
        key(&hub, 2, 64);
        delta(&hub, 3, 64);
        // Queue is now full (3/3): next delta triggers keyframe resync.
        assert_eq!(delta(&hub, 4, 64).dropped_subscribers, 1);

        // Drain 1 slot so capacity == 1 (enough for keyframe alone, NOT param_set + keyframe = 2).
        assert_eq!(next(&mut stalled).await.header.pts_us, 1);
        assert_eq!(key(&hub, 5, 64).dropped_subscribers, 1);
        assert_eq!(delta(&hub, 6, 64).dropped_subscribers, 1);

        // Drain remaining 2 slots so capacity == 3 >= 2; next keyframe delivers param_set + keyframe.
        assert_eq!(pts(&take(&mut stalled, 2).await), vec![2, 3]);
        assert_eq!(key(&hub, 7, 64).dropped_subscribers, 0);
        delta(&hub, 8, 64);
        let resumed = take(&mut stalled, 3).await;
        assert_eq!(pts(&resumed), vec![1, 7, 8]);
        assert!(resumed[0].header.flags.is_param_set());
        assert!(resumed[1].header.flags.is_keyframe());
        assert_idle(&mut stalled).await;
    }

    #[tokio::test]
    async fn end_of_stream_retires_stream_id_and_closes_existing_subscribers() {
        let hub = big_hub();
        let (first, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        param(&hub, 1);
        key(&hub, 2, 64);

        let eos_report = hub
            .publish_frame(CAM, MediaCodec::H264, FrameFlags::END_OF_STREAM, 3, &[])
            .unwrap();
        assert_eq!(eos_report.stream_id, first.stream_id);
        assert_eq!(eos_report.delivered_subscribers, 1);

        let got = take(&mut sub, 3).await;
        assert_eq!(pts(&got), vec![1, 2, 3]);
        assert!(got[2].header.flags.is_end_of_stream());
        // Channel closes cleanly after EOS.
        assert!(sub.recv().await.is_none());

        let metrics = hub.camera_metrics(CAM);
        assert_eq!(metrics.stream_id, None);
        assert_eq!(metrics.viewer_count, 0);
        assert_eq!(hub.telemetry(CAM).unwrap().stream_id, None);

        // Subsequent stream allocates a strictly newer stream_id.
        let (second, _sub2) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert!(second.stream_id > first.stream_id);
        let next_report = key(&hub, 10, 64);
        assert_eq!(next_report.stream_id, second.stream_id);
    }

    #[tokio::test]
    async fn gop_truncation_keeps_clean_prefix_until_next_keyframe() {
        let hub = MediaHub::new(config(64, 3, 1 << 20));
        key(&hub, 1, 64);
        for p in 2..=5 {
            delta(&hub, p, 64);
        }
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut sub, 3).await), vec![1, 2, 3]);
        assert_idle(&mut sub).await;

        // The late joiner must not see mid-GOP deltas that follow the truncation gap.
        let report = delta(&hub, 10, 64);
        assert_eq!(report.dropped_subscribers, 1);
        assert_idle(&mut sub).await;
        key(&hub, 11, 64);
        assert_eq!(pts(&take(&mut sub, 1).await), vec![11]);

        let (_, mut late) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut late, 1).await), vec![11]);
    }

    #[tokio::test]
    async fn gop_byte_budget_truncates() {
        let frame_size = FRAME_HEADER_LEN_FOR_TESTS;
        let hub = MediaHub::new(config(64, 100, frame_size + 100 + frame_size + 50 + 10));
        key(&hub, 1, 100);
        delta(&hub, 2, 50);
        delta(&hub, 3, 50);
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(pts(&take(&mut sub, 2).await), vec![1, 2]);
        assert_idle(&mut sub).await;
    }

    const FRAME_HEADER_LEN_FOR_TESTS: usize = watchwall_protocol::FRAME_HEADER_LEN;

    #[tokio::test]
    async fn discontinuity_and_end_of_stream_clear_cache() {
        let hub = big_hub();
        param(&hub, 1);
        key(&hub, 2, 64);
        delta(&hub, 3, 64);
        hub.publish_frame(
            CAM,
            MediaCodec::H264,
            FrameFlags::DISCONTINUITY,
            4,
            &mock::synthetic_h264_delta(4, 64),
        )
        .unwrap();
        assert_eq!(hub.camera_metrics(CAM).gop_len, 0);
        delta(&hub, 5, 64);
        assert_eq!(hub.camera_metrics(CAM).gop_len, 0);
        key(&hub, 6, 64);
        assert_eq!(hub.camera_metrics(CAM).gop_len, 1);

        hub.publish_frame(CAM, MediaCodec::H264, FrameFlags::END_OF_STREAM, 7, &[])
            .unwrap();
        let metrics = hub.camera_metrics(CAM);
        assert_eq!((metrics.gop_len, metrics.param_set_len), (0, 0));
        assert_eq!(hub.telemetry(CAM).unwrap().state, StreamState::Idle);
        let (_, mut sub) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_idle(&mut sub).await;
    }

    #[tokio::test]
    async fn fan_out_three_subscribers_identical_frames_and_raii_viewers() {
        let hub = big_hub();
        let (resp, mut a) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let (_, mut b) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let (_, mut c) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(resp.state, StreamState::Connecting);
        assert_ne!(resp.stream_id, 0);
        assert_eq!(hub.camera_metrics(CAM).viewer_count, 3);
        assert_eq!(hub.telemetry(CAM).unwrap().viewer_count, 3);

        param(&hub, 0);
        key(&hub, 1, 256);
        for p in 2..10 {
            let report = delta(&hub, p, 128);
            assert_eq!(report.delivered_subscribers, 3);
            assert_eq!(report.dropped_subscribers, 0);
            assert_eq!(report.stream_id, resp.stream_id);
        }

        let fa = take(&mut a, 10).await;
        let fb = take(&mut b, 10).await;
        let fc = take(&mut c, 10).await;
        for ((x, y), z) in fa.iter().zip(&fb).zip(&fc) {
            assert_eq!(x.encoded, y.encoded);
            assert_eq!(x.encoded, z.encoded);
            let decoded = MediaFrameRef::decode(&x.encoded).unwrap();
            assert_eq!(decoded.header, x.header);
            assert_eq!(decoded.header.stream_id, a.stream_id());
        }
        assert_eq!(a.stream_id(), resp.stream_id);
        assert_eq!(a.camera_id(), CAM);
        assert_eq!(hub.telemetry(CAM).unwrap().state, StreamState::Live);

        drop(a);
        assert_eq!(hub.camera_metrics(CAM).viewer_count, 2);
        drop(b);
        drop(c);
        assert_eq!(hub.camera_metrics(CAM).viewer_count, 0);
        assert_eq!(hub.telemetry(CAM).unwrap().viewer_count, 0);

        // Stream ids are allocated monotonically and never zero.
        let other = hub.ensure_stream("cam-kitchen", StreamProfile::Rtsp, false);
        assert!(other.stream_id > resp.stream_id);
    }

    #[tokio::test]
    async fn slow_subscriber_drops_and_resyncs_without_stalling_others() {
        let hub = MediaHub::new(config(4, 256, 1 << 20));
        let (_, mut stalled) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let (_, mut fast1) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let (_, mut fast2) = hub.subscribe(CAM, StreamProfile::Rtsp, false);

        let started = Instant::now();
        for i in 0..60u64 {
            if i % 15 == 0 {
                param(&hub, i);
                fast1.recv().await.unwrap();
                fast2.recv().await.unwrap();
                key(&hub, i, 256);
            } else {
                delta(&hub, i, 128);
            }
            // Fast subscribers drain in lock-step; they must never be the ones that drop.
            assert!(fast1.recv().await.is_some());
            assert!(fast2.recv().await.is_some());
        }
        assert!(started.elapsed() < Duration::from_millis(50));
        assert_eq!(fast1.dropped_frames(), 0);
        assert_eq!(fast2.dropped_frames(), 0);
        assert!(stalled.dropped_frames() > 0);
        assert_eq!(
            hub.camera_metrics(CAM).total_dropped_frames,
            stalled.dropped_frames()
        );
        assert_eq!(hub.camera_metrics(CAM).viewer_count, 3);

        // The stalled subscriber only ever sees a clean, contiguous prefix of what it missed.
        let buffered = take(&mut stalled, 4).await;
        assert_eq!(pts(&buffered), vec![0, 0, 1, 2]);
        assert_idle(&mut stalled).await;

        // Resync: deltas keep being dropped, next keyframe (with parameter sets) gets through.
        let dropped_before = stalled.dropped_frames();
        let report = delta(&hub, 100, 64);
        assert_eq!(report.dropped_subscribers, 1);
        assert_eq!(stalled.dropped_frames(), dropped_before + 1);
        let report = key(&hub, 101, 64);
        assert_eq!(report.dropped_subscribers, 0);
        delta(&hub, 102, 64);
        let resumed = take(&mut stalled, 3).await;
        assert!(resumed[0].header.flags.is_param_set());
        assert!(resumed[1].header.flags.is_keyframe());
        assert_eq!(resumed[1].header.pts_us, 101);
        assert_eq!(resumed[2].header.pts_us, 102);
        assert_eq!(stalled.dropped_frames(), dropped_before + 1);
    }

    #[tokio::test]
    async fn closed_subscriber_is_pruned_and_stop_stream_semantics() {
        let hub = big_hub();
        let (resp, sub) = hub.subscribe(CAM, StreamProfile::P2PHd, true);
        assert_eq!(resp.state, StreamState::Waking);
        assert_eq!(resp.profile, StreamProfile::P2PHd);

        let busy = hub.stop_stream(CAM, None);
        assert!(!busy.stopped);
        assert_eq!(busy.active_viewers, 1);
        drop(sub);
        let mismatch = hub.stop_stream(CAM, Some(resp.stream_id + 100));
        assert!(!mismatch.stopped);
        key(&hub, 1, 64);
        let stopped = hub.stop_stream(CAM, Some(resp.stream_id));
        assert!(stopped.stopped);
        assert_eq!(stopped.active_viewers, 0);
        let metrics = hub.camera_metrics(CAM);
        assert_eq!((metrics.stream_id, metrics.gop_len), (None, 0));
        assert_eq!(hub.telemetry(CAM).unwrap().state, StreamState::Idle);
        // A fresh stream gets a new id.
        let again = hub.ensure_stream(CAM, StreamProfile::Rtsp, false);
        assert!(again.stream_id > resp.stream_id);
        assert_eq!(again.state, StreamState::Connecting);
    }

    #[tokio::test]
    async fn invalid_frame_is_rejected() {
        let hub = big_hub();
        let err = hub
            .publish_frame(
                CAM,
                MediaCodec::H264,
                FrameFlags::NONE,
                0,
                &vec![0u8; watchwall_protocol::MAX_FRAME_PAYLOAD_BYTES as usize + 1],
            )
            .unwrap_err();
        assert!(matches!(err, HubError::InvalidRequest(_)));
    }

    fn viewer_events(
        rx: &mut mpsc::UnboundedReceiver<ViewerCountChange>,
    ) -> Vec<(u32, Option<u32>)> {
        let mut out = Vec::new();
        while let Ok(event) = rx.try_recv() {
            out.push((event.viewer_count, event.stream_id));
        }
        out
    }

    fn publish_to(
        hub: &MediaHub,
        stream_id: u32,
        flags: FrameFlags,
        pts: u64,
        payload: &[u8],
    ) -> Option<PublishReport> {
        hub.publish_frame_to_stream(stream_id, MediaCodec::H264, flags, pts, payload)
            .unwrap()
    }

    #[test]
    fn viewer_changes_report_subscribe_drop_and_closed_eviction() {
        let hub = big_hub();
        let mut changes = hub.subscribe_viewer_changes();
        let (resp, a) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let (_, mut b) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        let id = Some(resp.stream_id);
        let first = changes.try_recv().unwrap();
        assert_eq!(
            first.kind,
            StreamRouteKind::Live {
                camera_id: CAM.to_string()
            }
        );
        assert_eq!(first.active_profile, Some(StreamProfile::Rtsp));
        assert_eq!((first.viewer_count, first.stream_id), (1, id));
        assert_eq!(changes.try_recv().unwrap().viewer_count, 2);
        assert_eq!(hub.viewer_state_for_stream(resp.stream_id), Some((2, 2)));

        drop(a);
        assert_eq!(viewer_events(&mut changes), vec![(1, id)]);
        assert_eq!(hub.viewer_state_for_stream(resp.stream_id), Some((1, 3)));

        // A receiver closed behind the hub's back is evicted by the next publish, once.
        b.rx.close();
        let report = key(&hub, 1, 64);
        assert_eq!(report.dropped_subscribers, 1);
        assert_eq!(viewer_events(&mut changes), vec![(0, id)]);
        drop(b);
        assert!(viewer_events(&mut changes).is_empty());
        assert_eq!(hub.viewer_state_for_stream(resp.stream_id), Some((0, 4)));

        // A dropped listener is forgotten without disturbing the others.
        let mut second = hub.subscribe_viewer_changes();
        drop(changes);
        let (_, _c) = hub.subscribe(CAM, StreamProfile::Rtsp, false);
        assert_eq!(viewer_events(&mut second), vec![(1, id)]);
        assert_eq!(lock(&hub.inner.viewer_listeners).len(), 1);
    }

    #[tokio::test]
    async fn publish_to_stream_replays_gop_resyncs_and_ignores_unknown_ids() {
        let hub = MediaHub::new(config(3, 256, 1 << 20));
        let (id, none) = hub.create_playback_stream(CAM, false);
        assert!(none.is_none());
        assert!(publish_to(&hub, id + 1000, FrameFlags::NONE, 1, &[]).is_none());

        let params = mock::synthetic_h264_param_set();
        let report = publish_to(&hub, id, FrameFlags::PARAM_SET, 1, &params).unwrap();
        assert_eq!((report.stream_id, report.delivered_subscribers), (id, 0));
        let k = mock::synthetic_h264_keyframe(2, 64);
        publish_to(&hub, id, FrameFlags::KEYFRAME, 2, &k).unwrap();
        let d = |pts| mock::synthetic_h264_delta(pts, 64);
        publish_to(&hub, id, FrameFlags::NONE, 3, &d(3)).unwrap();

        let (found, mut late) = hub.subscribe_playback_by_camera(CAM).unwrap();
        assert_eq!(found, id);
        assert_eq!(pts(&take(&mut late, 3).await), vec![1, 2, 3]);
        assert_idle(&mut late).await;

        // Queue (3 slots) fills, the next delta forces a resync, and a keyframe recovers it.
        for p in 4..=6 {
            publish_to(&hub, id, FrameFlags::NONE, p, &d(p)).unwrap();
        }
        let overflow = publish_to(&hub, id, FrameFlags::NONE, 7, &d(7)).unwrap();
        assert_eq!(overflow.dropped_subscribers, 1);
        assert_eq!(pts(&take(&mut late, 3).await), vec![4, 5, 6]);
        publish_to(
            &hub,
            id,
            FrameFlags::KEYFRAME,
            8,
            &mock::synthetic_h264_keyframe(8, 64),
        )
        .unwrap();
        assert_eq!(pts(&take(&mut late, 2).await), vec![1, 8]);

        // Stream ended: id is retired and publishing returns None.
        assert!(hub.end_stream_by_id(id, MediaCodec::H264, false));
        assert!(publish_to(&hub, id, FrameFlags::NONE, 9, &d(9)).is_none());
    }

    #[tokio::test]
    async fn end_stream_by_id_uses_last_pts_flags_cleanup_and_is_idempotent() {
        let hub = big_hub();
        let mut changes = hub.subscribe_viewer_changes();
        let (id, sub) = hub.create_playback_stream(CAM, true);
        let mut sub = sub.unwrap();
        assert_eq!(viewer_events(&mut changes), vec![(1, Some(id))]);
        publish_to(
            &hub,
            id,
            FrameFlags::KEYFRAME,
            100,
            &mock::synthetic_h264_keyframe(100, 64),
        )
        .unwrap();
        // Out-of-order pts never lowers the high-water mark.
        publish_to(
            &hub,
            id,
            FrameFlags::NONE,
            40,
            &mock::synthetic_h264_delta(40, 64),
        )
        .unwrap();

        assert!(hub.end_stream_by_id(id, MediaCodec::H264, true));
        let got = take(&mut sub, 3).await;
        let eos = &got[2];
        assert!(eos.header.flags.is_end_of_stream() && eos.header.flags.is_discontinuity());
        assert_eq!(eos.header.pts_us, 101);
        assert!(sub.recv().await.is_none());
        assert!(!hub.end_stream_by_id(id, MediaCodec::H264, true));
        assert!(lock(&hub.inner.stream_routes).is_empty());
        assert!(lock(&hub.inner.playback_streams).is_empty());
        assert_eq!(hub.viewer_count_for_stream(id), None);
        assert!(hub.stream_telemetry_by_id(id).is_none());
        assert!(hub.subscribe_playback_by_camera(CAM).is_none());
        drop(sub);
        assert!(viewer_events(&mut changes).is_empty());

        let (id2, sub2) = hub.create_playback_stream(CAM, true);
        let mut sub2 = sub2.unwrap();
        assert!(id2 > id);
        assert!(hub.end_stream_by_id(id2, MediaCodec::H264, false));
        let eos = next(&mut sub2).await;
        assert_eq!(eos.header.flags, FrameFlags::END_OF_STREAM);
        assert_eq!(eos.header.pts_us, 1);
    }

    #[tokio::test]
    async fn playback_eos_drains_after_a_full_media_buffer() {
        let hub = MediaHub::new(config(1, 16, 1 << 20));
        let (id, sub) = hub.create_playback_stream(CAM, true);
        let mut sub = sub.unwrap();
        let report = publish_to(
            &hub,
            id,
            FrameFlags::KEYFRAME,
            100,
            &mock::synthetic_h264_keyframe(100, 64),
        )
        .unwrap();
        assert_eq!(report.delivered_subscribers, 1);
        let report = publish_to(
            &hub,
            id,
            FrameFlags::NONE,
            101,
            &mock::synthetic_h264_delta(101, 64),
        )
        .unwrap();
        assert_eq!(report.dropped_subscribers, 1);
        assert!(hub.end_stream_by_id(id, MediaCodec::H264, false));
        let frames = take(&mut sub, 2).await;
        assert!(frames[0].header.flags.is_keyframe());
        assert!(frames[1].header.flags.is_end_of_stream());
        assert!(sub.recv().await.is_none());
    }

    #[tokio::test]
    async fn aux_p2p_is_isolated_from_persistent_rtsp_ingest() {
        let hub = big_hub();
        let mut changes = hub.subscribe_viewer_changes();
        let ingest = hub.acquire_persistent_ingest(CAM);
        assert!(hub.has_persistent_ingest(CAM));
        assert!(!hub.has_persistent_ingest("other"));
        let primary = hub.ensure_stream(CAM, StreamProfile::Rtsp, false);
        param(&hub, 1);
        key(&hub, 2, 64);
        let before = hub.camera_metrics(CAM);

        let (aux, mut sub) = hub.subscribe_aux_p2p(CAM, StreamProfile::P2PHd);
        assert_ne!(aux.stream_id, primary.stream_id);
        assert_eq!(aux.profile, StreamProfile::P2PHd);
        assert_eq!(viewer_events(&mut changes), vec![(1, Some(aux.stream_id))]);
        assert_eq!(
            hub.ensure_aux_p2p_stream(CAM, StreamProfile::P2PHd)
                .stream_id,
            aux.stream_id
        );

        let report = publish_to(
            &hub,
            aux.stream_id,
            FrameFlags::KEYFRAME,
            50,
            &mock::synthetic_h264_keyframe(50, 64),
        )
        .unwrap();
        assert_eq!(report.delivered_subscribers, 1);
        let frame = next(&mut sub).await;
        assert_eq!(frame.header.stream_id, aux.stream_id);
        assert_eq!(hub.camera_metrics(CAM), before);
        let (kind, telemetry) = hub.stream_telemetry_by_id(aux.stream_id).unwrap();
        assert_eq!(
            kind,
            StreamRouteKind::AuxP2p {
                camera_id: CAM.to_string()
            }
        );
        assert_eq!(
            (telemetry.state, telemetry.viewer_count),
            (StreamState::Live, 1)
        );
        assert_eq!(hub.viewer_count_for_stream(primary.stream_id), Some(0));

        assert!(!hub.stop_aux_p2p_stream(CAM, Some(aux.stream_id)).stopped);
        drop(sub);
        assert_eq!(viewer_events(&mut changes), vec![(0, Some(aux.stream_id))]);
        assert!(hub.stop_aux_p2p_stream(CAM, Some(aux.stream_id)).stopped);
        assert!(hub.stream_telemetry_by_id(aux.stream_id).is_none());
        let primary_after = hub.telemetry(CAM).unwrap();
        assert_eq!(primary_after.stream_id, Some(primary.stream_id));
        assert_eq!(primary_after.state, StreamState::Live);
        assert_eq!(hub.camera_metrics(CAM), before);
        drop(ingest);
        assert!(!hub.has_persistent_ingest(CAM));
    }

    #[tokio::test]
    async fn playback_streams_attach_latest_and_release_when_idle() {
        let hub = big_hub();
        let mut changes = hub.subscribe_viewer_changes();
        let (old, _) = hub.create_playback_stream(CAM, false);
        let (latest, _) = hub.create_playback_stream(CAM, false);
        assert!(latest > old);
        assert!(hub.subscribe_playback_by_camera("elsewhere").is_none());
        assert!(viewer_events(&mut changes).is_empty());

        let (id, sub) = hub.subscribe_playback_by_camera(CAM).unwrap();
        assert_eq!((id, sub.stream_id()), (latest, latest));
        assert_eq!(viewer_events(&mut changes), vec![(1, Some(latest))]);
        let (kind, telemetry) = hub.stream_telemetry_by_id(latest).unwrap();
        assert_eq!(
            kind,
            StreamRouteKind::SdPlayback {
                camera_id: CAM.to_string(),
                stream_id: latest
            }
        );
        assert_eq!(telemetry.active_profile, Some(StreamProfile::SdPlayback));
        assert_eq!(telemetry.state, StreamState::Connecting);

        hub.set_stream_codecs(latest, Some(MediaCodec::H265), Some(MediaCodec::Aac));
        let telemetry = hub.stream_telemetry_by_id(latest).unwrap().1;
        assert_eq!(telemetry.video_codec, Some(MediaCodec::H265));
        assert_eq!(telemetry.audio_codec, Some(MediaCodec::Aac));

        assert!(!hub.release_idle_stream_by_id(latest));
        drop(sub);
        assert_eq!(viewer_events(&mut changes), vec![(0, Some(latest))]);
        assert!(hub.release_idle_stream_by_id(latest));
        assert!(!hub.release_idle_stream_by_id(latest));
        assert!(!hub.release_idle_stream_by_id(latest + 1000));
        assert!(hub.stream_telemetry_by_id(latest).is_none());

        // The older orphan is still attachable; the released one is not.
        assert_eq!(hub.subscribe_playback_by_camera(CAM).unwrap().0, old);
    }
}
