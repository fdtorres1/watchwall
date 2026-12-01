use std::net::SocketAddr;
use std::sync::Arc;
use std::time::{SystemTime, UNIX_EPOCH};

use axum::http::StatusCode;
use axum::response::Response;
use axum::{middleware, Json, Router};
use tokio::net::TcpListener;
use tokio::sync::oneshot;
use tokio::task::JoinHandle;
use watchwall_protocol::{ApiError, ApiErrorCode, HealthResponse};

use crate::auth::AuthConfig;
use crate::bridge::manager::BridgeSupervisor;
use crate::error::HubError;
use crate::rtsp::RtspIngestManager;
use crate::state::AppState;

pub mod api;
pub mod auth;
pub mod bridge;
pub mod config;
pub mod error;
pub mod media;
pub mod mock;
pub mod rtsp;
pub mod state;
pub mod store;
pub mod ws;

/// Build the hub's current health response using the crate version.
pub fn health_response() -> HealthResponse {
    HealthResponse::ok(env!("CARGO_PKG_VERSION"))
}

/// Current Unix epoch time in milliseconds.
pub fn now_unix_ms() -> u64 {
    SystemTime::now()
        .duration_since(UNIX_EPOCH)
        .map(|duration| duration.as_millis() as u64)
        .unwrap_or(0)
}

async fn not_found_fallback() -> Response {
    use axum::response::IntoResponse;
    HubError::NotFound("route not found".to_string()).into_response()
}

async fn method_not_allowed_fallback() -> (StatusCode, Json<ApiError>) {
    (
        StatusCode::METHOD_NOT_ALLOWED,
        Json(ApiError::new(
            ApiErrorCode::InvalidRequest,
            "method not allowed",
        )),
    )
}

/// Assemble the complete Axum router (`/api/v1/*`, `/ws`, fallback, and bearer auth middleware).
pub fn build_router(state: Arc<AppState>) -> Router {
    let auth = AuthConfig::from_hub_config(&state.config);
    Router::new()
        .merge(api::api_router())
        .merge(ws::ws_router())
        .fallback(not_found_fallback)
        .method_not_allowed_fallback(method_not_allowed_fallback)
        .layer(middleware::from_fn_with_state(
            auth,
            auth::bearer_auth_middleware,
        ))
        .with_state(state)
}

/// Handle to a running HTTP/WebSocket hub server bound to a TCP listener.
pub struct RunningHub {
    /// Actual bound socket address (useful when binding port `0`).
    pub addr: SocketAddr,
    /// Shared hub application state.
    pub state: Arc<AppState>,
    rtsp_manager: Option<RtspIngestManager>,
    bridge_supervisor: Option<BridgeSupervisor>,
    shutdown_tx: Option<oneshot::Sender<()>>,
    join_handle: Option<JoinHandle<Result<(), HubError>>>,
}

impl RunningHub {
    /// Trigger graceful shutdown and wait for the server task to finish.
    pub async fn shutdown(mut self) -> Result<(), HubError> {
        if let Some(supervisor) = self.bridge_supervisor.take() {
            supervisor.shutdown().await;
        }
        if let Some(manager) = self.rtsp_manager.take() {
            manager.shutdown().await;
        }
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
        if let Some(handle) = self.join_handle.take() {
            handle
                .await
                .map_err(|err| HubError::Internal(format!("hub server task panicked: {err}")))??;
        }
        Ok(())
    }
}

impl Drop for RunningHub {
    fn drop(&mut self) {
        if let Some(supervisor) = self.bridge_supervisor.take() {
            supervisor.cancel();
        }
        if let Some(manager) = self.rtsp_manager.take() {
            manager.cancel_all();
        }
        if let Some(tx) = self.shutdown_tx.take() {
            let _ = tx.send(());
        }
    }
}

/// Validate config, bind `state.config.bind_addr`, and spawn the Axum server.
pub async fn spawn_hub(state: Arc<AppState>) -> Result<RunningHub, HubError> {
    state
        .config
        .validate()
        .map_err(|err| HubError::InvalidRequest(err.to_string()))?;

    let rtsp_manager = if state.config.rtsp_cameras.is_empty() {
        None
    } else {
        Some(RtspIngestManager::spawn_configured(Arc::clone(&state)).await?)
    };

    let bridge_supervisor = if state.config.bridge.enabled && state.bridge_controller().is_some() {
        match BridgeSupervisor::spawn(Arc::clone(&state)) {
            Ok(supervisor) => Some(supervisor),
            Err(err) => {
                if let Some(manager) = rtsp_manager {
                    manager.shutdown().await;
                }
                return Err(err);
            }
        }
    } else {
        None
    };

    let bind_addr = state.config.bind_addr;
    let bound = TcpListener::bind(bind_addr)
        .await
        .map_err(|err| HubError::Internal(format!("bind {bind_addr}: {err}")))
        .and_then(|listener| {
            let addr = listener
                .local_addr()
                .map_err(|err| HubError::Internal(format!("read local_addr: {err}")))?;
            Ok((listener, addr))
        });
    let (listener, addr) = match bound {
        Ok(bound) => bound,
        Err(err) => {
            if let Some(supervisor) = bridge_supervisor {
                supervisor.shutdown().await;
            }
            if let Some(manager) = rtsp_manager {
                manager.shutdown().await;
            }
            return Err(err);
        }
    };

    let app = build_router(Arc::clone(&state));
    let (shutdown_tx, shutdown_rx) = oneshot::channel::<()>();

    let join_handle = tokio::spawn(async move {
        axum::serve(listener, app)
            .with_graceful_shutdown(async move {
                let _ = shutdown_rx.await;
            })
            .await
            .map_err(|err| HubError::Internal(format!("hub server error: {err}")))
    });

    Ok(RunningHub {
        addr,
        state,
        rtsp_manager,
        bridge_supervisor,
        shutdown_tx: Some(shutdown_tx),
        join_handle: Some(join_handle),
    })
}
