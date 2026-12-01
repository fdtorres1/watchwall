//! Camera inventory and stream telemetry contracts.
use crate::{CameraId, MediaCodec};
use serde::{Deserialize, Serialize};

/// Camera power source.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PowerMode {
    /// Mains powered.
    Wired,
    /// Battery or solar powered.
    BatterySolar,
}
/// Supported camera feature.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum CameraCapability {
    /// RTSP streaming.
    Rtsp,
    /// Peer-to-peer streaming.
    #[serde(rename = "p2p")]
    P2P,
    /// Pan, tilt, zoom.
    Ptz,
    /// Two-way audio.
    Talkback,
    /// SD card playback.
    SdPlayback,
}
/// Stream source profile.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamProfile {
    /// RTSP.
    Rtsp,
    /// Peer-to-peer.
    #[serde(rename = "p2p")]
    P2P,
    /// High-definition peer-to-peer.
    #[serde(rename = "p2p_hd")]
    P2PHd,
    /// SD recording playback.
    SdPlayback,
}
/// Current stream lifecycle state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum StreamState {
    /// No stream.
    Idle,
    /// Camera waking.
    Waking,
    /// Connecting.
    Connecting,
    /// Live.
    Live,
    /// Reconnecting.
    Reconnecting,
    /// Offline.
    Offline,
}
/// Current stream metrics.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct StreamTelemetry {
    /// Lifecycle state.
    pub state: StreamState,
    /// Active profile.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub active_profile: Option<StreamProfile>,
    /// Active stream identifier.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub stream_id: Option<u32>,
    /// Video codec.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub video_codec: Option<MediaCodec>,
    /// Audio codec.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub audio_codec: Option<MediaCodec>,
    /// Frame width.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    /// Frame height.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// Frames per second.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub fps: Option<f32>,
    /// Bitrate in kilobits per second.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub bitrate_kbps: Option<u32>,
    /// Age of last frame in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_frame_age_ms: Option<u64>,
    /// Connected viewers.
    #[serde(default)]
    pub viewer_count: u32,
    /// Last update timestamp in milliseconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<u64>,
}
/// Battery charging state.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum ChargingStatus {
    /// Not charging.
    NotCharging,
    /// Charging.
    Charging,
    /// Solar charging.
    SolarCharging,
    /// Fully charged.
    Full,
    /// Unrecognized state.
    #[serde(other)]
    Unknown,
}
/// Battery and solar measurements.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct BatterySolarTelemetry {
    /// Battery percentage.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub battery_percent: Option<u8>,
    /// Charging state.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub charging_status: Option<ChargingStatus>,
    /// Whether a solar panel is connected.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub solar_panel_connected: Option<bool>,
    /// Solar power in milliwatts.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub solar_charging_mw: Option<u32>,
    /// Temperature in Celsius.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub temperature_c: Option<i16>,
    /// Wireless signal in dBm.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub wifi_rssi_dbm: Option<i16>,
    /// Last update timestamp.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub updated_at_ms: Option<u64>,
}
/// Metadata for a camera snapshot.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SnapshotMetadata {
    /// Camera identifier.
    pub camera_id: CameraId,
    /// Capture time in milliseconds.
    pub captured_at_ms: u64,
    /// MIME type.
    pub content_type: String,
    /// Size in bytes.
    pub byte_len: u64,
    /// Image width.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub width: Option<u32>,
    /// Image height.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub height: Option<u32>,
    /// Entity tag.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub etag: Option<String>,
}
/// Camera inventory entry.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct CameraInfo {
    /// Camera identifier.
    pub id: CameraId,
    /// Display name.
    pub name: String,
    /// Model name.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub model: Option<String>,
    /// Power source.
    pub power_mode: PowerMode,
    /// Available features.
    #[serde(default)]
    pub capabilities: Vec<CameraCapability>,
    /// Preferred stream profile.
    pub preferred_profile: StreamProfile,
    /// Current stream metrics.
    pub stream: StreamTelemetry,
    /// Battery and solar metrics.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub battery_solar: Option<BatterySolarTelemetry>,
    /// Last snapshot timestamp.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub last_snapshot_at_ms: Option<u64>,
    /// Idle sleep timeout in seconds.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub idle_sleep_timeout_secs: Option<u32>,
    /// Whether the camera is enabled.
    #[serde(default = "crate::default_true")]
    pub enabled: bool,
}
impl CameraInfo {
    /// Returns whether the camera supports a feature.
    pub fn has_capability(&self, cap: CameraCapability) -> bool {
        self.capabilities.contains(&cap)
    }
    /// Returns whether the camera uses battery or solar power.
    pub fn is_battery_solar(&self) -> bool {
        self.power_mode == PowerMode::BatterySolar
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn camera_defaults_and_tags() {
        for (power, profile) in [("wired", "rtsp"), ("battery_solar", "p2p_hd")] {
            let json = serde_json::json!({"id":"cam-porch-solar","name":"Porch","power_mode":power,"preferred_profile":profile,"stream":{"state":"idle"},"capabilities":["p2p"]});
            let camera: CameraInfo = serde_json::from_value(json).unwrap();
            assert!(camera.enabled && camera.has_capability(CameraCapability::P2P));
            assert_eq!(camera.is_battery_solar(), power == "battery_solar");
            assert_eq!(
                serde_json::from_value::<CameraInfo>(serde_json::to_value(&camera).unwrap())
                    .unwrap(),
                camera
            );
        }
        assert_eq!(
            serde_json::to_string(&StreamProfile::P2P).unwrap(),
            "\"p2p\""
        );
        assert_eq!(
            serde_json::to_string(&StreamProfile::P2PHd).unwrap(),
            "\"p2p_hd\""
        );
        assert_eq!(
            serde_json::from_str::<ChargingStatus>("\"future\"").unwrap(),
            ChargingStatus::Unknown
        );
    }
}
