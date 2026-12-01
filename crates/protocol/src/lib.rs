use serde::{Deserialize, Serialize};

pub mod api;
pub mod auth;
pub mod bridge;
pub mod camera;
pub mod events;
pub mod frame;
pub use api::*;
pub use auth::*;
pub use bridge::*;
pub use camera::*;
pub use events::*;
pub use frame::*;

/// Stable camera identifier.
pub type CameraId = String;

pub(crate) const fn default_protocol_version() -> u32 {
    PROTOCOL_VERSION
}
pub(crate) const fn default_true() -> bool {
    true
}

/// Current WatchWall wire protocol version shared between hub, bridge, and macOS clients.
pub const PROTOCOL_VERSION: u32 = 1;

/// Baseline health payload returned by the WatchWall hub.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct HealthResponse {
    /// Health status.
    pub status: String,
    /// Hub version.
    pub version: String,
    /// Wire protocol version.
    pub protocol_version: u32,
}

impl HealthResponse {
    /// Construct an `"ok"` health payload for the given crate version.
    pub fn ok(version: impl Into<String>) -> Self {
        Self {
            status: "ok".to_string(),
            version: version.into(),
            protocol_version: PROTOCOL_VERSION,
        }
    }
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn health_response_round_trips_json() {
        let original = HealthResponse::ok("0.1.0");
        let encoded = serde_json::to_string(&original).expect("serialize HealthResponse");
        let decoded: HealthResponse =
            serde_json::from_str(&encoded).expect("deserialize HealthResponse");
        assert_eq!(decoded, original);
        assert_eq!(decoded.protocol_version, PROTOCOL_VERSION);
    }
}
