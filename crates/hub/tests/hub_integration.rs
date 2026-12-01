use std::{sync::Arc, time::Duration};

use axum::{
    body::{to_bytes, Body},
    http::{header, Method, Request, StatusCode},
    Router,
};
use futures_util::{SinkExt, StreamExt};
use serde_json::{json, Value};
use tempfile::TempDir;
use tokio::net::TcpStream;
use tokio_tungstenite::{
    connect_async,
    tungstenite::{client::IntoClientRequest, Message},
    MaybeTlsStream, WebSocketStream,
};
use tower::ServiceExt;
use watchwall_hub::{
    build_router,
    config::HubConfig,
    mock::{default_mock_cameras, SyntheticStreamConfig, SyntheticStreamPublisher},
    spawn_hub,
    state::{AppState, MockCameraBackend},
    store::HubStore,
};
use watchwall_protocol::{
    ApiError, ApiErrorCode, AuthState, AuthStatusResponse, CameraCapability, EventKind,
    EventRecord, FrameFlags, MediaFrame, SdRecordingListResponse, SnapshotMetadata,
    StreamStartResponse, StreamStopResponse, WsServerEnvelope, WsServerMessage,
};

const CAMERA: &str = "cam-living-room";
const TOKEN: &str = "example-token-do-not-use";
type Socket = WebSocketStream<MaybeTlsStream<TcpStream>>;

fn setup(dir: &TempDir, token: Option<&str>) -> Arc<AppState> {
    let config = HubConfig {
        bind_addr: "127.0.0.1:0".parse().unwrap(),
        data_dir: dir.path().into(),
        auth_token: token.map(str::to_owned),
        ..HubConfig::default()
    };
    Arc::new(AppState::with_backend(
        config,
        HubStore::open(&dir.path().join("test.db")).unwrap(),
        Arc::new(MockCameraBackend),
    ))
}

async fn seed(state: &AppState) {
    for camera in default_mock_cameras() {
        state.register_camera(camera).await.unwrap();
    }
}

async fn request(
    app: &Router,
    method: Method,
    path: &str,
    body: Option<Value>,
    auth: Option<&str>,
) -> axum::response::Response {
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
    app.clone()
        .oneshot(builder.body(body).unwrap())
        .await
        .unwrap()
}

async fn json_body(response: axum::response::Response) -> Value {
    serde_json::from_slice(&to_bytes(response.into_body(), 1024 * 1024).await.unwrap()).unwrap()
}

async fn connect(
    addr: std::net::SocketAddr,
    auth: Option<&str>,
) -> Result<Socket, Box<tokio_tungstenite::tungstenite::Error>> {
    let mut req = format!("ws://{addr}/ws").into_client_request().unwrap();
    if let Some(auth) = auth {
        req.headers_mut()
            .insert(header::AUTHORIZATION, auth.parse().unwrap());
    }
    connect_async(req)
        .await
        .map(|(socket, _)| socket)
        .map_err(Box::new)
}

async fn receive(socket: &mut Socket) -> WsServerEnvelope {
    let msg = tokio::time::timeout(Duration::from_secs(2), socket.next())
        .await
        .unwrap()
        .unwrap()
        .unwrap();
    serde_json::from_str(msg.to_text().unwrap()).unwrap()
}

async fn send(socket: &mut Socket, message: Value) {
    socket
        .send(Message::Text(message.to_string().into()))
        .await
        .unwrap();
}

/// Receive the next text envelope, skipping interleaved binary media frames.
async fn receive_text(socket: &mut Socket) -> WsServerEnvelope {
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(2), socket.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let Message::Text(text) = msg {
            return serde_json::from_str(text.as_str()).unwrap();
        }
    }
}

/// Receive the next media frame, skipping text envelopes.
async fn receive_frame(socket: &mut Socket) -> MediaFrame {
    loop {
        let msg = tokio::time::timeout(Duration::from_secs(2), socket.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap();
        if let Message::Binary(bytes) = msg {
            return MediaFrame::decode(&bytes).unwrap();
        }
    }
}

/// Send a `Ping` and wait for its `Pong`: every earlier message on this socket is processed.
async fn ping_barrier(socket: &mut Socket, id: &str) {
    send(
        socket,
        json!({"request_id":id, "message":{"type":"ping", "timestamp_ms":7}}),
    )
    .await;
    let pong = receive(socket).await;
    assert_eq!(pong.request_id.as_deref(), Some(id));
    assert!(matches!(pong.message, WsServerMessage::Pong { .. }));
}

async fn wait_viewers(state: &AppState, expected: u32) {
    tokio::time::timeout(Duration::from_secs(2), async {
        while state.media.camera_metrics(CAMERA).viewer_count != expected {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap_or_else(|_| panic!("viewer_count never reached {expected}"));
}

async fn expect_error(
    app: &Router,
    method: Method,
    path: &str,
    body: Option<Value>,
    status: StatusCode,
    code: ApiErrorCode,
) {
    let response = request(app, method, path, body, None).await;
    assert_eq!(response.status(), status, "{path}");
    let error: ApiError = serde_json::from_value(json_body(response).await).unwrap();
    assert_eq!(error.code, code, "{path}");
}

async fn event_ids(app: &Router, query: &str) -> Vec<String> {
    let response = request(
        app,
        Method::GET,
        &format!("/api/v1/events?{query}"),
        None,
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK, "{query}");
    json_body(response).await["events"]
        .as_array()
        .unwrap()
        .iter()
        .map(|v| v["id"].as_str().unwrap().to_owned())
        .collect()
}

fn event(id: &str, camera: &str, at: u64) -> EventRecord {
    EventRecord {
        id: id.into(),
        camera_id: camera.into(),
        kind: EventKind::Motion,
        occurred_at_ms: at,
        duration_ms: None,
        label: None,
        confidence: None,
        thumbnail_url: None,
        recording_id: None,
        acknowledged: false,
    }
}

fn snapshot() -> SnapshotMetadata {
    SnapshotMetadata {
        camera_id: CAMERA.into(),
        captured_at_ms: 123,
        content_type: "image/jpeg".into(),
        byte_len: 0,
        width: None,
        height: None,
        etag: None,
    }
}

#[tokio::test]
async fn config_refuses_non_loopback_without_auth_token() {
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, None);
    let mut config = state.config.clone();
    config.bind_addr = "0.0.0.0:0".parse().unwrap();
    assert!(config.validate().is_err());
    let invalid = Arc::new(AppState::new(config.clone(), state.store.clone()));
    assert!(spawn_hub(invalid).await.is_err());
    config.auth_token = Some(TOKEN.into());
    assert!(config.validate().is_ok());
    assert!(state.config.validate().is_ok());
    spawn_hub(state).await.unwrap().shutdown().await.unwrap();
}

#[tokio::test]
async fn bearer_auth_enforced_on_rest_and_ws() {
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, Some(TOKEN));
    let app = build_router(state.clone());
    let hub = spawn_hub(state).await.unwrap();
    for path in ["/api/v1/health", "/api/v1/cameras", "/api/v1/events"] {
        for auth in [None, Some("Bearer wrong"), Some("Basic example")] {
            let response = request(&app, Method::GET, path, None, auth).await;
            assert_eq!(response.status(), StatusCode::UNAUTHORIZED);
            let err: ApiError = serde_json::from_value(json_body(response).await).unwrap();
            assert_eq!(err.code, ApiErrorCode::Unauthorized);
        }
        assert_eq!(
            request(
                &app,
                Method::GET,
                path,
                None,
                Some("Bearer example-token-do-not-use")
            )
            .await
            .status(),
            StatusCode::OK
        );
    }
    for auth in [None, Some("Bearer wrong")] {
        let err = connect(hub.addr, auth).await.unwrap_err();
        assert!(
            matches!(*err, tokio_tungstenite::tungstenite::Error::Http(ref response) if response.status() == StatusCode::UNAUTHORIZED)
        );
    }
    let mut socket = connect(hub.addr, Some("Bearer example-token-do-not-use"))
        .await
        .unwrap();
    assert!(matches!(
        receive(&mut socket).await.message,
        WsServerMessage::Hello { .. }
    ));
    socket.close(None).await.unwrap();
    hub.shutdown().await.unwrap();
    let state = setup(&dir, None);
    let app = build_router(state.clone());
    let hub = spawn_hub(state).await.unwrap();
    assert_eq!(
        request(&app, Method::GET, "/api/v1/health", None, None)
            .await
            .status(),
        StatusCode::OK
    );
    let mut socket = connect(hub.addr, None).await.unwrap();
    assert!(matches!(
        receive(&mut socket).await.message,
        WsServerMessage::Hello { .. }
    ));
    socket.close(None).await.unwrap();
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn sqlite_persists_across_reopen() {
    let dir = TempDir::new().unwrap();
    let path = dir.path().join("persist.db");
    let store = HubStore::open(&path).unwrap();
    let camera = default_mock_cameras()
        .into_iter()
        .find(|c| c.id == CAMERA)
        .unwrap();
    store.upsert_camera(camera).await.unwrap();
    let bytes = vec![0xff, 0xd8, 0xff, 0xd9];
    let metadata = store.put_snapshot(snapshot(), bytes.clone()).await.unwrap();
    store
        .insert_event(event("event-1", CAMERA, 100))
        .await
        .unwrap();
    store.acknowledge_event("event-1", true).await.unwrap();
    drop(store);
    let store = HubStore::open(&path).unwrap();
    assert_eq!(
        store
            .get_camera(CAMERA)
            .await
            .unwrap()
            .unwrap()
            .last_snapshot_at_ms,
        Some(123)
    );
    assert_eq!(
        store.get_snapshot(CAMERA).await.unwrap().unwrap(),
        (metadata, bytes)
    );
    assert!(
        store
            .get_event("event-1")
            .await
            .unwrap()
            .unwrap()
            .acknowledged
    );
}

#[tokio::test]
async fn ws_control_ping_events_and_error_handling() {
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, None);
    seed(&state).await;
    let hub = spawn_hub(state.clone()).await.unwrap();
    let mut socket = connect(hub.addr, None).await.unwrap();
    assert!(matches!(
        receive(&mut socket).await.message,
        WsServerMessage::Hello { .. }
    ));
    for invalid in ["{", r#"{"message":{"type":"unknown"}}"#] {
        socket.send(Message::Text(invalid.into())).await.unwrap();
        assert!(
            matches!(receive(&mut socket).await.message, WsServerMessage::Error { error } if error.code == ApiErrorCode::InvalidRequest)
        );
    }
    send(&mut socket, json!({"request_id":"barrier", "message":{"type":"subscribe_events", "camera_ids":[CAMERA]}})).await;
    send(
        &mut socket,
        json!({"request_id":"ping", "message":{"type":"ping", "timestamp_ms":42}}),
    )
    .await;
    let pong = receive(&mut socket).await;
    assert_eq!(pong.request_id.as_deref(), Some("ping"));
    assert!(matches!(
        pong.message,
        WsServerMessage::Pong {
            timestamp_ms: 42,
            ..
        }
    ));
    // The filter only admits CAMERA: the kitchen event is excluded, so the first delivered event
    // (recorded afterwards) must be for CAMERA.
    state
        .record_event(event("event-kitchen-0", "cam-kitchen", 90))
        .await
        .unwrap();
    state
        .record_event(event("event-1", CAMERA, 100))
        .await
        .unwrap();
    match receive(&mut socket).await.message {
        WsServerMessage::EventReceived { event } => {
            assert_eq!(event.camera_id, CAMERA);
            assert_eq!(event.id, "event-1");
        }
        other => panic!("expected CAMERA event, got {other:?}"),
    }
    state
        .record_snapshot(snapshot(), vec![0xff, 0xd8, 0xff, 0xd9])
        .await
        .unwrap();
    assert!(matches!(
        receive(&mut socket).await.message,
        WsServerMessage::SnapshotUpdated { .. }
    ));
    // Unfiltered subscription receives events for every camera.
    send(
        &mut socket,
        json!({"message":{"type":"subscribe_events", "camera_ids":[]}}),
    )
    .await;
    ping_barrier(&mut socket, "barrier-all").await;
    state
        .record_event(event("event-kitchen-1", "cam-kitchen", 110))
        .await
        .unwrap();
    match receive(&mut socket).await.message {
        WsServerMessage::EventReceived { event } => assert_eq!(event.camera_id, "cam-kitchen"),
        other => panic!("expected kitchen event, got {other:?}"),
    }
    state
        .record_event(event("event-2", CAMERA, 120))
        .await
        .unwrap();
    assert!(matches!(
        receive(&mut socket).await.message,
        WsServerMessage::EventReceived { event } if event.camera_id == CAMERA
    ));
    // After unsubscribing, no further events are delivered.
    send(
        &mut socket,
        json!({"message":{"type":"unsubscribe_events"}}),
    )
    .await;
    ping_barrier(&mut socket, "barrier-none").await;
    state
        .record_event(event("event-3", CAMERA, 130))
        .await
        .unwrap();
    state
        .record_event(event("event-kitchen-2", "cam-kitchen", 140))
        .await
        .unwrap();
    tokio::time::sleep(Duration::from_millis(50)).await;
    // The very next message is the Pong: no event slipped through.
    ping_barrier(&mut socket, "after-unsubscribe").await;
    send(
        &mut socket,
        json!({"protocol_version":99,"message":{"type":"ping", "timestamp_ms":1}}),
    )
    .await;
    assert!(
        matches!(receive(&mut socket).await.message, WsServerMessage::Error { error } if error.code == ApiErrorCode::InvalidRequest)
    );
    assert!(matches!(
        tokio::time::timeout(Duration::from_secs(2), socket.next())
            .await
            .unwrap(),
        Some(Ok(Message::Close(_))) | None
    ));
    drop(socket);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn rest_endpoints_cameras_snapshots_streams_events_auth_and_errors() {
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, None);
    seed(&state).await;
    let app = build_router(state.clone());
    let health = json_body(request(&app, Method::GET, "/api/v1/health", None, None).await).await;
    assert_eq!(health["status"], "ok");
    assert_eq!(health["protocol_version"], 1);
    let path = "/api/v1/cameras/cam-living-room/snapshot";
    assert_eq!(
        request(&app, Method::GET, path, None, None).await.status(),
        StatusCode::NOT_FOUND
    );
    let refresh = json_body(request(&app, Method::POST, path, None, None).await).await;
    let response = request(&app, Method::GET, path, None, None).await;
    assert_eq!(response.status(), StatusCode::OK);
    assert_eq!(response.headers()[header::CONTENT_TYPE], "image/jpeg");
    assert_eq!(
        response.headers()[header::ETAG],
        refresh["snapshot"]["etag"].as_str().unwrap()
    );
    let (_, bytes) = state.store.get_snapshot(CAMERA).await.unwrap().unwrap();
    assert_eq!(
        to_bytes(response.into_body(), 65536)
            .await
            .unwrap()
            .as_ref(),
        bytes
    );
    let cameras = json_body(request(&app, Method::GET, "/api/v1/cameras", None, None).await).await;
    let camera = cameras["cameras"]
        .as_array()
        .unwrap()
        .iter()
        .find(|v| v["id"] == CAMERA)
        .unwrap();
    assert_eq!(
        camera["last_snapshot_at_ms"],
        refresh["snapshot"]["captured_at_ms"]
    );
    for (method, path, body, status, code) in [
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/stream/start",
            Some(json!({"camera_id":"other"})),
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
        (
            Method::POST,
            "/api/v1/cameras/missing/stream/start",
            Some(json!({"camera_id":"missing"})),
            StatusCode::NOT_FOUND,
            ApiErrorCode::NotFound,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-porch-solar/stream/start",
            Some(json!({"camera_id":"cam-porch-solar","profile":"rtsp"})),
            StatusCode::UNPROCESSABLE_ENTITY,
            ApiErrorCode::UnsupportedCapability,
        ),
        (
            Method::GET,
            "/api/v1/events?cursor=invalid",
            None,
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-porch-solar/ptz",
            Some(json!({"camera_id":"cam-porch-solar","command":{"action":"stop"}})),
            StatusCode::UNPROCESSABLE_ENTITY,
            ApiErrorCode::UnsupportedCapability,
        ),
    ] {
        let response = request(&app, method, path, body, None).await;
        assert_eq!(response.status(), status, "{path}");
        let error: ApiError = serde_json::from_value(json_body(response).await).unwrap();
        assert_eq!(error.code, code);
    }
    for i in 0..5 {
        state
            .record_event(event(&format!("event-{i}"), CAMERA, 100 + i))
            .await
            .unwrap();
    }
    let mut cursor = None;
    let mut ids = Vec::new();
    loop {
        let path = match &cursor {
            Some(cursor) => format!("/api/v1/events?limit=2&cursor={cursor}"),
            None => "/api/v1/events?limit=2".to_owned(),
        };
        let page = json_body(request(&app, Method::GET, &path, None, None).await).await;
        ids.extend(
            page["events"]
                .as_array()
                .unwrap()
                .iter()
                .map(|v| v["id"].as_str().unwrap().to_owned()),
        );
        cursor = page["next_cursor"].as_str().map(str::to_owned);
        if cursor.is_none() {
            break;
        }
    }
    assert_eq!(ids, ["event-4", "event-3", "event-2", "event-1", "event-0"]);

    // Event filtering: camera_id, kind, since_ms, until_ms (and combinations).
    let mut kitchen = event("event-k1", "cam-kitchen", 200);
    kitchen.kind = EventKind::Person;
    state.record_event(kitchen).await.unwrap();
    let mut person = event("event-p1", CAMERA, 300);
    person.kind = EventKind::Person;
    state.record_event(person).await.unwrap();
    assert_eq!(event_ids(&app, "camera_id=cam-kitchen").await, ["event-k1"]);
    assert_eq!(
        event_ids(&app, "camera_id=cam-living-room&kind=motion").await,
        ["event-4", "event-3", "event-2", "event-1", "event-0"]
    );
    assert_eq!(
        event_ids(&app, "kind=person").await,
        ["event-p1", "event-k1"]
    );
    assert_eq!(
        event_ids(&app, "camera_id=cam-living-room&kind=person").await,
        ["event-p1"]
    );
    assert!(event_ids(&app, "camera_id=cam-porch-solar")
        .await
        .is_empty());
    assert!(event_ids(&app, "kind=ring").await.is_empty());
    assert_eq!(event_ids(&app, "since_ms=300").await, ["event-p1"]);
    assert_eq!(event_ids(&app, "until_ms=100").await, ["event-0"]);
    assert_eq!(
        event_ids(&app, "since_ms=102&until_ms=200").await,
        ["event-k1", "event-4", "event-3", "event-2"]
    );
    assert_eq!(
        event_ids(
            &app,
            "camera_id=cam-living-room&kind=motion&since_ms=101&until_ms=103"
        )
        .await,
        ["event-3", "event-2", "event-1"]
    );
    expect_error(
        &app,
        Method::GET,
        "/api/v1/events?since_ms=200&until_ms=100",
        None,
        StatusCode::BAD_REQUEST,
        ApiErrorCode::InvalidRequest,
    )
    .await;

    // Auth status and challenge.
    let status: AuthStatusResponse = serde_json::from_value(
        json_body(request(&app, Method::GET, "/api/v1/auth/status", None, None).await).await,
    )
    .unwrap();
    assert_eq!(status.auth, AuthState::Unconfigured);
    assert!(!status.bridge_connected);
    let challenge =
        json!({"kind":"captcha","challenge_id":"challenge-synthetic","answer":"synthetic"});
    let unbridged = build_router(Arc::new(AppState::new(
        state.config.clone(),
        state.store.clone(),
    )));
    for router in [&app, &unbridged] {
        expect_error(
            router,
            Method::POST,
            "/api/v1/auth/challenge",
            Some(challenge.clone()),
            StatusCode::SERVICE_UNAVAILABLE,
            ApiErrorCode::BridgeUnavailable,
        )
        .await;
    }
    expect_error(
        &app,
        Method::POST,
        "/api/v1/auth/challenge",
        Some(json!({"kind":"unknown"})),
        StatusCode::BAD_REQUEST,
        ApiErrorCode::InvalidRequest,
    )
    .await;
    let status: AuthStatusResponse = serde_json::from_value(
        json_body(request(&app, Method::GET, "/api/v1/auth/status", None, None).await).await,
    )
    .unwrap();
    assert_eq!(status.auth, AuthState::Unconfigured);

    // Snapshot refresh without a bridge is unavailable (and cached snapshots remain readable).
    expect_error(
        &unbridged,
        Method::POST,
        "/api/v1/cameras/cam-living-room/snapshot",
        None,
        StatusCode::SERVICE_UNAVAILABLE,
        ApiErrorCode::BridgeUnavailable,
    )
    .await;
    assert_eq!(
        request(&unbridged, Method::GET, path, None, None)
            .await
            .status(),
        StatusCode::OK
    );

    // Recordings and SD playback.
    let mut no_sd = default_mock_cameras().remove(1);
    no_sd.id = "cam-no-sd".into();
    no_sd.capabilities = vec![CameraCapability::Rtsp];
    state.register_camera(no_sd).await.unwrap();
    let response = request(
        &app,
        Method::GET,
        "/api/v1/cameras/cam-living-room/recordings?from_ms=100&to_ms=200&limit=1",
        None,
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let recordings: SdRecordingListResponse =
        serde_json::from_value(json_body(response).await).unwrap();
    assert_eq!(recordings.camera_id, CAMERA);
    assert!(recordings.recordings.is_empty());
    let start = json!({"camera_id":CAMERA,"recording_id":"recording-synthetic"});
    let stop = json!({"camera_id":CAMERA,"session_id":"session-synthetic"});
    let mut cases = vec![
        (
            Method::GET,
            "/api/v1/cameras/cam-living-room/recordings?limit=invalid",
            None,
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
        (
            Method::GET,
            "/api/v1/cameras/missing/recordings",
            None,
            StatusCode::NOT_FOUND,
            ApiErrorCode::NotFound,
        ),
        (
            Method::GET,
            "/api/v1/cameras/cam-no-sd/recordings",
            None,
            StatusCode::UNPROCESSABLE_ENTITY,
            ApiErrorCode::UnsupportedCapability,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/start",
            Some(json!({"camera_id":"other","recording_id":"r"})),
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/start",
            Some(start.clone()),
            StatusCode::SERVICE_UNAVAILABLE,
            ApiErrorCode::BridgeUnavailable,
        ),
        (
            Method::POST,
            "/api/v1/cameras/missing/playback/start",
            Some(json!({"camera_id":"missing","recording_id":"r"})),
            StatusCode::NOT_FOUND,
            ApiErrorCode::NotFound,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-no-sd/playback/start",
            Some(json!({"camera_id":"cam-no-sd","recording_id":"r"})),
            StatusCode::UNPROCESSABLE_ENTITY,
            ApiErrorCode::UnsupportedCapability,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/stop",
            Some(json!({"camera_id":"other","session_id":"s"})),
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/stop",
            Some(stop.clone()),
            StatusCode::SERVICE_UNAVAILABLE,
            ApiErrorCode::BridgeUnavailable,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-no-sd/playback/stop",
            Some(json!({"camera_id":"cam-no-sd","session_id":"s"})),
            StatusCode::UNPROCESSABLE_ENTITY,
            ApiErrorCode::UnsupportedCapability,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/stop",
            Some(json!({})),
            StatusCode::BAD_REQUEST,
            ApiErrorCode::InvalidRequest,
        ),
    ];
    for (method, path, body, status, code) in cases.drain(..) {
        expect_error(&app, method, path, body, status, code).await;
    }
    for (method, path, body) in [
        (
            Method::GET,
            "/api/v1/cameras/cam-living-room/recordings",
            None,
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/start",
            Some(start),
        ),
        (
            Method::POST,
            "/api/v1/cameras/cam-living-room/playback/stop",
            Some(stop),
        ),
    ] {
        expect_error(
            &unbridged,
            method,
            path,
            body,
            StatusCode::SERVICE_UNAVAILABLE,
            ApiErrorCode::BridgeUnavailable,
        )
        .await;
    }

    // Stream start/stop without viewers.
    let response = request(
        &app,
        Method::POST,
        "/api/v1/cameras/cam-kitchen/stream/start",
        Some(json!({"camera_id":"cam-kitchen"})),
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let idle_start: StreamStartResponse =
        serde_json::from_value(json_body(response).await).unwrap();
    assert_eq!(idle_start.camera_id, "cam-kitchen");
    let response = request(
        &app,
        Method::POST,
        "/api/v1/cameras/cam-kitchen/stream/stop",
        Some(json!({"camera_id":"cam-kitchen","stream_id":idle_start.stream_id})),
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let idle_stop: StreamStopResponse = serde_json::from_value(json_body(response).await).unwrap();
    assert!(idle_stop.stopped);
    assert_eq!(idle_stop.active_viewers, 0);
    expect_error(
        &app,
        Method::POST,
        "/api/v1/cameras/missing/stream/stop",
        Some(json!({"camera_id":"missing"})),
        StatusCode::NOT_FOUND,
        ApiErrorCode::NotFound,
    )
    .await;
    expect_error(
        &app,
        Method::POST,
        "/api/v1/cameras/cam-living-room/stream/stop",
        Some(json!({"camera_id":"other"})),
        StatusCode::BAD_REQUEST,
        ApiErrorCode::InvalidRequest,
    )
    .await;

    // Stream stop is refused while a live WebSocket viewer is attached.
    let hub = spawn_hub(state.clone()).await.unwrap();
    let mut viewer = connect(hub.addr, None).await.unwrap();
    receive(&mut viewer).await;
    send(
        &mut viewer,
        json!({"request_id":"sub","message":{"type":"subscribe_stream","camera_id":CAMERA}}),
    )
    .await;
    let stream_id = match receive(&mut viewer).await.message {
        WsServerMessage::StreamSubscribed { stream_id, .. } => stream_id,
        other => panic!("expected StreamSubscribed, got {other:?}"),
    };
    let start_path = format!("/api/v1/cameras/{CAMERA}/stream/start");
    let stop_path = format!("/api/v1/cameras/{CAMERA}/stream/stop");
    let response = request(
        &app,
        Method::POST,
        &start_path,
        Some(json!({"camera_id":CAMERA})),
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let started: StreamStartResponse = serde_json::from_value(json_body(response).await).unwrap();
    assert_eq!(started.camera_id, CAMERA);
    assert_eq!(started.stream_id, stream_id);
    for body in [
        json!({"camera_id":CAMERA,"stream_id":stream_id}),
        json!({"camera_id":CAMERA}),
    ] {
        let response = request(&app, Method::POST, &stop_path, Some(body), None).await;
        assert_eq!(response.status(), StatusCode::OK);
        let stopped: StreamStopResponse =
            serde_json::from_value(json_body(response).await).unwrap();
        assert!(!stopped.stopped);
        assert_eq!(stopped.active_viewers, 1);
    }
    viewer.close(None).await.unwrap();
    drop(viewer);
    wait_viewers(&state, 0).await;
    let response = request(
        &app,
        Method::POST,
        &stop_path,
        Some(json!({"camera_id":CAMERA,"stream_id":stream_id})),
        None,
    )
    .await;
    assert_eq!(response.status(), StatusCode::OK);
    let stopped: StreamStopResponse = serde_json::from_value(json_body(response).await).unwrap();
    assert!(stopped.stopped);
    assert_eq!(stopped.active_viewers, 0);
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn ws_late_join_gop_replay_under_200ms_and_multi_client_fanout() {
    let dir = TempDir::new().unwrap();
    let state = setup(&dir, None);
    seed(&state).await;
    let publisher = SyntheticStreamPublisher::spawn(
        state.media.clone(),
        SyntheticStreamConfig {
            frame_interval: Duration::from_millis(25),
            gop_size: 20,
            ..SyntheticStreamConfig::default()
        },
    );
    tokio::time::timeout(Duration::from_secs(2), async {
        while state.media.camera_metrics(CAMERA).published_frames < 5 {
            tokio::time::sleep(Duration::from_millis(10)).await;
        }
    })
    .await
    .unwrap();
    let hub = spawn_hub(state.clone()).await.unwrap();
    let mut a = connect(hub.addr, None).await.unwrap();
    let mut b = connect(hub.addr, None).await.unwrap();
    receive(&mut a).await;
    receive(&mut b).await;
    let mut frames: Vec<Vec<MediaFrame>> = Vec::new();
    let mut stream_ids = Vec::new();
    for socket in [&mut a, &mut b] {
        let started = std::time::Instant::now();
        send(
            socket,
            json!({"message":{"type":"subscribe_stream","camera_id":CAMERA}}),
        )
        .await;
        let stream_id = match receive(socket).await.message {
            WsServerMessage::StreamSubscribed { stream_id, .. } => stream_id,
            other => panic!("expected StreamSubscribed, got {other:?}"),
        };
        let mut client_frames = Vec::new();
        while client_frames.len() < 2 {
            let msg = tokio::time::timeout(Duration::from_millis(200), socket.next())
                .await
                .unwrap()
                .unwrap()
                .unwrap();
            if let Message::Binary(bytes) = msg {
                client_frames.push(MediaFrame::decode(&bytes).unwrap());
            }
        }
        assert!(client_frames[0]
            .header
            .flags
            .contains(FrameFlags::PARAM_SET));
        assert!(client_frames[1].header.flags.contains(FrameFlags::KEYFRAME));
        assert!(started.elapsed() < Duration::from_millis(200));
        // Collect more frames (rest of the GOP replay plus live frames).
        while client_frames.len() < 30 {
            client_frames.push(receive_frame(socket).await);
        }
        frames.push(client_frames);
        stream_ids.push(stream_id);
    }
    assert_eq!(stream_ids[0], stream_ids[1]);
    for (client_frames, stream_id) in frames.iter().zip(&stream_ids) {
        let mut last_pts = 0;
        for frame in client_frames {
            assert_eq!(frame.header.stream_id, *stream_id);
            assert!(frame.header.pts_us >= last_pts, "pts must not decrease");
            last_pts = frame.header.pts_us;
        }
    }
    // Both clients observe identical frames (same pts, flags, payload) for the overlap.
    let key = |frame: &MediaFrame| (frame.header.pts_us, frame.header.flags.is_param_set());
    let mut matched = 0;
    for frame_a in &frames[0] {
        if let Some(frame_b) = frames[1].iter().find(|f| key(f) == key(frame_a)) {
            assert_eq!(frame_a.header.flags, frame_b.header.flags);
            assert_eq!(frame_a.payload, frame_b.payload);
            matched += 1;
        }
    }
    assert!(matched >= 5, "clients shared only {matched} frames");
    assert_eq!(state.media.camera_metrics(CAMERA).viewer_count, 2);
    let stream_id = stream_ids[0];
    send(
        &mut a,
        json!({
            "request_id":"unsub",
            "message":{"type":"unsubscribe_stream","camera_id":CAMERA,"stream_id":stream_id}
        }),
    )
    .await;
    let unsubscribed = receive_text(&mut a).await;
    assert_eq!(unsubscribed.request_id.as_deref(), Some("unsub"));
    assert!(matches!(
        unsubscribed.message,
        WsServerMessage::StreamUnsubscribed { camera_id, stream_id: id }
            if camera_id == CAMERA && id == stream_id
    ));
    assert_eq!(state.media.camera_metrics(CAMERA).viewer_count, 1);
    b.close(None).await.unwrap();
    drop(b);
    wait_viewers(&state, 0).await;
    drop(a);
    publisher.stop().await;
    hub.shutdown().await.unwrap();
}

#[tokio::test]
async fn ws_slow_subscriber_backpressure_does_not_stall_fast_clients() {
    let dir = TempDir::new().unwrap();
    let mut config = setup(&dir, None).config.clone();
    config.subscriber_channel_capacity = 4;
    let state = Arc::new(AppState::with_backend(
        config,
        HubStore::open(&dir.path().join("slow.db")).unwrap(),
        Arc::new(MockCameraBackend),
    ));
    seed(&state).await;
    let publisher = SyntheticStreamPublisher::spawn(
        state.media.clone(),
        SyntheticStreamConfig {
            frame_interval: Duration::from_millis(5),
            gop_size: 10,
            payload_bytes: 131_072,
            ..SyntheticStreamConfig::default()
        },
    );
    let hub = spawn_hub(state.clone()).await.unwrap();
    let mut fast = connect(hub.addr, None).await.unwrap();
    let mut slow = connect(hub.addr, None).await.unwrap();
    for socket in [&mut fast, &mut slow] {
        receive(socket).await;
        send(
            socket,
            json!({"message":{"type":"subscribe_stream","camera_id":CAMERA}}),
        )
        .await;
        assert!(matches!(
            receive(socket).await.message,
            WsServerMessage::StreamSubscribed { .. }
        ));
    }
    let mut frames = Vec::new();
    tokio::time::timeout(Duration::from_secs(10), async {
        let keyframes = |frames: &[MediaFrame]| {
            frames
                .iter()
                .filter(|f: &&MediaFrame| f.header.flags.is_keyframe())
                .count()
        };
        while keyframes(&frames) < 4 || state.media.camera_metrics(CAMERA).total_dropped_frames == 0
        {
            frames.push(receive_frame(&mut fast).await);
        }
    })
    .await
    .expect("fast client must receive frames while slow client drops frames");
    assert!(frames.len() >= 30);
    let step = 5_000;
    let gop_us = 10 * step;
    let stream_id = frames[0].header.stream_id;
    let mut last_pts = frames[0].header.pts_us;
    let mut last_key_pts: Option<u64> = None;
    for frame in &frames {
        assert_eq!(frame.header.stream_id, stream_id);
        let delta = frame
            .header
            .pts_us
            .checked_sub(last_pts)
            .expect("monotonic pts");
        // Param sets share a keyframe's pts; every other frame advances exactly one interval.
        assert!(
            delta == 0 || delta == step,
            "fast client dropped frames: step {delta}"
        );
        last_pts = frame.header.pts_us;
        if frame.header.flags.is_keyframe() {
            if let Some(previous) = last_key_pts {
                assert_eq!(frame.header.pts_us - previous, gop_us, "GOP gap");
            }
            last_key_pts = Some(frame.header.pts_us);
        }
    }
    assert!(
        frames
            .iter()
            .filter(|f| f.header.flags.is_keyframe())
            .count()
            >= 3
    );
    assert!(state.media.camera_metrics(CAMERA).total_dropped_frames > 0);
    drop(slow);
    drop(fast);
    publisher.stop().await;
    hub.shutdown().await.unwrap();
}
