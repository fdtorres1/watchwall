use std::{
    collections::VecDeque,
    net::SocketAddr,
    sync::{Arc, Mutex},
    time::{Duration, Instant},
};

use axum::{
    body::{to_bytes, Body},
    http::{Request, StatusCode},
};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::{SinkExt, StreamExt};
use serde_json::json;
use tempfile::TempDir;
use tokio::{
    io::{AsyncReadExt, AsyncWriteExt},
    net::{TcpListener, TcpStream},
    task::JoinHandle,
};
use tokio_tungstenite::{connect_async, tungstenite::Message, MaybeTlsStream, WebSocketStream};
use tower::ServiceExt;
use watchwall_hub::{
    build_router,
    config::{HubConfig, RtspCameraConfig, RtspIngestConfig, RtspTransport},
    rtsp::redact_error_text,
    spawn_hub,
    state::{AppState, MockCameraBackend},
    store::HubStore,
};
use watchwall_protocol::{
    CameraListResponse, FrameFlags, MediaCodec, MediaFrame, StreamProfile, StreamState,
    StreamStopResponse, WsServerEnvelope, WsServerMessage,
};

const CAMERA: &str = "cam-wired-1";
const SPS: &str = "Z2QACqzZRCbARAAAAwAEAAADAAg8SJZY";
const PPS: &str = "aOvjyyLA";
const VPS265: &str = "QAEMAf//AWAAAAMAkAAAAwAAAwAelZgJ";
const SPS265: &str = "QgEBAWAAAAMAkAAAAwAAAwAeoCCBBZZWaSTK8BaAgAAAAwCAAAADAIQ=";
const PPS265: &str = "RAHBcrQiQA==";
type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

#[derive(Clone, Copy)]
enum Behavior {
    H264,
    H265,
    Inband,
    Drop,
    DropAfterGop,
    StallVideo,
}

struct Server {
    addr: SocketAddr,
    times: Arc<Mutex<Vec<Instant>>>,
    task: JoinHandle<()>,
}

impl Drop for Server {
    fn drop(&mut self) {
        self.task.abort();
    }
}

impl Server {
    async fn start(script: Vec<Behavior>, audio: bool, auth: bool) -> Self {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let addr = listener.local_addr().unwrap();
        let times = Arc::new(Mutex::new(Vec::new()));
        let recorded = Arc::clone(&times);
        let task = tokio::spawn(async move {
            let mut script: VecDeque<_> = script.into();
            loop {
                let Ok((socket, _)) = listener.accept().await else {
                    break;
                };
                recorded.lock().unwrap().push(Instant::now());
                let behavior = script.pop_front().unwrap_or(Behavior::H264);
                if !matches!(behavior, Behavior::Drop) {
                    tokio::spawn(serve(socket, addr, behavior, audio, auth));
                }
            }
        });
        Self { addr, times, task }
    }
    fn url(&self) -> String {
        format!("rtsp://{}/live", self.addr)
    }
}

async fn serve(
    mut socket: TcpStream,
    addr: SocketAddr,
    behavior: Behavior,
    audio: bool,
    auth: bool,
) {
    let mut input = Vec::new();
    let mut buf = [0; 4096];
    let mut playing = false;
    let stall_video = matches!(behavior, Behavior::StallVideo);
    let packet_interval = Duration::from_millis(if stall_video { 20 } else { 35 });
    let mut tick = tokio::time::interval(packet_interval);
    let mut frame = 0u32;
    let mut video_seq = 100u16;
    let mut audio_seq = 200u16;
    let mut video_channel = 0u8;
    let mut audio_channel = 2u8;
    loop {
        tokio::select! {
            read = socket.read(&mut buf) => {
                let Ok(n) = read else { return }; if n == 0 { return; }
                input.extend_from_slice(&buf[..n]);
                while let Some(end) = input.windows(4).position(|w| w == b"\r\n\r\n") {
                    let request = String::from_utf8_lossy(&input[..end + 4]).to_string();
                    input.drain(..end + 4);
                    let method = request.split_whitespace().next().unwrap_or("");
                    let header = |name: &str| request.lines().find_map(|line| line.split_once(':').filter(|(key, _)| key.eq_ignore_ascii_case(name)).map(|(_, value)| value.trim()));
                    let cseq = header("CSeq").unwrap_or("0");
                    let expected = format!("Basic {}", STANDARD.encode("testuser:s3cr3t-pass"));
                    let (status, headers, body) = if auth && header("Authorization") != Some(expected.as_str()) {
                        ("401 Unauthorized", "WWW-Authenticate: Basic realm=\"watchwall-test\"\r\n".to_owned(), String::new())
                    } else { match method {
                        "DESCRIBE" => {
                            let (encoding, fmtp) = match behavior {
                                Behavior::H265 => ("H265", format!("sprop-vps={VPS265};sprop-sps={SPS265};sprop-pps={PPS265}")),
                                Behavior::Inband => ("H264", "packetization-mode=1".to_owned()),
                                _ => ("H264", format!("packetization-mode=1;sprop-parameter-sets={SPS},{PPS}")),
                            };
                            let mut sdp = format!("v=0\r\no=- 0 0 IN IP4 127.0.0.1\r\ns=synthetic\r\nt=0 0\r\na=control:*\r\nm=video 0 RTP/AVP 96\r\na=rtpmap:96 {encoding}/90000\r\na=fmtp:96 {fmtp}\r\na=control:trackID=0\r\n");
                            if audio { sdp.push_str("m=audio 0 RTP/AVP 97\r\na=rtpmap:97 mpeg4-generic/44100/2\r\na=fmtp:97 streamtype=5;profile-level-id=1;mode=AAC-hbr;sizelength=13;indexlength=3;indexdeltalength=3;config=1210\r\na=control:trackID=1\r\n"); }
                            ("200 OK", format!("Content-Type: application/sdp\r\nContent-Base: rtsp://{addr}/live/\r\n"), sdp)
                        },
                        "SETUP" => {
                            let transport = header("Transport").unwrap_or("");
                            let channels = transport.split("interleaved=").nth(1).and_then(|s| s.split(';').next()).unwrap_or("0-1");
                            let channel = channels.split('-').next().unwrap().parse().unwrap();
                            if request.contains("trackID=1") { audio_channel = channel; } else { video_channel = channel; }
                            ("200 OK", format!("Session: synthetic-session;timeout=60\r\nTransport: RTP/AVP/TCP;unicast;interleaved={channels};ssrc=12345678\r\n"), String::new())
                        },
                        "PLAY" => { playing = true; tick = tokio::time::interval_at(tokio::time::Instant::now() + Duration::from_millis(150), packet_interval); ("200 OK", format!("Session: synthetic-session\r\nRTP-Info: url=rtsp://{addr}/live/trackID=0;seq=100;rtptime=0\r\n"), String::new()) },
                        "OPTIONS" => ("200 OK", "Public: OPTIONS, DESCRIBE, SETUP, PLAY, TEARDOWN, GET_PARAMETER\r\n".to_owned(), String::new()),
                        _ => ("200 OK", "Session: synthetic-session\r\n".to_owned(), String::new()),
                    }};
                    let response = format!("RTSP/1.0 {status}\r\nCSeq: {cseq}\r\n{headers}Content-Length: {}\r\n\r\n{body}", body.len());
                    if socket.write_all(response.as_bytes()).await.is_err() { return; }
                    if method == "TEARDOWN" { return; }
                }
            },
            _ = tick.tick(), if playing => {
                if matches!(behavior, Behavior::DropAfterGop) && frame >= 8 { return; }
                let ts = frame * 3150;
                let key = if matches!(behavior, Behavior::Inband) { frame == 1 } else { frame == 0 };
                if matches!(behavior, Behavior::Inband) && key {
                    let sps = STANDARD.decode(SPS).unwrap(); let pps = STANDARD.decode(PPS).unwrap();
                    let mut stap = vec![0x78];
                    for nal in [&sps[..], &pps[..], &[0x65, 0x88, 0x84][..]] { stap.extend_from_slice(&(nal.len() as u16).to_be_bytes()); stap.extend_from_slice(nal); }
                    if send_rtp(&mut socket, video_channel, 96, &mut video_seq, ts, true, &stap).await.is_err() { return; }
                } else if key && !matches!(behavior, Behavior::H265) {
                    if send_rtp(&mut socket, video_channel, 96, &mut video_seq, ts, false, &[0x7c, 0x85, 0x88]).await.is_err() { return; }
                    if send_rtp(&mut socket, video_channel, 96, &mut video_seq, ts, true, &[0x7c, 0x45, 0x84]).await.is_err() { return; }
                } else if !stall_video {
                    let nal: &[u8] = if matches!(behavior, Behavior::H265) { if key { &[38, 1, 0x80] } else { &[2, 1, 0x80] } } else { &[0x41, 0x9a, 0x20] };
                    if send_rtp(&mut socket, video_channel, 96, &mut video_seq, ts, true, nal).await.is_err() { return; }
                }
                if audio && (frame > 0 || stall_video) {
                    // AAC-LC stereo silence, generated from a synthetic silent source.
                    let audio_ts = frame * if stall_video { 1024 } else { 1544 };
                    if send_rtp(&mut socket, audio_channel, 97, &mut audio_seq, audio_ts, true, &[0, 16, 0, 48, 0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c]).await.is_err() { return; }
                }
                frame += 1;
            }
        }
    }
}

async fn send_rtp(
    socket: &mut TcpStream,
    channel: u8,
    pt: u8,
    seq: &mut u16,
    timestamp: u32,
    marker: bool,
    payload: &[u8],
) -> std::io::Result<()> {
    let len = (12 + payload.len()) as u16;
    let mut packet = vec![
        b'$',
        channel,
        (len >> 8) as u8,
        len as u8,
        0x80,
        pt | if marker { 0x80 } else { 0 },
    ];
    packet.extend_from_slice(&seq.to_be_bytes());
    *seq = seq.wrapping_add(1);
    packet.extend_from_slice(&timestamp.to_be_bytes());
    packet.extend_from_slice(&0x12345678u32.to_be_bytes());
    packet.extend_from_slice(payload);
    socket.write_all(&packet).await
}

fn camera(url: String) -> RtspCameraConfig {
    RtspCameraConfig {
        id: CAMERA.into(),
        name: "Synthetic".into(),
        model: None,
        rtsp_url: url,
        username: None,
        password: None,
        transport: RtspTransport::Tcp,
        include_audio: true,
        enabled: true,
        extra_capabilities: vec![],
    }
}
fn setup(dir: &TempDir, camera: RtspCameraConfig) -> Arc<AppState> {
    setup_with_ingest(
        dir,
        camera,
        RtspIngestConfig {
            connect_timeout: Duration::from_secs(2),
            read_timeout: Duration::from_secs(2),
            initial_backoff: Duration::from_millis(25),
            max_backoff: Duration::from_millis(100),
            offline_after_failures: 2,
            telemetry_interval: Duration::from_millis(100),
            teardown_timeout: Duration::from_millis(500),
        },
    )
}
fn setup_with_ingest(
    dir: &TempDir,
    camera: RtspCameraConfig,
    rtsp_ingest: RtspIngestConfig,
) -> Arc<AppState> {
    let config = HubConfig {
        bind_addr: "127.0.0.1:0".parse().unwrap(),
        data_dir: dir.path().into(),
        rtsp_cameras: vec![camera],
        rtsp_ingest,
        ..HubConfig::default()
    };
    Arc::new(AppState::with_backend(
        config,
        HubStore::open(&dir.path().join("test.db")).unwrap(),
        Arc::new(MockCameraBackend),
    ))
}
async fn socket(addr: SocketAddr) -> Socket {
    let (mut socket, _) = connect_async(format!("ws://{addr}/ws")).await.unwrap();
    let _ = socket.next().await.unwrap().unwrap();
    socket
        .send(Message::Text(
            json!({"message":{"type":"subscribe_stream","camera_id":CAMERA}})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
    loop {
        let msg = socket.next().await.unwrap().unwrap();
        if let Message::Text(text) = msg {
            let envelope: WsServerEnvelope = serde_json::from_str(&text).unwrap();
            if matches!(envelope.message, WsServerMessage::StreamSubscribed { .. }) {
                break;
            }
        }
    }
    socket
}
async fn frame(socket: &mut Socket) -> MediaFrame {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            if let Message::Binary(bytes) = socket.next().await.unwrap().unwrap() {
                break MediaFrame::decode(&bytes).unwrap();
            }
        }
    })
    .await
    .expect("media frame")
}
async fn live(state: &AppState) {
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            if state
                .media
                .telemetry(CAMERA)
                .is_some_and(|t| t.state == StreamState::Live)
            {
                break;
            }
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .expect("live stream");
}
async fn camera_info(state: &Arc<AppState>) -> watchwall_protocol::CameraInfo {
    let response = build_router(Arc::clone(state))
        .oneshot(
            Request::builder()
                .uri("/api/v1/cameras")
                .body(Body::empty())
                .unwrap(),
        )
        .await
        .unwrap();
    let bytes = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    let list: CameraListResponse = serde_json::from_slice(&bytes).unwrap();
    list.cameras.into_iter().find(|c| c.id == CAMERA).unwrap()
}
fn types(frame: &MediaFrame, hevc: bool) -> Vec<u8> {
    frame
        .payload
        .split(|_| false)
        .flat_map(|bytes| {
            bytes
                .windows(5)
                .filter(|w| w[..4] == [0, 0, 0, 1])
                .map(|w| if hevc { (w[4] >> 1) & 63 } else { w[4] & 31 })
        })
        .collect()
}

#[tokio::test]
async fn stop_endpoint_preserves_persistent_rtsp_stream_without_viewers() {
    let server = Server::start(vec![Behavior::H264], false, false).await;
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, camera(server.url()));
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    live(&state).await;
    let stream_id = state.media.telemetry(CAMERA).unwrap().stream_id.unwrap();
    let stop = build_router(Arc::clone(&state))
        .oneshot(
            Request::post(format!("/api/v1/cameras/{CAMERA}/stream/stop"))
                .header("content-type", "application/json")
                .body(Body::from(
                    json!({"camera_id": CAMERA, "stream_id": stream_id}).to_string(),
                ))
                .unwrap(),
        )
        .await
        .unwrap();
    assert_eq!(stop.status(), StatusCode::OK);
    let body = to_bytes(stop.into_body(), 1024).await.unwrap();
    let stop: StreamStopResponse = serde_json::from_slice(&body).unwrap();
    assert!(!stop.stopped);
    assert_eq!(stop.active_viewers, 0);
    let telemetry = state.media.telemetry(CAMERA).unwrap();
    assert_eq!(telemetry.stream_id, Some(stream_id));
    assert_eq!(telemetry.state, StreamState::Live);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn h264_and_aac_loopback_ingest_and_ws_gop_replay() {
    let server = Server::start(vec![Behavior::H264], true, false).await;
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, camera(server.url()));
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    let mut early = socket(hub.addr).await;
    let params = frame(&mut early).await;
    let key = frame(&mut early).await;
    assert!(params.header.flags.contains(FrameFlags::PARAM_SET));
    assert_eq!(types(&params, false), [7, 8]);
    assert!(key.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(types(&key, false), [5]);
    let mut delta = false;
    let mut aac = false;
    let mut last_pts = key.header.pts_us;
    for _ in 0..70 {
        let f = frame(&mut early).await;
        assert!(f.header.pts_us >= last_pts);
        last_pts = f.header.pts_us;
        if f.header.codec == MediaCodec::Aac {
            assert!(f.payload.starts_with(&[0xff, 0xf1]));
            assert_eq!(&f.payload[7..], &[0x21, 0x10, 0x04, 0x60, 0x8c, 0x1c]);
            aac = true;
        } else if types(&f, false).contains(&1) {
            delta = true;
        }
    }
    assert!(delta && aac);
    let info = camera_info(&state).await;
    assert_eq!(info.stream.state, StreamState::Live);
    assert_eq!(info.stream.video_codec, Some(MediaCodec::H264));
    assert_eq!(info.stream.audio_codec, Some(MediaCodec::Aac));
    assert!(info.stream.width.unwrap_or(0) > 0 && info.stream.height.unwrap_or(0) > 0);
    assert!(
        info.stream.fps.is_some()
            && info.stream.bitrate_kbps.is_some()
            && info.stream.last_frame_age_ms.is_some()
    );
    let mut late = socket(hub.addr).await;
    let p = frame(&mut late).await;
    let k = frame(&mut late).await;
    assert!(p.header.flags.contains(FrameFlags::PARAM_SET));
    assert!(k.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(p.header.stream_id, params.header.stream_id);
    let mut late_delta = false;
    let mut late_audio = false;
    let mut late_pts = k.header.pts_us;
    for _ in 0..10 {
        let f = frame(&mut late).await;
        assert!(f.header.pts_us >= late_pts);
        late_pts = f.header.pts_us;
        if f.header.codec == MediaCodec::Aac {
            assert!(f.payload.starts_with(&[0xff, 0xf1]));
            late_audio = true;
        } else if types(&f, false).contains(&1) {
            late_delta = true;
        }
    }
    assert!(late_delta && late_audio);
    drop(early);
    drop(late);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn h265_loopback_ingest_extracts_vps_sps_pps_and_idr() {
    let server = Server::start(vec![Behavior::H265], false, false).await;
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, camera(server.url()));
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    let mut early = socket(hub.addr).await;
    let p = frame(&mut early).await;
    let k = frame(&mut early).await;
    let d = frame(&mut early).await;
    assert!(p.header.flags.contains(FrameFlags::PARAM_SET));
    assert_eq!(types(&p, true), [32, 33, 34]);
    assert!(k.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(types(&k, true), [19]);
    assert_eq!(types(&d, true), [1]);
    let info = camera_info(&state).await;
    assert_eq!(info.stream.video_codec, Some(MediaCodec::H265));
    assert!(info.stream.width.unwrap_or(0) > 0 && info.stream.height.unwrap_or(0) > 0);
    let mut late = socket(hub.addr).await;
    assert!(frame(&mut late)
        .await
        .header
        .flags
        .contains(FrameFlags::PARAM_SET));
    assert!(frame(&mut late)
        .await
        .header
        .flags
        .contains(FrameFlags::KEYFRAME));
    drop(early);
    drop(late);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn inband_param_sets_and_pre_idr_delta_skipping() {
    let server = Server::start(vec![Behavior::Inband], false, false).await;
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, camera(server.url()));
    let hub = spawn_hub(state).await.unwrap();
    let mut viewer = socket(hub.addr).await;
    let p = frame(&mut viewer).await;
    let k = frame(&mut viewer).await;
    let d = frame(&mut viewer).await;
    assert!(p.header.flags.contains(FrameFlags::PARAM_SET));
    assert_eq!(types(&p, false), [7, 8]);
    assert!(k.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(types(&k, false), [5]);
    assert_eq!(types(&d, false), [1]);
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn dropout_exponential_backoff_offline_recovery_discontinuity_and_eos() {
    let server = Server::start(
        vec![
            Behavior::DropAfterGop,
            Behavior::Drop,
            Behavior::Drop,
            Behavior::H264,
        ],
        false,
        false,
    )
    .await;
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, camera(server.url()));
    let mut notices = state.bus.subscribe();
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    let mut viewer = socket(hub.addr).await;
    let first = frame(&mut viewer).await;
    let id = first.header.stream_id;
    let mut last = first.header.pts_us;
    let mut saw_recovery = false;
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let f = frame(&mut viewer).await;
            assert_eq!(f.header.stream_id, id);
            assert!(f.header.pts_us >= last);
            last = f.header.pts_us;
            if f.header
                .flags
                .contains(FrameFlags::PARAM_SET | FrameFlags::DISCONTINUITY)
            {
                let k = frame(&mut viewer).await;
                assert!(k.header.flags.contains(FrameFlags::KEYFRAME));
                assert!(k.header.pts_us >= last);
                saw_recovery = true;
                break;
            }
        }
    })
    .await
    .unwrap();
    assert!(saw_recovery);
    let times = server.times.lock().unwrap().clone();
    assert!(times.len() >= 4);
    assert!(times[2].duration_since(times[1]) >= Duration::from_millis(20));
    assert!(times[3].duration_since(times[2]) >= Duration::from_millis(40));
    let mut states = Vec::new();
    while let Ok(notice) = notices.try_recv() {
        if let WsServerMessage::StreamTelemetryUpdated { telemetry, .. } = notice.message {
            states.push(telemetry.state);
        }
    }
    assert!(
        states.contains(&StreamState::Live)
            && states.contains(&StreamState::Reconnecting)
            && states.contains(&StreamState::Offline),
        "{states:?}"
    );
    let (_, mut direct) = state.media.subscribe(CAMERA, StreamProfile::Rtsp, false);
    drop(viewer);
    hub.shutdown().await.unwrap();
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            if direct
                .recv()
                .await
                .unwrap()
                .header
                .flags
                .contains(FrameFlags::END_OF_STREAM)
            {
                break;
            }
        }
    })
    .await
    .unwrap();
    while let Ok(notice) = notices.try_recv() {
        if let WsServerMessage::StreamTelemetryUpdated { telemetry, .. } = notice.message {
            states.push(telemetry.state);
        }
    }
    assert_eq!(states.last(), Some(&StreamState::Idle));
}

#[tokio::test]
async fn stalled_video_with_active_audio_triggers_timeout_and_reconnect() {
    let server = Server::start(vec![Behavior::StallVideo, Behavior::H264], true, false).await;
    let dir = TempDir::new().unwrap();
    let state = setup_with_ingest(
        &dir,
        camera(server.url()),
        RtspIngestConfig {
            connect_timeout: Duration::from_secs(2),
            read_timeout: Duration::from_millis(250),
            initial_backoff: Duration::from_millis(25),
            max_backoff: Duration::from_millis(100),
            offline_after_failures: 3,
            telemetry_interval: Duration::from_millis(50),
            teardown_timeout: Duration::from_millis(500),
        },
    );
    let mut notices = state.bus.subscribe();
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    let mut viewer = socket(hub.addr).await;

    let params = frame(&mut viewer).await;
    assert!(params.header.flags.contains(FrameFlags::PARAM_SET));
    let stream_id = params.header.stream_id;
    let key = frame(&mut viewer).await;
    assert!(key.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(key.header.stream_id, stream_id);
    assert!(key.header.pts_us >= params.header.pts_us);

    let resume_flags = FrameFlags::PARAM_SET | FrameFlags::DISCONTINUITY;
    let resumed = tokio::time::timeout(Duration::from_secs(3), async {
        let mut last_pts = key.header.pts_us;
        let mut audio_frames = 0;
        loop {
            let next = frame(&mut viewer).await;
            assert_eq!(next.header.stream_id, stream_id);
            assert!(next.header.pts_us >= last_pts);
            last_pts = next.header.pts_us;
            if next.header.flags.contains(resume_flags) {
                assert!(
                    audio_frames >= 3,
                    "expected ongoing AAC while video stalled"
                );
                break next;
            }
            assert_eq!(next.header.codec, MediaCodec::Aac);
            audio_frames += 1;
        }
    })
    .await
    .expect("stalled video should reconnect despite ongoing AAC");
    let recovered_key = frame(&mut viewer).await;
    assert!(recovered_key.header.flags.contains(FrameFlags::KEYFRAME));
    assert_eq!(recovered_key.header.stream_id, stream_id);
    assert!(recovered_key.header.pts_us >= resumed.header.pts_us);
    assert!(server.times.lock().unwrap().len() >= 2);

    let mut states = Vec::new();
    while let Ok(notice) = notices.try_recv() {
        if let WsServerMessage::StreamTelemetryUpdated { telemetry, .. } = notice.message {
            states.push(telemetry.state);
        }
    }
    let mut observed = states.iter().copied();
    for expected in [
        StreamState::Live,
        StreamState::Reconnecting,
        StreamState::Live,
    ] {
        assert!(observed.any(|state| state == expected), "{states:?}");
    }
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn rtsp_basic_auth_and_credential_redaction() {
    let server = Server::start(vec![Behavior::H264], false, true).await;
    let dir = TempDir::new().unwrap();
    let query = "credential=sample-cred&signature=sample-sig";
    let mut config = camera(format!(
        "rtsp://testuser:s3cr3t-pass@{}/live?{query}",
        server.addr
    ));
    let state = setup(&dir, config.clone());
    let hub = spawn_hub(Arc::clone(&state)).await.unwrap();
    live(&state).await;
    let mut viewer = socket(hub.addr).await;
    assert!(frame(&mut viewer)
        .await
        .header
        .flags
        .contains(FrameFlags::PARAM_SET));
    config.rtsp_url = format!("rtsp://testuser:wrong-s3cr3t@{}/live?{query}", server.addr);
    for text in [
        config.redacted_url(),
        format!("{config:?}"),
        redact_error_text(&format!(
            "failed {} and rtsp://testuser:s3cr3t-pass@{}/live",
            config.rtsp_url, server.addr
        )),
    ] {
        assert!(text.contains("?credential=<redacted>&signature=<redacted>"));
        for value in ["wrong-s3cr3t", "s3cr3t-pass", "sample-cred", "sample-sig"] {
            assert!(!text.contains(value), "{text}");
        }
    }
    drop(viewer);
    hub.shutdown().await.unwrap();
    let bad_dir = TempDir::new().unwrap();
    let bad_state = setup(&bad_dir, config);
    let mut notices = bad_state.bus.subscribe();
    let bad_hub = spawn_hub(Arc::clone(&bad_state)).await.unwrap();
    tokio::time::timeout(Duration::from_secs(8), async {
        loop {
            let notice = notices.recv().await.unwrap();
            let diagnostic = format!("{notice:?}");
            for value in ["wrong-s3cr3t", "s3cr3t-pass", "sample-cred", "sample-sig"] {
                assert!(!diagnostic.contains(value));
            }
            if matches!(notice.message, WsServerMessage::StreamTelemetryUpdated { telemetry, .. } if telemetry.state == StreamState::Offline) { break; }
        }
    }).await.expect("bad credentials should reach offline");
    assert_ne!(
        bad_state.media.telemetry(CAMERA).unwrap().state,
        StreamState::Live
    );
    bad_hub.shutdown().await.unwrap();
}
