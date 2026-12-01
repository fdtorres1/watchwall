use serde::{Deserialize, Serialize};

/// Current WatchWall wire protocol version shared between hub, bridge, and macOS clients.
pub const PROTOCOL_VERSION: u32 = 1;

/// Baseline health payload returned by the WatchWall hub.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
pub struct HealthResponse {
    pub status: String,
    pub version: String,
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
