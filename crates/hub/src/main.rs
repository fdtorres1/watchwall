use std::process::ExitCode;
use std::sync::Arc;

use tokio::net::TcpListener;
use tracing_subscriber::filter::filter_fn;
use tracing_subscriber::prelude::*;
use tracing_subscriber::EnvFilter;
use watchwall_hub::config::HubConfig;
use watchwall_hub::rtsp::RtspIngestManager;
use watchwall_hub::state::{AppState, MockCameraBackend};
use watchwall_hub::store::HubStore;
use watchwall_hub::{build_router, health_response};

#[tokio::main]
async fn main() -> ExitCode {
    let args: Vec<String> = std::env::args().collect();
    if args.iter().any(|arg| arg == "--version" || arg == "-V") {
        let health = health_response();
        println!(
            "watchwall-hub {} (protocol v{})",
            health.version, health.protocol_version
        );
        return ExitCode::SUCCESS;
    }

    let filter = EnvFilter::try_from_default_env().unwrap_or_else(|_| EnvFilter::new("info"));
    // Only the hub's RTSP diagnostics have passed through credential redaction.
    let _ = tracing_subscriber::registry()
        .with(filter_fn(|metadata| {
            let target = metadata.target();
            target != "retina" && !target.starts_with("retina::")
        }))
        .with(filter)
        .with(tracing_subscriber::fmt::layer())
        .try_init();

    if let Err(err) = run(&args).await {
        eprintln!("watchwall-hub error: {err}");
        return ExitCode::FAILURE;
    }
    ExitCode::SUCCESS
}

async fn run(args: &[String]) -> Result<(), String> {
    let mut config = HubConfig::from_env().map_err(|err| err.to_string())?;
    if args.iter().any(|arg| arg == "--mock-streams") {
        config.mock_streams = true;
    }
    config.validate().map_err(|err| err.to_string())?;

    let store = HubStore::open(&config.database_path()).map_err(|err| err.to_string())?;
    let state = if config.mock_streams {
        Arc::new(AppState::with_backend(
            config,
            store,
            Arc::new(MockCameraBackend),
        ))
    } else {
        Arc::new(AppState::new(config, store))
    };

    let mock_publishers = if state.config.mock_streams {
        state
            .seed_mock_data()
            .await
            .map_err(|err| err.to_string())?
    } else {
        Vec::new()
    };

    let listener = TcpListener::bind(state.config.bind_addr)
        .await
        .map_err(|err| format!("failed to bind {}: {err}", state.config.bind_addr))?;
    let local_addr = listener
        .local_addr()
        .map_err(|err| format!("failed to read listener address: {err}"))?;

    let rtsp_manager = if state.config.rtsp_cameras.is_empty() {
        None
    } else {
        Some(
            RtspIngestManager::spawn_configured(Arc::clone(&state))
                .await
                .map_err(|err| err.to_string())?,
        )
    };

    tracing::info!(
        bind_addr = %local_addr,
        auth_enabled = state.config.requires_auth(),
        mock_streams = state.config.mock_streams,
        rtsp_cameras = state.config.rtsp_cameras.len(),
        data_dir = %state.config.data_dir.display(),
        "watchwall-hub listening"
    );

    let app = build_router(Arc::clone(&state));
    let serve_result = axum::serve(listener, app)
        .with_graceful_shutdown(async move {
            shutdown_signal().await;
            if let Some(manager) = rtsp_manager {
                manager.shutdown().await;
            }
        })
        .await
        .map_err(|err| format!("server exited with error: {err}"));

    for publisher in mock_publishers {
        publisher.stop().await;
    }

    serve_result
}

async fn shutdown_signal() {
    let ctrl_c = async {
        let _ = tokio::signal::ctrl_c().await;
    };

    #[cfg(unix)]
    let terminate = async {
        match tokio::signal::unix::signal(tokio::signal::unix::SignalKind::terminate()) {
            Ok(mut sigterm) => {
                let _ = sigterm.recv().await;
            }
            Err(_) => std::future::pending::<()>().await,
        }
    };

    #[cfg(not(unix))]
    let terminate = std::future::pending::<()>();

    tokio::select! {
        _ = ctrl_c => {}
        _ = terminate => {}
    }

    tracing::info!("shutdown signal received; stopping watchwall-hub");
}

#[cfg(test)]
mod tests {
    use super::*;
    use watchwall_protocol::PROTOCOL_VERSION;

    #[test]
    fn hub_health_response_matches_crate_and_protocol() {
        let health = health_response();
        assert_eq!(health.status, "ok");
        assert_eq!(health.version, env!("CARGO_PKG_VERSION"));
        assert_eq!(health.protocol_version, PROTOCOL_VERSION);
    }
}
