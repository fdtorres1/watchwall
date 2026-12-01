//! Strictly synthetic cameras, payloads, and a synthetic stream publisher.
//!
//! Nothing here is derived from real camera data: payloads are well-formed Annex-B / ADTS / JPEG
//! containers filled with deterministic, zero-free pattern bytes (so they can never emulate a
//! start code), and camera identifiers are the placeholders used in `docs/PROTOCOL.md`.

use std::time::Duration;

use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use tokio::time::{interval, MissedTickBehavior};
use watchwall_protocol::{
    BatterySolarTelemetry, CameraCapability, CameraInfo, ChargingStatus, FrameFlags, MediaCodec,
    PowerMode, StreamProfile, StreamState, StreamTelemetry,
};

use crate::media::MediaHub;

const START_CODE: [u8; 4] = [0, 0, 0, 1];

/// Builds `start code + nal header + body` of exactly `total_len` bytes (at least the minimum).
/// Body bytes are in `1..=251`, so they never contain a zero byte.
fn nal_unit(nal_header: &[u8], seq: u64, total_len: usize) -> Vec<u8> {
    let min_len = START_CODE.len() + nal_header.len() + 1;
    let total_len = total_len.max(min_len);
    let mut out = Vec::with_capacity(total_len);
    out.extend_from_slice(&START_CODE);
    out.extend_from_slice(nal_header);
    let body_len = total_len - out.len();
    out.extend((0..body_len).map(|i| ((seq.wrapping_add(i as u64)) % 251) as u8 + 1));
    out
}

fn annex_b(nals: &[(&[u8], &[u8])]) -> Vec<u8> {
    let mut out = Vec::new();
    for (header, body) in nals {
        out.extend_from_slice(&START_CODE);
        out.extend_from_slice(header);
        out.extend_from_slice(body);
    }
    out
}

/// Synthetic H.264 parameter sets: Annex-B SPS (NAL type 7) followed by PPS (NAL type 8).
pub fn synthetic_h264_param_set() -> Vec<u8> {
    annex_b(&[
        (&[0x67], &[0x42, 0xC0, 0x1E, 0xDA, 0x05, 0x07, 0xE8, 0x40]),
        (&[0x68], &[0xCE, 0x3C, 0x80]),
    ])
}

/// Synthetic H.264 IDR slice (Annex-B NAL type 5) of `payload_len` bytes.
pub fn synthetic_h264_keyframe(seq: u64, payload_len: usize) -> Vec<u8> {
    nal_unit(&[0x65], seq, payload_len)
}

/// Synthetic H.264 non-IDR slice (Annex-B NAL type 1) of `payload_len` bytes.
pub fn synthetic_h264_delta(seq: u64, payload_len: usize) -> Vec<u8> {
    nal_unit(&[0x41], seq, payload_len)
}

/// Synthetic H.265 parameter sets: Annex-B VPS/SPS/PPS (NAL types 32/33/34).
pub fn synthetic_h265_param_set() -> Vec<u8> {
    annex_b(&[
        (&[0x40, 0x01], &[0x0C, 0x01, 0xFF, 0xFF, 0x01, 0x60]),
        (&[0x42, 0x01], &[0x01, 0x01, 0x60, 0x90, 0x99, 0xA0]),
        (&[0x44, 0x01], &[0xC1, 0x72, 0xB4, 0x62]),
    ])
}

/// Synthetic H.265 IDR slice (Annex-B NAL type 19) of `payload_len` bytes.
pub fn synthetic_h265_keyframe(seq: u64, payload_len: usize) -> Vec<u8> {
    nal_unit(&[0x26, 0x01], seq, payload_len)
}

/// Synthetic H.265 trailing slice (Annex-B NAL type 1) of `payload_len` bytes.
pub fn synthetic_h265_delta(seq: u64, payload_len: usize) -> Vec<u8> {
    nal_unit(&[0x02, 0x01], seq, payload_len)
}

/// Synthetic AAC-LC frame: a 7-byte ADTS header (44.1 kHz, stereo) plus a small body.
pub fn synthetic_aac_frame(seq: u64) -> Vec<u8> {
    const BODY_LEN: usize = 24;
    let frame_len = 7 + BODY_LEN;
    let mut out = Vec::with_capacity(frame_len);
    out.push(0xFF);
    out.push(0xF1); // MPEG-4, layer 0, no CRC
    out.push((1 << 6) | (4 << 2)); // AAC-LC, 44.1 kHz, channel config high bit 0
    out.push((2 << 6) | ((frame_len >> 11) & 0x03) as u8); // channel config 2
    out.push(((frame_len >> 3) & 0xFF) as u8);
    out.push((((frame_len & 0x07) as u8) << 5) | 0x1F);
    out.push(0xFC);
    out.extend((0..BODY_LEN).map(|i| ((seq.wrapping_add(i as u64)) % 251) as u8 + 1));
    out
}

/// Minimal synthetic JPEG: SOI, a COM marker carrying `tag`, EOI.
pub fn synthetic_jpeg(tag: &str) -> Vec<u8> {
    let tag_bytes = &tag.as_bytes()[..tag.len().min(0xFFFF - 2)];
    let segment_len = (tag_bytes.len() + 2) as u16;
    let mut out = vec![0xFF, 0xD8, 0xFF, 0xFE];
    out.extend_from_slice(&segment_len.to_be_bytes());
    out.extend_from_slice(tag_bytes);
    out.extend_from_slice(&[0xFF, 0xD9]);
    out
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

/// Synthetic demo camera fleet matching the placeholders in `docs/PROTOCOL.md`.
pub fn default_mock_cameras() -> Vec<CameraInfo> {
    let wired = |id: &str, name: &str| CameraInfo {
        id: id.to_string(),
        name: name.to_string(),
        model: Some("Synthetic Wired Camera".to_string()),
        power_mode: PowerMode::Wired,
        capabilities: vec![
            CameraCapability::Rtsp,
            CameraCapability::P2P,
            CameraCapability::Ptz,
            CameraCapability::SdPlayback,
        ],
        preferred_profile: StreamProfile::Rtsp,
        stream: idle_telemetry(),
        battery_solar: None,
        last_snapshot_at_ms: None,
        idle_sleep_timeout_secs: None,
        enabled: true,
    };
    vec![
        wired("cam-living-room", "Living Room"),
        wired("cam-kitchen", "Kitchen"),
        CameraInfo {
            id: "cam-porch-solar".to_string(),
            name: "Porch (Solar)".to_string(),
            model: Some("Synthetic Solar Camera".to_string()),
            power_mode: PowerMode::BatterySolar,
            capabilities: vec![CameraCapability::P2P, CameraCapability::SdPlayback],
            preferred_profile: StreamProfile::P2PHd,
            stream: idle_telemetry(),
            battery_solar: Some(BatterySolarTelemetry {
                battery_percent: Some(82),
                charging_status: Some(ChargingStatus::SolarCharging),
                solar_panel_connected: Some(true),
                solar_charging_mw: Some(2400),
                temperature_c: Some(21),
                wifi_rssi_dbm: Some(-58),
                updated_at_ms: None,
            }),
            last_snapshot_at_ms: None,
            idle_sleep_timeout_secs: Some(30),
            enabled: true,
        },
    ]
}

/// Configuration for a [`SyntheticStreamPublisher`].
#[derive(Debug, Clone)]
pub struct SyntheticStreamConfig {
    /// Camera the frames are published under.
    pub camera_id: String,
    /// Video codec (`H264` or `H265`; a non-video codec falls back to `H264`).
    pub codec: MediaCodec,
    /// Stream profile reported in telemetry.
    pub profile: StreamProfile,
    /// Time between video frames.
    pub frame_interval: Duration,
    /// Frames per GOP (one keyframe plus `gop_size - 1` deltas); clamped to at least 1.
    pub gop_size: u32,
    /// Approximate payload size of keyframe and delta slices.
    pub payload_bytes: usize,
    /// Interleave one synthetic AAC frame after every video frame.
    pub include_audio: bool,
}

impl Default for SyntheticStreamConfig {
    fn default() -> Self {
        Self {
            camera_id: "cam-living-room".to_string(),
            codec: MediaCodec::H264,
            profile: StreamProfile::Rtsp,
            frame_interval: Duration::from_millis(33),
            gop_size: 30,
            payload_bytes: 2048,
            include_audio: false,
        }
    }
}

impl SyntheticStreamConfig {
    /// Default configuration for `camera_id`.
    pub fn for_camera(camera_id: impl Into<String>) -> Self {
        Self {
            camera_id: camera_id.into(),
            ..Self::default()
        }
    }
}

/// Spawns synthetic publishing tasks.
pub struct SyntheticStreamPublisher;

impl SyntheticStreamPublisher {
    /// Starts publishing into `media` until the handle is stopped or dropped.
    pub fn spawn(media: MediaHub, config: SyntheticStreamConfig) -> SyntheticPublisherHandle {
        let (stop_tx, stop_rx) = oneshot::channel();
        let camera_id = config.camera_id.clone();
        let join = tokio::spawn(run_publisher(media, config, stop_rx));
        SyntheticPublisherHandle {
            camera_id,
            stop_tx: Some(stop_tx),
            join: Some(join),
        }
    }
}

/// Handle to a running synthetic publisher; dropping it signals shutdown.
pub struct SyntheticPublisherHandle {
    camera_id: String,
    stop_tx: Option<oneshot::Sender<()>>,
    join: Option<JoinHandle<()>>,
}

impl SyntheticPublisherHandle {
    /// Camera this publisher feeds.
    pub fn camera_id(&self) -> &str {
        &self.camera_id
    }

    /// Whether the publishing task has already exited.
    pub fn is_finished(&self) -> bool {
        self.join.as_ref().map_or(true, JoinHandle::is_finished)
    }

    /// Signals shutdown and waits for the task to publish `END_OF_STREAM` and exit.
    pub async fn stop(mut self) {
        if let Some(stop_tx) = self.stop_tx.take() {
            let _ = stop_tx.send(());
        }
        if let Some(join) = self.join.take() {
            let _ = join.await;
        }
    }
}

impl Drop for SyntheticPublisherHandle {
    fn drop(&mut self) {
        if let Some(stop_tx) = self.stop_tx.take() {
            let _ = stop_tx.send(());
        }
    }
}

fn publish(
    media: &MediaHub,
    camera_id: &str,
    codec: MediaCodec,
    flags: FrameFlags,
    pts_us: u64,
    payload: &[u8],
) {
    if let Err(err) = media.publish_frame(camera_id, codec, flags, pts_us, payload) {
        tracing::warn!(camera_id, error = %err, "synthetic publisher failed to publish frame");
    }
}

async fn run_publisher(
    media: MediaHub,
    config: SyntheticStreamConfig,
    mut stop_rx: oneshot::Receiver<()>,
) {
    let codec = if config.codec.is_video() {
        config.codec
    } else {
        MediaCodec::H264
    };
    let gop_size = config.gop_size.max(1);
    let frame_interval = config.frame_interval.max(Duration::from_millis(1));
    let interval_us = u64::try_from(frame_interval.as_micros())
        .unwrap_or(u64::MAX)
        .max(1);
    let camera_id = config.camera_id.as_str();

    let mut ticker = interval(frame_interval);
    ticker.set_missed_tick_behavior(MissedTickBehavior::Delay);
    media.ensure_stream(camera_id, config.profile, false);

    let mut pts_us = 0u64;
    let mut frame_no = 0u64;
    'run: loop {
        for index in 0..gop_size {
            tokio::select! {
                biased;
                _ = &mut stop_rx => break 'run,
                _ = ticker.tick() => {}
            }
            let (param_set, keyframe, delta) = match codec {
                MediaCodec::H265 => (
                    synthetic_h265_param_set(),
                    synthetic_h265_keyframe(frame_no, config.payload_bytes),
                    synthetic_h265_delta(frame_no, config.payload_bytes),
                ),
                _ => (
                    synthetic_h264_param_set(),
                    synthetic_h264_keyframe(frame_no, config.payload_bytes),
                    synthetic_h264_delta(frame_no, config.payload_bytes),
                ),
            };
            if index == 0 {
                publish(
                    &media,
                    camera_id,
                    codec,
                    FrameFlags::PARAM_SET,
                    pts_us,
                    &param_set,
                );
                publish(
                    &media,
                    camera_id,
                    codec,
                    FrameFlags::KEYFRAME,
                    pts_us,
                    &keyframe,
                );
            } else {
                publish(&media, camera_id, codec, FrameFlags::NONE, pts_us, &delta);
            }
            if config.include_audio {
                publish(
                    &media,
                    camera_id,
                    MediaCodec::Aac,
                    FrameFlags::NONE,
                    pts_us,
                    &synthetic_aac_frame(frame_no),
                );
            }
            pts_us = pts_us.saturating_add(interval_us);
            frame_no += 1;
        }
    }
    publish(
        &media,
        camera_id,
        codec,
        FrameFlags::END_OF_STREAM,
        pts_us,
        &[],
    );
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{FanoutFrame, MediaHubConfig, MediaSubscriber};
    use tokio::time::timeout;
    use watchwall_protocol::MediaFrameRef;

    fn hub() -> MediaHub {
        MediaHub::new(MediaHubConfig {
            subscriber_channel_capacity: 256,
            max_gop_frames: 256,
            max_gop_bytes: 1 << 20,
        })
    }

    fn nal_types_h264(payload: &[u8]) -> Vec<u8> {
        let mut types = Vec::new();
        let mut i = 0;
        while i + 4 < payload.len() {
            if payload[i..i + 4] == START_CODE {
                types.push(payload[i + 4] & 0x1F);
                i += 4;
            } else {
                i += 1;
            }
        }
        types
    }

    fn nal_types_h265(payload: &[u8]) -> Vec<u8> {
        let mut types = Vec::new();
        let mut i = 0;
        while i + 4 < payload.len() {
            if payload[i..i + 4] == START_CODE {
                types.push((payload[i + 4] >> 1) & 0x3F);
                i += 4;
            } else {
                i += 1;
            }
        }
        types
    }

    #[test]
    fn synthetic_h264_payloads_have_expected_nal_types() {
        assert_eq!(nal_types_h264(&synthetic_h264_param_set()), vec![7, 8]);
        let key = synthetic_h264_keyframe(7, 300);
        assert_eq!((key.len(), nal_types_h264(&key)), (300, vec![5]));
        let delta = synthetic_h264_delta(7, 120);
        assert_eq!((delta.len(), nal_types_h264(&delta)), (120, vec![1]));
        // Tiny requests are clamped to a valid minimal NAL instead of panicking.
        assert!(synthetic_h264_keyframe(0, 0).len() >= 6);
    }

    #[test]
    fn synthetic_h265_aac_and_jpeg_are_well_formed() {
        assert_eq!(
            nal_types_h265(&synthetic_h265_param_set()),
            vec![32, 33, 34]
        );
        assert_eq!(nal_types_h265(&synthetic_h265_keyframe(1, 80)), vec![19]);
        assert_eq!(nal_types_h265(&synthetic_h265_delta(1, 80)), vec![1]);

        let aac = synthetic_aac_frame(3);
        assert_eq!(&aac[..2], &[0xFF, 0xF1]);
        let adts_len = (usize::from(aac[3] & 0x03) << 11)
            | (usize::from(aac[4]) << 3)
            | usize::from(aac[5] >> 5);
        assert_eq!(adts_len, aac.len());

        let jpeg = synthetic_jpeg("front-door");
        assert_eq!(&jpeg[..2], &[0xFF, 0xD8]);
        assert_eq!(&jpeg[jpeg.len() - 2..], &[0xFF, 0xD9]);
        assert_eq!(&jpeg[2..4], &[0xFF, 0xFE]);
        assert!(jpeg.windows(10).any(|w| w == b"front-door"));
    }

    #[test]
    fn default_cameras_match_protocol_placeholders() {
        let cameras = default_mock_cameras();
        let ids: Vec<_> = cameras.iter().map(|c| c.id.as_str()).collect();
        assert_eq!(
            ids,
            vec!["cam-living-room", "cam-kitchen", "cam-porch-solar"]
        );
        assert!(cameras[0].has_capability(CameraCapability::Ptz));
        assert_eq!(cameras[0].preferred_profile, StreamProfile::Rtsp);
        let solar = &cameras[2];
        assert!(solar.is_battery_solar());
        assert_eq!(solar.preferred_profile, StreamProfile::P2PHd);
        assert!(solar.battery_solar.is_some());
        assert!(!solar.has_capability(CameraCapability::Rtsp));
        for camera in &cameras {
            let json = serde_json::to_value(camera).unwrap();
            assert_eq!(serde_json::from_value::<CameraInfo>(json).unwrap(), *camera);
        }
    }

    async fn collect_until(
        sub: &mut MediaSubscriber,
        mut done: impl FnMut(&[FanoutFrame]) -> bool,
    ) -> Vec<FanoutFrame> {
        let mut frames = Vec::new();
        while !done(&frames) {
            let frame = timeout(Duration::from_secs(2), sub.recv())
                .await
                .expect("frame within 2s")
                .expect("channel open");
            frames.push(frame);
        }
        frames
    }

    #[tokio::test]
    async fn synthetic_publisher_streams_valid_frames_and_ends_on_stop() {
        let hub = hub();
        let (_, mut sub) = hub.subscribe("cam-living-room", StreamProfile::Rtsp, false);
        let mut cfg = SyntheticStreamConfig::for_camera("cam-living-room");
        cfg.frame_interval = Duration::from_millis(5);
        cfg.gop_size = 4;
        cfg.payload_bytes = 256;
        cfg.include_audio = true;
        let handle = SyntheticStreamPublisher::spawn(hub.clone(), cfg);
        assert_eq!(handle.camera_id(), "cam-living-room");

        let live = collect_until(&mut sub, |f| f.len() >= 20).await;
        assert!(live[0].header.flags.is_param_set());
        assert!(live[1].header.flags.is_keyframe());
        assert_eq!(live[2].header.codec, MediaCodec::Aac);
        let keyframes = live.iter().filter(|f| f.header.flags.is_keyframe()).count();
        assert!(keyframes >= 2, "gop repeats");
        let mut last_pts = 0;
        for frame in &live {
            let decoded = MediaFrameRef::decode(&frame.encoded).expect("valid wire frame");
            assert_eq!(decoded.header, frame.header);
            assert_eq!(decoded.header.stream_id, sub.stream_id());
            assert!(decoded.header.pts_us >= last_pts, "pts is monotonic");
            last_pts = decoded.header.pts_us;
        }
        assert_eq!(
            hub.telemetry("cam-living-room").unwrap().state,
            StreamState::Live
        );

        handle.stop().await;
        let tail = collect_until(&mut sub, |f| {
            f.last().is_some_and(|l| l.header.flags.is_end_of_stream())
        })
        .await;
        let eos = tail.last().unwrap();
        assert_eq!(eos.header.payload_len, 0);
        assert_eq!(eos.header.stream_id, sub.stream_id());
        assert_eq!(
            hub.telemetry("cam-living-room").unwrap().state,
            StreamState::Idle
        );
        assert_eq!(hub.camera_metrics("cam-living-room").gop_len, 0);
    }

    #[tokio::test]
    async fn dropping_publisher_handle_publishes_end_of_stream() {
        let hub = hub();
        let (_, mut sub) = hub.subscribe("cam-kitchen", StreamProfile::Rtsp, false);
        let mut cfg = SyntheticStreamConfig::for_camera("cam-kitchen");
        cfg.codec = MediaCodec::H265;
        cfg.frame_interval = Duration::from_millis(5);
        cfg.gop_size = 3;
        let handle = SyntheticStreamPublisher::spawn(hub.clone(), cfg);
        let first = collect_until(&mut sub, |f| f.len() >= 3).await;
        assert_eq!(first[0].header.codec, MediaCodec::H265);
        drop(handle);
        let tail = collect_until(&mut sub, |f| {
            f.last().is_some_and(|l| l.header.flags.is_end_of_stream())
        })
        .await;
        assert!(tail.last().unwrap().header.flags.is_end_of_stream());
    }
}
