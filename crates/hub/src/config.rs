use std::fmt;
use std::net::SocketAddr;
use std::path::PathBuf;
use thiserror::Error;
use watchwall_protocol::DEFAULT_HUB_BIND_ADDR;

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

        Ok(())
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

    fn lookup_from(pairs: &[(&str, &str)]) -> impl Fn(&str) -> Option<String> {
        let map: HashMap<String, String> = pairs
            .iter()
            .map(|(k, v)| ((*k).to_string(), (*v).to_string()))
            .collect();
        move |key| map.get(key).cloned()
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
}
