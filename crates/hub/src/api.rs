use std::sync::Arc;

use axum::extract::{Path, State};
use axum::http::{header, HeaderValue, StatusCode};
use axum::response::{IntoResponse, Response};
use axum::routing::{get, post};
use axum::{Json, Router};
use serde::Deserialize;
use watchwall_protocol::{
    AuthChallengeResponse, AuthChallengeSubmission, AuthStatusResponse, CameraCapability,
    CameraInfo, CameraListResponse, EventListResponse, EventQuery, HealthResponse,
    PtzCommandRequest, PtzCommandResponse, SdPlaybackSession, SdPlaybackStartRequest,
    SdPlaybackStopRequest, SdRecordingListRequest, SdRecordingListResponse,
    SnapshotRefreshResponse, StreamProfile, StreamStartRequest, StreamStartResponse,
    StreamStopRequest, StreamStopResponse,
};

use crate::error::{ApiJson, ApiQuery, HubError};
use crate::state::AppState;

/// Build the REST routes for the current hub protocol.
pub fn api_router() -> Router<Arc<AppState>> {
    Router::new()
        .route("/api/v1/health", get(health))
        .route("/api/v1/cameras", get(cameras))
        .route(
            "/api/v1/cameras/{id}/snapshot",
            get(get_snapshot).post(refresh_snapshot),
        )
        .route("/api/v1/cameras/{id}/stream/start", post(start_stream))
        .route("/api/v1/cameras/{id}/stream/stop", post(stop_stream))
        .route("/api/v1/events", get(events))
        .route("/api/v1/auth/status", get(auth_status))
        .route("/api/v1/auth/challenge", post(submit_auth_challenge))
        .route("/api/v1/cameras/{id}/ptz", post(send_ptz))
        .route("/api/v1/cameras/{id}/recordings", get(list_recordings))
        .route("/api/v1/cameras/{id}/playback/start", post(start_playback))
        .route("/api/v1/cameras/{id}/playback/stop", post(stop_playback))
}

async fn health() -> Json<HealthResponse> {
    Json(crate::health_response())
}

async fn cameras(State(state): State<Arc<AppState>>) -> Result<Json<CameraListResponse>, HubError> {
    Ok(Json(CameraListResponse {
        cameras: state.list_cameras().await?,
    }))
}

async fn get_snapshot(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Response, HubError> {
    state.require_camera(&id).await?;
    let (metadata, bytes) = state
        .store
        .get_snapshot(&id)
        .await?
        .ok_or_else(|| HubError::NotFound(format!("no cached snapshot for camera {id}")))?;

    let content_type = HeaderValue::from_str(metadata.content_type.trim())
        .ok()
        .filter(|value| !value.is_empty())
        .unwrap_or_else(|| HeaderValue::from_static("image/jpeg"));
    let mut response = bytes.into_response();
    let headers = response.headers_mut();
    headers.insert(header::CONTENT_TYPE, content_type);
    headers.insert(header::CACHE_CONTROL, HeaderValue::from_static("no-store"));
    if let Some(etag) = metadata
        .etag
        .as_deref()
        .and_then(crate::store::normalize_http_etag)
    {
        let etag = HeaderValue::from_bytes(etag.as_bytes())
            .map_err(|_| HubError::Internal("invalid cached snapshot ETag".into()))?;
        headers.insert(header::ETAG, etag);
    }
    Ok(response)
}

async fn refresh_snapshot(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
) -> Result<Json<SnapshotRefreshResponse>, HubError> {
    let camera = state.require_camera(&id).await?;
    let before_gen = state.snapshot_generation(&id).await;
    let (mut metadata, bytes) = state.backend.refresh_snapshot(&camera).await?;
    metadata.camera_id = id;
    let snapshot = state
        .record_refreshed_snapshot(metadata, bytes, before_gen)
        .await?;
    Ok(Json(SnapshotRefreshResponse { snapshot }))
}

async fn start_stream(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<StreamStartRequest>,
) -> Result<Json<StreamStartResponse>, HubError> {
    require_matching_camera_id(&id, &req.camera_id)?;
    let camera = state.require_camera(&id).await?;
    let profile = req.profile.unwrap_or(camera.preferred_profile);
    let capability = match profile {
        StreamProfile::Rtsp => CameraCapability::Rtsp,
        StreamProfile::P2P | StreamProfile::P2PHd => CameraCapability::P2P,
        StreamProfile::SdPlayback => CameraCapability::SdPlayback,
    };
    require_capability(&camera, capability)?;
    Ok(Json(
        state
            .start_camera_stream(&camera, profile, req.idle_timeout_secs)
            .await?,
    ))
}

async fn stop_stream(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<StreamStopRequest>,
) -> Result<Json<StreamStopResponse>, HubError> {
    require_matching_camera_id(&id, &req.camera_id)?;
    let camera = state.require_camera(&id).await?;
    Ok(Json(
        state.stop_camera_stream(&camera, req.stream_id).await?,
    ))
}

async fn events(
    State(state): State<Arc<AppState>>,
    ApiQuery(query): ApiQuery<EventQuery>,
) -> Result<Json<EventListResponse>, HubError> {
    let response = state
        .store
        .query_events(
            query,
            state.config.default_events_limit,
            state.config.max_events_limit,
        )
        .await?;
    Ok(Json(response))
}

async fn auth_status(State(state): State<Arc<AppState>>) -> Json<AuthStatusResponse> {
    Json(state.auth_status().await)
}

async fn submit_auth_challenge(
    State(state): State<Arc<AppState>>,
    ApiJson(submission): ApiJson<AuthChallengeSubmission>,
) -> Result<Json<AuthChallengeResponse>, HubError> {
    let response = state.backend.submit_auth_challenge(submission).await?;
    if state.bridge_controller().is_none() {
        let bridge_connected = state.auth_status().await.bridge_connected;
        state
            .set_auth_status(response.auth.clone(), bridge_connected)
            .await;
    }
    Ok(Json(response))
}

async fn send_ptz(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<PtzCommandRequest>,
) -> Result<Json<PtzCommandResponse>, HubError> {
    require_matching_camera_id(&id, &req.camera_id)?;
    let camera = state.require_camera(&id).await?;
    require_capability(&camera, CameraCapability::Ptz)?;
    Ok(Json(state.backend.send_ptz(&camera, req.command).await?))
}

#[derive(Deserialize)]
struct RecordingsQueryParams {
    from_ms: Option<u64>,
    to_ms: Option<u64>,
    limit: Option<u32>,
}

async fn list_recordings(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiQuery(params): ApiQuery<RecordingsQueryParams>,
) -> Result<Json<SdRecordingListResponse>, HubError> {
    if matches!((params.from_ms, params.to_ms), (Some(from), Some(to)) if from > to) {
        return Err(HubError::InvalidRequest(
            "from_ms must be at or before to_ms".into(),
        ));
    }
    let camera = state.require_camera(&id).await?;
    require_capability(&camera, CameraCapability::SdPlayback)?;
    let request = SdRecordingListRequest {
        camera_id: id,
        from_ms: params.from_ms,
        to_ms: params.to_ms,
        limit: params.limit,
    };
    Ok(Json(
        state.backend.list_sd_recordings(&camera, request).await?,
    ))
}

async fn start_playback(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<SdPlaybackStartRequest>,
) -> Result<Json<SdPlaybackSession>, HubError> {
    require_matching_camera_id(&id, &req.camera_id)?;
    let camera = state.require_camera(&id).await?;
    require_capability(&camera, CameraCapability::SdPlayback)?;
    let (session, _) = state.start_sd_playback_session(&camera, req, false).await?;
    Ok(Json(session))
}

async fn stop_playback(
    State(state): State<Arc<AppState>>,
    Path(id): Path<String>,
    ApiJson(req): ApiJson<SdPlaybackStopRequest>,
) -> Result<StatusCode, HubError> {
    require_matching_camera_id(&id, &req.camera_id)?;
    let camera = state.require_camera(&id).await?;
    require_capability(&camera, CameraCapability::SdPlayback)?;
    state.stop_sd_playback_session(&camera, req).await?;
    Ok(StatusCode::NO_CONTENT)
}

fn require_matching_camera_id(path_id: &str, body_id: &str) -> Result<(), HubError> {
    if path_id != body_id {
        return Err(HubError::InvalidRequest(
            "body camera_id must match the path camera ID".into(),
        ));
    }
    Ok(())
}

fn require_capability(camera: &CameraInfo, capability: CameraCapability) -> Result<(), HubError> {
    if !camera.has_capability(capability) {
        return Err(HubError::UnsupportedCapability(format!(
            "camera {} does not support {capability:?}",
            camera.id
        )));
    }
    Ok(())
}

#[cfg(test)]
mod tests {
    use super::*;
    use axum::body::{to_bytes, Body};
    use axum::http::{Method, Request};
    use serde::de::DeserializeOwned;
    use serde_json::json;
    use tower::ServiceExt;
    use watchwall_protocol::{ApiError, ApiErrorCode, AuthState, EventKind, EventRecord};

    use crate::config::HubConfig;
    use crate::mock::{default_mock_cameras, synthetic_jpeg};
    use crate::state::{CameraBackend, MockCameraBackend, UnbridgedBackend};
    use crate::store::HubStore;

    const WIRED: &str = "cam-living-room";

    async fn setup(backend: impl CameraBackend + 'static) -> (Router, Arc<AppState>) {
        let state = Arc::new(AppState::with_backend(
            HubConfig::default(),
            HubStore::open_in_memory().unwrap(),
            Arc::new(backend),
        ));
        for camera in default_mock_cameras() {
            state.register_camera(camera).await.unwrap();
        }
        (api_router().with_state(state.clone()), state)
    }

    async fn request(app: &Router, method: Method, path: &str, json: Option<String>) -> Response {
        let mut req = Request::builder().method(method).uri(path);
        let body = if let Some(json) = json {
            req = req.header(header::CONTENT_TYPE, "application/json");
            Body::from(json)
        } else {
            Body::empty()
        };
        app.clone().oneshot(req.body(body).unwrap()).await.unwrap()
    }

    async fn response_json<T: DeserializeOwned>(response: Response, status: StatusCode) -> T {
        assert_eq!(response.status(), status);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "application/json");
        let bytes = to_bytes(response.into_body(), 64 * 1024).await.unwrap();
        serde_json::from_slice(&bytes).unwrap()
    }

    #[tokio::test]
    async fn health_cameras_and_auth_status() {
        let (app, _) = setup(MockCameraBackend).await;
        let response = request(&app, Method::GET, "/api/v1/health", None).await;
        assert_eq!(
            response_json::<HealthResponse>(response, StatusCode::OK).await,
            crate::health_response()
        );

        let response = request(&app, Method::GET, "/api/v1/cameras", None).await;
        let list: CameraListResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(list.cameras.len(), default_mock_cameras().len());
        assert!(list.cameras.iter().any(|camera| camera.id == WIRED));

        let response = request(&app, Method::GET, "/api/v1/auth/status", None).await;
        let status: AuthStatusResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(status.auth, AuthState::Unconfigured);
        assert!(!status.bridge_connected);
    }

    #[tokio::test]
    async fn refresh_snapshot_then_serve_cached_bytes_with_unbridged_backend() {
        let (app, state) = setup(MockCameraBackend).await;
        let path = "/api/v1/cameras/cam-living-room/snapshot";
        let response = request(&app, Method::POST, path, None).await;
        let refresh: SnapshotRefreshResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(refresh.snapshot.camera_id, WIRED);
        let expected_bytes =
            synthetic_jpeg(&format!("mock-{WIRED}-{}", refresh.snapshot.captured_at_ms));
        assert_eq!(refresh.snapshot.byte_len, expected_bytes.len() as u64);

        let cache_only_app = api_router().with_state(Arc::new(AppState::new(
            HubConfig::default(),
            state.store.clone(),
        )));
        let response = request(&cache_only_app, Method::GET, path, None).await;
        assert_eq!(response.status(), StatusCode::OK);
        assert_eq!(response.headers()[header::CONTENT_TYPE], "image/jpeg");
        assert_eq!(response.headers()[header::CACHE_CONTROL], "no-store");
        assert_eq!(
            response.headers()[header::ETAG],
            refresh.snapshot.etag.as_deref().unwrap()
        );
        let bytes = to_bytes(response.into_body(), 64 * 1024).await.unwrap();
        assert_eq!(bytes.as_ref(), expected_bytes);
    }

    #[tokio::test]
    async fn starts_preferred_stream_and_stops_it_by_id() {
        let (app, _) = setup(MockCameraBackend).await;
        let response = request(
            &app,
            Method::POST,
            "/api/v1/cameras/cam-porch-solar/stream/start",
            Some(json!({ "camera_id": "cam-porch-solar" }).to_string()),
        )
        .await;
        let start: StreamStartResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(start.camera_id, "cam-porch-solar");
        assert_eq!(start.profile, StreamProfile::P2PHd);
        assert_eq!(start.state, watchwall_protocol::StreamState::Waking);

        let response = request(
            &app,
            Method::POST,
            "/api/v1/cameras/cam-porch-solar/stream/stop",
            Some(json!({ "camera_id": start.camera_id, "stream_id": start.stream_id }).to_string()),
        )
        .await;
        let stop: StreamStopResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(stop.camera_id, "cam-porch-solar");
        assert!(stop.stopped);
        assert_eq!(stop.active_viewers, 0);
    }

    #[tokio::test]
    async fn queries_events_and_delegates_ptz_and_recordings() {
        let (app, state) = setup(MockCameraBackend).await;
        let event = state
            .record_event(EventRecord {
                id: "synthetic-event".into(),
                camera_id: WIRED.into(),
                kind: EventKind::Motion,
                occurred_at_ms: 100,
                duration_ms: None,
                label: None,
                confidence: None,
                thumbnail_url: None,
                recording_id: None,
                acknowledged: false,
            })
            .await
            .unwrap();
        let response = request(
            &app,
            Method::GET,
            "/api/v1/events?camera_id=cam-living-room&kind=motion&limit=1",
            None,
        )
        .await;
        let events: EventListResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(events.events, vec![event]);

        let response = request(
            &app,
            Method::POST,
            "/api/v1/cameras/cam-living-room/ptz",
            Some(json!({ "camera_id": WIRED, "command": { "action": "stop" } }).to_string()),
        )
        .await;
        let ptz: PtzCommandResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(ptz.camera_id, WIRED);
        assert!(ptz.accepted);

        let response = request(
            &app,
            Method::GET,
            "/api/v1/cameras/cam-living-room/recordings?from_ms=100&to_ms=200&limit=1",
            None,
        )
        .await;
        let recordings: SdRecordingListResponse = response_json(response, StatusCode::OK).await;
        assert_eq!(recordings.camera_id, WIRED);
        assert!(recordings.recordings.is_empty());
    }

    #[tokio::test]
    async fn camera_routes_return_protocol_errors() {
        let (app, _) = setup(UnbridgedBackend).await;
        let cases = [
            (
                Method::POST,
                "/api/v1/cameras/cam-living-room/stream/start",
                Some(json!({ "camera_id": "cam-kitchen" }).to_string()),
                StatusCode::BAD_REQUEST,
                ApiErrorCode::InvalidRequest,
            ),
            (
                Method::GET,
                "/api/v1/cameras/unknown/snapshot",
                None,
                StatusCode::NOT_FOUND,
                ApiErrorCode::NotFound,
            ),
            (
                Method::GET,
                "/api/v1/cameras/cam-living-room/snapshot",
                None,
                StatusCode::NOT_FOUND,
                ApiErrorCode::NotFound,
            ),
            (
                Method::POST,
                "/api/v1/cameras/cam-porch-solar/stream/start",
                Some(json!({ "camera_id": "cam-porch-solar", "profile": "rtsp" }).to_string()),
                StatusCode::UNPROCESSABLE_ENTITY,
                ApiErrorCode::UnsupportedCapability,
            ),
            (
                Method::POST,
                "/api/v1/cameras/cam-porch-solar/ptz",
                Some(
                    json!({ "camera_id": "cam-porch-solar", "command": { "action": "stop" } })
                        .to_string(),
                ),
                StatusCode::UNPROCESSABLE_ENTITY,
                ApiErrorCode::UnsupportedCapability,
            ),
            (
                Method::POST,
                "/api/v1/cameras/cam-living-room/stream/start",
                Some("{".into()),
                StatusCode::BAD_REQUEST,
                ApiErrorCode::InvalidRequest,
            ),
            (
                Method::GET,
                "/api/v1/cameras/cam-living-room/recordings?limit=invalid",
                None,
                StatusCode::BAD_REQUEST,
                ApiErrorCode::InvalidRequest,
            ),
            (
                Method::POST,
                "/api/v1/cameras/cam-living-room/snapshot",
                None,
                StatusCode::SERVICE_UNAVAILABLE,
                ApiErrorCode::BridgeUnavailable,
            ),
        ];
        for (method, path, body, status, code) in cases {
            let response = request(&app, method, path, body).await;
            let error: ApiError = response_json(response, status).await;
            assert_eq!(error.code, code, "{path}");
        }
    }
}
