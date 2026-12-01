use std::sync::Arc;

use futures_util::StreamExt;
use retina::client::{
    Demuxed, InitialTimestampPolicy, PlayOptions, Session, SessionGroup, SessionOptions,
    SetupOptions, TeardownPolicy, Transport,
};
use retina::codec::{CodecItem, ParametersRef, VideoFrame};
use tokio::sync::watch;
use tokio::task::JoinHandle;
use tokio::time::{self, Instant, MissedTickBehavior};
use watchwall_protocol::{FrameFlags, MediaCodec, StreamProfile, StreamState};

use super::codec::{convert_length_prefixed_video_au, video_param_sets_from_retina, wrap_aac_adts};
use super::{
    parse_rtsp_target, redact_error_text, AacAdtsConfig, ExponentialBackoff,
    MonotonicPtsNormalizer, ParsedRtspTarget,
};
use crate::config::{RtspCameraConfig, RtspIngestConfig, RtspTransport};
use crate::error::HubError;
use crate::state::AppState;

/// Handle to a camera's RTSP ingest task. Dropping it requests shutdown.
pub struct RtspCameraWorker {
    camera_id: String,
    shutdown_tx: watch::Sender<bool>,
    join: Option<JoinHandle<()>>,
}

impl RtspCameraWorker {
    /// Returns the camera ID this worker publishes to.
    pub fn camera_id(&self) -> &str {
        &self.camera_id
    }

    /// Returns whether the worker's task has exited.
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().is_none_or(JoinHandle::is_finished)
    }

    /// Requests shutdown without waiting for the task to exit.
    pub fn cancel(&self) {
        let _ = self.shutdown_tx.send(true);
    }

    /// Requests shutdown and waits for the worker to finish.
    pub async fn stop(mut self) {
        self.cancel();
        if let Some(join) = self.join.take() {
            let _ = join.await;
        }
    }
}

impl Drop for RtspCameraWorker {
    fn drop(&mut self) {
        self.cancel();
    }
}

/// Owns RTSP ingest workers for the hub's enabled cameras.
pub struct RtspIngestManager {
    workers: Vec<RtspCameraWorker>,
}

impl RtspIngestManager {
    /// Registers all configured cameras and starts a worker for each enabled camera.
    pub async fn spawn_configured(state: Arc<AppState>) -> Result<Self, HubError> {
        let cameras = state.config.rtsp_cameras.clone();
        let ingest = state.config.rtsp_ingest.clone();
        let mut manager = Self {
            workers: Vec::new(),
        };

        for camera in cameras {
            if let Err(err) = state.register_camera(camera.to_camera_info()).await {
                manager.shutdown().await;
                return Err(err);
            }
            if camera.enabled {
                match Self::spawn_camera(Arc::clone(&state), camera, ingest.clone()) {
                    Ok(worker) => manager.workers.push(worker),
                    Err(err) => {
                        manager.shutdown().await;
                        return Err(err);
                    }
                }
            }
        }
        Ok(manager)
    }

    /// Validates the target and starts ingest for a single camera on the current Tokio runtime.
    pub fn spawn_camera(
        state: Arc<AppState>,
        camera: RtspCameraConfig,
        ingest: RtspIngestConfig,
    ) -> Result<RtspCameraWorker, HubError> {
        let target = parse_rtsp_target(
            &camera.rtsp_url,
            camera.username.as_deref(),
            camera.password.as_deref(),
        )
        .map_err(HubError::InvalidRequest)?;
        let camera_id = camera.id.clone();
        let (shutdown_tx, shutdown_rx) = watch::channel(false);
        let worker = CameraIngest {
            state,
            camera_id: camera.id,
            transport: camera.transport,
            include_audio: camera.include_audio,
            ingest,
            target,
        };
        let join = tokio::spawn(worker.run_camera_worker(shutdown_rx));

        Ok(RtspCameraWorker {
            camera_id,
            shutdown_tx,
            join: Some(join),
        })
    }

    /// Lists the camera IDs managed by this instance.
    pub fn camera_ids(&self) -> Vec<&str> {
        self.workers
            .iter()
            .map(RtspCameraWorker::camera_id)
            .collect()
    }

    /// Requests shutdown of all workers without blocking.
    pub fn cancel_all(&self) {
        for worker in &self.workers {
            worker.cancel();
        }
    }

    /// Requests shutdown of all workers and waits for every task to exit.
    pub async fn shutdown(mut self) {
        self.cancel_all();
        for worker in self.workers.drain(..) {
            worker.stop().await;
        }
    }
}

impl Drop for RtspIngestManager {
    fn drop(&mut self) {
        self.cancel_all();
    }
}

struct CameraIngest {
    state: Arc<AppState>,
    camera_id: String,
    transport: RtspTransport,
    include_audio: bool,
    ingest: RtspIngestConfig,
    target: ParsedRtspTarget,
}

struct WorkerProgress {
    backoff: ExponentialBackoff,
    pts: MonotonicPtsNormalizer,
    has_ever_been_live: bool,
    needs_discontinuity_on_resume: bool,
    last_video_codec: Option<MediaCodec>,
}

enum SessionOutcome {
    Shutdown,
    Failed(String),
}

struct SessionTracks {
    demuxed: Demuxed,
    video_idx: usize,
    video_codec: MediaCodec,
    audio_idx: Option<usize>,
}

#[derive(Default)]
struct SessionMedia {
    video_dimensions: Option<(u32, u32)>,
    current_param_sets: Option<Vec<u8>>,
    aac_config: Option<AacAdtsConfig>,
    warned_unframeable_aac: bool,
    param_sets_dirty: bool,
    pending_discontinuity: bool,
    live: bool,
}

impl CameraIngest {
    async fn run_camera_worker(self, mut shutdown_rx: watch::Receiver<bool>) {
        let camera_id = &self.camera_id;
        let _ingest_guard = self.state.media.acquire_persistent_ingest(camera_id);
        self.state
            .media
            .ensure_stream(camera_id, StreamProfile::Rtsp, false);
        self.set_stream_state(StreamState::Connecting);

        let mut progress = WorkerProgress {
            backoff: ExponentialBackoff::new(self.ingest.initial_backoff, self.ingest.max_backoff),
            pts: MonotonicPtsNormalizer::new(),
            has_ever_been_live: false,
            needs_discontinuity_on_resume: false,
            last_video_codec: None,
        };

        while !*shutdown_rx.borrow() {
            let outcome = self
                .run_single_session(&mut shutdown_rx, &mut progress)
                .await;
            let SessionOutcome::Failed(reason) = outcome else {
                break;
            };
            if *shutdown_rx.borrow() {
                break;
            }

            let delay = progress.backoff.next_delay();
            progress.needs_discontinuity_on_resume = progress.has_ever_been_live;
            let next_state = if progress
                .backoff
                .is_offline(self.ingest.offline_after_failures)
            {
                StreamState::Offline
            } else {
                StreamState::Reconnecting
            };
            self.set_stream_state(next_state);
            tracing::warn!(
                %camera_id,
                url = %self.target.redacted_url,
                failures = progress.backoff.failures(),
                retry_ms = delay.as_millis() as u64,
                state = ?next_state,
                %reason,
                "rtsp session interrupted; scheduling reconnect"
            );
            tokio::select! {
                biased;
                _ = wait_for_shutdown(&mut shutdown_rx) => break,
                _ = time::sleep(delay) => {}
            }
        }

        let stream_id = self
            .state
            .media
            .telemetry(camera_id)
            .and_then(|t| t.stream_id);
        if stream_id.is_some() {
            let _ = self.state.media.publish_frame(
                camera_id,
                progress.last_video_codec.unwrap_or(MediaCodec::H264),
                FrameFlags::END_OF_STREAM,
                progress.pts.next_eos_pts(),
                &[],
            );
            self.broadcast_telemetry();
        } else {
            self.set_stream_state(StreamState::Idle);
        }
    }

    async fn run_single_session(
        &self,
        shutdown_rx: &mut watch::Receiver<bool>,
        progress: &mut WorkerProgress,
    ) -> SessionOutcome {
        let session_group = Arc::new(SessionGroup::default().named(self.camera_id.clone()));
        let connection = tokio::select! {
            biased;
            _ = wait_for_shutdown(shutdown_rx) => None,
            result = time::timeout(
                self.ingest.connect_timeout,
                self.connect(Arc::clone(&session_group), &mut progress.last_video_codec),
            ) => Some(result),
        };

        let outcome = match connection {
            None => SessionOutcome::Shutdown,
            Some(Err(_)) => SessionOutcome::Failed("connection timed out".into()),
            Some(Ok(Err(reason))) => SessionOutcome::Failed(reason),
            Some(Ok(Ok(tracks))) => self.read_session(tracks, shutdown_rx, progress).await,
        };
        // The connection future and demuxer have dropped, including after a partial setup.
        let _ = time::timeout(self.ingest.teardown_timeout, session_group.await_teardown()).await;
        outcome
    }

    async fn connect(
        &self,
        session_group: Arc<SessionGroup>,
        last_video_codec: &mut Option<MediaCodec>,
    ) -> Result<SessionTracks, String> {
        let options = SessionOptions::default()
            .creds(self.target.creds.clone())
            .user_agent(format!("WatchWall/{}", env!("CARGO_PKG_VERSION")))
            .session_group(session_group)
            .teardown(TeardownPolicy::Auto);
        let mut session = Session::describe(self.target.clean_url.clone(), options)
            .await
            .map_err(|err| redact_error_text(&err.to_string()))?;

        let (video_idx, video_codec) = session
            .streams()
            .iter()
            .enumerate()
            .find_map(|(idx, stream)| {
                if !stream.media().eq_ignore_ascii_case("video") {
                    return None;
                }
                let encoding = stream.encoding_name();
                if encoding.eq_ignore_ascii_case("h264") {
                    Some((idx, MediaCodec::H264))
                } else if encoding.eq_ignore_ascii_case("h265") {
                    Some((idx, MediaCodec::H265))
                } else {
                    None
                }
            })
            .ok_or_else(|| "no supported H.264 or H.265 video track".to_owned())?;
        *last_video_codec = Some(video_codec);
        let mut audio_idx = None;
        if self.include_audio {
            audio_idx = session.streams().iter().position(|stream| {
                stream.media().eq_ignore_ascii_case("audio")
                    && stream.encoding_name().eq_ignore_ascii_case("mpeg4-generic")
            });
        }

        let transport = match self.transport {
            RtspTransport::Tcp => Transport::Tcp(Default::default()),
            RtspTransport::Udp => Transport::Udp(Default::default()),
        };
        session
            .setup(
                video_idx,
                SetupOptions::default().transport(transport.clone()),
            )
            .await
            .map_err(|err| redact_error_text(&err.to_string()))?;
        if let Some(idx) = audio_idx {
            if let Err(err) = session
                .setup(idx, SetupOptions::default().transport(transport))
                .await
            {
                tracing::warn!(
                    camera_id = %self.camera_id,
                    url = %self.target.redacted_url,
                    reason = %redact_error_text(&err.to_string()),
                    "rtsp audio setup failed; continuing with video"
                );
                audio_idx = None;
            }
        }

        let demuxed = session
            .play(PlayOptions::default().initial_timestamp(InitialTimestampPolicy::Permissive))
            .await
            .and_then(Session::demuxed)
            .map_err(|err| redact_error_text(&err.to_string()))?;
        Ok(SessionTracks {
            demuxed,
            video_idx,
            video_codec,
            audio_idx,
        })
    }

    async fn read_session(
        &self,
        mut tracks: SessionTracks,
        shutdown_rx: &mut watch::Receiver<bool>,
        progress: &mut WorkerProgress,
    ) -> SessionOutcome {
        let mut media = SessionMedia {
            pending_discontinuity: progress.needs_discontinuity_on_resume,
            aac_config: tracks.aac_config(),
            ..SessionMedia::default()
        };
        media.refresh_video_parameters(self, &tracks);
        progress.pts.begin_session();

        let interval = self.ingest.telemetry_interval;
        let mut telemetry_ticker = time::interval_at(Instant::now() + interval, interval);
        telemetry_ticker.set_missed_tick_behavior(MissedTickBehavior::Delay);
        let mut video_deadline = Instant::now() + self.ingest.read_timeout;

        loop {
            if Instant::now() >= video_deadline {
                return SessionOutcome::Failed("video stream timed out".into());
            }
            let next = tokio::select! {
                biased;
                _ = wait_for_shutdown(shutdown_rx) => return SessionOutcome::Shutdown,
                _ = time::sleep_until(video_deadline) => {
                    return SessionOutcome::Failed("video stream timed out".into());
                }
                _ = telemetry_ticker.tick(), if media.live => {
                    self.broadcast_telemetry();
                    continue;
                }
                next = tracks.demuxed.next() => next,
            };
            let item = match next {
                None => return SessionOutcome::Failed("RTSP stream ended".into()),
                Some(Err(err)) => {
                    return SessionOutcome::Failed(redact_error_text(&err.to_string()));
                }
                Some(Ok(item)) => item,
            };

            match item {
                CodecItem::VideoFrame(frame) if frame.stream_id() == tracks.video_idx => {
                    match media.publish_video(self, &tracks, frame, progress) {
                        Ok(true) => video_deadline = Instant::now() + self.ingest.read_timeout,
                        Ok(false) => {}
                        Err(err) => {
                            return SessionOutcome::Failed(redact_error_text(&err.to_string()));
                        }
                    }
                }
                CodecItem::AudioFrame(frame)
                    if media.live && tracks.audio_idx == Some(frame.stream_id()) =>
                {
                    if media.aac_config.is_none() {
                        media.aac_config = tracks.aac_config();
                    }
                    let payload = match wrap_aac_adts(media.aac_config, frame.data()) {
                        Ok(payload) => payload,
                        Err(err) => {
                            if !media.warned_unframeable_aac {
                                tracing::warn!(
                                    camera_id = %self.camera_id,
                                    url = %self.target.redacted_url,
                                    reason = %err,
                                    "skipping AAC frame without valid ADTS framing"
                                );
                                media.warned_unframeable_aac = true;
                            }
                            continue;
                        }
                    };
                    let pts_us = progress.pts.normalize_audio(frame.timestamp());
                    let flags = media.take_discontinuity(frame.loss());
                    let _ = self.state.media.publish_frame(
                        &self.camera_id,
                        MediaCodec::Aac,
                        flags,
                        pts_us,
                        &payload,
                    );
                }
                _ => {}
            }
        }
    }

    fn set_stream_state(&self, state: StreamState) {
        let camera_id = &self.camera_id;
        let telemetry =
            self.state
                .media
                .set_stream_state(camera_id, Some(StreamProfile::Rtsp), state);
        self.state.broadcast_stream_telemetry(camera_id, telemetry);
    }

    fn broadcast_telemetry(&self) {
        let camera_id = &self.camera_id;
        if let Some(telemetry) = self.state.media.telemetry(camera_id) {
            self.state.broadcast_stream_telemetry(camera_id, telemetry);
        }
    }
}

impl SessionTracks {
    fn aac_config(&self) -> Option<AacAdtsConfig> {
        let idx = self.audio_idx?;
        let ParametersRef::Audio(params) = self.demuxed.streams()[idx].parameters()? else {
            return None;
        };
        AacAdtsConfig::from_audio_specific_config(params.extra_data())
    }
}

impl SessionMedia {
    fn refresh_video_parameters(&mut self, camera: &CameraIngest, tracks: &SessionTracks) -> bool {
        let Some(ParametersRef::Video(params)) =
            tracks.demuxed.streams()[tracks.video_idx].parameters()
        else {
            return false;
        };
        let (width, height) = params.pixel_dimensions();
        if width > 0 && height > 0 && self.video_dimensions != Some((width, height)) {
            self.video_dimensions = Some((width, height));
            camera
                .state
                .media
                .set_video_dimensions(&camera.camera_id, Some(width), Some(height));
        }
        video_param_sets_from_retina(tracks.video_codec, params)
            .is_ok_and(|param_sets| self.update_param_sets(param_sets))
    }

    fn update_param_sets(&mut self, param_sets: Vec<u8>) -> bool {
        if self.current_param_sets.as_ref() == Some(&param_sets) {
            return false;
        }
        self.current_param_sets = Some(param_sets);
        self.param_sets_dirty = true;
        true
    }

    fn take_discontinuity(&mut self, loss: u16) -> FrameFlags {
        if std::mem::take(&mut self.pending_discontinuity) || loss > 0 {
            FrameFlags::DISCONTINUITY
        } else {
            FrameFlags::NONE
        }
    }

    fn publish_video(
        &mut self,
        camera: &CameraIngest,
        tracks: &SessionTracks,
        frame: VideoFrame,
        progress: &mut WorkerProgress,
    ) -> Result<bool, HubError> {
        let camera_id = &camera.camera_id;
        let video_codec = tracks.video_codec;
        let refresh_params = frame.has_new_parameters() || self.current_param_sets.is_none();
        let params_updated = refresh_params && self.refresh_video_parameters(camera, tracks);
        let converted = match convert_length_prefixed_video_au(
            video_codec,
            frame.data(),
            frame.is_random_access_point(),
        ) {
            Ok(converted) => converted,
            Err(err) => {
                tracing::warn!(
                    %camera_id,
                    url = %camera.target.redacted_url,
                    reason = %redact_error_text(&err.to_string()),
                    "skipping malformed rtsp video access unit"
                );
                return Ok(false);
            }
        };
        if let Some(param_sets) = converted
            .inband_param_sets
            .filter(|_| refresh_params && !params_updated)
        {
            self.update_param_sets(param_sets);
        }
        if !converted.has_vcl_nal || (!self.live && !converted.is_keyframe) {
            return Ok(false);
        }

        let pts_us = progress.pts.normalize_video(frame.timestamp());
        if self.param_sets_dirty {
            let flags = FrameFlags::PARAM_SET | self.take_discontinuity(0);
            if let Some(param_sets) = &self.current_param_sets {
                camera.state.media.publish_frame(
                    camera_id,
                    video_codec,
                    flags,
                    pts_us,
                    param_sets,
                )?;
            }
            self.param_sets_dirty = false;
        }

        let mut flags = self.take_discontinuity(frame.loss());
        if converted.is_keyframe {
            flags |= FrameFlags::KEYFRAME;
        }
        camera.state.media.publish_frame(
            camera_id,
            video_codec,
            flags,
            pts_us,
            &converted.annex_b_payload,
        )?;

        if !self.live {
            self.live = true;
            progress.backoff.reset();
            progress.has_ever_been_live = true;
            progress.needs_discontinuity_on_resume = false;
            camera.broadcast_telemetry();
        }
        Ok(true)
    }
}

async fn wait_for_shutdown(receiver: &mut watch::Receiver<bool>) {
    let _ = receiver.wait_for(|requested| *requested).await;
}
