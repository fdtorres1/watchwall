//! Event, PTZ, and SD recording contracts.
use crate::CameraId;
use serde::{Deserialize, Serialize};
/// PTZ movement direction.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum PtzDirection {
    /// Up.
    Up,
    /// Down.
    Down,
    /// Left.
    Left,
    /// Right.
    Right,
}
/// A PTZ operation.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(tag = "action", rename_all = "snake_case")]
pub enum PtzCommand {
    /// Move in a direction.
    Step {
        /// Movement direction.
        direction: PtzDirection,
        /// Duration in milliseconds.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        duration_ms: Option<u32>,
        /// Movement speed.
        #[serde(default, skip_serializing_if = "Option::is_none")]
        speed: Option<u8>,
    },
    /// Stop movement.
    Stop,
    /// Go to a preset.
    Preset {
        /// Preset identifier.
        preset_id: String,
    },
    /// Sweep through 360 degrees.
    #[serde(rename = "sweep_360")]
    Sweep360,
    /// Calibrate the camera.
    Calibrate,
}
/// Event category.
#[derive(Debug, Clone, Copy, PartialEq, Eq, Hash, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub enum EventKind {
    /// Motion detected.
    Motion,
    /// Person detected.
    Person,
    /// Pet detected.
    Pet,
    /// Vehicle detected.
    Vehicle,
    /// Doorbell ring.
    Ring,
    /// Sound detected.
    Sound,
    /// Crying detected.
    Crying,
    /// Camera went offline.
    CameraOffline,
    /// Camera came online.
    CameraOnline,
    /// Low battery.
    BatteryLow,
    /// Unrecognized event.
    #[serde(other)]
    Unknown,
}
/// PtzCommandRequest payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct PtzCommandRequest {
    /// camera id.
    pub camera_id: CameraId,
    /// command.
    pub command: PtzCommand,
}
/// PtzCommandResponse payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct PtzCommandResponse {
    /// camera id.
    pub camera_id: CameraId,
    /// accepted.
    #[serde(default)]
    pub accepted: bool,
    /// message.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub message: Option<String>,
}
/// EventRecord payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct EventRecord {
    /// id.
    pub id: String,
    /// camera id.
    pub camera_id: CameraId,
    /// kind.
    pub kind: EventKind,
    /// occurred at ms.
    pub occurred_at_ms: u64,
    /// duration ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub duration_ms: Option<u64>,
    /// label.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub label: Option<String>,
    /// confidence.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub confidence: Option<f32>,
    /// thumbnail url.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail_url: Option<String>,
    /// recording id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub recording_id: Option<String>,
    /// acknowledged.
    #[serde(default)]
    pub acknowledged: bool,
}
/// EventQuery payload.
#[derive(Debug, Clone, PartialEq, Eq, Default, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct EventQuery {
    /// camera id.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub camera_id: Option<CameraId>,
    /// kind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub kind: Option<EventKind>,
    /// since ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub since_ms: Option<u64>,
    /// until ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub until_ms: Option<u64>,
    /// limit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
    /// cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub cursor: Option<String>,
}
/// EventListResponse payload.
#[derive(Debug, Clone, PartialEq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct EventListResponse {
    /// events.
    #[serde(default)]
    pub events: Vec<EventRecord>,
    /// next cursor.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub next_cursor: Option<String>,
}
/// SdRecording payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdRecording {
    /// recording id.
    pub recording_id: String,
    /// camera id.
    pub camera_id: CameraId,
    /// start time ms.
    pub start_time_ms: u64,
    /// end time ms.
    pub end_time_ms: u64,
    /// duration ms.
    pub duration_ms: u64,
    /// trigger kind.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub trigger_kind: Option<EventKind>,
    /// thumbnail url.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub thumbnail_url: Option<String>,
    /// size bytes.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub size_bytes: Option<u64>,
    /// storage path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage_path: Option<String>,
}
/// SdRecordingListRequest payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdRecordingListRequest {
    /// camera id.
    pub camera_id: CameraId,
    /// from ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub from_ms: Option<u64>,
    /// to ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub to_ms: Option<u64>,
    /// limit.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub limit: Option<u32>,
}
/// SdRecordingListResponse payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdRecordingListResponse {
    /// camera id.
    pub camera_id: CameraId,
    /// recordings.
    #[serde(default)]
    pub recordings: Vec<SdRecording>,
}
/// SdPlaybackStartRequest payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdPlaybackStartRequest {
    /// camera id.
    pub camera_id: CameraId,
    /// recording id.
    pub recording_id: String,
    /// start offset ms.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub start_offset_ms: Option<u64>,
    /// storage path.
    #[serde(default, skip_serializing_if = "Option::is_none")]
    pub storage_path: Option<String>,
}
/// SdPlaybackStopRequest payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdPlaybackStopRequest {
    /// camera id.
    pub camera_id: CameraId,
    /// session id.
    pub session_id: String,
}
/// SdPlaybackSession payload.
#[derive(Debug, Clone, PartialEq, Eq, Serialize, Deserialize)]
#[serde(rename_all = "snake_case")]
pub struct SdPlaybackSession {
    /// session id.
    pub session_id: String,
    /// camera id.
    pub camera_id: CameraId,
    /// recording id.
    pub recording_id: String,
    /// stream id.
    pub stream_id: u32,
    /// started at ms.
    pub started_at_ms: u64,
}

#[cfg(test)]
mod tests {
    use super::*;
    #[test]
    fn commands_events_and_playback() {
        for command in [
            PtzCommand::Step {
                direction: PtzDirection::Up,
                duration_ms: Some(100),
                speed: None,
            },
            PtzCommand::Stop,
            PtzCommand::Preset {
                preset_id: "one".into(),
            },
            PtzCommand::Sweep360,
            PtzCommand::Calibrate,
        ] {
            let json = serde_json::to_string(&command).unwrap();
            if command == PtzCommand::Sweep360 {
                assert!(json.contains("sweep_360"));
            }
            assert_eq!(serde_json::from_str::<PtzCommand>(&json).unwrap(), command);
        }
        assert_eq!(
            serde_json::from_str::<EventKind>("\"future\"").unwrap(),
            EventKind::Unknown
        );
        let query: EventQuery =
            serde_json::from_str("{\"camera_id\":\"cam-living-room\"}").unwrap();
        assert_eq!(
            serde_json::from_str::<EventQuery>(&serde_json::to_string(&query).unwrap()).unwrap(),
            query
        );
        let list: EventListResponse = serde_json::from_str("{}").unwrap();
        assert!(list.events.is_empty());
        let request = SdPlaybackStartRequest {
            camera_id: "cam-living-room".into(),
            recording_id: "recording".into(),
            start_offset_ms: Some(100),
            storage_path: None,
        };
        assert_eq!(
            serde_json::from_str::<SdPlaybackStartRequest>(
                &serde_json::to_string(&request).unwrap()
            )
            .unwrap(),
            request
        );
        let recording = SdRecording {
            recording_id: "rec".into(),
            camera_id: "cam-living-room".into(),
            start_time_ms: 1,
            end_time_ms: 2,
            duration_ms: 1,
            trigger_kind: Some(EventKind::Motion),
            thumbnail_url: None,
            size_bytes: None,
            storage_path: None,
        };
        let recordings = SdRecordingListResponse {
            camera_id: "cam-living-room".into(),
            recordings: vec![recording],
        };
        assert_eq!(
            serde_json::from_str::<SdRecordingListResponse>(
                &serde_json::to_string(&recordings).unwrap()
            )
            .unwrap(),
            recordings
        );
        let list_request = SdRecordingListRequest {
            camera_id: "cam-living-room".into(),
            from_ms: Some(1),
            to_ms: None,
            limit: None,
        };
        assert_eq!(
            serde_json::from_str::<SdRecordingListRequest>(
                &serde_json::to_string(&list_request).unwrap()
            )
            .unwrap(),
            list_request
        );
        let stop = SdPlaybackStopRequest {
            camera_id: "cam-living-room".into(),
            session_id: "session".into(),
        };
        assert_eq!(
            serde_json::from_str::<SdPlaybackStopRequest>(&serde_json::to_string(&stop).unwrap())
                .unwrap(),
            stop
        );
        let session = SdPlaybackSession {
            session_id: "session".into(),
            camera_id: "cam-living-room".into(),
            recording_id: "rec".into(),
            stream_id: 1,
            started_at_ms: 2,
        };
        assert_eq!(
            serde_json::from_str::<SdPlaybackSession>(&serde_json::to_string(&session).unwrap())
                .unwrap(),
            session
        );
    }
}
