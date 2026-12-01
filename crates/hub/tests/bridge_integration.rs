use std::{net::SocketAddr, sync::Arc, time::Duration};

use axum::{
    body::{to_bytes, Body},
    http::{header, Method, Request, StatusCode},
    response::Response,
    Router,
};
use base64::{engine::general_purpose::STANDARD, Engine};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tempfile::TempDir;
use tokio::{
    net::{TcpListener, TcpStream},
    time::{sleep, timeout, Instant},
};
use tokio_tungstenite::{
    accept_async, connect_async,
    tungstenite::{client::IntoClientRequest, Error, Message},
    MaybeTlsStream, WebSocketStream,
};
use tower::ServiceExt;
use watchwall_hub::{
    build_router,
    config::{BridgeSupervisorConfig, HubConfig},
    mock::{
        synthetic_aac_frame, synthetic_h264_delta, synthetic_h264_keyframe,
        synthetic_h264_param_set, synthetic_jpeg,
    },
    spawn_hub,
    state::AppState,
    store::HubStore,
    RunningHub,
};
use watchwall_protocol::{
    FrameFlags, HubToBridgeEnvelope, MediaCodec, MediaFrame, SnapshotMetadata, StreamProfile,
    StreamState, PROTOCOL_VERSION,
};

const SOLAR: &str = "synthetic-solar";
const WIRED: &str = "synthetic-wired";
const AUTH: &str = "Bearer synthetic-bridge-test-token";
const LIMIT: Duration = Duration::from_secs(5);
const IDLE: Duration = Duration::from_millis(400);
const RECONNECT: Duration = Duration::from_millis(200);
type Client = WebSocketStream<MaybeTlsStream<TcpStream>>;

fn config(dir: &TempDir, endpoint: &SocketAddr) -> HubConfig {
    HubConfig {
        bind_addr: "127.0.0.1:0".parse().unwrap(),
        data_dir: dir.path().into(),
        bridge: BridgeSupervisorConfig {
            enabled: true,
            spawn: false,
            ipc_url: format!("ws://{endpoint}/ipc"),
            connect_timeout: Duration::from_secs(2),
            request_timeout: Duration::from_secs(2),
            initial_backoff: RECONNECT,
            max_backoff: RECONNECT * 2,
            default_battery_idle_timeout: IDLE,
            ..BridgeSupervisorConfig::default()
        },
        ..HubConfig::default()
    }
}

async fn spawn(config: HubConfig) -> (RunningHub, Router) {
    let store = HubStore::open(&config.data_dir.join("bridge-test.sqlite")).unwrap();
    let state = Arc::new(AppState::new(config, store));
    let app = build_router(state.clone());
    (spawn_hub(state).await.unwrap(), app)
}

async fn listener() -> TcpListener {
    TcpListener::bind("127.0.0.1:0").await.unwrap()
}

async fn request(
    app: &Router,
    method: Method,
    path: &str,
    body: Option<Value>,
    auth: Option<&str>,
) -> Response {
    let mut builder = Request::builder().method(method).uri(path);
    if let Some(auth) = auth {
        builder = builder.header(header::AUTHORIZATION, auth);
    }
    let body = if let Some(body) = body {
        builder = builder.header(header::CONTENT_TYPE, "application/json");
        Body::from(body.to_string())
    } else {
        Body::empty()
    };
    timeout(LIMIT, app.clone().oneshot(builder.body(body).unwrap()))
        .await
        .expect("HTTP request timed out")
        .unwrap()
}

async fn response_json(response: Response, status: StatusCode) -> Value {
    let actual = response.status();
    let body = to_bytes(response.into_body(), 1024 * 1024).await.unwrap();
    assert_eq!(actual, status, "{}", String::from_utf8_lossy(&body));
    serde_json::from_slice(&body).unwrap()
}

async fn connect(addr: SocketAddr, auth: Option<&str>) -> Result<Client, Box<Error>> {
    let mut req = format!("ws://{addr}/ws").into_client_request().unwrap();
    if let Some(auth) = auth {
        req.headers_mut()
            .insert(header::AUTHORIZATION, auth.parse().unwrap());
    }
    timeout(LIMIT, connect_async(req))
        .await
        .expect("client WebSocket upgrade timed out")
        .map(|(socket, _)| socket)
        .map_err(Box::new)
}

async fn client(hub: &RunningHub, auth: Option<&str>) -> Client {
    let mut client = connect(hub.addr, auth).await.unwrap();
    let first = timeout(LIMIT, client.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    assert_eq!(decode_text(first)["message"]["type"], "hello");
    client
}

fn decode_text(message: Message) -> Value {
    serde_json::from_str(message.to_text().unwrap()).unwrap()
}

async fn next_message(client: &mut Client) -> Message {
    timeout(LIMIT, client.next())
        .await
        .expect("expected WebSocket message")
        .unwrap()
        .unwrap()
}

fn decode_media(message: Message) -> MediaFrame {
    let Message::Binary(bytes) = message else {
        panic!("expected media before the terminal reply, received {message:?}");
    };
    MediaFrame::decode(&bytes).unwrap()
}

async fn send(client: &mut Client, id: &str, body: Value) {
    client
        .send(Message::Text(
            json!({"request_id": id, "message": body})
                .to_string()
                .into(),
        ))
        .await
        .unwrap();
}

async fn matching_text(client: &mut Client, matches: impl Fn(&Value) -> bool) -> Value {
    timeout(LIMIT, async {
        loop {
            if let Message::Text(text) = client.next().await.unwrap().unwrap() {
                let value = serde_json::from_str(&text).unwrap();
                if matches(&value) {
                    return value["message"].clone();
                }
            }
        }
    })
    .await
    .expect("expected WebSocket envelope")
}

async fn reply(client: &mut Client, id: &str, kind: &str) -> Value {
    let body = matching_text(client, |v| v["request_id"] == id).await;
    assert_eq!(body["type"], kind, "{body}");
    body
}

async fn events(client: &mut Client) {
    send(client, "events", json!({"type": "subscribe_events"})).await;
    send(
        client,
        "barrier",
        json!({"type": "ping", "timestamp_ms": 21}),
    )
    .await;
    assert_eq!(reply(client, "barrier", "pong").await["timestamp_ms"], 21);
}

async fn media(client: &mut Client) -> MediaFrame {
    timeout(LIMIT, async {
        loop {
            if let Message::Binary(bytes) = client.next().await.unwrap().unwrap() {
                return MediaFrame::decode(&bytes).unwrap();
            }
        }
    })
    .await
    .expect("expected WebSocket media frame")
}

fn authenticated() -> Value {
    json!({"state": "authenticated", "authenticated_at_ms": 100})
}

fn descriptor(id: &str) -> Value {
    json!({
        "id": id,
        "name": format!("Fixture {id}"),
        "model": "Synthetic bridge model",
        "power_mode": if id == SOLAR { "battery_solar" } else { "wired" },
        "capabilities": ["p2p", "ptz", "sd_playback"],
        "online": true
    })
}

struct Ipc(WebSocketStream<TcpStream>);

impl Ipc {
    async fn accept(listener: &TcpListener) -> Self {
        timeout(LIMIT, async {
            let (stream, _) = listener.accept().await.unwrap();
            Self(accept_async(stream).await.unwrap())
        })
        .await
        .expect("expected bridge connection")
    }

    async fn send(&mut self, request: Option<&Value>, body: Value) {
        let mut envelope = json!({"protocol_version": PROTOCOL_VERSION, "message": body});
        if let Some(request) = request {
            assert!(request["request_id"].is_string(), "{request}");
            envelope["request_id"] = request["request_id"].clone();
        }
        self.0
            .send(Message::Text(envelope.to_string().into()))
            .await
            .unwrap();
    }

    async fn receive(&mut self) -> Value {
        let message = self.0.next().await.expect("IPC closed").unwrap();
        let value = decode_text(message);
        let envelope: HubToBridgeEnvelope = serde_json::from_value(value.clone()).unwrap();
        assert_eq!(envelope.protocol_version, PROTOCOL_VERSION);
        value
    }

    async fn expect(&mut self, kind: &str) -> Value {
        let envelope = timeout(LIMIT, self.receive())
            .await
            .expect("expected IPC request");
        assert_eq!(envelope["message"]["type"], kind, "{envelope}");
        envelope
    }

    async fn quiet(&mut self, duration: Duration) {
        if let Ok(message) = timeout(duration, self.receive()).await {
            panic!("unexpected IPC request: {message}");
        }
    }

    async fn ready(&mut self, auth: &Value, cameras: &[Value]) {
        self.send(
            None,
            json!({
                "type": "ready", "bridge_version": "fixture", "protocol_version": PROTOCOL_VERSION,
                "auth": auth, "cameras": cameras
            }),
        )
        .await;
        let status = self.expect("get_auth_status").await;
        self.send(Some(&status), auth_message(auth)).await;
    }

    async fn list(&mut self, cameras: &[Value]) {
        let list = self.expect("list_cameras").await;
        self.send(
            Some(&list),
            json!({"type": "camera_list", "cameras": cameras}),
        )
        .await;
    }

    async fn frame(&mut self, frame: &MediaFrame) {
        self.0
            .send(Message::Binary(frame.encode().unwrap().into()))
            .await
            .unwrap();
    }

    async fn started(&mut self, camera: &str, profile: &str) -> u32 {
        let start = self.expect("start_p2p_stream").await;
        self.confirm_start(&start, camera, profile).await
    }

    async fn confirm_start(&mut self, start: &Value, camera: &str, profile: &str) -> u32 {
        let id = stream_id(&start["message"]);
        assert_eq!(
            start["message"],
            json!({
                "type": "start_p2p_stream", "camera_id": camera, "stream_id": id,
                "profile": profile, "idle_timeout_secs": 0
            })
        );
        self.send(
            Some(start),
            json!({
                "type": "p2p_stream_started", "camera_id": camera, "stream_id": id,
                "profile": profile, "video_codec": "h264", "audio_codec": "aac"
            }),
        )
        .await;
        id
    }

    async fn confirm_p2p_stop(&mut self, stop: &Value, correlated: bool) {
        self.send(
            correlated.then_some(stop),
            json!({
                "type": "p2p_stream_stopped",
                "camera_id": stop["message"]["camera_id"],
                "stream_id": stop["message"]["stream_id"],
            }),
        )
        .await;
    }
}

fn auth_message(auth: &Value) -> Value {
    json!({"type": "auth_state_changed", "auth": auth, "updated_at_ms": 101})
}

fn stream_id(v: &Value) -> u32 {
    let id = u32::try_from(v["stream_id"].as_u64().expect("missing stream_id")).unwrap();
    assert_ne!(id, 0);
    id
}

fn h264(id: u32, flags: FrameFlags, pts: u64, payload: Vec<u8>) -> MediaFrame {
    MediaFrame::new(id, MediaCodec::H264, flags, pts, payload).unwrap()
}

fn keyframe(id: u32, pts: u64) -> MediaFrame {
    h264(
        id,
        FrameFlags::KEYFRAME,
        pts,
        synthetic_h264_keyframe(pts, 64),
    )
}

async fn subscribe(client: &mut Client, camera: &str, profile: &str) {
    send(
        client,
        "sub",
        json!({
            "type": "subscribe_stream", "camera_id": camera, "profile": profile
        }),
    )
    .await;
}

async fn unsubscribe(client: &mut Client, id: u32) {
    send(
        client,
        "unsub",
        json!({
            "type": "unsubscribe_stream", "camera_id": SOLAR, "stream_id": id
        }),
    )
    .await;
    assert_eq!(
        reply(client, "unsub", "stream_unsubscribed").await["stream_id"],
        id
    );
}

async fn wait_for<Fut>(mut check: impl FnMut() -> Fut)
where
    Fut: std::future::Future<Output = bool>,
{
    timeout(LIMIT, async {
        while !check().await {
            sleep(Duration::from_millis(5)).await;
        }
    })
    .await
    .expect("expected state was never reached");
}

fn rtsp_config() -> watchwall_hub::config::RtspCameraConfig {
    // A synthetic persistent ingest publishes frames directly in the coexistence test.
    serde_json::from_value(json!({
        "id": WIRED, "name": "Fixture RTSP camera",
        "rtsp_url": "rtsp://127.0.0.1:8554/fixture", "enabled": false
    }))
    .unwrap()
}

async fn camera_list(app: &Router) -> Vec<Value> {
    response_json(
        request(app, Method::GET, "/api/v1/cameras", None, None).await,
        StatusCode::OK,
    )
    .await["cameras"]
        .as_array()
        .unwrap()
        .clone()
}

#[tokio::test]
async fn handshake_discovers_cameras_and_merges_rtsp_capabilities() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.rtsp_cameras.push(rtsp_config());
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;

    ipc.ready(&authenticated(), &[]).await;
    ipc.list(&[descriptor(SOLAR), descriptor(WIRED)]).await;
    for id in [SOLAR, WIRED] {
        matching_text(&mut viewer, |v| {
            v["message"]["type"] == "camera_updated" && v["message"]["camera"]["id"] == id
        })
        .await;
    }
    let cameras = camera_list(&app).await;
    assert_eq!(cameras.len(), 2);
    let wired = cameras.iter().find(|c| c["id"] == WIRED).unwrap();
    assert_eq!(wired["preferred_profile"], "rtsp");
    let capabilities = wired["capabilities"].as_array().unwrap();
    for capability in ["rtsp", "p2p", "ptz", "sd_playback"] {
        assert!(capabilities.contains(&json!(capability)), "{wired}");
    }
    let solar = cameras.iter().find(|c| c["id"] == SOLAR).unwrap();
    assert_eq!(solar["power_mode"], "battery_solar");
    assert_eq!(solar["preferred_profile"], "p2p_hd");
    assert!(solar["idle_sleep_timeout_secs"].is_null());

    drop(viewer);
    hub.shutdown().await.unwrap();
    assert!(matches!(
        timeout(LIMIT, ipc.0.next()).await.unwrap(),
        Some(Ok(Message::Close(_)))
    ));
}

async fn online(hub: &RunningHub, ipc: &mut Ipc, camera: &str) {
    ipc.ready(&authenticated(), &[]).await;
    ipc.list(&[descriptor(camera)]).await;
    wait_for(|| async { hub.state.get_camera(camera).await.unwrap().is_some() }).await;
}

#[tokio::test]
async fn camera_state_update_takes_precedence_over_older_inventory_reply() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    ipc.0.get_mut().set_nodelay(true).unwrap();
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;

    let mut stale = descriptor(SOLAR);
    stale["online"] = json!(false);
    stale["battery_solar"] = json!({"battery_percent": 40});
    let mut fresh = descriptor(SOLAR);
    fresh["battery_solar"] = json!({"battery_percent": 85});

    for round in 0..4 {
        ipc.send(None, auth_message(&authenticated())).await;
        let list = ipc.expect("list_cameras").await;
        // Let the unsolicited update race the background inventory writes.
        // The last camera is a signal that the entire reply has been applied.
        let marker = format!("synthetic-inventory-complete-{round}");
        let mut cameras: Vec<_> = (0..16)
            .map(|index| descriptor(&format!("synthetic-inventory-{index}")))
            .collect();
        cameras.extend([stale.clone(), descriptor(&marker)]);
        ipc.send(
            Some(&list),
            json!({"type": "camera_list", "cameras": cameras}),
        )
        .await;
        ipc.send(
            None,
            json!({"type": "camera_state_updated", "camera": fresh}),
        )
        .await;

        matching_text(&mut viewer, |v| {
            let camera = &v["message"]["camera"];
            v["message"]["type"] == "camera_updated"
                && camera["id"] == SOLAR
                && camera["battery_solar"]["battery_percent"] == 85
        })
        .await;
        wait_for(|| async {
            camera_list(&app)
                .await
                .iter()
                .any(|camera| camera["id"] == marker)
        })
        .await;

        let cameras = camera_list(&app).await;
        let solar = cameras.iter().find(|camera| camera["id"] == SOLAR).unwrap();
        assert_eq!(solar["stream"]["state"], "idle", "{solar}");
        assert_eq!(solar["battery_solar"]["battery_percent"], 85, "{solar}");
    }

    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn websocket_keeps_reading_during_p2p_wake_and_supersedes_pending_subscriptions() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.rtsp_cameras.push(rtsp_config());
    let (hub, _) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;

    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let wake = ipc.expect("start_p2p_stream").await;
    let id = stream_id(&wake["message"]);
    send(
        &mut viewer,
        "during-wake",
        json!({"type": "ping", "timestamp_ms": 41}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "during-wake", "pong").await["timestamp_ms"],
        41
    );
    send(
        &mut viewer,
        "other-camera",
        json!({"type": "subscribe_stream", "camera_id": WIRED, "profile": "rtsp"}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "other-camera", "stream_subscribed").await["camera_id"],
        WIRED
    );

    send(
        &mut viewer,
        "cancel-wake",
        json!({"type": "unsubscribe_stream", "camera_id": SOLAR}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "cancel-wake", "error").await["error"]["code"],
        "not_found"
    );
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id) == Some(0) }).await;
    send(
        &mut viewer,
        "superseded",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "p2p_hd"}),
    )
    .await;
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id) == Some(1) }).await;
    send(
        &mut viewer,
        "replacement",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "p2p_hd"}),
    )
    .await;
    send(
        &mut viewer,
        "barrier",
        json!({"type": "ping", "timestamp_ms": 42}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "barrier", "pong").await["timestamp_ms"],
        42
    );
    ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    let attached = decode_text(
        timeout(LIMIT, viewer.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
    );
    assert_eq!(attached["request_id"], "replacement");
    assert_eq!(attached["message"]["type"], "stream_subscribed");
    assert_eq!(attached["message"]["stream_id"], id);
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id) == Some(1) }).await;
    ipc.quiet(Duration::from_millis(25)).await;

    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn unsupported_rtsp_subscription_leaves_a_pending_p2p_wake_running() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;

    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let wake = ipc.expect("start_p2p_stream").await;
    send(
        &mut viewer,
        "unsupported-rtsp",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "rtsp"}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "unsupported-rtsp", "error").await["error"]["code"],
        "unsupported_capability"
    );

    let id = ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    let subscribed = reply(&mut viewer, "sub", "stream_subscribed").await;
    assert_eq!(subscribed["stream_id"], id);
    assert_eq!(subscribed["profile"], "p2p_hd");
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn websocket_disconnect_detaches_viewer_before_p2p_wake_completes() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let wake = ipc.expect("start_p2p_stream").await;
    let id = stream_id(&wake["message"]);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(1));
    drop(viewer);
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id) == Some(0) }).await;
    ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    let stop = ipc.expect("stop_p2p_stream").await;
    assert_eq!(stop["message"]["stream_id"], id);
    ipc.confirm_p2p_stop(&stop, true).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), None);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn websocket_caps_in_flight_bridge_operations_without_blocking_ping() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let wake = ipc.expect("start_p2p_stream").await;
    let stream_id = stream_id(&wake["message"]);
    let command = json!({"type": "ptz_command", "camera_id": SOLAR, "command": {"action": "stop"}});
    for n in 0..15 {
        send(&mut viewer, &n.to_string(), command.clone()).await;
    }
    ipc.expect("ptz_command").await;
    send(&mut viewer, "overflow", command).await;
    assert_eq!(
        reply(&mut viewer, "overflow", "error").await["error"]["code"],
        "conflict"
    );
    send(
        &mut viewer,
        "overflow-wake",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "p2p_hd"}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "overflow-wake", "error").await["error"]["code"],
        "conflict"
    );
    send(
        &mut viewer,
        "ping",
        json!({"type": "ping", "timestamp_ms": 43}),
    )
    .await;
    assert_eq!(reply(&mut viewer, "ping", "pong").await["timestamp_ms"], 43);
    ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        stream_id
    );
    drop(viewer);
    hub.shutdown().await.unwrap();
}

async fn start_p2p_rest(app: &Router, idle_timeout_secs: Option<u32>) -> Value {
    let path = format!("/api/v1/cameras/{SOLAR}/stream/start");
    let mut body = json!({"camera_id": SOLAR, "profile": "p2p_hd"});
    if let Some(seconds) = idle_timeout_secs {
        body["idle_timeout_secs"] = json!(seconds);
    }
    response_json(
        request(app, Method::POST, &path, Some(body), None).await,
        StatusCode::OK,
    )
    .await
}

#[tokio::test]
async fn rest_p2p_start_arms_idle_stop_without_a_websocket_viewer() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let (response, id) = tokio::join!(start_p2p_rest(&app, None), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(response["stream_id"], id);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));
    let stop = ipc.expect("stop_p2p_stream").await;
    assert_eq!(stop["message"]["stream_id"], id);
    ipc.confirm_p2p_stop(&stop, true).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), None);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn rest_p2p_zero_idle_timeout_keeps_the_stream_available_for_viewers() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    let default_idle = Duration::from_millis(150);
    settings.bridge.default_battery_idle_timeout = default_idle;
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;

    let (response, id) = tokio::join!(start_p2p_rest(&app, Some(0)), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(response["stream_id"], id);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));
    ipc.quiet(default_idle * 2).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));

    let mut viewer = client(&hub, None).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        id
    );
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(1));
    unsubscribe(&mut viewer, id).await;
    ipc.quiet(default_idle * 2).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));

    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn discovered_battery_camera_uses_the_current_idle_default_after_restart() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.bridge.default_battery_idle_timeout = Duration::from_secs(1);
    let (hub, app) = spawn(settings.clone()).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;

    let cameras = camera_list(&app).await;
    let camera = cameras.iter().find(|camera| camera["id"] == SOLAR).unwrap();
    assert_eq!(camera["power_mode"], "battery_solar");
    assert_eq!(camera["idle_sleep_timeout_secs"], Value::Null);
    hub.shutdown().await.unwrap();
    drop((app, ipc));

    let idle = Duration::from_millis(150);
    settings.bridge.default_battery_idle_timeout = Duration::ZERO;
    let (hub, app) = spawn(settings.clone()).await;
    let mut ipc = Ipc::accept(&server).await;
    let stored = hub.state.store.get_camera(SOLAR).await.unwrap().unwrap();
    assert_eq!(stored.idle_sleep_timeout_secs, None);
    ipc.ready(&authenticated(), &[descriptor(SOLAR)]).await;
    ipc.list(&[]).await;

    let (response, id) = tokio::join!(start_p2p_rest(&app, None), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(response["stream_id"], id);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));
    ipc.quiet(Duration::from_millis(1_200)).await;

    let mut viewer = client(&hub, None).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let subscribed = tokio::select! {
        biased;
        message = ipc.receive() => panic!("unexpected IPC request: {message}"),
        reply = reply(&mut viewer, "sub", "stream_subscribed") => reply,
    };
    assert_eq!(subscribed["stream_id"], id);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(1));
    drop(viewer);
    hub.shutdown().await.unwrap();
    drop((app, ipc));

    settings.bridge.default_battery_idle_timeout = idle;
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    ipc.ready(&authenticated(), &[descriptor(SOLAR)]).await;
    ipc.list(&[]).await;

    let started_at = Instant::now();
    let (response, id) = tokio::join!(start_p2p_rest(&app, None), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(response["stream_id"], id);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));
    let stop = ipc.expect("stop_p2p_stream").await;
    assert!(started_at.elapsed() >= idle);
    assert_eq!(stop["message"]["stream_id"], id);
    ipc.confirm_p2p_stop(&stop, true).await;
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn p2p_idle_timer_restarts_after_rapid_reattach_and_detach() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;

    let (start, initial_viewer) = hub.state.media.subscribe(SOLAR, StreamProfile::P2PHd, true);
    let (_, id) = tokio::join!(start_p2p_rest(&app, None), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(id, start.stream_id);
    drop(initial_viewer);
    sleep(IDLE / 2).await;

    // Queue both viewer transitions before yielding to the supervisor. The live
    // viewer count is already zero by the time it sees the attachment.
    let (reattached, viewer) = hub.state.media.subscribe(SOLAR, StreamProfile::P2PHd, true);
    assert_eq!(reattached.stream_id, id);
    drop(viewer);
    let detached_at = Instant::now();

    let stop = ipc.expect("stop_p2p_stream").await;
    assert!(detached_at.elapsed() >= IDLE);
    assert_eq!(stop["message"]["stream_id"], id);
    ipc.confirm_p2p_stop(&stop, true).await;
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn p2p_retries_transient_stream_busy_after_unsolicited_stop() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let path = format!("/api/v1/cameras/{SOLAR}/stream/start");
    let body = json!({"camera_id": SOLAR, "profile": "p2p_hd", "idle_timeout_secs": 30});

    let (response, ()) = tokio::join!(
        request(&app, Method::POST, &path, Some(body.clone()), None),
        async {
            let start = ipc.expect("start_p2p_stream").await;
            bridge_error(&mut ipc, &start, "stream_busy").await;
        }
    );
    assert_eq!(response.status(), StatusCode::CONFLICT);
    ipc.quiet(Duration::from_millis(100)).await;

    let (_, first) = tokio::join!(start_p2p_rest(&app, Some(30)), ipc.started(SOLAR, "p2p_hd"));
    ipc.send(
        None,
        json!({"type": "p2p_stream_stopped", "camera_id": SOLAR, "stream_id": first}),
    )
    .await;
    wait_for(|| async { hub.state.media.viewer_count_for_stream(first).is_none() }).await;
    let (response, next) = tokio::join!(start_p2p_rest(&app, Some(30)), async {
        let start = ipc.expect("start_p2p_stream").await;
        bridge_error(&mut ipc, &start, "stream_busy").await;
        let retry = ipc.expect("start_p2p_stream").await;
        assert_eq!(retry["message"], start["message"]);
        ipc.confirm_start(&retry, SOLAR, "p2p_hd").await
    });
    assert_ne!(first, next);
    assert_eq!(response["stream_id"], next);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn p2p_restarts_after_binary_eos_before_a_stop_notice() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let first = ipc.started(SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        first
    );

    let eos = MediaFrame::end_of_stream(first, MediaCodec::H264, 120);
    ipc.frame(&eos).await;
    let (mut saw_eos, mut saw_idle) = (false, false);
    while !saw_eos || !saw_idle {
        match next_message(&mut viewer).await {
            Message::Binary(bytes) => {
                assert_eq!(MediaFrame::decode(&bytes).unwrap(), eos);
                saw_eos = true;
            }
            Message::Text(text) => {
                let envelope: Value = serde_json::from_str(&text).unwrap();
                let message = &envelope["message"];
                saw_idle |= message["type"] == "stream_telemetry_updated"
                    && message["camera_id"] == SOLAR
                    && message["telemetry"]["state"] == "idle";
            }
            other => panic!("unexpected WebSocket message: {other:?}"),
        }
    }
    let (response, next) = tokio::join!(start_p2p_rest(&app, Some(30)), async {
        let start = ipc.expect("start_p2p_stream").await;
        bridge_error(&mut ipc, &start, "stream_busy").await;
        let retry = ipc.expect("start_p2p_stream").await;
        assert_eq!(retry["message"], start["message"]);
        ipc.confirm_start(&retry, SOLAR, "p2p_hd").await
    });
    assert_ne!(first, next);
    assert_eq!(response["stream_id"], next);

    ipc.send(
        None,
        json!({"type": "p2p_stream_stopped", "camera_id": SOLAR, "stream_id": first}),
    )
    .await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        next
    );
    let frame = keyframe(next, 200);
    ipc.frame(&frame).await;
    assert_eq!(media(&mut viewer).await, frame);
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn rest_p2p_stop_serializes_a_new_start_until_bridge_confirmation() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let (response, id) = tokio::join!(start_p2p_rest(&app, Some(30)), ipc.started(SOLAR, "p2p_hd"));
    assert_eq!(response["stream_id"], id);
    let stop_response = tokio::spawn({
        let app = app.clone();
        async move {
            let path = format!("/api/v1/cameras/{SOLAR}/stream/stop");
            let body = json!({"camera_id": SOLAR, "stream_id": id});
            response_json(
                request(&app, Method::POST, &path, Some(body), None).await,
                StatusCode::OK,
            )
            .await
        }
    });
    let stop = ipc.expect("stop_p2p_stream").await;
    assert_eq!(stop["message"]["stream_id"], id);
    // The sidecar emits a stop notice before the correlated reply.
    ipc.confirm_p2p_stop(&stop, false).await;
    let restarted = tokio::spawn(async move { start_p2p_rest(&app, Some(30)).await });
    wait_for(|| async {
        hub.state
            .media
            .camera_metrics(SOLAR)
            .stream_id
            .is_some_and(|next| next != id)
    })
    .await;
    ipc.quiet(Duration::from_millis(50)).await;
    ipc.confirm_p2p_stop(&stop, true).await;
    let next = ipc.started(SOLAR, "p2p_hd").await;
    assert_ne!(next, id);
    assert_eq!(
        stop_response.await.unwrap(),
        json!({"camera_id": SOLAR, "stopped": true, "active_viewers": 0})
    );
    assert_eq!(restarted.await.unwrap()["stream_id"], next);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn p2p_wake_stops_upstream_if_its_media_route_was_retired() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let pending = tokio::spawn(async move {
        let path = format!("/api/v1/cameras/{SOLAR}/stream/start");
        request(
            &app,
            Method::POST,
            &path,
            Some(json!({"camera_id": SOLAR})),
            None,
        )
        .await
    });
    let wake = ipc.expect("start_p2p_stream").await;
    let id = stream_id(&wake["message"]);
    assert!(hub.state.media.release_idle_stream_by_id(id));
    ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    let stop = ipc.expect("stop_p2p_stream").await;
    assert_eq!(stop["message"]["stream_id"], id);
    ipc.confirm_p2p_stop(&stop, true).await;
    assert_eq!(
        response_json(pending.await.unwrap(), StatusCode::CONFLICT).await["code"],
        "conflict"
    );
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn failed_p2p_stop_closes_ipc_and_allows_a_clean_restart() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let (_, id) = tokio::join!(start_p2p_rest(&app, Some(30)), ipc.started(SOLAR, "p2p_hd"));
    let stop_path = format!("/api/v1/cameras/{SOLAR}/stream/stop");
    let (response, ()) = tokio::join!(
        request(
            &app,
            Method::POST,
            &stop_path,
            Some(json!({"camera_id": SOLAR, "stream_id": id})),
            None,
        ),
        async {
            let stop = ipc.expect("stop_p2p_stream").await;
            bridge_error(&mut ipc, &stop, "timeout").await;
            assert!(matches!(
                timeout(LIMIT, ipc.0.next()).await.unwrap(),
                None | Some(Err(_))
            ));
        }
    );
    assert!(matches!(
        response.status(),
        StatusCode::GATEWAY_TIMEOUT | StatusCode::SERVICE_UNAVAILABLE
    ));
    assert_eq!(hub.state.media.viewer_count_for_stream(id), None);
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let (response, next) =
        tokio::join!(start_p2p_rest(&app, Some(30)), ipc.started(SOLAR, "p2p_hd"));
    assert_ne!(id, next);
    assert_eq!(response["stream_id"], next);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn p2p_single_flight_fans_out_media_replays_gop_and_stops_after_idle() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut first = client(&hub, None).await;
    let mut second = client(&hub, None).await;
    tokio::join!(
        subscribe(&mut first, SOLAR, "p2p_hd"),
        subscribe(&mut second, SOLAR, "p2p_hd")
    );

    let pending = ipc.expect("start_p2p_stream").await;
    let id = stream_id(&pending["message"]);
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id) == Some(2) }).await;
    ipc.quiet(Duration::from_millis(25)).await;
    ipc.confirm_start(&pending, SOLAR, "p2p_hd").await;
    for viewer in [&mut first, &mut second] {
        assert_eq!(
            reply(viewer, "sub", "stream_subscribed").await["stream_id"],
            id
        );
    }

    let frames = [
        h264(id, FrameFlags::PARAM_SET, 100, synthetic_h264_param_set()),
        keyframe(id, 200),
        h264(id, FrameFlags::NONE, 300, synthetic_h264_delta(300, 64)),
        MediaFrame::new(
            id,
            MediaCodec::Aac,
            FrameFlags::NONE,
            400,
            synthetic_aac_frame(400),
        )
        .unwrap(),
    ];
    for expected in &frames {
        ipc.frame(expected).await;
        // Exact equality on both sockets checks payload, stream ID, codec, flags and PTS.
        assert_eq!(&media(&mut first).await, expected);
        assert_eq!(&media(&mut second).await, expected);
    }

    let mut late = client(&hub, None).await;
    timeout(Duration::from_millis(200), async {
        subscribe(&mut late, SOLAR, "p2p_hd").await;
        assert_eq!(
            reply(&mut late, "sub", "stream_subscribed").await["stream_id"],
            id
        );
        assert_eq!(media(&mut late).await, frames[0]);
        assert_eq!(media(&mut late).await, frames[1]);
    })
    .await
    .expect("late viewer did not receive cached parameter sets and keyframe within 200ms");

    unsubscribe(&mut first, id).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(2));
    ipc.quiet(IDLE + Duration::from_millis(25)).await;
    unsubscribe(&mut second, id).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(1));
    let last_viewer = Instant::now();
    unsubscribe(&mut late, id).await;
    ipc.quiet(Duration::from_millis(35)).await;

    // Rejoin before the old deadline and require the same live stream, with no new IPC start.
    subscribe(&mut first, SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut first, "sub", "stream_subscribed").await["stream_id"],
        id
    );
    assert!(last_viewer.elapsed() < IDLE);
    ipc.quiet(IDLE + Duration::from_millis(25)).await;
    for expected in &frames {
        assert_eq!(&media(&mut first).await, expected);
    }
    let fresh = keyframe(id, 500);
    ipc.frame(&fresh).await;
    assert_eq!(media(&mut first).await, fresh);

    let idle_started = Instant::now();
    unsubscribe(&mut first, id).await;
    let stop = ipc.expect("stop_p2p_stream").await;
    assert_eq!(stop["message"]["camera_id"], SOLAR);
    assert_eq!(stop["message"]["stream_id"], id);
    assert!(idle_started.elapsed() >= IDLE);
    ipc.send(
        Some(&stop),
        json!({
            "type": "p2p_stream_stopped", "camera_id": SOLAR, "stream_id": id
        }),
    )
    .await;
    assert_eq!(
        hub.state.media.telemetry(SOLAR).unwrap().state,
        StreamState::Idle
    );

    drop((first, second, late));
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn wired_auxiliary_p2p_does_not_replace_persistent_rtsp() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.rtsp_cameras.push(rtsp_config());
    let (hub, _) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    ipc.ready(&authenticated(), &[]).await;
    let mut solar = descriptor(SOLAR);
    solar["capabilities"] = json!(["rtsp", "p2p", "ptz", "sd_playback"]);
    ipc.list(&[descriptor(WIRED), solar]).await;
    wait_for(|| async {
        hub.state
            .require_camera(WIRED)
            .await
            .unwrap()
            .capabilities
            .contains(&watchwall_protocol::CameraCapability::P2P)
    })
    .await;

    let _persistent = hub.state.media.acquire_persistent_ingest(WIRED);
    let primary = hub
        .state
        .media
        .ensure_stream(WIRED, StreamProfile::Rtsp, false);
    let mut rtsp = client(&hub, None).await;
    subscribe(&mut rtsp, WIRED, "rtsp").await;
    assert_eq!(
        reply(&mut rtsp, "sub", "stream_subscribed").await["stream_id"],
        primary.stream_id
    );
    let publish_rtsp = |pts| {
        let frame = keyframe(primary.stream_id, pts);
        hub.state
            .media
            .publish_frame_to_stream(
                primary.stream_id,
                frame.header.codec,
                frame.header.flags,
                pts,
                &frame.payload,
            )
            .unwrap()
            .expect("persistent RTSP route");
        frame
    };
    let initial = publish_rtsp(100);
    assert_eq!(media(&mut rtsp).await, initial);

    let mut aux = client(&hub, None).await;
    events(&mut aux).await;
    subscribe(&mut aux, WIRED, "p2p_hd").await;
    let auxiliary = ipc.started(WIRED, "p2p_hd").await;
    assert_ne!(auxiliary, primary.stream_id);
    assert_eq!(
        reply(&mut aux, "sub", "stream_subscribed").await["stream_id"],
        auxiliary
    );
    let p2p = keyframe(auxiliary, 150);
    // A bridge frame naming an RTSP route must be ignored, even when it is EOS.
    ipc.frame(&MediaFrame::end_of_stream(
        primary.stream_id,
        MediaCodec::H264,
        125,
    ))
    .await;
    ipc.frame(&p2p).await;
    timeout(LIMIT, async {
        loop {
            match aux.next().await.unwrap().unwrap() {
                Message::Binary(bytes) => {
                    assert_eq!(MediaFrame::decode(&bytes).unwrap(), p2p);
                    break;
                }
                message @ Message::Text(_) => {
                    let value = decode_text(message);
                    assert_ne!(value["message"]["type"], "stream_telemetry_updated");
                }
                _ => {}
            }
        }
    })
    .await
    .unwrap();
    let rtsp_frame = publish_rtsp(200);
    assert_eq!(media(&mut rtsp).await, rtsp_frame);
    assert_eq!(
        hub.state.media.telemetry(WIRED).unwrap().stream_id,
        Some(primary.stream_id)
    );

    subscribe(&mut aux, SOLAR, "p2p_hd").await;
    let solar_id = ipc.started(SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut aux, "sub", "stream_subscribed").await["stream_id"],
        solar_id
    );
    send(
        &mut rtsp,
        "bad-rtsp",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "rtsp"}),
    )
    .await;
    assert_eq!(
        reply(&mut rtsp, "bad-rtsp", "error").await["error"]["code"],
        "unsupported_capability"
    );
    let solar_metrics = hub.state.media.telemetry(SOLAR).unwrap();
    assert_eq!(solar_metrics.active_profile, Some(StreamProfile::P2PHd));
    assert_eq!(solar_metrics.stream_id, Some(solar_id));
    assert_eq!(solar_metrics.viewer_count, 1);

    drop((aux, rtsp));
    hub.shutdown().await.unwrap();
}

async fn assert_snapshot(app: &Router, path: &str, expected: &[u8]) {
    let response = request(app, Method::GET, path, None, None).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()[header::CONTENT_TYPE], "image/jpeg");
    assert_eq!(
        to_bytes(response.into_body(), 1024 * 1024).await.unwrap(),
        expected
    );
}

#[tokio::test]
async fn cached_snapshot_etags_match_sqlite_and_http() {
    let dir = TempDir::new().unwrap();
    let database = dir.path().join("snapshot.sqlite");
    let store = HubStore::open(&database).unwrap();
    let state = Arc::new(AppState::new(HubConfig::default(), store.clone()));
    let camera = watchwall_hub::mock::default_mock_cameras().remove(0);
    let id = camera.id.clone();
    state.register_camera(camera).await.unwrap();
    let app = build_router(state);
    let path = format!("/api/v1/cameras/{id}/snapshot");
    let image = synthetic_jpeg("fixture-etag");
    let mut metadata = SnapshotMetadata {
        camera_id: id.clone(),
        captured_at_ms: 100,
        content_type: "image/jpeg".into(),
        byte_len: image.len() as u64,
        width: None,
        height: None,
        etag: None,
    };

    for (input, legacy, expected) in [
        ("\"café\"", false, Some("\"café\"")),
        ("W/\"東京\"", false, Some("W/\"東京\"")),
        ("old-digest", true, Some("\"old-digest\"")),
        ("W/\"invalid tag\"", true, None),
    ] {
        if legacy {
            rusqlite::Connection::open(&database)
                .unwrap()
                .execute(
                    "UPDATE snapshots SET etag = ? WHERE camera_id = ?",
                    [input, &id],
                )
                .unwrap();
        } else {
            metadata.etag = Some(input.into());
            let saved = store
                .put_snapshot(metadata.clone(), image.clone())
                .await
                .unwrap();
            assert_eq!(saved.etag.as_deref(), expected);
        }

        let cached_metadata = store.get_snapshot_metadata(&id).await.unwrap().unwrap();
        let (snapshot, bytes) = store.get_snapshot(&id).await.unwrap().unwrap();
        assert_eq!(cached_metadata.etag.as_deref(), expected);
        assert_eq!(snapshot, cached_metadata);
        assert_eq!(bytes, image);

        let response = request(&app, Method::GET, &path, None, None).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(
            response
                .headers()
                .get(header::ETAG)
                .map(|tag| tag.as_bytes()),
            expected.map(str::as_bytes),
        );
        assert_eq!(to_bytes(response.into_body(), 1024).await.unwrap(), image);
    }
}

#[tokio::test]
async fn bridge_push_event_and_snapshot_refresh_persist_and_broadcast() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;

    let path = format!("/api/v1/cameras/{SOLAR}/snapshot");
    let thumbnail = synthetic_jpeg("synthetic-event-thumbnail");
    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-event", "camera_id": SOLAR, "kind": "person",
                "occurred_at_ms": 100, "acknowledged": false
            },
            "thumbnail_base64": STANDARD.encode(&thumbnail),
            "thumbnail_mime_type": "image/jpeg"
        }),
    )
    .await;
    let snapshot = matching_text(&mut viewer, |v| v["message"]["type"] == "snapshot_updated").await;
    assert_eq!(snapshot["snapshot"]["camera_id"], SOLAR);
    assert_eq!(snapshot["snapshot"]["captured_at_ms"], 100);
    let event = matching_text(&mut viewer, |v| v["message"]["type"] == "event_received").await;
    assert!(event["event"]["thumbnail_url"].is_null());
    assert_eq!(event["event"]["id"], "fixture-event");
    let history = response_json(
        request(&app, Method::GET, "/api/v1/events", None, None).await,
        StatusCode::OK,
    )
    .await;
    assert_eq!(history["events"], json!([event["event"]]));
    assert_snapshot(&app, &path, &thumbnail).await;

    let refreshed = synthetic_jpeg("synthetic-manual-refresh");
    assert_ne!(refreshed, thumbnail);
    let proxy = async {
        let req = ipc.expect("refresh_snapshot").await;
        assert_eq!(req["message"]["camera_id"], SOLAR);
        ipc.send(
            Some(&req),
            json!({
                "type": "snapshot_captured",
                "metadata": {
                    "camera_id": SOLAR, "captured_at_ms": 200,
                    "content_type": "image/jpeg", "byte_len": refreshed.len(),
                    "etag": "0123456789abcdef"
                },
                "image_base64": STANDARD.encode(&refreshed)
            }),
        )
        .await;
    };
    let (response, ()) = tokio::join!(request(&app, Method::POST, &path, None, None), proxy);
    let response = response_json(response, StatusCode::OK).await;
    assert_eq!(response["snapshot"]["etag"], "\"0123456789abcdef\"");
    let announced = matching_text(&mut viewer, |v| {
        v["message"]["type"] == "snapshot_updated"
            && v["message"]["snapshot"]["captured_at_ms"] == 200
    })
    .await;
    assert_eq!(announced["snapshot"], response["snapshot"]);
    let cached = request(&app, Method::GET, &path, None, None).await;
    assert_eq!(cached.status(), StatusCode::OK);
    assert_eq!(cached.headers()[header::CONTENT_TYPE], "image/jpeg");
    assert_eq!(cached.headers()[header::ETAG], "\"0123456789abcdef\"");
    assert_eq!(
        to_bytes(cached.into_body(), 1024 * 1024).await.unwrap(),
        refreshed
    );

    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-stale-thumb", "camera_id": SOLAR, "kind": "person",
                "occurred_at_ms": 150, "acknowledged": false, "thumbnail_url": path
            },
            "thumbnail_base64": STANDARD.encode(&thumbnail),
        }),
    )
    .await;
    let notice = matching_text(&mut viewer, |v| {
        matches!(
            v["message"]["type"].as_str(),
            Some("snapshot_updated" | "event_received")
        )
    })
    .await;
    assert_eq!(notice["type"], "event_received");
    assert!(notice["event"]["thumbnail_url"].is_null());

    ipc.send(
        None,
        json!({
            "type": "snapshot_captured",
            "metadata": {
                "camera_id": SOLAR, "captured_at_ms": 175,
                "content_type": "image/jpeg", "byte_len": thumbnail.len()
            },
            "image_base64": STANDARD.encode(&thumbnail)
        }),
    )
    .await;
    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-no-thumbnail", "camera_id": SOLAR, "kind": "motion",
                "occurred_at_ms": 250, "acknowledged": false
            }
        }),
    )
    .await;
    let notice = matching_text(&mut viewer, |v| {
        matches!(
            v["message"]["type"].as_str(),
            Some("snapshot_updated" | "event_received")
        )
    })
    .await;
    assert_eq!(notice["type"], "event_received");
    assert_eq!(notice["event"]["id"], "fixture-no-thumbnail");
    assert!(notice["event"].get("thumbnail_url").is_none());

    let database = hub.state.config.data_dir.join("bridge-test.sqlite");
    let reopened = HubStore::open(&database).unwrap();
    let (metadata, bytes) = reopened.get_snapshot(SOLAR).await.unwrap().unwrap();
    assert_eq!(metadata.captured_at_ms, 200);
    assert_eq!(metadata.etag.as_deref(), Some("\"0123456789abcdef\""));
    assert_eq!(bytes.as_slice(), refreshed);

    // Older hubs stored the bridge digest verbatim. Keep serving it as a valid header.
    rusqlite::Connection::open(&database)
        .unwrap()
        .execute(
            "UPDATE snapshots SET etag = ? WHERE camera_id = ?",
            ["0123456789abcdef", SOLAR],
        )
        .unwrap();
    let legacy = request(&app, Method::GET, &path, None, None).await;
    assert_eq!(legacy.status(), StatusCode::OK);
    assert_eq!(legacy.headers()[header::ETAG], "\"0123456789abcdef\"");

    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn delayed_rest_snapshot_refresh_preserves_the_newer_push_snapshot() {
    assert_delayed_refresh_preserves_push_snapshot(100).await;
}

#[tokio::test]
async fn delayed_rest_snapshot_refresh_with_completion_timestamp_preserves_push_snapshot() {
    // A missing Last-Modified header can give older image bytes the download completion time.
    assert_delayed_refresh_preserves_push_snapshot(999).await;
}

#[tokio::test]
async fn rest_snapshot_refresh_waits_for_a_push_snapshot_queued_before_its_reply() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;
    let path = format!("/api/v1/cameras/{SOLAR}/snapshot");
    let pushed = synthetic_jpeg("synthetic-queued-push");
    let refreshed = synthetic_jpeg("synthetic-stale-refresh");

    let proxy = async {
        let refresh = ipc.expect("refresh_snapshot").await;
        // Each notice requires SQLite work, leaving the push queued as the reply arrives.
        for _ in 0..32 {
            ipc.send(
                None,
                json!({"type": "camera_state_updated", "camera": descriptor(SOLAR)}),
            )
            .await;
        }
        ipc.send(
            None,
            json!({
                "type": "push_event",
                "event": {
                    "id": "fixture-queued-snapshot", "camera_id": SOLAR, "kind": "person",
                    "occurred_at_ms": 250, "acknowledged": false
                },
                "thumbnail_base64": STANDARD.encode(&pushed),
                "thumbnail_mime_type": "image/jpeg"
            }),
        )
        .await;
        ipc.send(
            Some(&refresh),
            json!({
                "type": "snapshot_captured",
                "metadata": {
                    "camera_id": SOLAR, "captured_at_ms": 999,
                    "content_type": "image/jpeg", "byte_len": refreshed.len()
                },
                "image_base64": STANDARD.encode(&refreshed)
            }),
        )
        .await;
    };
    let (response, ()) = tokio::join!(request(&app, Method::POST, &path, None, None), proxy);
    let response = response_json(response, StatusCode::OK).await;
    assert_eq!(response["snapshot"]["captured_at_ms"], 250);
    assert_snapshot(&app, &path, &pushed).await;

    let snapshot = matching_text(&mut viewer, |v| v["message"]["type"] == "snapshot_updated").await;
    assert_eq!(snapshot["snapshot"], response["snapshot"]);
    matching_text(&mut viewer, |v| v["message"]["type"] == "event_received").await;
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

async fn assert_delayed_refresh_preserves_push_snapshot(refresh_captured_at_ms: u64) {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;
    let path = format!("/api/v1/cameras/{SOLAR}/snapshot");
    let pushed = synthetic_jpeg("synthetic-newer-push");
    let refreshed = synthetic_jpeg("synthetic-older-refresh");

    let proxy = async {
        let refresh = ipc.expect("refresh_snapshot").await;
        ipc.send(
            None,
            json!({
                "type": "push_event",
                "event": {
                    "id": "fixture-newer-snapshot", "camera_id": SOLAR, "kind": "person",
                    "occurred_at_ms": 250, "acknowledged": false
                },
                "thumbnail_base64": STANDARD.encode(&pushed),
                "thumbnail_mime_type": "image/jpeg"
            }),
        )
        .await;
        let snapshot =
            matching_text(&mut viewer, |v| v["message"]["type"] == "snapshot_updated").await;
        assert_eq!(snapshot["snapshot"]["captured_at_ms"], 250);
        matching_text(&mut viewer, |v| v["message"]["type"] == "event_received").await;
        ipc.send(
            Some(&refresh),
            json!({
                "type": "snapshot_captured",
                "metadata": {
                    "camera_id": SOLAR, "captured_at_ms": refresh_captured_at_ms,
                    "content_type": "image/jpeg", "byte_len": refreshed.len()
                },
                "image_base64": STANDARD.encode(&refreshed)
            }),
        )
        .await;
        snapshot["snapshot"].clone()
    };
    let (response, pushed_metadata) =
        tokio::join!(request(&app, Method::POST, &path, None, None), proxy);
    let response = response_json(response, StatusCode::OK).await;
    assert_eq!(response["snapshot"], pushed_metadata);
    assert_snapshot(&app, &path, &pushed).await;
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn late_correlated_snapshot_reply_after_timeout_preserves_push_snapshot() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.bridge.request_timeout = Duration::from_millis(250);
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    events(&mut viewer).await;
    let path = format!("/api/v1/cameras/{SOLAR}/snapshot");

    let (response, refresh) = tokio::join!(
        request(&app, Method::POST, &path, None, None),
        ipc.expect("refresh_snapshot"),
    );
    assert_eq!(
        response_json(response, StatusCode::GATEWAY_TIMEOUT).await["code"],
        "timeout"
    );
    let pushed = synthetic_jpeg("fixture-newer-push");
    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-push-after-timeout", "camera_id": SOLAR, "kind": "person",
                "occurred_at_ms": 250, "acknowledged": false
            },
            "thumbnail_base64": STANDARD.encode(&pushed),
        }),
    )
    .await;
    let snapshot = matching_text(&mut viewer, |v| v["message"]["type"] == "snapshot_updated").await;
    assert_eq!(snapshot["snapshot"]["captured_at_ms"], 250);
    assert_snapshot(&app, &path, &pushed).await;

    let stale = synthetic_jpeg("fixture-stale-download");
    ipc.send(
        Some(&refresh),
        json!({
            "type": "snapshot_captured",
            "metadata": {
                "camera_id": SOLAR, "captured_at_ms": 999,
                "content_type": "image/jpeg", "byte_len": stale.len()
            },
            "image_base64": STANDARD.encode(&stale)
        }),
    )
    .await;
    // The following event proves the manager processed the late reply in wire order.
    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-late-reply-barrier", "camera_id": SOLAR, "kind": "motion",
                "occurred_at_ms": 300, "acknowledged": false
            }
        }),
    )
    .await;
    let notice = matching_text(&mut viewer, |v| {
        v["message"]["type"] == "snapshot_updated"
            || v["message"]["event"]["id"] == "fixture-late-reply-barrier"
    })
    .await;
    assert_eq!(
        notice["type"], "event_received",
        "unexpected snapshot update: {notice}"
    );
    assert_snapshot(&app, &path, &pushed).await;
    drop(viewer);
    hub.shutdown().await.unwrap();
}

async fn authorized_fixture(dir: &TempDir, server: &TcpListener) -> (RunningHub, Router, Ipc) {
    let mut settings = config(dir, &server.local_addr().unwrap());
    settings.auth_token = Some(AUTH.strip_prefix("Bearer ").unwrap().into());
    let (hub, app) = spawn(settings).await;
    let ipc = Ipc::accept(server).await;
    (hub, app, ipc)
}

async fn bridge_error(ipc: &mut Ipc, req: &Value, code: &str) {
    ipc.send(
        Some(req),
        json!({
            "type": "error", "error": {"code": code, "message": "synthetic bridge error"}
        }),
    )
    .await;
}

async fn confirm_ptz(ipc: &mut Ipc, req: &Value, camera: &str) {
    assert_eq!(
        req["message"],
        json!({
            "type": "ptz_command", "camera_id": camera, "command": {"action": "stop"}
        })
    );
    ipc.send(
        Some(req),
        json!({
            "type": "ptz_result", "result": {"camera_id": camera, "accepted": true}
        }),
    )
    .await;
}

#[tokio::test]
async fn websocket_ptz_step_and_stop_reach_the_bridge_in_wire_order() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    ipc.ready(&authenticated(), &[]).await;
    ipc.list(&[descriptor(SOLAR), descriptor(WIRED)]).await;
    wait_for(|| async { hub.state.get_camera(WIRED).await.unwrap().is_some() }).await;
    let mut viewer = client(&hub, None).await;
    let step = json!({"action": "step", "direction": "left"});
    let stop = json!({"action": "stop"});
    for (id, camera, command) in [
        ("step", SOLAR, &step),
        ("stop", SOLAR, &stop),
        ("other-stop", WIRED, &stop),
    ] {
        send(
            &mut viewer,
            id,
            json!({"type": "ptz_command", "camera_id": camera, "command": command}),
        )
        .await;
    }
    let first = ipc.expect("ptz_command").await;
    let second = ipc.expect("ptz_command").await;
    let (step_req, other_req) = if first["message"]["camera_id"] == SOLAR {
        (first, second)
    } else {
        (second, first)
    };
    assert_eq!(step_req["message"]["camera_id"], SOLAR);
    assert_eq!(step_req["message"]["command"], step);
    confirm_ptz(&mut ipc, &other_req, WIRED).await;
    assert_eq!(
        reply(&mut viewer, "other-stop", "ptz_result").await["result"]["camera_id"],
        WIRED
    );
    ipc.quiet(Duration::from_millis(50)).await;
    ipc.send(
        Some(&step_req),
        json!({"type": "ptz_result", "result": {"camera_id": SOLAR, "accepted": true}}),
    )
    .await;
    let stop_req = ipc.expect("ptz_command").await;
    confirm_ptz(&mut ipc, &stop_req, SOLAR).await;
    reply(&mut viewer, "step", "ptz_result").await;
    reply(&mut viewer, "stop", "ptz_result").await;
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn authenticated_rest_and_ws_proxy_ptz_and_recordings() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, WIRED).await;
    let path = format!("/api/v1/cameras/{WIRED}/ptz");
    let ptz = json!({"camera_id": WIRED, "command": {"action": "stop"}});

    for auth in [None, Some("Bearer invalid-fixture-token")] {
        let response = request(&app, Method::POST, &path, Some(ptz.clone()), auth).await;
        assert_eq!(
            response_json(response, StatusCode::UNAUTHORIZED).await["code"],
            "unauthorized"
        );
        let error = connect(hub.addr, auth).await.unwrap_err();
        assert!(
            matches!(*error, Error::Http(ref response) if response.status() == StatusCode::UNAUTHORIZED)
        );
    }

    let (response, ()) = tokio::join!(
        request(&app, Method::POST, &path, Some(ptz.clone()), Some(AUTH)),
        async {
            let req = ipc.expect("ptz_command").await;
            confirm_ptz(&mut ipc, &req, WIRED).await;
        }
    );
    assert_eq!(
        response_json(response, StatusCode::OK).await,
        json!({"camera_id": WIRED, "accepted": true})
    );

    let mut viewer = client(&hub, Some(AUTH)).await;
    send(
        &mut viewer,
        "ptz",
        json!({
            "type": "ptz_command", "camera_id": WIRED, "command": {"action": "stop"}
        }),
    )
    .await;
    let req = ipc.expect("ptz_command").await;
    confirm_ptz(&mut ipc, &req, WIRED).await;
    assert_eq!(
        reply(&mut viewer, "ptz", "ptz_result").await["result"]["accepted"],
        true
    );

    for (bridge, status, public) in [
        (
            "unsupported_operation",
            StatusCode::UNPROCESSABLE_ENTITY,
            "unsupported_capability",
        ),
        ("stream_busy", StatusCode::CONFLICT, "conflict"),
        ("timeout", StatusCode::GATEWAY_TIMEOUT, "timeout"),
        (
            "not_authenticated",
            StatusCode::SERVICE_UNAVAILABLE,
            "bridge_unavailable",
        ),
    ] {
        let (response, ()) = tokio::join!(
            request(&app, Method::POST, &path, Some(ptz.clone()), Some(AUTH)),
            async {
                let req = ipc.expect("ptz_command").await;
                bridge_error(&mut ipc, &req, bridge).await;
            }
        );
        assert_eq!(response_json(response, status).await["code"], public);
    }

    let recordings = format!("/api/v1/cameras/{WIRED}/recordings?from_ms=101&to_ms=402&limit=3");
    let fixture = json!({
        "recording_id": "fixture-recording", "camera_id": WIRED,
        "start_time_ms": 150, "end_time_ms": 250, "duration_ms": 100
    });
    let (response, ()) = tokio::join!(
        request(&app, Method::GET, &recordings, None, Some(AUTH)),
        async {
            let req = ipc.expect("list_sd_recordings").await;
            assert_eq!(
                req["message"]["request"],
                json!({
                    "camera_id": WIRED, "from_ms": 101, "to_ms": 402, "limit": 3
                })
            );
            ipc.send(
                Some(&req),
                json!({
                    "type": "sd_recording_list",
                    "response": {"camera_id": WIRED, "recordings": [fixture]}
                }),
            )
            .await;
        }
    );
    assert_eq!(
        response_json(response, StatusCode::OK).await["recordings"],
        json!([fixture])
    );

    drop(viewer);
    hub.shutdown().await.unwrap();
}

async fn auth_status(app: &Router, auth: Option<&str>) -> Value {
    response_json(
        request(app, Method::GET, "/api/v1/auth/status", None, auth).await,
        StatusCode::OK,
    )
    .await
}

async fn auth_notice(viewer: &mut Client, auth: &Value) {
    let body = matching_text(viewer, |v| {
        v["request_id"].is_null()
            && v["message"]["type"] == "auth_state_changed"
            && v["message"]["auth"] == *auth
    })
    .await;
    assert_eq!(body["bridge_connected"], true);
}

#[tokio::test]
async fn captcha_and_two_factor_flow_broadcasts_and_resyncs_inventory() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    let mut observer = client(&hub, Some(AUTH)).await;
    events(&mut observer).await;
    let captcha = json!({
        "state": "captcha_required",
        "challenge": {"challenge_id": "fixture-captcha", "image_base64": "AAEC", "mime_type": "image/png"}
    });
    let two_factor = json!({
        "state": "two_factor_required",
        "challenge": {"challenge_id": "fixture-2fa", "method": "email", "destination_hint": "f***@example.test"}
    });
    ipc.ready(&captcha, &[]).await;
    ipc.list(&[]).await;
    auth_notice(&mut observer, &captcha).await;
    let status = auth_status(&app, Some(AUTH)).await;
    assert_eq!(status["auth"], captcha);
    assert_eq!(status["bridge_connected"], true);

    let path = "/api/v1/auth/challenge";
    let answer =
        json!({"kind": "captcha", "challenge_id": "fixture-captcha", "answer": "fixture-answer"});
    let (response, ()) = tokio::join!(
        request(&app, Method::POST, path, Some(answer.clone()), Some(AUTH)),
        async {
            let req = ipc.expect("submit_auth_challenge").await;
            assert_eq!(req["message"]["submission"], answer);
            ipc.send(Some(&req), auth_message(&two_factor)).await;
        }
    );
    let response = response_json(response, StatusCode::OK).await;
    assert_eq!(response["accepted"], true);
    assert_eq!(response["auth"], two_factor);
    auth_notice(&mut observer, &two_factor).await;
    assert_eq!(auth_status(&app, Some(AUTH)).await["auth"], two_factor);

    let mut code = json!({"kind": "two_factor", "challenge_id": "fixture-2fa", "code": "000000"});
    let (rejected, ()) = tokio::join!(
        request(&app, Method::POST, path, Some(code.clone()), Some(AUTH)),
        async {
            let req = ipc.expect("submit_auth_challenge").await;
            assert_eq!(req["message"]["submission"], code);
            bridge_error(&mut ipc, &req, "challenge_required").await;
        }
    );
    assert_eq!(
        response_json(rejected, StatusCode::CONFLICT).await["code"],
        "conflict"
    );
    send(
        &mut viewer,
        "reject",
        json!({"type": "submit_auth_challenge", "submission": code}),
    )
    .await;
    let req = ipc.expect("submit_auth_challenge").await;
    assert_eq!(req["message"]["submission"], code);
    bridge_error(&mut ipc, &req, "challenge_required").await;
    assert_eq!(
        reply(&mut viewer, "reject", "error").await["error"]["code"],
        "conflict"
    );
    assert_eq!(auth_status(&app, Some(AUTH)).await["auth"], two_factor);

    code["code"] = json!("111111");
    send(
        &mut viewer,
        "accept",
        json!({"type": "submit_auth_challenge", "submission": code}),
    )
    .await;
    let req = ipc.expect("submit_auth_challenge").await;
    assert_eq!(req["message"]["submission"], code);
    ipc.send(Some(&req), auth_message(&authenticated())).await;
    assert_eq!(
        reply(&mut viewer, "accept", "auth_state_changed").await["auth"],
        authenticated()
    );
    auth_notice(&mut observer, &authenticated()).await;
    ipc.list(&[descriptor(SOLAR)]).await;
    let camera = matching_text(&mut observer, |v| v["message"]["type"] == "camera_updated").await;
    assert_eq!(camera["camera"]["id"], SOLAR);
    assert_eq!(auth_status(&app, Some(AUTH)).await["auth"], authenticated());

    drop((viewer, observer));
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn shared_auth_status_follows_wire_order_across_rest_ws_and_unsolicited_updates() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut observer = client(&hub, Some(AUTH)).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    events(&mut observer).await;
    let challenge =
        json!({"kind": "captcha", "challenge_id": "fixture", "answer": "fixture-answer"});
    let earlier = json!({"state": "connecting"});
    let latest = json!({"state": "unconfigured"});
    let (response, ()) = tokio::join!(
        request(
            &app,
            Method::POST,
            "/api/v1/auth/challenge",
            Some(challenge.clone()),
            Some(AUTH)
        ),
        async {
            let req = ipc.expect("submit_auth_challenge").await;
            ipc.send(Some(&req), auth_message(&earlier)).await;
        }
    );
    assert_eq!(
        response_json(response, StatusCode::OK).await["auth"],
        earlier
    );
    ipc.send(None, auth_message(&latest)).await;
    auth_notice(&mut observer, &latest).await;
    assert_eq!(auth_status(&app, Some(AUTH)).await["auth"], latest);

    send(
        &mut viewer,
        "ordered-auth",
        json!({"type": "submit_auth_challenge", "submission": challenge}),
    )
    .await;
    let req = ipc.expect("submit_auth_challenge").await;
    ipc.send(None, auth_message(&latest)).await;
    ipc.send(Some(&req), auth_message(&earlier)).await;
    let mut barrier = descriptor(SOLAR);
    barrier["name"] = json!("Fixture wire order barrier");
    ipc.send(
        None,
        json!({"type": "camera_state_updated", "camera": barrier}),
    )
    .await;
    assert_eq!(
        reply(&mut viewer, "ordered-auth", "auth_state_changed").await["auth"],
        earlier
    );
    matching_text(&mut observer, |v| {
        v["message"]["camera"]["name"] == barrier["name"]
    })
    .await;
    assert_eq!(auth_status(&app, Some(AUTH)).await["auth"], earlier);
    drop((observer, viewer));
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn stale_auth_challenge_reply_preserves_newer_rest_and_websocket_status() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    events(&mut viewer).await;
    let challenge =
        json!({"kind": "captcha", "challenge_id": "fixture", "answer": "fixture-answer"});
    let stale = json!({"state": "connecting"});
    let latest = json!({"state": "unconfigured"});
    let rest = request(
        &app,
        Method::POST,
        "/api/v1/auth/challenge",
        Some(challenge.clone()),
        Some(AUTH),
    );
    tokio::pin!(rest);
    let req = tokio::select! {
        req = ipc.expect("submit_auth_challenge") => req,
        _ = &mut rest => panic!("auth challenge finished before its sidecar reply"),
    };
    ipc.send(Some(&req), auth_message(&stale)).await;
    ipc.send(None, auth_message(&latest)).await;
    // Leave the REST future unpolled until the later wire update is applied.
    auth_notice(&mut viewer, &latest).await;
    assert_eq!(
        response_json(rest.await, StatusCode::OK).await["auth"],
        latest
    );

    let newest = json!({
        "state": "two_factor_required",
        "challenge": {"challenge_id": "fixture-next", "method": "email"}
    });
    send(
        &mut viewer,
        "challenge",
        json!({"type": "submit_auth_challenge", "submission": challenge}),
    )
    .await;
    let req = ipc.expect("submit_auth_challenge").await;
    ipc.send(Some(&req), auth_message(&stale)).await;
    ipc.send(None, auth_message(&newest)).await;
    let mut newest_notice = None;
    let mut challenge_reply_seen = false;
    timeout(LIMIT, async {
        while newest_notice.is_none() || !challenge_reply_seen {
            let envelope = decode_text(next_message(&mut viewer).await);
            let body = &envelope["message"];
            if let Some(newest) = &newest_notice {
                assert_eq!(body, newest, "WebSocket authentication rolled back");
            }
            if envelope["request_id"] == "challenge" {
                assert_eq!(body["type"], "auth_state_changed");
                assert_eq!(body["bridge_connected"], true);
                challenge_reply_seen = true;
            } else if body["auth"] == newest {
                newest_notice = Some(body.clone());
            }
        }
    })
    .await
    .unwrap();
    let mut notice = newest_notice.unwrap();
    notice.as_object_mut().unwrap().remove("type");
    assert_eq!(notice, auth_status(&app, Some(AUTH)).await);
    drop(viewer);
    hub.shutdown().await.unwrap();
}

fn playback_request() -> Value {
    json!({"camera_id": SOLAR, "recording_id": "fixture-recording", "start_offset_ms": 50})
}

fn playback_stop(session: &Value) -> Value {
    json!({"camera_id": SOLAR, "session_id": session["session_id"]})
}

async fn start_playback(ipc: &mut Ipc, session_id: &str) -> Value {
    let req = ipc.expect("start_sd_playback").await;
    assert_eq!(req["message"]["request"], playback_request());
    let session = playback_session(&req, session_id);
    ipc.send(
        Some(&req),
        json!({"type": "sd_playback_started", "session": session}),
    )
    .await;
    session
}

fn playback_session(req: &Value, session_id: &str) -> Value {
    let id = stream_id(&req["message"]);
    json!({
        "camera_id": SOLAR, "recording_id": "fixture-recording",
        "session_id": session_id, "stream_id": id, "started_at_ms": 300
    })
}

fn stopped_message(session: &Value) -> Value {
    json!({
        "type": "sd_playback_stopped", "camera_id": SOLAR,
        "session_id": session["session_id"], "stream_id": session["stream_id"]
    })
}

async fn stop_playback(ipc: &mut Ipc, session: &Value) {
    let req = ipc.expect("stop_sd_playback").await;
    assert_eq!(
        req["message"],
        json!({
            "type": "stop_sd_playback", "camera_id": SOLAR,
            "session_id": session["session_id"], "stream_id": session["stream_id"]
        })
    );
    ipc.send(Some(&req), stopped_message(session)).await;
}

async fn begin_ws_playback(viewer: &mut Client, ipc: &mut Ipc, session_id: &str) -> Value {
    send(
        viewer,
        "play",
        json!({"type": "start_sd_playback", "request": playback_request()}),
    )
    .await;
    start_playback(ipc, session_id).await
}

#[tokio::test]
async fn websocket_serializes_ptz_and_playback_start_for_the_same_camera() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, None).await;
    send(
        &mut viewer,
        "ptz",
        json!({"type": "ptz_command", "camera_id": SOLAR, "command": {"action": "stop"}}),
    )
    .await;
    send(
        &mut viewer,
        "play",
        json!({"type": "start_sd_playback", "request": playback_request()}),
    )
    .await;
    let ptz = ipc.expect("ptz_command").await;
    ipc.quiet(Duration::from_millis(50)).await;
    confirm_ptz(&mut ipc, &ptz, SOLAR).await;
    let session = start_playback(&mut ipc, "fixture-after-ptz").await;
    reply(&mut viewer, "ptz", "ptz_result").await;
    assert_eq!(
        reply(&mut viewer, "play", "sd_playback_started").await["session"],
        session
    );
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn playback_subscription_changes_leave_a_pending_live_wake_running() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let path = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let (response, session) = tokio::join!(
        request(&app, Method::POST, &path, Some(playback_request()), None),
        start_playback(&mut ipc, "fixture-playback-during-wake"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);
    let mut viewer = client(&hub, None).await;
    send(
        &mut viewer,
        "live",
        json!({"type": "subscribe_stream", "camera_id": SOLAR, "profile": "p2p_hd"}),
    )
    .await;
    let wake = ipc.expect("start_p2p_stream").await;
    let live_id = stream_id(&wake["message"]);
    let playback_id = stream_id(&session);
    subscribe(&mut viewer, SOLAR, "sd_playback").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        playback_id
    );
    assert_eq!(hub.state.media.viewer_count_for_stream(live_id), Some(1));
    unsubscribe(&mut viewer, playback_id).await;
    assert_eq!(hub.state.media.viewer_count_for_stream(live_id), Some(1));

    ipc.confirm_start(&wake, SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "live", "stream_subscribed").await["stream_id"],
        live_id
    );
    stop_playback(&mut ipc, &session).await;
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn short_sd_clips_send_started_frames_eos_and_stopped_without_retaining_a_session() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;

    for ends_before_reply in [false, true] {
        send(
            &mut viewer,
            "short",
            json!({"type": "start_sd_playback", "request": playback_request()}),
        )
        .await;
        let req = ipc.expect("start_sd_playback").await;
        let session = playback_session(&req, "fixture-short");
        let started = json!({"type": "sd_playback_started", "session": session});
        let id = stream_id(&session);
        let frame = keyframe(id, 100);
        let eos = MediaFrame::end_of_stream(id, MediaCodec::H264, 101);
        if !ends_before_reply {
            ipc.send(Some(&req), started.clone()).await;
        }
        ipc.frame(&frame).await;
        if !ends_before_reply {
            ipc.frame(&eos).await;
        }
        ipc.send(None, stopped_message(&session)).await;
        if ends_before_reply {
            wait_for(|| async { hub.state.media.viewer_count_for_stream(id).is_none() }).await;
            ipc.send(Some(&req), started.clone()).await;
        }

        let ack = decode_text(next_message(&mut viewer).await);
        assert_eq!(ack["request_id"], "short");
        assert_eq!(ack["message"], started);
        assert_eq!(decode_media(next_message(&mut viewer).await), frame);
        assert_eq!(decode_media(next_message(&mut viewer).await), eos);
        let stopped = decode_text(next_message(&mut viewer).await);
        assert!(stopped["request_id"].is_null());
        assert_eq!(stopped["message"], stopped_message(&session));

        send(
            &mut viewer,
            "stop-short",
            json!({"type": "stop_sd_playback", "request": playback_stop(&session)}),
        )
        .await;
        assert_eq!(
            reply(&mut viewer, "stop-short", "error").await["error"]["code"],
            "not_found"
        );
        assert_eq!(hub.state.media.viewer_count_for_stream(id), None);
    }
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn explicit_websocket_playback_stop_drains_trailing_media_before_its_reply() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    let session_id = "fixture-drain";
    send(
        &mut viewer,
        "play",
        json!({"type": "start_sd_playback", "request": playback_request()}),
    )
    .await;
    send(
        &mut viewer,
        "stop",
        json!({"type": "stop_sd_playback", "request": {"camera_id": SOLAR, "session_id": session_id}}),
    )
    .await;
    let session = start_playback(&mut ipc, session_id).await;
    assert_eq!(
        reply(&mut viewer, "play", "sd_playback_started").await["session"],
        session
    );

    let stop = ipc.expect("stop_sd_playback").await;
    assert_eq!(stop["message"]["stream_id"], session["stream_id"]);
    let id = stream_id(&session);
    let frame = keyframe(id, 100);
    let eos = MediaFrame::end_of_stream(id, MediaCodec::H264, 101);
    ipc.frame(&frame).await;
    ipc.frame(&eos).await;
    ipc.send(Some(&stop), stopped_message(&session)).await;
    assert_eq!(decode_media(next_message(&mut viewer).await), frame);
    assert_eq!(decode_media(next_message(&mut viewer).await), eos);
    let ack = decode_text(next_message(&mut viewer).await);
    assert_eq!(ack["request_id"], "stop");
    assert_eq!(ack["message"], stopped_message(&session));
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn sd_playback_and_live_media_share_a_socket_with_ordered_control_and_cleanup() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    // Deliberately omit subscribe_events: playback completion belongs to its owner.
    let mut viewer = client(&hub, Some(AUTH)).await;
    subscribe(&mut viewer, SOLAR, "p2p_hd").await;
    let live = ipc.started(SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        live
    );
    let initial_live_frame = keyframe(live, 100);
    ipc.frame(&initial_live_frame).await;
    assert_eq!(media(&mut viewer).await, initial_live_frame);

    let session = begin_ws_playback(&mut viewer, &mut ipc, "fixture-explicit-stop").await;
    let playback = stream_id(&session);
    assert_ne!(playback, live);
    let parameters = h264(
        playback,
        FrameFlags::DISCONTINUITY | FrameFlags::PARAM_SET,
        10,
        synthetic_h264_param_set(),
    );
    let recording = keyframe(playback, 20);
    // Write playback media before reading the acknowledgment. Inspect the raw message
    // order so a helper cannot silently skip media that arrived before the reply.
    ipc.frame(&parameters).await;
    ipc.frame(&recording).await;
    let first = timeout(LIMIT, viewer.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    let ack = decode_text(first);
    assert_eq!(ack["request_id"], "play");
    assert_eq!(
        ack["message"],
        json!({"type": "sd_playback_started", "session": session})
    );
    assert_eq!(media(&mut viewer).await, parameters);
    assert_eq!(media(&mut viewer).await, recording);
    let next_live_frame = keyframe(live, 110);
    ipc.frame(&next_live_frame).await;
    assert_eq!(media(&mut viewer).await, next_live_frame);

    send(
        &mut viewer,
        "stop",
        json!({
            "type": "stop_sd_playback", "request": playback_stop(&session)
        }),
    )
    .await;
    stop_playback(&mut ipc, &session).await;
    assert_eq!(
        reply(&mut viewer, "stop", "sd_playback_stopped").await,
        stopped_message(&session)
    );

    let automatic = begin_ws_playback(&mut viewer, &mut ipc, "fixture-end-of-stream").await;
    assert_eq!(
        reply(&mut viewer, "play", "sd_playback_started").await["session"],
        automatic
    );
    let automatic_id = stream_id(&automatic);
    let eos = MediaFrame::end_of_stream(automatic_id, MediaCodec::H264, 30);
    ipc.frame(&eos).await;
    ipc.send(None, stopped_message(&automatic)).await;
    assert_eq!(media(&mut viewer).await, eos);
    let stopped = matching_text(&mut viewer, |v| {
        v["request_id"].is_null() && v["message"]["type"] == "sd_playback_stopped"
    })
    .await;
    assert_eq!(stopped, stopped_message(&automatic));

    let orphan = begin_ws_playback(&mut viewer, &mut ipc, "fixture-orphan").await;
    assert_eq!(
        reply(&mut viewer, "play", "sd_playback_started").await["session"],
        orphan
    );
    let orphan_frame = keyframe(stream_id(&orphan), 40);
    ipc.frame(&orphan_frame).await;
    assert_eq!(media(&mut viewer).await, orphan_frame);
    drop(viewer);
    stop_playback(&mut ipc, &orphan).await;

    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn sd_playback_can_be_started_and_stopped_over_authenticated_rest() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let start = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let stop = format!("/api/v1/cameras/{SOLAR}/playback/stop");
    let (response, session) = tokio::join!(
        request(
            &app,
            Method::POST,
            &start,
            Some(playback_request()),
            Some(AUTH)
        ),
        start_playback(&mut ipc, "fixture-rest-session"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);
    let (failed, ()) = tokio::join!(
        request(
            &app,
            Method::POST,
            &stop,
            Some(playback_stop(&session)),
            Some(AUTH)
        ),
        async {
            let req = ipc.expect("stop_sd_playback").await;
            bridge_error(&mut ipc, &req, "timeout").await;
        },
    );
    assert_eq!(
        response_json(failed, StatusCode::GATEWAY_TIMEOUT).await["code"],
        "timeout"
    );
    assert_eq!(
        hub.state.media.viewer_count_for_stream(stream_id(&session)),
        Some(0)
    );
    let (response, ()) = tokio::join!(
        request(
            &app,
            Method::POST,
            &stop,
            Some(playback_stop(&session)),
            Some(AUTH)
        ),
        stop_playback(&mut ipc, &session),
    );
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    assert!(to_bytes(response.into_body(), 1024)
        .await
        .unwrap()
        .is_empty());

    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn failed_websocket_playback_stop_is_retryable_until_an_unsolicited_stop() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, _, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    let session = begin_ws_playback(&mut viewer, &mut ipc, "fixture-stop-retry").await;
    let id = stream_id(&session);
    assert_eq!(
        reply(&mut viewer, "play", "sd_playback_started").await["session"],
        session
    );
    let stop = json!({"type": "stop_sd_playback", "request": playback_stop(&session)});

    send(&mut viewer, "first-stop", stop.clone()).await;
    let first = ipc.expect("stop_sd_playback").await;
    let trailing = keyframe(id, 123);
    ipc.frame(&trailing).await;
    bridge_error(&mut ipc, &first, "timeout").await;
    assert_eq!(
        reply(&mut viewer, "first-stop", "error").await["error"]["code"],
        "timeout"
    );
    assert_eq!(media(&mut viewer).await, trailing);
    assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(1));

    send(&mut viewer, "second-stop", stop.clone()).await;
    let second = ipc.expect("stop_sd_playback").await;
    let eos = MediaFrame::end_of_stream(id, MediaCodec::H264, 124);
    ipc.frame(&eos).await;
    ipc.send(None, stopped_message(&session)).await;
    let mut barrier = descriptor(SOLAR);
    barrier["name"] = json!("Fixture stop processed");
    ipc.send(
        None,
        json!({"type": "camera_state_updated", "camera": barrier}),
    )
    .await;
    wait_for(|| async {
        hub.state.get_camera(SOLAR).await.unwrap().unwrap().name == "Fixture stop processed"
    })
    .await;
    bridge_error(&mut ipc, &second, "timeout").await;
    assert_eq!(decode_media(next_message(&mut viewer).await), eos);
    assert_eq!(
        reply(&mut viewer, "second-stop", "sd_playback_stopped").await,
        stopped_message(&session)
    );

    send(&mut viewer, "third-stop", stop).await;
    assert_eq!(
        reply(&mut viewer, "third-stop", "error").await["error"]["code"],
        "not_found"
    );
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn failed_explicit_stop_retries_after_the_last_playback_viewer_leaves() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    let session = begin_ws_playback(&mut viewer, &mut ipc, "fixture-stop-viewer-left").await;
    reply(&mut viewer, "play", "sd_playback_started").await;
    let id = stream_id(&session);
    let stop = format!("/api/v1/cameras/{SOLAR}/playback/stop");
    let body = playback_stop(&session);
    let (failure, ()) = tokio::join!(
        request(&app, Method::POST, &stop, Some(body.clone()), Some(AUTH)),
        async {
            let explicit = ipc.expect("stop_sd_playback").await;
            assert_eq!(explicit["message"]["stream_id"], id);
            unsubscribe(&mut viewer, id).await;
            assert_eq!(hub.state.media.viewer_count_for_stream(id), Some(0));
            // Let the supervisor handle the detach while the explicit stop is pending.
            ipc.quiet(Duration::from_millis(50)).await;
            bridge_error(&mut ipc, &explicit, "timeout").await;
        },
    );
    assert_eq!(
        response_json(failure, StatusCode::GATEWAY_TIMEOUT).await["code"],
        "timeout"
    );
    stop_playback(&mut ipc, &session).await;
    wait_for(|| async { hub.state.media.viewer_count_for_stream(id).is_none() }).await;
    let again = request(&app, Method::POST, &stop, Some(body), Some(AUTH)).await;
    assert_eq!(again.status(), StatusCode::NOT_FOUND);
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn timed_out_explicit_playback_stop_retires_the_session_after_binary_eos() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.bridge.request_timeout = Duration::from_secs(1);
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut observer = client(&hub, None).await;
    events(&mut observer).await;
    let start = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let stop = format!("/api/v1/cameras/{SOLAR}/playback/stop");
    let (response, session) = tokio::join!(
        request(&app, Method::POST, &start, Some(playback_request()), None),
        start_playback(&mut ipc, "fixture-stop-after-eos"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);
    let id = stream_id(&session);
    let body = playback_stop(&session);

    let (failure, ()) = tokio::join!(
        request(&app, Method::POST, &stop, Some(body.clone()), None),
        async {
            let pending = ipc.expect("stop_sd_playback").await;
            assert_eq!(pending["message"]["stream_id"], id);
            ipc.frame(&MediaFrame::end_of_stream(id, MediaCodec::H264, 124))
                .await;
            wait_for(|| async { hub.state.media.viewer_count_for_stream(id).is_none() }).await;
            // Leave the stop unanswered and send no unsolicited stop message.
        },
    );
    assert_eq!(
        response_json(failure, StatusCode::GATEWAY_TIMEOUT).await["code"],
        "timeout"
    );
    let retired = request(&app, Method::POST, &stop, Some(body), None).await;
    assert_eq!(
        response_json(retired, StatusCode::NOT_FOUND).await["code"],
        "not_found"
    );
    let notice = matching_text(&mut observer, |v| {
        v["request_id"].is_null() && v["message"]["type"] == "sd_playback_stopped"
    })
    .await;
    assert_eq!(notice, stopped_message(&session));
    drop(observer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn failed_automatic_playback_stop_closes_ipc_and_retires_the_session() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut viewer = client(&hub, Some(AUTH)).await;
    let session = begin_ws_playback(&mut viewer, &mut ipc, "fixture-orphan-recovery").await;
    reply(&mut viewer, "play", "sd_playback_started").await;
    drop(viewer);

    let stop = ipc.expect("stop_sd_playback").await;
    assert_eq!(stop["message"]["stream_id"], session["stream_id"]);
    bridge_error(&mut ipc, &stop, "timeout").await;
    assert!(matches!(
        timeout(LIMIT, ipc.0.next()).await.unwrap(),
        None | Some(Err(_))
    ));
    assert_eq!(
        hub.state.media.viewer_count_for_stream(stream_id(&session)),
        None
    );

    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let path = format!("/api/v1/cameras/{SOLAR}/playback/stop");
    let response = request(
        &app,
        Method::POST,
        &path,
        Some(playback_stop(&session)),
        Some(AUTH),
    )
    .await;
    assert_eq!(response.status(), StatusCode::NOT_FOUND);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn rest_playback_stop_drains_websocket_frames_before_a_single_terminal_notice() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let start = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let stop = format!("/api/v1/cameras/{SOLAR}/playback/stop");
    let (response, session) = tokio::join!(
        request(
            &app,
            Method::POST,
            &start,
            Some(playback_request()),
            Some(AUTH)
        ),
        start_playback(&mut ipc, "fixture-rest-trailing"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);
    let id = stream_id(&session);
    let mut viewer = client(&hub, Some(AUTH)).await;
    events(&mut viewer).await;
    subscribe(&mut viewer, SOLAR, "sd_playback").await;
    assert_eq!(
        reply(&mut viewer, "sub", "stream_subscribed").await["stream_id"],
        id
    );
    let frames = [
        keyframe(id, 100),
        h264(id, FrameFlags::NONE, 110, synthetic_h264_delta(110, 64)),
        MediaFrame::end_of_stream(id, MediaCodec::H264, 120),
    ];
    let (response, ()) = tokio::join!(
        request(
            &app,
            Method::POST,
            &stop,
            Some(playback_stop(&session)),
            Some(AUTH)
        ),
        async {
            let req = ipc.expect("stop_sd_playback").await;
            for frame in &frames {
                ipc.frame(frame).await;
            }
            ipc.send(Some(&req), stopped_message(&session)).await;
        },
    );
    assert_eq!(response.status(), StatusCode::NO_CONTENT);
    for expected in frames {
        let next = timeout(LIMIT, viewer.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        let Message::Binary(bytes) = next else {
            panic!("playback ended before its last media frame")
        };
        assert_eq!(MediaFrame::decode(&bytes).unwrap(), expected);
    }
    let terminal = decode_text(
        timeout(LIMIT, viewer.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap(),
    );
    assert!(terminal["request_id"].is_null());
    assert_eq!(terminal["message"], stopped_message(&session));
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn event_only_socket_receives_one_correlated_playback_stop() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app, mut ipc) = authorized_fixture(&dir, &server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let path = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let (response, session) = tokio::join!(
        request(
            &app,
            Method::POST,
            &path,
            Some(playback_request()),
            Some(AUTH)
        ),
        start_playback(&mut ipc, "fixture-event-only"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);
    let mut viewer = client(&hub, Some(AUTH)).await;
    events(&mut viewer).await;
    send(
        &mut viewer,
        "stop",
        json!({"type": "stop_sd_playback", "request": playback_stop(&session)}),
    )
    .await;
    let stop = ipc.expect("stop_sd_playback").await;
    ipc.send(None, stopped_message(&session)).await;
    // This event follows the stop notice on the bus, before the correlated reply.
    ipc.send(
        None,
        json!({
            "type": "push_event",
            "event": {
                "id": "fixture-after-stop", "camera_id": SOLAR, "kind": "motion",
                "occurred_at_ms": 350, "acknowledged": false
            }
        }),
    )
    .await;
    let next = decode_text(next_message(&mut viewer).await);
    assert_eq!(next["message"]["type"], "event_received", "{next}");
    assert_eq!(next["message"]["event"]["id"], "fixture-after-stop");
    ipc.send(Some(&stop), stopped_message(&session)).await;
    let terminal = decode_text(next_message(&mut viewer).await);
    assert_eq!(terminal["request_id"], "stop");
    assert_eq!(terminal["message"], stopped_message(&session));
    assert!(timeout(Duration::from_millis(50), viewer.next())
        .await
        .is_err());
    drop(viewer);
    hub.shutdown().await.unwrap();
}

async fn disconnected(viewer: &mut Client, app: &Router) {
    let notice = matching_text(viewer, |v| {
        v["message"]["type"] == "auth_state_changed" && v["message"]["bridge_connected"] == false
    })
    .await;
    assert_eq!(notice["auth"]["state"], "connecting");
    assert_eq!(auth_status(app, None).await["bridge_connected"], false);
}

#[tokio::test]
async fn event_only_socket_receives_error_and_playback_stop_on_bridge_disconnect() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.bridge.heartbeat_interval = Duration::from_secs(1);
    settings.bridge.heartbeat_timeout = Duration::from_secs(2);
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let path = format!("/api/v1/cameras/{SOLAR}/playback/start");
    let (response, session) = tokio::join!(
        request(&app, Method::POST, &path, Some(playback_request()), None),
        start_playback(&mut ipc, "fixture-stop-disconnect"),
    );
    assert_eq!(response_json(response, StatusCode::OK).await, session);

    let mut observer = client(&hub, None).await;
    events(&mut observer).await;
    let heartbeat = ipc.expect("ping").await;
    send(
        &mut observer,
        "stop",
        json!({"type": "stop_sd_playback", "request": playback_stop(&session)}),
    )
    .await;
    let stop = ipc.expect("stop_sd_playback").await;
    assert_eq!(stop["message"]["stream_id"], session["stream_id"]);
    // A failed heartbeat retires playback before the pending stop can finish.
    bridge_error(&mut ipc, &heartbeat, "bridge_unavailable").await;

    let error = matching_text(&mut observer, |v| {
        v["request_id"] == "stop" || v["message"]["type"] == "sd_playback_stopped"
    })
    .await;
    assert_eq!(error["type"], "error", "{error}");
    assert_eq!(error["error"]["code"], "bridge_unavailable");
    let notice = matching_text(&mut observer, |v| {
        v["request_id"].is_null() && v["message"]["type"] == "sd_playback_stopped"
    })
    .await;
    assert_eq!(notice, stopped_message(&session));
    wait_for(|| async { auth_status(&app, None).await["bridge_connected"] == false }).await;
    drop(observer);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn unexpected_ipc_disconnect_ends_media_fails_pending_rpc_and_resyncs() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let (hub, app) = spawn(config(&dir, &server.local_addr().unwrap())).await;
    let mut ipc = Ipc::accept(&server).await;
    online(&hub, &mut ipc, SOLAR).await;
    let mut stream = client(&hub, None).await;
    let mut observer = client(&hub, None).await;
    events(&mut observer).await;
    subscribe(&mut stream, SOLAR, "p2p_hd").await;
    let id = ipc.started(SOLAR, "p2p_hd").await;
    assert_eq!(
        reply(&mut stream, "sub", "stream_subscribed").await["stream_id"],
        id
    );
    let frame = keyframe(id, 100);
    ipc.frame(&frame).await;
    assert_eq!(media(&mut stream).await, frame);
    assert_eq!(auth_status(&app, None).await["bridge_connected"], true);

    let path = format!("/api/v1/cameras/{SOLAR}/ptz");
    let (pending, dropped_at) = tokio::join!(
        request(
            &app,
            Method::POST,
            &path,
            Some(json!({"camera_id": SOLAR, "command": {"action": "stop"}})),
            None
        ),
        async {
            ipc.expect("ptz_command").await;
            let dropped_at = Instant::now();
            drop(ipc);
            dropped_at
        },
    );
    assert_eq!(
        response_json(pending, StatusCode::SERVICE_UNAVAILABLE).await["code"],
        "bridge_unavailable"
    );
    let eos = media(&mut stream).await;
    assert_eq!(eos.header.stream_id, id);
    assert_eq!(
        eos.header.flags,
        FrameFlags::DISCONTINUITY | FrameFlags::END_OF_STREAM
    );
    assert!(eos.payload.is_empty());
    disconnected(&mut observer, &app).await;

    let mut restarted = Ipc::accept(&server).await;
    assert!(dropped_at.elapsed() >= RECONNECT);
    let mut updated = descriptor(SOLAR);
    updated["name"] = json!("Fixture camera after reconnect");
    restarted.ready(&authenticated(), &[]).await;
    restarted.list(&[updated.clone()]).await;
    auth_notice(&mut observer, &authenticated()).await;
    let camera = matching_text(&mut observer, |v| {
        v["message"]["type"] == "camera_updated"
            && v["message"]["camera"]["name"] == updated["name"]
    })
    .await;
    assert_eq!(camera["camera"]["id"], SOLAR);
    assert_eq!(camera_list(&app).await[0]["name"], updated["name"]);
    assert_eq!(auth_status(&app, None).await["bridge_connected"], true);

    drop((stream, observer));
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn unanswered_ipc_heartbeat_closes_connection_and_resyncs() {
    let dir = TempDir::new().unwrap();
    let server = listener().await;
    let mut settings = config(&dir, &server.local_addr().unwrap());
    settings.bridge.heartbeat_interval = Duration::from_millis(250);
    settings.bridge.heartbeat_timeout = Duration::from_millis(200);
    let (hub, app) = spawn(settings).await;
    let mut ipc = Ipc::accept(&server).await;
    let mut observer = client(&hub, None).await;
    events(&mut observer).await;
    online(&hub, &mut ipc, SOLAR).await;
    let ping = ipc.expect("ping").await;
    ipc.send(
        Some(&ping),
        json!({
            "type": "pong", "timestamp_ms": ping["message"]["timestamp_ms"], "bridge_time_ms": 200
        }),
    )
    .await;
    ipc.expect("ping").await;
    disconnected(&mut observer, &app).await;
    let closed = timeout(LIMIT, ipc.0.next()).await.unwrap();
    assert!(matches!(
        closed,
        None | Some(Err(_)) | Some(Ok(Message::Close(_)))
    ));

    let mut restarted = Ipc::accept(&server).await;
    restarted.ready(&authenticated(), &[]).await;
    restarted.list(&[descriptor(SOLAR)]).await;
    auth_notice(&mut observer, &authenticated()).await;
    assert_eq!(auth_status(&app, None).await["bridge_connected"], true);

    drop(observer);
    hub.shutdown().await.unwrap();
}

#[test]
fn config_rejects_non_loopback_non_websocket_and_userinfo_ipc_urls() {
    for url in [
        "ws://192.0.2.10:8792/ipc",
        "http://127.0.0.1:8792/ipc",
        "ws://fixture-user@127.0.0.1:8792/ipc",
    ] {
        let mut config = HubConfig::default();
        config.bridge.enabled = true;
        config.bridge.ipc_url = url.into();
        let error = config.validate().unwrap_err();
        assert!(error.to_string().contains("bridge.ipc_url"), "{error}");
    }
}

// A bundled test fixture keeps child supervision independent of bridge/node_modules.
// The hub sends short, masked RFC 6455 text frames and may follow shutdown with a close.
#[cfg(any(target_os = "macos", target_os = "linux"))]
const NODE_FIXTURE: &str = r#"
const http = require('node:http');
const crypto = require('node:crypto');
const fs = require('node:fs');
const journal = 'child-journal';
const mark = text => fs.appendFileSync(journal, text + '\n');

if (!fs.existsSync(journal)) {
    mark('crash ' + process.pid);
    process.exit(19);
}
mark('running ' + process.pid);

const auth = { state: 'authenticated', authenticated_at_ms: 100 };
const cameras = [{
    id: 'synthetic-child-camera', name: 'Fixture child camera',
    power_mode: 'wired', capabilities: ['p2p'], online: true
}];
const version = Number(process.argv[2]);
const server = http.createServer();
const sockets = new Set();

function shutdown(reason) {
    mark(reason);
    for (const socket of sockets) socket.end();
    server.close();
    if (fs.existsSync('hold-shutdown')) {
        const gate = setInterval(() => {
            if (fs.existsSync('finish-shutdown')) clearInterval(gate);
        }, 10);
    }
}
process.once('SIGTERM', () => shutdown('sigterm'));

function frame(socket, opcode, payload) {
    let header;
    if (payload.length < 126) {
        header = Buffer.from([0x80 | opcode, payload.length]);
    } else {
        header = Buffer.alloc(4);
        header[0] = 0x80 | opcode;
        header[1] = 126;
        header.writeUInt16BE(payload.length, 2);
    }
    socket.write(Buffer.concat([header, payload]));
}

function send(socket, message, requestId) {
    const envelope = { protocol_version: version, request_id: requestId, message };
    frame(socket, 1, Buffer.from(JSON.stringify(envelope)));
}

function handle(socket, { message, request_id }) {
    mark(message.type);
    switch (message.type) {
        case 'get_auth_status':
            send(socket, { type: 'auth_state_changed', auth, updated_at_ms: 101 }, request_id);
            break;
        case 'list_cameras':
            send(socket, { type: 'camera_list', cameras }, request_id);
            break;
        case 'ping':
            send(socket, {
                type: 'pong', timestamp_ms: message.timestamp_ms, bridge_time_ms: Date.now()
            }, request_id);
            break;
        case 'shutdown':
            shutdown('ipc-shutdown');
            break;
        default:
            throw new Error('unexpected fixture IPC command');
    }
}

server.on('upgrade', (request, socket, head) => {
    const key = request.headers['sec-websocket-key'];
    if (request.url !== process.env.WATCHWALL_BRIDGE_PATH || !key) {
        socket.destroy();
        return;
    }
    mark('path ' + request.url);
    const accept = crypto.createHash('sha1')
        .update(key + '258EAFA5-E914-47DA-95CA-C5AB0DC85B11').digest('base64');
    socket.write(
        'HTTP/1.1 101 Switching Protocols\r\n' +
        'Upgrade: websocket\r\nConnection: Upgrade\r\n' +
        'Sec-WebSocket-Accept: ' + accept + '\r\n\r\n'
    );
    sockets.add(socket);
    socket.on('close', () => sockets.delete(socket));
    socket.on('error', () => socket.destroy());

    let pending = Buffer.alloc(0);
    const receive = chunk => {
        pending = Buffer.concat([pending, chunk]);
        while (pending.length >= 2) {
            const opcode = pending[0] & 0x0f;
            let size = pending[1] & 0x7f;
            let offset = 2;
            if ((pending[0] & 0x80) === 0 || (pending[1] & 0x80) === 0 || size === 127) {
                socket.destroy();
                return;
            }
            if (size === 126) {
                if (pending.length < 4) return;
                size = pending.readUInt16BE(2);
                offset = 4;
            }
            if (pending.length < offset + 4 + size) return;
            const mask = pending.subarray(offset, offset + 4);
            const payload = pending.subarray(offset + 4, offset + 4 + size);
            pending = pending.subarray(offset + 4 + size);
            for (let i = 0; i < size; i++) payload[i] ^= mask[i % 4];
            if (opcode === 8) {
                if (!socket.writableEnded) {
                    frame(socket, 8, payload);
                    socket.end();
                }
                return;
            }
            if (opcode === 9) frame(socket, 10, payload);
            if (opcode === 1) handle(socket, JSON.parse(payload.toString()));
        }
    };
    socket.on('data', receive);
    send(socket, { type: 'ready', bridge_version: 'fixture', protocol_version: version, auth });
    if (head.length) receive(head);
});
server.listen(Number(process.env.WATCHWALL_BRIDGE_PORT), process.env.WATCHWALL_BRIDGE_HOST, () => {
    mark('listening ' + server.address().address);
});
"#;

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn pid_absent(pid: i32) -> bool {
    assert!(pid > 0);
    // SAFETY: Signal zero only checks for this positive PID and never delivers a signal.
    let result = unsafe { libc::kill(pid, 0) };
    result == -1 && std::io::Error::last_os_error().raw_os_error() == Some(libc::ESRCH)
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
fn managed_node_config(dir: &TempDir, endpoint: &SocketAddr) -> HubConfig {
    std::fs::write(dir.path().join("sidecar.cjs"), NODE_FIXTURE).unwrap();
    let mut settings = config(dir, endpoint);
    settings.bridge.spawn = true;
    settings.bridge.command = "node".into();
    settings.bridge.args = vec!["sidecar.cjs".into(), PROTOCOL_VERSION.to_string()];
    settings.bridge.working_dir = Some(dir.path().into());
    settings.bridge.startup_timeout = Duration::from_secs(3);
    settings.bridge.heartbeat_interval = Duration::from_millis(100);
    settings.bridge.heartbeat_timeout = Duration::from_millis(250);
    settings.bridge.shutdown_timeout = Duration::from_secs(2);
    settings
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn managed_wildcard_listener_does_not_authorize_upgrade_to_foreign_peer() {
    use std::process::Stdio;

    use tokio::io::{AsyncBufReadExt, BufReader};
    use watchwall_hub::{
        bridge::client::{validate_loopback_ipc_url, IpcClient},
        error::HubError,
    };

    if TcpListener::bind("[::]:0").await.is_err() {
        return;
    }
    let foreign = listener().await;
    let address = foreign.local_addr().unwrap();
    let endpoint = validate_loopback_ipc_url(&format!("ws://{address}/ipc"))
        .unwrap()
        .for_managed_spawn();
    // The managed child listens on the same port over IPv6 only.
    let mut child = tokio::process::Command::new("node")
        .args([
            "-e",
            r#"require('node:net').createServer().listen({host: '::', ipv6Only: true,
                port: Number(process.argv[1])}, () => console.log('listening'));"#,
            &address.port().to_string(),
        ])
        .stdout(Stdio::piped())
        .kill_on_drop(true)
        .spawn()
        .unwrap();
    let pid = child.id().unwrap();
    let mut stdout = BufReader::new(child.stdout.take().unwrap()).lines();
    assert_eq!(
        timeout(LIMIT, stdout.next_line())
            .await
            .unwrap()
            .unwrap()
            .as_deref(),
        Some("listening")
    );

    let observe_foreign = async {
        let (stream, _) = foreign.accept().await.unwrap();
        stream.peek(&mut [0]).await.unwrap()
    };
    let connect = IpcClient::connect(&endpoint, LIMIT, Arc::new(|_| {}), Some(pid));
    let (result, bytes) = timeout(LIMIT * 2, async { tokio::join!(connect, observe_foreign) })
        .await
        .unwrap();
    child.kill().await.unwrap();

    assert_eq!(bytes, 0, "the foreign peer received upgrade bytes");
    assert!(matches!(
        result,
        Err(HubError::BridgeUnavailable(message))
            if message == "bridge connection is not owned by the managed child"
    ));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn managed_localhost_bridge_starts_when_ipv6_loopback_port_is_occupied() {
    let Ok(ipv6) = TcpListener::bind("[::1]:0").await else {
        return;
    };
    let address = ipv6.local_addr().unwrap();
    let dir = TempDir::new().unwrap();
    let journal = dir.path().join("child-journal");
    std::fs::write(&journal, []).unwrap();
    let mut settings = managed_node_config(&dir, &address);
    settings.bridge.ipc_url = format!("ws://localhost:{}/ipc", address.port());
    let (hub, app) = spawn(settings).await;

    wait_for(|| async {
        auth_status(&app, None).await["bridge_connected"] == true
            && camera_list(&app)
                .await
                .iter()
                .any(|camera| camera["id"] == "synthetic-child-camera")
    })
    .await;
    let entries = std::fs::read_to_string(&journal).unwrap();
    assert!(entries.lines().any(|line| line == "listening 127.0.0.1"));
    let active: i32 = entries
        .lines()
        .find_map(|line| line.strip_prefix("running "))
        .unwrap()
        .parse()
        .unwrap();
    assert!(!pid_absent(active), "the managed child should be live");

    timeout(LIMIT, hub.shutdown()).await.unwrap().unwrap();
    assert!(pid_absent(active), "the managed child should be reaped");
    drop(ipv6);
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
#[allow(clippy::result_large_err)] // Tungstenite requires its ErrorResponse type.
async fn managed_bridge_waits_for_foreign_sidecar_to_release_ipc_port() {
    use tokio_tungstenite::{
        accept_hdr_async,
        tungstenite::handshake::server::{ErrorResponse, Request},
    };

    let dir = TempDir::new().unwrap();
    let journal = dir.path().join("child-journal");
    std::fs::write(&journal, []).unwrap();
    let foreign = listener().await;
    let (hub, app) = spawn(managed_node_config(&dir, &foreign.local_addr().unwrap())).await;

    let mut saw_connection = false;
    let mut saw_shutdown = false;
    let serve_foreign = async {
        let (stream, _) = foreign.accept().await.unwrap();
        saw_connection = true;
        let socket = accept_hdr_async(stream, |request: &Request, response| {
            if request.uri().path() == "/ipc" {
                Ok(response)
            } else {
                let mut error = ErrorResponse::new(None);
                *error.status_mut() = StatusCode::NOT_FOUND;
                Err(error)
            }
        })
        .await;
        if let Ok(socket) = socket {
            let mut ipc = Ipc(socket);
            let auth = authenticated();
            let cameras = [descriptor("foreign-camera")];
            ipc.ready(&auth, &cameras).await;
            ipc.list(&cameras).await;
            while let Some(Ok(Message::Text(text))) = ipc.0.next().await {
                let message: Value = serde_json::from_str(&text).unwrap();
                saw_shutdown |= message["message"]["type"] == "shutdown";
            }
        }
    };
    let check_disconnected = async {
        let until = Instant::now() + Duration::from_millis(450);
        loop {
            assert_eq!(auth_status(&app, None).await["bridge_connected"], false);
            assert!(camera_list(&app)
                .await
                .iter()
                .all(|camera| camera["id"] != "foreign-camera"));
            if Instant::now() >= until {
                break;
            }
            sleep(Duration::from_millis(20)).await;
        }
    };
    let _ = tokio::join!(
        timeout(Duration::from_millis(450), serve_foreign),
        check_disconnected
    );
    assert!(!saw_connection, "the hub connected to the foreign sidecar");
    assert!(!saw_shutdown, "the hub shut down the foreign sidecar");
    assert!(std::fs::read_to_string(&journal).unwrap().is_empty());
    drop(foreign);

    wait_for(|| async {
        auth_status(&app, None).await["bridge_connected"] == true
            && camera_list(&app)
                .await
                .iter()
                .any(|camera| camera["id"] == "synthetic-child-camera")
    })
    .await;
    let entries = std::fs::read_to_string(&journal).unwrap();
    let nonce = entries
        .lines()
        .find_map(|line| line.strip_prefix("path /ipc/"))
        .expect("the hub should connect on the managed child's nonce path");
    assert_eq!(nonce.len(), 32);
    assert!(nonce
        .bytes()
        .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
    let active: i32 = entries
        .lines()
        .find_map(|line| line.strip_prefix("running "))
        .unwrap()
        .parse()
        .unwrap();
    assert!(!pid_absent(active), "the managed child should be live");

    timeout(LIMIT, hub.shutdown()).await.unwrap().unwrap();
    assert!(pid_absent(active), "the managed child should be reaped");
    assert!(std::fs::read_to_string(&journal)
        .unwrap()
        .lines()
        .any(|line| line == "ipc-shutdown"));
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
#[tokio::test]
async fn managed_node_child_restarts_and_publishes_disconnect_before_exit() {
    let dir = TempDir::new().unwrap();
    let journal = dir.path().join("child-journal");
    let reserved = listener().await;
    let settings = managed_node_config(&dir, &reserved.local_addr().unwrap());
    // The child must bind this port itself. Reserve it through fixture preparation.
    drop(reserved);
    let (hub, app) = spawn(settings).await;

    wait_for(|| async {
        let entries = std::fs::read_to_string(&journal).unwrap_or_default();
        entries.lines().filter(|&line| line == "ping").count() >= 2
    })
    .await;
    let entries = std::fs::read_to_string(&journal).unwrap();
    let lines: Vec<_> = entries.lines().collect();
    let crashed: i32 = lines[0].strip_prefix("crash ").unwrap().parse().unwrap();
    let active: i32 = lines[1].strip_prefix("running ").unwrap().parse().unwrap();
    assert_ne!(crashed, active);
    assert!(pid_absent(crashed), "first child should be reaped");
    assert!(!pid_absent(active), "second child should be live");
    assert_eq!(
        lines
            .iter()
            .filter(|line| line.starts_with("running "))
            .count(),
        1
    );
    assert!(lines.contains(&"get_auth_status"));
    assert!(lines.contains(&"list_cameras"));
    assert_eq!(auth_status(&app, None).await["bridge_connected"], true);
    assert_eq!(camera_list(&app).await[0]["id"], "synthetic-child-camera");

    std::fs::write(dir.path().join("hold-shutdown"), []).unwrap();
    let shutdown = tokio::spawn(hub.shutdown());
    wait_for(|| async {
        std::fs::read_to_string(&journal)
            .unwrap()
            .lines()
            .any(|line| line == "ipc-shutdown")
    })
    .await;
    let status = auth_status(&app, None).await;
    assert!(!pid_absent(active), "child should still be shutting down");
    std::fs::write(dir.path().join("finish-shutdown"), []).unwrap();
    timeout(LIMIT, shutdown).await.unwrap().unwrap().unwrap();
    assert_eq!(status["bridge_connected"], false);
    assert_eq!(status["auth"], authenticated());
    assert!(
        pid_absent(active),
        "supervised Node child leaked after shutdown"
    );
    let entries = std::fs::read_to_string(&journal).unwrap();
    assert!(
        entries.lines().any(|line| line == "ipc-shutdown"),
        "{entries}"
    );
    assert!(!entries.lines().any(|line| line == "sigterm"), "{entries}");
}
