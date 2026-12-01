use std::process::ExitCode;
use std::sync::Arc;

use tokio::net::TcpListener;
use tracing_subscriber::filter::filter_fn;
use tracing_subscriber::prelude::*;
use tracing_subscriber::EnvFilter;
use watchwall_hub::bridge::manager::BridgeSupervisor;
use watchwall_hub::config::HubConfig;
use watchwall_hub::rtsp::RtspIngestManager;
use watchwall_hub::state::{AppState, MockCameraBackend};
use watchwall_hub::store::HubStore;
use watchwall_hub::{build_router, health_response};

fn allow_log_target(target: &str) -> bool {
    !matches!(
        target.split("::").next(),
        Some("retina" | "tungstenite" | "tokio_tungstenite")
    )
}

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
    // Transport traces can contain RTSP credentials and WebSocket payloads.
    let _ = tracing_subscriber::registry()
        .with(filter_fn(|metadata| allow_log_target(metadata.target())))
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

    let bridge_supervisor = if !state.config.mock_streams && state.config.bridge.enabled {
        Some(BridgeSupervisor::spawn(Arc::clone(&state)).map_err(|err| err.to_string())?)
    } else {
        None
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
            if let Some(supervisor) = bridge_supervisor {
                supervisor.shutdown().await;
            }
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
    use futures_util::{SinkExt, StreamExt};
    use std::io::{self, Write};
    use std::sync::Mutex;
    use std::time::Duration;
    use tokio_tungstenite::{accept_async, tungstenite::Message};
    use watchwall_hub::bridge::client::{validate_loopback_ipc_url, IpcSession};
    use watchwall_protocol::{
        AuthChallengeSubmission, AuthState, BridgeToHubEnvelope, BridgeToHubMessage,
        HubToBridgeEnvelope, HubToBridgeMessage, PROTOCOL_VERSION,
    };

    #[derive(Clone, Default)]
    struct Capture(Arc<Mutex<Vec<u8>>>);

    impl Write for Capture {
        fn write(&mut self, bytes: &[u8]) -> io::Result<usize> {
            self.0.lock().unwrap().extend_from_slice(bytes);
            Ok(bytes.len())
        }

        fn flush(&mut self) -> io::Result<()> {
            Ok(())
        }
    }

    #[tokio::test]
    async fn trace_logs_omit_ipc_challenge_answers_and_codes() {
        for target in ["retina", "tungstenite", "tokio_tungstenite"] {
            assert!(!allow_log_target(target));
            assert!(!allow_log_target(&format!("{target}::transport")));
            assert!(allow_log_target(&format!("{target}_other")));
        }
        let capture = Capture::default();
        let writer = capture.clone();
        tracing_subscriber::registry()
            .with(filter_fn(|metadata| allow_log_target(metadata.target())))
            .with(EnvFilter::new("trace"))
            .with(tracing_subscriber::fmt::layer().with_writer(move || writer.clone()))
            .try_init()
            .unwrap();

        const ANSWER: &str = "synthetic-captcha-answer";
        const CODE: &str = "901263";
        const DEADLINE: Duration = Duration::from_secs(3);
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint =
            validate_loopback_ipc_url(&format!("ws://{}/ipc", listener.local_addr().unwrap()))
                .unwrap();
        let peer = tokio::spawn(async move {
            let mut socket = accept_async(listener.accept().await.unwrap().0)
                .await
                .unwrap();
            let ready = BridgeToHubEnvelope::new(
                None,
                BridgeToHubMessage::Ready {
                    bridge_version: "fixture".into(),
                    protocol_version: PROTOCOL_VERSION,
                    auth: AuthState::Unconfigured,
                    cameras: Vec::new(),
                },
            );
            socket
                .send(Message::Text(serde_json::to_string(&ready).unwrap().into()))
                .await
                .unwrap();
            for expected in [ANSWER, CODE] {
                let text = socket.next().await.unwrap().unwrap().into_text().unwrap();
                assert!(text.contains(expected));
                let request: HubToBridgeEnvelope = serde_json::from_str(&text).unwrap();
                assert!(matches!(
                    request.message,
                    HubToBridgeMessage::SubmitAuthChallenge { .. }
                ));
                let reply = BridgeToHubEnvelope::new(
                    request.request_id,
                    BridgeToHubMessage::AuthStateChanged {
                        auth: AuthState::Unconfigured,
                        updated_at_ms: 0,
                    },
                );
                socket
                    .send(Message::Text(serde_json::to_string(&reply).unwrap().into()))
                    .await
                    .unwrap();
            }
        });
        let (session, _) = IpcSession::connect(&endpoint, DEADLINE, Arc::new(|_| {}))
            .await
            .unwrap();
        for submission in [
            AuthChallengeSubmission::Captcha {
                challenge_id: "fixture-captcha".into(),
                answer: ANSWER.into(),
            },
            AuthChallengeSubmission::TwoFactor {
                challenge_id: "fixture-2fa".into(),
                code: CODE.into(),
            },
        ] {
            session
                .client
                .request(
                    HubToBridgeMessage::SubmitAuthChallenge { submission },
                    DEADLINE,
                )
                .await
                .unwrap();
        }
        tokio::time::timeout(DEADLINE, peer).await.unwrap().unwrap();
        tracing::trace!("challenge IPC test completed");
        let bytes = capture.0.lock().unwrap();
        let logs = String::from_utf8_lossy(&bytes);
        assert!(logs.contains("challenge IPC test completed"));
        assert!(!logs.contains(ANSWER));
        assert!(!logs.contains(CODE));
    }

    #[test]
    fn hub_health_response_matches_crate_and_protocol() {
        let health = health_response();
        assert_eq!(health.status, "ok");
        assert_eq!(health.version, env!("CARGO_PKG_VERSION"));
        assert_eq!(health.protocol_version, PROTOCOL_VERSION);
    }
}
