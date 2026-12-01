use std::collections::HashSet;
use std::net::SocketAddr;
use std::path::PathBuf;
use std::time::Duration;
use std::{fmt, fs};

use serde::{Deserialize, Serialize};
use thiserror::Error;
use watchwall_protocol::{
    CameraCapability, CameraInfo, PowerMode, StreamProfile, StreamState, StreamTelemetry,
    DEFAULT_BRIDGE_IPC_HOST, DEFAULT_BRIDGE_IPC_PATH, DEFAULT_BRIDGE_IPC_PORT,
    DEFAULT_HUB_BIND_ADDR,
};

use crate::bridge::client::validate_loopback_ipc_url;
use crate::rtsp::{parse_rtsp_target, redact_rtsp_url};

const RTSP_CAMERAS_JSON: &str = "WATCHWALL_RTSP_CAMERAS_JSON";
const RTSP_CAMERAS_FILE: &str = "WATCHWALL_RTSP_CAMERAS_FILE";

/// Default local data directory used for SQLite persistence.
pub const DEFAULT_DATA_DIR: &str = "./local/data";
/// Default bounded per-subscriber media channel capacity.
pub const DEFAULT_SUBSCRIBER_CHANNEL_CAPACITY: usize = 64;
/// Default maximum number of frames retained per camera GOP cache.
pub const DEFAULT_MAX_GOP_FRAMES: usize = 256;
/// Default maximum byte budget retained per camera GOP cache (16 MiB).
pub const DEFAULT_MAX_GOP_BYTES: usize = 16 * 1024 * 1024;
/// Default page size for event timeline queries.
pub const DEFAULT_EVENTS_LIMIT: u32 = 50;
/// Maximum page size allowed for event timeline queries.
pub const MAX_EVENTS_LIMIT: u32 = 200;

/// Configuration validation and parsing errors.
#[derive(Debug, Error, Clone, PartialEq, Eq)]
pub enum ConfigError {
    /// Failed to parse `WATCHWALL_HUB_BIND` as a socket address.
    #[error("invalid WATCHWALL_HUB_BIND socket address '{value}': {reason}")]
    InvalidBindAddr {
        /// Raw string value.
        value: String,
        /// Parse error message.
        reason: String,
    },
    /// Non-loopback binding was requested without configuring `WATCHWALL_AUTH_TOKEN`.
    #[error("refusing to bind non-loopback address {0} without WATCHWALL_AUTH_TOKEN configured")]
    AuthTokenRequiredForNonLoopback(SocketAddr),
    /// Another numeric or boolean configuration setting is invalid.
    #[error("invalid configuration setting '{key}': {reason}")]
    InvalidSetting {
        /// Setting key or field name.
        key: &'static str,
        /// Validation failure description.
        reason: String,
    },
}

/// Transport used for RTP packets in an RTSP session.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum RtspTransport {
    /// RTP interleaved over the RTSP TCP connection.
    #[default]
    Tcp,
    /// RTP sent directly over UDP.
    Udp,
}

/// Settings for a wired camera backed by a direct RTSP session.
#[derive(Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct RtspCameraConfig {
    /// Stable hub camera identifier.
    pub id: String,
    /// Display name, falling back to the identifier when blank.
    #[serde(default)]
    pub name: String,
    /// Optional camera model.
    #[serde(default)]
    pub model: Option<String>,
    /// RTSP endpoint, optionally including embedded credentials.
    pub rtsp_url: String,
    /// Explicit username override.
    #[serde(default)]
    pub username: Option<String>,
    /// Explicit password override.
    #[serde(default)]
    pub password: Option<String>,
    /// Transport for this camera's media.
    #[serde(default)]
    pub transport: RtspTransport,
    /// Whether to ingest audio when available.
    #[serde(default = "default_true")]
    pub include_audio: bool,
    /// Whether to enable this camera.
    #[serde(default = "default_true")]
    pub enabled: bool,
    /// Additional features that the camera supports.
    #[serde(default)]
    pub extra_capabilities: Vec<CameraCapability>,
}

fn default_true() -> bool {
    true
}

impl fmt::Debug for RtspCameraConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        f.debug_struct("RtspCameraConfig")
            .field("id", &self.id)
            .field("name", &self.name)
            .field("model", &self.model)
            .field("rtsp_url", &self.redacted_url())
            .field("username", &self.username.as_ref().map(|_| "<redacted>"))
            .field("password", &self.password.as_ref().map(|_| "<redacted>"))
            .field("transport", &self.transport)
            .field("include_audio", &self.include_audio)
            .field("enabled", &self.enabled)
            .field("extra_capabilities", &self.extra_capabilities)
            .finish()
    }
}

impl RtspCameraConfig {
    /// Returns an endpoint suitable for diagnostic output.
    pub fn redacted_url(&self) -> String {
        redact_rtsp_url(&self.rtsp_url)
    }

    /// Builds the hub's public camera record without connection credentials.
    pub fn to_camera_info(&self) -> CameraInfo {
        let mut capabilities = vec![CameraCapability::Rtsp];
        for &capability in &self.extra_capabilities {
            if !capabilities.contains(&capability) {
                capabilities.push(capability);
            }
        }
        CameraInfo {
            id: self.id.clone(),
            name: if self.name.trim().is_empty() {
                self.id.clone()
            } else {
                self.name.clone()
            },
            model: self.model.clone(),
            power_mode: PowerMode::Wired,
            capabilities,
            preferred_profile: StreamProfile::Rtsp,
            stream: StreamTelemetry {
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
            },
            battery_solar: None,
            last_snapshot_at_ms: None,
            idle_sleep_timeout_secs: None,
            enabled: self.enabled,
        }
    }
}

/// Shared timing and health thresholds for direct RTSP ingest.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct RtspIngestConfig {
    /// Maximum time to establish and start a session.
    pub connect_timeout: Duration,
    /// Maximum time to wait for the next media item.
    pub read_timeout: Duration,
    /// Delay after the first failure.
    pub initial_backoff: Duration,
    /// Maximum retry delay.
    pub max_backoff: Duration,
    /// Consecutive failures before the stream is marked offline.
    pub offline_after_failures: u32,
    /// Interval between periodic telemetry updates.
    pub telemetry_interval: Duration,
    /// Maximum time to wait for RTSP teardown.
    pub teardown_timeout: Duration,
}

impl Default for RtspIngestConfig {
    fn default() -> Self {
        Self {
            connect_timeout: Duration::from_secs(10),
            read_timeout: Duration::from_secs(15),
            initial_backoff: Duration::from_secs(1),
            max_backoff: Duration::from_secs(30),
            offline_after_failures: 3,
            telemetry_interval: Duration::from_secs(2),
            teardown_timeout: Duration::from_secs(2),
        }
    }
}

impl RtspIngestConfig {
    fn validate(&self) -> Result<(), ConfigError> {
        for (key, duration) in [
            ("rtsp_ingest.connect_timeout", self.connect_timeout),
            ("rtsp_ingest.read_timeout", self.read_timeout),
            ("rtsp_ingest.initial_backoff", self.initial_backoff),
            ("rtsp_ingest.max_backoff", self.max_backoff),
            ("rtsp_ingest.telemetry_interval", self.telemetry_interval),
            ("rtsp_ingest.teardown_timeout", self.teardown_timeout),
        ] {
            if duration.is_zero() {
                return Err(invalid_setting(key, "must be greater than zero"));
            }
        }
        if self.max_backoff < self.initial_backoff {
            return Err(invalid_setting(
                "rtsp_ingest.max_backoff",
                "must be at least initial_backoff",
            ));
        }
        if self.offline_after_failures == 0 {
            return Err(invalid_setting(
                "rtsp_ingest.offline_after_failures",
                "must be greater than zero",
            ));
        }
        Ok(())
    }
}

/// Local sidecar transport, launch settings, and supervision time limits.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct BridgeSupervisorConfig {
    pub enabled: bool,
    pub spawn: bool,
    pub ipc_url: String,
    pub command: PathBuf,
    pub args: Vec<String>,
    pub working_dir: Option<PathBuf>,
    pub connect_timeout: Duration,
    pub startup_timeout: Duration,
    pub request_timeout: Duration,
    pub heartbeat_interval: Duration,
    pub heartbeat_timeout: Duration,
    pub initial_backoff: Duration,
    pub max_backoff: Duration,
    pub shutdown_timeout: Duration,
    pub default_battery_idle_timeout: Duration,
    pub wired_p2p_idle_timeout: Duration,
}

impl Default for BridgeSupervisorConfig {
    fn default() -> Self {
        Self {
            enabled: false,
            spawn: true,
            ipc_url: format!(
                "ws://{DEFAULT_BRIDGE_IPC_HOST}:{DEFAULT_BRIDGE_IPC_PORT}{DEFAULT_BRIDGE_IPC_PATH}"
            ),
            command: PathBuf::from("node"),
            args: vec!["local/bridge/dist/index.js".to_string()],
            working_dir: None,
            connect_timeout: Duration::from_secs(5),
            startup_timeout: Duration::from_secs(15),
            request_timeout: Duration::from_secs(20),
            heartbeat_interval: Duration::from_secs(15),
            heartbeat_timeout: Duration::from_secs(5),
            initial_backoff: Duration::from_secs(1),
            max_backoff: Duration::from_secs(30),
            shutdown_timeout: Duration::from_secs(5),
            default_battery_idle_timeout: Duration::from_secs(60),
            wired_p2p_idle_timeout: Duration::from_secs(10),
        }
    }
}

impl BridgeSupervisorConfig {
    fn from_lookup(lookup: &impl Fn(&str) -> Option<String>) -> Result<Self, ConfigError> {
        let mut config = Self::default();
        let nonempty = |key| {
            lookup(key)
                .map(|value| value.trim().to_owned())
                .filter(|value| !value.is_empty())
        };

        for (key, setting) in [
            ("WATCHWALL_BRIDGE_ENABLED", &mut config.enabled),
            ("WATCHWALL_BRIDGE_SPAWN", &mut config.spawn),
        ] {
            if let Some(value) = nonempty(key) {
                *setting = parse_bool(key, &value)?;
            }
        }

        if let Some(url) = nonempty("WATCHWALL_BRIDGE_IPC_URL") {
            config.ipc_url = url;
        } else {
            let host = nonempty("WATCHWALL_BRIDGE_HOST");
            let port = nonempty("WATCHWALL_BRIDGE_PORT");
            let path = nonempty("WATCHWALL_BRIDGE_PATH");
            if host.is_some() || port.is_some() || path.is_some() {
                let host = host.as_deref().unwrap_or(DEFAULT_BRIDGE_IPC_HOST);
                let host = match host.to_ascii_lowercase().as_str() {
                    "::1" => "[::1]",
                    "[::1]" | "127.0.0.1" | "localhost" => host,
                    _ => {
                        return Err(invalid_setting(
                            "WATCHWALL_BRIDGE_HOST",
                            "must have a loopback host",
                        ));
                    }
                };
                let port = match port {
                    Some(value) => value.parse::<u16>().map_err(|_| {
                        invalid_setting("WATCHWALL_BRIDGE_PORT", "must be a u16 port number")
                    })?,
                    None => DEFAULT_BRIDGE_IPC_PORT,
                };
                let path = path.as_deref().unwrap_or(DEFAULT_BRIDGE_IPC_PATH);
                if !path.starts_with('/') {
                    return Err(invalid_setting(
                        "WATCHWALL_BRIDGE_PATH",
                        "must start with /",
                    ));
                }
                config.ipc_url = format!("ws://{host}:{port}{path}");
            }
        }

        if let Some(command) = lookup("WATCHWALL_BRIDGE_COMMAND") {
            config.command = PathBuf::from(command.trim());
        }
        if let Some(entrypoint) = nonempty("WATCHWALL_BRIDGE_ENTRYPOINT") {
            config.args = vec![entrypoint];
        }
        config.working_dir = nonempty("WATCHWALL_BRIDGE_WORKDIR").map(PathBuf::from);

        for (key, setting) in [
            (
                "WATCHWALL_BRIDGE_BATTERY_IDLE_TIMEOUT_SECS",
                &mut config.default_battery_idle_timeout,
            ),
            (
                "WATCHWALL_BRIDGE_WIRED_P2P_IDLE_TIMEOUT_SECS",
                &mut config.wired_p2p_idle_timeout,
            ),
        ] {
            if let Some(value) = nonempty(key) {
                *setting = Duration::from_secs(value.parse().map_err(|_| {
                    invalid_setting(key, "must be an unsigned integer number of seconds")
                })?);
            }
        }
        Ok(config)
    }

    /// Validate the local transport and supervision settings, including when disabled.
    pub fn validate(&self) -> Result<(), ConfigError> {
        validate_loopback_ipc_url(&self.ipc_url)
            .map_err(|reason| invalid_setting("bridge.ipc_url", reason))?;
        for (key, duration) in [
            ("bridge.connect_timeout", self.connect_timeout),
            ("bridge.startup_timeout", self.startup_timeout),
            ("bridge.request_timeout", self.request_timeout),
            ("bridge.heartbeat_interval", self.heartbeat_interval),
            ("bridge.heartbeat_timeout", self.heartbeat_timeout),
            ("bridge.initial_backoff", self.initial_backoff),
            ("bridge.max_backoff", self.max_backoff),
            ("bridge.shutdown_timeout", self.shutdown_timeout),
        ] {
            if duration.is_zero() {
                return Err(invalid_setting(key, "must be greater than zero"));
            }
        }
        if self.max_backoff < self.initial_backoff {
            return Err(invalid_setting(
                "bridge.max_backoff",
                "must be at least initial_backoff",
            ));
        }
        if self.enabled && self.spawn && self.command.as_os_str().is_empty() {
            return Err(invalid_setting("bridge.command", "must not be empty"));
        }
        Ok(())
    }
}

/// Runtime configuration for `watchwall-hub`.
#[derive(Clone, PartialEq, Eq)]
pub struct HubConfig {
    /// Listener bind address (defaults to `127.0.0.1:8791`).
    pub bind_addr: SocketAddr,
    /// Optional bearer auth token (required when binding non-loopback addresses).
    pub auth_token: Option<String>,
    /// Directory where SQLite database and hub state files live.
    pub data_dir: PathBuf,
    /// Enable synthetic mock cameras and stream publisher on startup.
    pub mock_streams: bool,
    /// Per-subscriber media channel capacity for backpressure/drop behavior.
    pub subscriber_channel_capacity: usize,
    /// Maximum frames retained per camera in the GOP cache.
    pub max_gop_frames: usize,
    /// Maximum total bytes retained per camera in the GOP cache.
    pub max_gop_bytes: usize,
    /// Default page size for `GET /api/v1/events`.
    pub default_events_limit: u32,
    /// Maximum page size for `GET /api/v1/events`.
    pub max_events_limit: u32,
    /// Cameras to ingest via direct RTSP sessions.
    pub rtsp_cameras: Vec<RtspCameraConfig>,
    /// Timing and health thresholds for RTSP ingest.
    pub rtsp_ingest: RtspIngestConfig,
    /// Settings for the loopback bridge and its managed process.
    pub bridge: BridgeSupervisorConfig,
}

impl fmt::Debug for HubConfig {
    fn fmt(&self, f: &mut fmt::Formatter<'_>) -> fmt::Result {
        let redacted_token = self.auth_token.as_ref().map(|_| "<redacted>");
        f.debug_struct("HubConfig")
            .field("bind_addr", &self.bind_addr)
            .field("auth_token", &redacted_token)
            .field("data_dir", &self.data_dir)
            .field("mock_streams", &self.mock_streams)
            .field(
                "subscriber_channel_capacity",
                &self.subscriber_channel_capacity,
            )
            .field("max_gop_frames", &self.max_gop_frames)
            .field("max_gop_bytes", &self.max_gop_bytes)
            .field("default_events_limit", &self.default_events_limit)
            .field("max_events_limit", &self.max_events_limit)
            .field("rtsp_cameras", &self.rtsp_cameras)
            .field("rtsp_ingest", &self.rtsp_ingest)
            .field("bridge", &self.bridge)
            .finish()
    }
}

impl Default for HubConfig {
    fn default() -> Self {
        let bind_addr = DEFAULT_HUB_BIND_ADDR
            .parse()
            .expect("DEFAULT_HUB_BIND_ADDR must be a valid SocketAddr");
        Self {
            bind_addr,
            auth_token: None,
            data_dir: PathBuf::from(DEFAULT_DATA_DIR),
            mock_streams: false,
            subscriber_channel_capacity: DEFAULT_SUBSCRIBER_CHANNEL_CAPACITY,
            max_gop_frames: DEFAULT_MAX_GOP_FRAMES,
            max_gop_bytes: DEFAULT_MAX_GOP_BYTES,
            default_events_limit: DEFAULT_EVENTS_LIMIT,
            max_events_limit: MAX_EVENTS_LIMIT,
            rtsp_cameras: Vec::new(),
            rtsp_ingest: RtspIngestConfig::default(),
            bridge: BridgeSupervisorConfig::default(),
        }
    }
}

impl HubConfig {
    /// Load configuration from process environment variables and validate it.
    pub fn from_env() -> Result<Self, ConfigError> {
        Self::from_lookup(|key| std::env::var(key).ok())
    }

    /// Load configuration using a custom environment variable lookup closure.
    pub fn from_lookup<F>(lookup: F) -> Result<Self, ConfigError>
    where
        F: Fn(&str) -> Option<String>,
    {
        let mut config = Self::default();

        if let Some(raw_bind) = lookup("WATCHWALL_HUB_BIND") {
            let trimmed = raw_bind.trim();
            if !trimmed.is_empty() {
                config.bind_addr = trimmed
                    .parse()
                    .map_err(|err| ConfigError::InvalidBindAddr {
                        value: trimmed.to_string(),
                        reason: format!("{err}"),
                    })?;
            }
        }

        if let Some(raw_token) = lookup("WATCHWALL_AUTH_TOKEN") {
            let trimmed = raw_token.trim();
            config.auth_token = if trimmed.is_empty() {
                None
            } else {
                Some(trimmed.to_string())
            };
        }

        if let Some(raw_dir) = lookup("WATCHWALL_DATA_DIR") {
            let trimmed = raw_dir.trim();
            if !trimmed.is_empty() {
                config.data_dir = PathBuf::from(trimmed);
            }
        }

        if let Some(raw_mock) = lookup("WATCHWALL_MOCK_STREAMS") {
            let trimmed = raw_mock.trim();
            if !trimmed.is_empty() {
                config.mock_streams = parse_bool("WATCHWALL_MOCK_STREAMS", trimmed)?;
            }
        }

        if let Some(raw_cap) = lookup("WATCHWALL_SUBSCRIBER_CHANNEL_CAPACITY") {
            let trimmed = raw_cap.trim();
            if !trimmed.is_empty() {
                config.subscriber_channel_capacity =
                    trimmed.parse().map_err(|err| ConfigError::InvalidSetting {
                        key: "WATCHWALL_SUBSCRIBER_CHANNEL_CAPACITY",
                        reason: format!("{err}"),
                    })?;
            }
        }

        if let Some(raw_frames) = lookup("WATCHWALL_MAX_GOP_FRAMES") {
            let trimmed = raw_frames.trim();
            if !trimmed.is_empty() {
                config.max_gop_frames =
                    trimmed.parse().map_err(|err| ConfigError::InvalidSetting {
                        key: "WATCHWALL_MAX_GOP_FRAMES",
                        reason: format!("{err}"),
                    })?;
            }
        }

        if let Some(raw_bytes) = lookup("WATCHWALL_MAX_GOP_BYTES") {
            let trimmed = raw_bytes.trim();
            if !trimmed.is_empty() {
                config.max_gop_bytes =
                    trimmed.parse().map_err(|err| ConfigError::InvalidSetting {
                        key: "WATCHWALL_MAX_GOP_BYTES",
                        reason: format!("{err}"),
                    })?;
            }
        }

        let inline = lookup(RTSP_CAMERAS_JSON);
        let file = lookup(RTSP_CAMERAS_FILE);
        let inline = inline
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty());
        let file = file
            .as_deref()
            .map(str::trim)
            .filter(|value| !value.is_empty());
        config.rtsp_cameras = match (inline, file) {
            (Some(_), Some(_)) => {
                return Err(invalid_setting(
                    RTSP_CAMERAS_JSON,
                    "cannot be set together with WATCHWALL_RTSP_CAMERAS_FILE",
                ))
            }
            (Some(json), None) => parse_rtsp_cameras(RTSP_CAMERAS_JSON, json)?,
            (None, Some(path)) => {
                let json = fs::read_to_string(path).map_err(|err| {
                    invalid_setting(
                        RTSP_CAMERAS_FILE,
                        format!("could not read camera configuration: {err}"),
                    )
                })?;
                parse_rtsp_cameras(RTSP_CAMERAS_FILE, &json)?
            }
            (None, None) => Vec::new(),
        };

        config.bridge = BridgeSupervisorConfig::from_lookup(&lookup)?;
        config.validate()?;
        Ok(config)
    }

    /// Validate security invariants and numeric bounds.
    pub fn validate(&self) -> Result<(), ConfigError> {
        let has_token = self
            .auth_token
            .as_deref()
            .map(|token| !token.trim().is_empty())
            .unwrap_or(false);

        if !self.bind_addr.ip().is_loopback() && !has_token {
            return Err(ConfigError::AuthTokenRequiredForNonLoopback(self.bind_addr));
        }

        if self.subscriber_channel_capacity == 0 {
            return Err(ConfigError::InvalidSetting {
                key: "subscriber_channel_capacity",
                reason: "must be greater than zero".to_string(),
            });
        }
        if self.max_gop_frames == 0 {
            return Err(ConfigError::InvalidSetting {
                key: "max_gop_frames",
                reason: "must be greater than zero".to_string(),
            });
        }
        if self.max_gop_bytes == 0 {
            return Err(ConfigError::InvalidSetting {
                key: "max_gop_bytes",
                reason: "must be greater than zero".to_string(),
            });
        }
        if self.default_events_limit == 0 {
            return Err(ConfigError::InvalidSetting {
                key: "default_events_limit",
                reason: "must be greater than zero".to_string(),
            });
        }
        if self.max_events_limit < self.default_events_limit {
            return Err(ConfigError::InvalidSetting {
                key: "max_events_limit",
                reason: "must be greater than or equal to default_events_limit".to_string(),
            });
        }

        let mut ids = HashSet::new();
        for (index, cam) in self.rtsp_cameras.iter().enumerate() {
            let id = cam.id.trim();
            if id.is_empty() {
                return Err(invalid_setting(
                    "rtsp_cameras",
                    format!("camera at index {index} has an empty id"),
                ));
            }
            if !ids.insert(id) {
                return Err(invalid_setting(
                    "rtsp_cameras",
                    format!("camera at index {index} has a duplicate id"),
                ));
            }
            parse_rtsp_target(
                &cam.rtsp_url,
                cam.username.as_deref(),
                cam.password.as_deref(),
            )
            .map_err(|err| {
                invalid_setting("rtsp_cameras", format!("camera at index {index}: {err}"))
            })?;
        }

        self.rtsp_ingest.validate()?;
        self.bridge.validate()
    }

    /// Returns true if bearer-token authentication must be enforced.
    pub fn requires_auth(&self) -> bool {
        self.auth_token
            .as_deref()
            .map(|token| !token.trim().is_empty())
            .unwrap_or(false)
            || !self.bind_addr.ip().is_loopback()
    }

    /// Path to the hub's embedded SQLite database file.
    pub fn database_path(&self) -> PathBuf {
        self.data_dir.join("watchwall.db")
    }
}

fn invalid_setting(key: &'static str, reason: impl Into<String>) -> ConfigError {
    ConfigError::InvalidSetting {
        key,
        reason: reason.into(),
    }
}

fn parse_rtsp_cameras(key: &'static str, json: &str) -> Result<Vec<RtspCameraConfig>, ConfigError> {
    serde_json::from_str(json).map_err(|err| {
        let (line, column) = (err.line(), err.column());
        invalid_setting(
            key,
            format!("invalid camera JSON at line {line}, column {column}"),
        )
    })
}

fn parse_bool(key: &'static str, raw: &str) -> Result<bool, ConfigError> {
    match raw.to_ascii_lowercase().as_str() {
        "1" | "true" | "yes" | "on" => Ok(true),
        "0" | "false" | "no" | "off" => Ok(false),
        other => Err(ConfigError::InvalidSetting {
            key,
            reason: format!("unrecognized boolean '{other}'"),
        }),
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use std::collections::HashMap;

    const CAMERA_JSON: &str = r#"[{"id":"test-camera","rtsp_url":"rtsp://camera.example/live"}]"#;

    fn lookup_from(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let map: HashMap<String, String> = pairs
            .iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect();
        move |key| map.get(key).cloned()
    }

    #[test]
    fn bridge_defaults_are_opt_in_and_loopback() {
        let bridge = HubConfig::from_lookup(|_| None).unwrap().bridge;
        assert!(!bridge.enabled);
        assert!(bridge.spawn);
        assert_eq!(bridge.ipc_url, "ws://127.0.0.1:8792/ipc");
        assert_eq!(bridge.command, PathBuf::from("node"));
        assert_eq!(bridge.args, ["local/bridge/dist/index.js"]);
        assert_eq!(bridge.working_dir, None);
        assert_eq!(bridge.connect_timeout, Duration::from_secs(5));
        assert_eq!(bridge.startup_timeout, Duration::from_secs(15));
        assert_eq!(bridge.request_timeout, Duration::from_secs(20));
        assert_eq!(bridge.heartbeat_interval, Duration::from_secs(15));
        assert_eq!(bridge.heartbeat_timeout, Duration::from_secs(5));
        assert_eq!(bridge.initial_backoff, Duration::from_secs(1));
        assert_eq!(bridge.max_backoff, Duration::from_secs(30));
        assert_eq!(bridge.shutdown_timeout, Duration::from_secs(5));
        assert_eq!(bridge.default_battery_idle_timeout, Duration::from_secs(60));
        assert_eq!(bridge.wired_p2p_idle_timeout, Duration::from_secs(10));
    }

    #[test]
    fn bridge_env_loads_launch_and_idle_settings() {
        let bridge = HubConfig::from_lookup(lookup_from(&[
            ("WATCHWALL_BRIDGE_ENABLED", " yes "),
            ("WATCHWALL_BRIDGE_SPAWN", "off"),
            ("WATCHWALL_BRIDGE_IPC_URL", " ws://localhost:9876/custom "),
            ("WATCHWALL_BRIDGE_PORT", "ignored"),
            ("WATCHWALL_BRIDGE_COMMAND", "node-test"),
            ("WATCHWALL_BRIDGE_ENTRYPOINT", "dist/test.js"),
            ("WATCHWALL_BRIDGE_WORKDIR", "test-bridge"),
            ("WATCHWALL_BRIDGE_BATTERY_IDLE_TIMEOUT_SECS", "0"),
            ("WATCHWALL_BRIDGE_WIRED_P2P_IDLE_TIMEOUT_SECS", "17"),
        ]))
        .unwrap()
        .bridge;
        assert!(bridge.enabled);
        assert!(!bridge.spawn);
        assert_eq!(bridge.ipc_url, "ws://localhost:9876/custom");
        assert_eq!(bridge.command, PathBuf::from("node-test"));
        assert_eq!(bridge.args, ["dist/test.js"]);
        assert_eq!(bridge.working_dir, Some(PathBuf::from("test-bridge")));
        assert_eq!(bridge.default_battery_idle_timeout, Duration::ZERO);
        assert_eq!(bridge.wired_p2p_idle_timeout, Duration::from_secs(17));
    }

    #[test]
    fn bridge_env_composes_endpoint_if_full_url_is_blank() {
        let bridge = HubConfig::from_lookup(lookup_from(&[
            ("WATCHWALL_BRIDGE_IPC_URL", " "),
            ("WATCHWALL_BRIDGE_HOST", "::1"),
            ("WATCHWALL_BRIDGE_PORT", "9876"),
            ("WATCHWALL_BRIDGE_PATH", "/custom"),
        ]))
        .unwrap()
        .bridge;
        assert_eq!(bridge.ipc_url, "ws://[::1]:9876/custom");
    }

    #[test]
    fn bridge_configuration_rejects_invalid_urls_and_env_values() {
        for (key, value, expected) in [
            (
                "WATCHWALL_BRIDGE_IPC_URL",
                "ws://sidecar.example:8792/ipc",
                "bridge.ipc_url",
            ),
            (
                "WATCHWALL_BRIDGE_IPC_URL",
                "http://127.0.0.1:8792/ipc",
                "bridge.ipc_url",
            ),
            ("WATCHWALL_BRIDGE_PORT", "65536", "WATCHWALL_BRIDGE_PORT"),
            ("WATCHWALL_BRIDGE_PATH", "ipc", "WATCHWALL_BRIDGE_PATH"),
            (
                "WATCHWALL_BRIDGE_HOST",
                "localhost/",
                "WATCHWALL_BRIDGE_HOST",
            ),
            (
                "WATCHWALL_BRIDGE_WIRED_P2P_IDLE_TIMEOUT_SECS",
                "-1",
                "WATCHWALL_BRIDGE_WIRED_P2P_IDLE_TIMEOUT_SECS",
            ),
        ] {
            assert!(matches!(
                HubConfig::from_lookup(lookup_from(&[(key, value)])),
                Err(ConfigError::InvalidSetting { key, .. }) if key == expected
            ));
        }
    }

    #[test]
    fn bridge_configuration_rejects_invalid_supervision_settings() {
        assert!(matches!(
            HubConfig::from_lookup(lookup_from(&[
                ("WATCHWALL_BRIDGE_ENABLED", "true"),
                ("WATCHWALL_BRIDGE_COMMAND", " "),
            ])),
            Err(ConfigError::InvalidSetting {
                key: "bridge.command",
                ..
            })
        ));
        for (field, bridge) in [
            (
                "bridge.heartbeat_timeout",
                BridgeSupervisorConfig {
                    heartbeat_timeout: Duration::ZERO,
                    ..BridgeSupervisorConfig::default()
                },
            ),
            (
                "bridge.max_backoff",
                BridgeSupervisorConfig {
                    max_backoff: Duration::from_millis(500),
                    ..BridgeSupervisorConfig::default()
                },
            ),
            (
                "bridge.command",
                BridgeSupervisorConfig {
                    enabled: true,
                    command: PathBuf::new(),
                    ..BridgeSupervisorConfig::default()
                },
            ),
        ] {
            let config = HubConfig {
                bridge,
                ..HubConfig::default()
            };
            assert!(
                matches!(config.validate(), Err(ConfigError::InvalidSetting { key, .. }) if key == field)
            );
        }
    }

    #[test]
    fn defaults_bind_loopback_without_auth() {
        let cfg = HubConfig::from_lookup(lookup_from(&[])).expect("default config");
        assert_eq!(cfg.bind_addr.to_string(), DEFAULT_HUB_BIND_ADDR);
        assert_eq!(cfg.auth_token, None);
        assert!(!cfg.requires_auth());
        assert!(!cfg.mock_streams);
        assert_eq!(cfg.data_dir, PathBuf::from("./local/data"));
        assert_eq!(
            cfg.database_path(),
            PathBuf::from("./local/data/watchwall.db")
        );
    }

    #[test]
    fn empty_token_treated_as_none_and_non_loopback_fails_closed() {
        let err = HubConfig::from_lookup(lookup_from(&[
            ("WATCHWALL_HUB_BIND", "0.0.0.0:8791"),
            ("WATCHWALL_AUTH_TOKEN", "   "),
        ]))
        .expect_err("non-loopback without token must fail");
        assert!(matches!(
            err,
            ConfigError::AuthTokenRequiredForNonLoopback(_)
        ));
    }

    #[test]
    fn non_loopback_with_token_succeeds_and_redacts_debug() {
        let cfg = HubConfig::from_lookup(lookup_from(&[
            ("WATCHWALL_HUB_BIND", "0.0.0.0:8791"),
            ("WATCHWALL_AUTH_TOKEN", "example-token-do-not-use"),
            ("WATCHWALL_MOCK_STREAMS", "yes"),
        ]))
        .expect("non-loopback with token should succeed");
        assert!(cfg.requires_auth());
        assert!(cfg.mock_streams);
        let debug_str = format!("{cfg:?}");
        assert!(debug_str.contains("<redacted>"));
        assert!(!debug_str.contains("example-token-do-not-use"));
    }

    #[test]
    fn rejects_zero_capacities() {
        let cfg = HubConfig {
            subscriber_channel_capacity: 0,
            ..HubConfig::default()
        };
        assert!(matches!(
            cfg.validate(),
            Err(ConfigError::InvalidSetting {
                key: "subscriber_channel_capacity",
                ..
            })
        ));

        let defaults = HubConfig::default();
        let cfg = HubConfig {
            max_events_limit: defaults.default_events_limit - 1,
            ..defaults
        };
        assert!(matches!(
            cfg.validate(),
            Err(ConfigError::InvalidSetting {
                key: "max_events_limit",
                ..
            })
        ));
    }

    #[test]
    fn parses_inline_rtsp_cameras_with_defaults() {
        let cfg = HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_JSON, CAMERA_JSON)])).unwrap();
        let [camera] = cfg.rtsp_cameras.as_slice() else {
            panic!("expected one camera")
        };
        assert_eq!(camera.transport, RtspTransport::Tcp);
        assert!(camera.include_audio && camera.enabled);
        assert_eq!(cfg.rtsp_ingest, RtspIngestConfig::default());
        let info = camera.to_camera_info();
        assert_eq!(info.id, "test-camera");
        assert_eq!(info.name, info.id);
        assert_eq!(info.power_mode, PowerMode::Wired);
        assert_eq!(info.preferred_profile, StreamProfile::Rtsp);
        assert_eq!(info.stream.state, StreamState::Idle);
        assert_eq!(info.capabilities, [CameraCapability::Rtsp]);
    }

    #[test]
    fn loads_rtsp_camera_file_and_rejects_conflicting_sources() {
        let dir = tempfile::tempdir().unwrap();
        let path = dir.path().join("cameras.json");
        fs::write(&path, CAMERA_JSON).unwrap();
        let path = path.to_str().unwrap();
        let cfg = HubConfig::from_lookup(lookup_from(&[
            (RTSP_CAMERAS_JSON, "  "),
            (RTSP_CAMERAS_FILE, path),
        ]))
        .unwrap();
        assert_eq!(cfg.rtsp_cameras[0].id, "test-camera");
        let err = HubConfig::from_lookup(lookup_from(&[
            (RTSP_CAMERAS_JSON, CAMERA_JSON),
            (RTSP_CAMERAS_FILE, path),
        ]))
        .unwrap_err();
        assert!(matches!(
            err,
            ConfigError::InvalidSetting {
                key: RTSP_CAMERAS_JSON,
                ..
            }
        ));
        fs::remove_file(path).unwrap();
        let err = HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_FILE, path)])).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::InvalidSetting {
                key: RTSP_CAMERAS_FILE,
                ..
            }
        ));
    }

    #[test]
    fn rejects_blank_and_duplicate_camera_ids() {
        for id in ["", "  ", "test-camera", " test-camera "] {
            let json = format!(
                r#"[{{"id":"test-camera","rtsp_url":"rtsp://camera.example/a"}},{{"id":"{id}","rtsp_url":"rtsp://camera.example/b"}}]"#
            );
            let err =
                HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_JSON, &json)])).unwrap_err();
            assert!(matches!(
                err,
                ConfigError::InvalidSetting {
                    key: "rtsp_cameras",
                    ..
                }
            ));
        }
    }

    #[test]
    fn rtsp_config_errors_do_not_echo_secrets() {
        let invalid_url = r#"[{"id":"test-camera","rtsp_url":"rtsp://url-user:url-password@[bad/live?token=url-token","password":"explicit-secret"}]"#;
        let err =
            HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_JSON, invalid_url)])).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::InvalidSetting {
                key: "rtsp_cameras",
                ..
            }
        ));
        let diagnostic = format!("{err} {err:?}");
        assert!(diagnostic.contains("<redacted>"));
        for secret in ["url-user", "url-password", "url-token", "explicit-secret"] {
            assert!(!diagnostic.contains(secret));
        }
        let invalid_enum = r#"[{"id":"test-camera","rtsp_url":"rtsp://camera.example","transport":"sample-private-value"}]"#;
        let err =
            HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_JSON, invalid_enum)])).unwrap_err();
        assert!(matches!(
            err,
            ConfigError::InvalidSetting {
                key: RTSP_CAMERAS_JSON,
                ..
            }
        ));
        assert!(!format!("{err} {err:?}").contains("sample-private-value"));
    }

    #[test]
    fn rtsp_debug_redacts_credentials_and_camera_info_deduplicates_features() {
        let json = r#"[{"id":"test-camera","name":"Synthetic camera","model":"Test model","rtsp_url":"rtsp://url-user:url-password@camera.example/live?access_token=url-token","username":"explicit-user","password":"explicit-secret","transport":"udp","enabled":false,"include_audio":false,"extra_capabilities":["rtsp","ptz","ptz"]}]"#;
        let cfg = HubConfig::from_lookup(lookup_from(&[(RTSP_CAMERAS_JSON, json)])).unwrap();
        let debug = format!("{cfg:?}");
        assert!(debug.contains("rtsp://<redacted>@camera.example/live?access_token=<redacted>"));
        for secret in [
            "url-user",
            "url-password",
            "url-token",
            "explicit-user",
            "explicit-secret",
        ] {
            assert!(!debug.contains(secret));
        }
        let camera = &cfg.rtsp_cameras[0];
        assert_eq!(camera.transport, RtspTransport::Udp);
        assert!(!camera.include_audio);
        let info = camera.to_camera_info();
        assert!(!info.enabled);
        assert_eq!(info.name, "Synthetic camera");
        assert_eq!(info.model.as_deref(), Some("Test model"));
        assert_eq!(
            info.capabilities,
            [CameraCapability::Rtsp, CameraCapability::Ptz]
        );
    }

    #[test]
    fn rejects_invalid_ingest_timing() {
        let mut config = HubConfig::default();
        config.rtsp_ingest.connect_timeout = Duration::ZERO;
        assert!(matches!(
            config.validate(),
            Err(ConfigError::InvalidSetting {
                key: "rtsp_ingest.connect_timeout",
                ..
            })
        ));
        config.rtsp_ingest = RtspIngestConfig {
            max_backoff: Duration::from_millis(1),
            ..RtspIngestConfig::default()
        };
        assert!(matches!(
            config.validate(),
            Err(ConfigError::InvalidSetting {
                key: "rtsp_ingest.max_backoff",
                ..
            })
        ));
        config.rtsp_ingest = RtspIngestConfig {
            offline_after_failures: 0,
            ..RtspIngestConfig::default()
        };
        assert!(matches!(
            config.validate(),
            Err(ConfigError::InvalidSetting {
                key: "rtsp_ingest.offline_after_failures",
                ..
            })
        ));
    }
}
