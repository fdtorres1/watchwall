use std::{
    fmt::Write as _,
    path::Path,
    sync::{Arc, Mutex},
};

use rusqlite::{
    params, params_from_iter,
    types::{Type, Value},
    Connection, OptionalExtension, Row, TransactionBehavior,
};
use serde::{de::DeserializeOwned, Serialize};
use watchwall_protocol::{
    CameraInfo, EventListResponse, EventQuery, EventRecord, SnapshotMetadata,
};

use crate::{error::HubError, now_unix_ms};

const CONNECTION_PRAGMAS: &str = "
    PRAGMA foreign_keys = ON;
    PRAGMA busy_timeout = 5000;
";

const SCHEMA: &str = "
    CREATE TABLE IF NOT EXISTS cameras (
        id TEXT PRIMARY KEY,
        name TEXT NOT NULL,
        model TEXT,
        power_mode TEXT NOT NULL,
        capabilities_json TEXT NOT NULL,
        preferred_profile TEXT NOT NULL,
        stream_json TEXT NOT NULL,
        battery_solar_json TEXT,
        last_snapshot_at_ms INTEGER,
        idle_sleep_timeout_secs INTEGER,
        enabled INTEGER NOT NULL DEFAULT 1,
        updated_at_ms INTEGER NOT NULL
    );
    CREATE TABLE IF NOT EXISTS snapshots (
        camera_id TEXT PRIMARY KEY REFERENCES cameras(id) ON DELETE CASCADE,
        captured_at_ms INTEGER NOT NULL,
        content_type TEXT NOT NULL,
        byte_len INTEGER NOT NULL,
        width INTEGER,
        height INTEGER,
        etag TEXT,
        image_bytes BLOB NOT NULL
    );
    CREATE TABLE IF NOT EXISTS events (
        id TEXT PRIMARY KEY,
        camera_id TEXT NOT NULL,
        kind TEXT NOT NULL,
        occurred_at_ms INTEGER NOT NULL,
        duration_ms INTEGER,
        label TEXT,
        confidence REAL,
        thumbnail_url TEXT,
        recording_id TEXT,
        acknowledged INTEGER NOT NULL DEFAULT 0
    );
    CREATE INDEX IF NOT EXISTS idx_events_occurred_id
        ON events (occurred_at_ms DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_events_camera_occurred
        ON events (camera_id, occurred_at_ms DESC, id DESC);
    CREATE INDEX IF NOT EXISTS idx_events_kind_occurred
        ON events (kind, occurred_at_ms DESC, id DESC);
";

const CAMERA_COLUMNS: &str = "id, name, model, power_mode, capabilities_json, preferred_profile,
    stream_json, battery_solar_json, last_snapshot_at_ms, idle_sleep_timeout_secs, enabled";
const SNAPSHOT_COLUMNS: &str =
    "camera_id, captured_at_ms, content_type, byte_len, width, height, etag";
const EVENT_COLUMNS: &str = "id, camera_id, kind, occurred_at_ms, duration_ms, label, confidence,
    thumbnail_url, recording_id, acknowledged";

pub(crate) fn normalize_http_etag(raw: &str) -> Option<String> {
    fn is_etag_char(byte: u8) -> bool {
        byte == 0x21 || (0x23..=0x7e).contains(&byte) || byte >= 0x80
    }

    let trimmed = raw.trim_ascii();
    if trimmed.is_empty() {
        return None;
    }
    let opaque = trimmed.strip_prefix("W/").unwrap_or(trimmed);
    if opaque
        .strip_prefix('"')
        .and_then(|tag| tag.strip_suffix('"'))
        .is_some_and(|tag| tag.bytes().all(is_etag_char))
    {
        return Some(trimmed.to_owned());
    }
    trimmed
        .bytes()
        .all(is_etag_char)
        .then(|| format!("\"{trimmed}\""))
}

/// Shared SQLite storage for camera inventory, cached snapshots, and the event timeline.
#[derive(Clone)]
pub struct HubStore {
    connection: Arc<Mutex<Connection>>,
}

impl HubStore {
    pub fn open(path: &Path) -> Result<Self, HubError> {
        if let Some(parent) = path
            .parent()
            .filter(|parent| !parent.as_os_str().is_empty())
        {
            let created = !parent.exists();
            std::fs::create_dir_all(parent).map_err(|error| {
                HubError::Internal(format!("create database directory: {error}"))
            })?;
            if created {
                restrict_unix_mode(parent, 0o700)?;
            }
        }
        let connection = Connection::open(path).map_err(sqlite_error)?;
        restrict_unix_mode(path, 0o600)?;
        Self::initialize(connection, true)
    }

    pub fn open_in_memory() -> Result<Self, HubError> {
        let connection = Connection::open_in_memory().map_err(sqlite_error)?;
        Self::initialize(connection, false)
    }

    fn initialize(connection: Connection, file_backed: bool) -> Result<Self, HubError> {
        connection
            .execute_batch(CONNECTION_PRAGMAS)
            .map_err(sqlite_error)?;
        if file_backed {
            connection
                .execute_batch("PRAGMA journal_mode = WAL; PRAGMA synchronous = NORMAL;")
                .map_err(sqlite_error)?;
        }
        connection.execute_batch(SCHEMA).map_err(sqlite_error)?;
        Ok(Self {
            connection: Arc::new(Mutex::new(connection)),
        })
    }

    async fn run<T, F>(&self, operation: F) -> Result<T, HubError>
    where
        T: Send + 'static,
        F: FnOnce(&mut Connection) -> Result<T, HubError> + Send + 'static,
    {
        let connection = Arc::clone(&self.connection);
        tokio::task::spawn_blocking(move || {
            let mut connection = connection
                .lock()
                .map_err(|_| HubError::Internal("SQLite connection lock poisoned".into()))?;
            operation(&mut connection)
        })
        .await
        .map_err(|error| HubError::Internal(format!("SQLite task failed: {error}")))?
    }

    pub async fn upsert_camera(&self, mut camera: CameraInfo) -> Result<CameraInfo, HubError> {
        self.run(move |connection| {
            let last_snapshot_at_ms = camera
                .last_snapshot_at_ms
                .map(|ms| sqlite_integer(ms, "last_snapshot_at_ms"))
                .transpose()?;
            let battery_solar_json = camera.battery_solar.as_ref().map(encode_json).transpose()?;
            // A cached snapshot is authoritative when an inventory update carries older telemetry.
            camera.last_snapshot_at_ms = connection.query_row(
                &format!(
                    "INSERT INTO cameras ({CAMERA_COLUMNS}, updated_at_ms)
                     VALUES (?1, ?2, ?3, ?4, ?5, ?6, ?7, ?8, ?9, ?10, ?11, ?12)
                     ON CONFLICT(id) DO UPDATE SET
                        name = excluded.name, model = excluded.model,
                        power_mode = excluded.power_mode, capabilities_json = excluded.capabilities_json,
                        preferred_profile = excluded.preferred_profile, stream_json = excluded.stream_json,
                        battery_solar_json = excluded.battery_solar_json,
                        last_snapshot_at_ms = COALESCE(
                            (SELECT captured_at_ms FROM snapshots WHERE camera_id = excluded.id),
                            excluded.last_snapshot_at_ms
                        ),
                        idle_sleep_timeout_secs = excluded.idle_sleep_timeout_secs,
                        enabled = excluded.enabled, updated_at_ms = excluded.updated_at_ms
                     RETURNING last_snapshot_at_ms"
                ),
                params![
                    camera.id,
                    camera.name,
                    camera.model,
                    encode_enum(&camera.power_mode)?,
                    encode_json(&camera.capabilities)?,
                    encode_enum(&camera.preferred_profile)?,
                    encode_json(&camera.stream)?,
                    battery_solar_json,
                    last_snapshot_at_ms,
                    camera.idle_sleep_timeout_secs,
                    camera.enabled,
                    sqlite_integer(now_unix_ms(), "updated_at_ms")?,
                ],
                |row| row.get(0),
            ).map_err(sqlite_error)?;
            Ok(camera)
        })
        .await
    }

    pub async fn get_camera(&self, camera_id: &str) -> Result<Option<CameraInfo>, HubError> {
        let camera_id = camera_id.to_owned();
        self.run(move |connection| {
            connection
                .query_row(
                    &format!("SELECT {CAMERA_COLUMNS} FROM cameras WHERE id = ?"),
                    [camera_id],
                    camera_from_row,
                )
                .optional()
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn list_cameras(&self) -> Result<Vec<CameraInfo>, HubError> {
        self.run(|connection| {
            let mut statement = connection
                .prepare(&format!(
                    "SELECT {CAMERA_COLUMNS} FROM cameras ORDER BY id ASC"
                ))
                .map_err(sqlite_error)?;
            let rows = statement
                .query_map([], camera_from_row)
                .map_err(sqlite_error)?;
            rows.collect::<rusqlite::Result<_>>().map_err(sqlite_error)
        })
        .await
    }

    pub async fn delete_camera(&self, camera_id: &str) -> Result<bool, HubError> {
        let camera_id = camera_id.to_owned();
        self.run(move |connection| {
            connection
                .execute("DELETE FROM cameras WHERE id = ?", [camera_id])
                .map(|rows| rows != 0)
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn put_snapshot(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
    ) -> Result<SnapshotMetadata, HubError> {
        self.write_snapshot(metadata, image_bytes, false)
            .await?
            .ok_or_else(|| HubError::Internal("unconditional snapshot write was skipped".into()))
    }

    /// Store a snapshot only if it is at least as recent as the current snapshot.
    pub async fn put_snapshot_if_newer(
        &self,
        metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
    ) -> Result<Option<SnapshotMetadata>, HubError> {
        self.write_snapshot(metadata, image_bytes, true).await
    }

    async fn write_snapshot(
        &self,
        mut metadata: SnapshotMetadata,
        image_bytes: Vec<u8>,
        only_if_newer: bool,
    ) -> Result<Option<SnapshotMetadata>, HubError> {
        self.run(move |connection| {
            let captured_at_ms = sqlite_integer(metadata.captured_at_ms, "captured_at_ms")?;
            metadata.byte_len = image_bytes.len() as u64;
            let byte_len = sqlite_integer(metadata.byte_len, "byte_len")?;
            metadata.etag = metadata.etag.as_deref().and_then(normalize_http_etag);
            if metadata.etag.is_none() {
                metadata.etag = Some(format!(
                    "\"{}-{}-{:016x}\"",
                    metadata.byte_len,
                    metadata.captured_at_ms,
                    fnv1a_64(&image_bytes)
                ));
            }

            let transaction = connection
                .transaction_with_behavior(TransactionBehavior::Immediate)
                .map_err(sqlite_error)?;
            if only_if_newer {
                let previous: Option<i64> = transaction
                    .query_row(
                        "SELECT captured_at_ms FROM snapshots WHERE camera_id = ?",
                        [&metadata.camera_id],
                        |row| row.get(0),
                    )
                    .optional()
                    .map_err(sqlite_error)?;
                if previous.is_some_and(|previous| previous > captured_at_ms) {
                    return Ok(None);
                }
            }
            let updated = transaction
                .execute(
                    "UPDATE cameras SET last_snapshot_at_ms = ? WHERE id = ?",
                    params![captured_at_ms, metadata.camera_id],
                )
                .map_err(sqlite_error)?;
            if updated == 0 {
                return Err(HubError::NotFound(format!("camera {}", metadata.camera_id)));
            }
            transaction
                .execute(
                    &format!(
                        "INSERT INTO snapshots ({SNAPSHOT_COLUMNS}, image_bytes)
                         VALUES (?, ?, ?, ?, ?, ?, ?, ?)
                         ON CONFLICT(camera_id) DO UPDATE SET
                            captured_at_ms = excluded.captured_at_ms,
                            content_type = excluded.content_type, byte_len = excluded.byte_len,
                            width = excluded.width, height = excluded.height, etag = excluded.etag,
                            image_bytes = excluded.image_bytes"
                    ),
                    params![
                        metadata.camera_id,
                        captured_at_ms,
                        metadata.content_type,
                        byte_len,
                        metadata.width,
                        metadata.height,
                        metadata.etag,
                        image_bytes,
                    ],
                )
                .map_err(sqlite_error)?;
            transaction.commit().map_err(sqlite_error)?;
            Ok(Some(metadata))
        })
        .await
    }

    pub async fn get_snapshot(
        &self,
        camera_id: &str,
    ) -> Result<Option<(SnapshotMetadata, Vec<u8>)>, HubError> {
        let camera_id = camera_id.to_owned();
        self.run(move |connection| {
            connection
                .query_row(
                    &format!(
                        "SELECT {SNAPSHOT_COLUMNS}, image_bytes FROM snapshots WHERE camera_id = ?"
                    ),
                    [camera_id],
                    |row| Ok((snapshot_from_row(row)?, row.get(7)?)),
                )
                .optional()
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn get_snapshot_metadata(
        &self,
        camera_id: &str,
    ) -> Result<Option<SnapshotMetadata>, HubError> {
        let camera_id = camera_id.to_owned();
        self.run(move |connection| {
            connection
                .query_row(
                    &format!("SELECT {SNAPSHOT_COLUMNS} FROM snapshots WHERE camera_id = ?"),
                    [camera_id],
                    snapshot_from_row,
                )
                .optional()
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn delete_snapshot(&self, camera_id: &str) -> Result<bool, HubError> {
        let camera_id = camera_id.to_owned();
        self.run(move |connection| {
            let transaction = connection.transaction().map_err(sqlite_error)?;
            let deleted = transaction
                .execute("DELETE FROM snapshots WHERE camera_id = ?", [&camera_id])
                .map_err(sqlite_error)?;
            if deleted != 0 {
                transaction
                    .execute(
                        "UPDATE cameras SET last_snapshot_at_ms = NULL WHERE id = ?",
                        [camera_id],
                    )
                    .map_err(sqlite_error)?;
            }
            transaction.commit().map_err(sqlite_error)?;
            Ok(deleted != 0)
        })
        .await
    }

    pub async fn insert_event(&self, event: EventRecord) -> Result<EventRecord, HubError> {
        if event.id.is_empty() {
            return Err(HubError::InvalidRequest(
                "event id must not be empty".into(),
            ));
        }
        self.run(move |connection| {
            let occurred_at_ms = sqlite_integer(event.occurred_at_ms, "occurred_at_ms")?;
            let duration_ms = event.duration_ms.map(|ms| sqlite_integer(ms, "duration_ms")).transpose()?;
            connection
                .execute(
                    &format!(
                        "INSERT INTO events ({EVENT_COLUMNS}) VALUES (?, ?, ?, ?, ?, ?, ?, ?, ?, ?)
                         ON CONFLICT(id) DO UPDATE SET
                            camera_id = excluded.camera_id, kind = excluded.kind,
                            occurred_at_ms = excluded.occurred_at_ms, duration_ms = excluded.duration_ms,
                            label = excluded.label, confidence = excluded.confidence,
                            thumbnail_url = excluded.thumbnail_url, recording_id = excluded.recording_id,
                            acknowledged = excluded.acknowledged"
                    ),
                    params![
                        event.id,
                        event.camera_id,
                        encode_enum(&event.kind)?,
                        occurred_at_ms,
                        duration_ms,
                        event.label,
                        event.confidence,
                        event.thumbnail_url,
                        event.recording_id,
                        event.acknowledged,
                    ],
                )
                .map_err(sqlite_error)?;
            Ok(event)
        })
        .await
    }

    pub async fn get_event(&self, event_id: &str) -> Result<Option<EventRecord>, HubError> {
        let event_id = event_id.to_owned();
        self.run(move |connection| {
            connection
                .query_row(
                    &format!("SELECT {EVENT_COLUMNS} FROM events WHERE id = ?"),
                    [event_id],
                    event_from_row,
                )
                .optional()
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn acknowledge_event(
        &self,
        event_id: &str,
        acknowledged: bool,
    ) -> Result<bool, HubError> {
        let event_id = event_id.to_owned();
        self.run(move |connection| {
            connection
                .execute(
                    "UPDATE events SET acknowledged = ? WHERE id = ?",
                    params![acknowledged, event_id],
                )
                .map(|rows| rows != 0)
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn delete_event(&self, event_id: &str) -> Result<bool, HubError> {
        let event_id = event_id.to_owned();
        self.run(move |connection| {
            connection
                .execute("DELETE FROM events WHERE id = ?", [event_id])
                .map(|rows| rows != 0)
                .map_err(sqlite_error)
        })
        .await
    }

    pub async fn query_events(
        &self,
        query: EventQuery,
        default_limit: u32,
        max_limit: u32,
    ) -> Result<EventListResponse, HubError> {
        let limit = query.limit.unwrap_or(default_limit).min(max_limit);
        if limit == 0 {
            return Err(HubError::InvalidRequest(
                "event limit must be greater than zero".into(),
            ));
        }
        if matches!((query.since_ms, query.until_ms), (Some(since), Some(until)) if since > until) {
            return Err(HubError::InvalidRequest(
                "since_ms must be at or before until_ms".into(),
            ));
        }

        let mut predicates = Vec::new();
        let mut values = Vec::new();
        if let Some(camera_id) = query.camera_id {
            predicates.push("camera_id = ?");
            values.push(Value::Text(camera_id));
        }
        if let Some(kind) = query.kind {
            predicates.push("kind = ?");
            values.push(Value::Text(encode_enum(&kind)?));
        }
        if let Some(since) = query.since_ms {
            predicates.push("occurred_at_ms >= ?");
            values.push(Value::Integer(sqlite_integer(since, "since_ms")?));
        }
        if let Some(until) = query.until_ms {
            predicates.push("occurred_at_ms <= ?");
            values.push(Value::Integer(sqlite_integer(until, "until_ms")?));
        }
        if let Some(cursor) = query.cursor {
            let (timestamp, id) = decode_cursor(&cursor)
                .ok_or_else(|| HubError::InvalidRequest("malformed event cursor".into()))?;
            predicates.push("(occurred_at_ms < ? OR (occurred_at_ms = ? AND id < ?))");
            values.extend([
                Value::Integer(timestamp),
                Value::Integer(timestamp),
                Value::Text(id),
            ]);
        }
        let mut sql = format!("SELECT {EVENT_COLUMNS} FROM events");
        if !predicates.is_empty() {
            sql.push_str(" WHERE ");
            sql.push_str(&predicates.join(" AND "));
        }
        sql.push_str(" ORDER BY occurred_at_ms DESC, id DESC LIMIT ?");
        values.push(Value::Integer(i64::from(limit) + 1));

        self.run(move |connection| {
            let mut statement = connection.prepare(&sql).map_err(sqlite_error)?;
            let rows = statement
                .query_map(params_from_iter(values), event_from_row)
                .map_err(sqlite_error)?;
            let mut events = rows
                .collect::<rusqlite::Result<Vec<_>>>()
                .map_err(sqlite_error)?;
            let next_cursor = if events.len() > limit as usize {
                events.pop();
                events.last().map(encode_cursor)
            } else {
                None
            };
            Ok(EventListResponse {
                events,
                next_cursor,
            })
        })
        .await
    }
}

fn camera_from_row(row: &Row<'_>) -> rusqlite::Result<CameraInfo> {
    Ok(CameraInfo {
        id: row.get(0)?,
        name: row.get(1)?,
        model: row.get(2)?,
        power_mode: decode_enum(row, 3)?,
        capabilities: decode_json(&row.get::<_, String>(4)?, 4)?,
        preferred_profile: decode_enum(row, 5)?,
        stream: decode_json(&row.get::<_, String>(6)?, 6)?,
        battery_solar: row
            .get::<_, Option<String>>(7)?
            .map(|json| decode_json(&json, 7))
            .transpose()?,
        last_snapshot_at_ms: row.get(8)?,
        idle_sleep_timeout_secs: row.get(9)?,
        enabled: row.get(10)?,
    })
}

fn snapshot_from_row(row: &Row<'_>) -> rusqlite::Result<SnapshotMetadata> {
    Ok(SnapshotMetadata {
        camera_id: row.get(0)?,
        captured_at_ms: row.get(1)?,
        content_type: row.get(2)?,
        byte_len: row.get(3)?,
        width: row.get(4)?,
        height: row.get(5)?,
        etag: row
            .get::<_, Option<String>>(6)?
            .and_then(|tag| normalize_http_etag(&tag)),
    })
}

fn event_from_row(row: &Row<'_>) -> rusqlite::Result<EventRecord> {
    Ok(EventRecord {
        id: row.get(0)?,
        camera_id: row.get(1)?,
        kind: decode_enum(row, 2)?,
        occurred_at_ms: row.get(3)?,
        duration_ms: row.get(4)?,
        label: row.get(5)?,
        confidence: row.get(6)?,
        thumbnail_url: row.get(7)?,
        recording_id: row.get(8)?,
        acknowledged: row.get(9)?,
    })
}

fn sqlite_error(error: rusqlite::Error) -> HubError {
    HubError::Internal(format!("SQLite: {error}"))
}

#[cfg(unix)]
fn restrict_unix_mode(path: &Path, mode: u32) -> Result<(), HubError> {
    use std::os::unix::fs::PermissionsExt;
    let permissions = std::fs::Permissions::from_mode(mode);
    std::fs::set_permissions(path, permissions)
        .map_err(|error| HubError::Internal(format!("set database permissions: {error}")))
}

#[cfg(not(unix))]
fn restrict_unix_mode(_path: &Path, _mode: u32) -> Result<(), HubError> {
    Ok(())
}

fn sqlite_integer(value: u64, field: &str) -> Result<i64, HubError> {
    i64::try_from(value)
        .map_err(|_| HubError::InvalidRequest(format!("{field} exceeds SQLite integer range")))
}

fn encode_json(value: &impl Serialize) -> Result<String, HubError> {
    serde_json::to_string(value)
        .map_err(|error| HubError::Internal(format!("serialize SQLite value: {error}")))
}

fn encode_enum(value: &impl Serialize) -> Result<String, HubError> {
    match serde_json::to_value(value) {
        Ok(serde_json::Value::String(name)) => Ok(name),
        Ok(_) => Err(HubError::Internal(
            "SQLite enum did not serialize as a string".into(),
        )),
        Err(error) => Err(HubError::Internal(format!(
            "serialize SQLite enum: {error}"
        ))),
    }
}

fn decode_json<T: DeserializeOwned>(json: &str, index: usize) -> rusqlite::Result<T> {
    serde_json::from_str(json).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(index, Type::Text, Box::new(error))
    })
}

fn decode_enum<T: DeserializeOwned>(row: &Row<'_>, index: usize) -> rusqlite::Result<T> {
    serde_json::from_value(serde_json::Value::String(row.get(index)?)).map_err(|error| {
        rusqlite::Error::FromSqlConversionFailure(index, Type::Text, Box::new(error))
    })
}

fn fnv1a_64(bytes: &[u8]) -> u64 {
    bytes.iter().fold(0xcbf2_9ce4_8422_2325, |hash, &byte| {
        (hash ^ u64::from(byte)).wrapping_mul(0x0100_0000_01b3)
    })
}

fn encode_cursor(event: &EventRecord) -> String {
    let payload = format!("{}:{}", event.occurred_at_ms, event.id);
    let mut cursor = String::with_capacity(payload.len() * 2);
    for byte in payload.bytes() {
        write!(cursor, "{byte:02x}").expect("writing to a String cannot fail");
    }
    cursor
}

fn decode_cursor(cursor: &str) -> Option<(i64, String)> {
    if cursor.len() % 2 != 0 || !cursor.bytes().all(|byte| byte.is_ascii_hexdigit()) {
        return None;
    }
    let bytes = cursor
        .as_bytes()
        .chunks_exact(2)
        .map(|pair| {
            let hex = std::str::from_utf8(pair).ok()?;
            u8::from_str_radix(hex, 16).ok()
        })
        .collect::<Option<Vec<_>>>()?;
    let payload = std::str::from_utf8(&bytes).ok()?;
    let (timestamp, id) = payload.split_once(':')?;
    if id.is_empty() || !timestamp.bytes().all(|byte| byte.is_ascii_digit()) {
        return None;
    }
    Some((timestamp.parse().ok()?, id.to_owned()))
}

#[cfg(test)]
mod tests {
    use super::*;
    use serde_json::json;
    use tempfile::TempDir;
    use watchwall_protocol::EventKind;

    fn camera(id: &str) -> CameraInfo {
        serde_json::from_value(json!({
            "id": id,
            "name": "Test camera",
            "model": "Test model",
            "power_mode": "battery_solar",
            "capabilities": ["p2p", "sd_playback"],
            "preferred_profile": "p2p_hd",
            "stream": { "state": "idle", "viewer_count": 2 },
            "battery_solar": { "battery_percent": 60 },
            "idle_sleep_timeout_secs": 30,
            "enabled": false
        }))
        .unwrap()
    }

    fn snapshot(camera_id: &str) -> SnapshotMetadata {
        SnapshotMetadata {
            camera_id: camera_id.into(),
            captured_at_ms: 100,
            content_type: "image/jpeg".into(),
            byte_len: 0,
            width: Some(640),
            height: Some(360),
            etag: None,
        }
    }

    fn event(id: &str, camera_id: &str, kind: EventKind, occurred_at_ms: u64) -> EventRecord {
        EventRecord {
            id: id.into(),
            camera_id: camera_id.into(),
            kind,
            occurred_at_ms,
            duration_ms: Some(4),
            label: Some("Test event".into()),
            confidence: Some(0.75),
            thumbnail_url: Some("/test/thumbnail".into()),
            recording_id: Some("recording-1".into()),
            acknowledged: false,
        }
    }

    #[tokio::test]
    async fn camera_crud_survives_reopening_file() {
        let data_dir = TempDir::new().unwrap();
        let path = data_dir.path().join("nested/watchwall.db");
        let store = HubStore::open(&path).unwrap();
        let mut cam_a = camera("cam-a");
        let cam_b = camera("cam-b");
        assert!(store.get_camera("cam-a").await.unwrap().is_none());
        assert_eq!(store.upsert_camera(cam_b.clone()).await.unwrap(), cam_b);
        store.upsert_camera(cam_a.clone()).await.unwrap();
        cam_a.name = "Renamed camera".into();
        cam_a.enabled = true;
        assert_eq!(store.upsert_camera(cam_a.clone()).await.unwrap(), cam_a);
        drop(store);

        let store = HubStore::open(&path).unwrap();
        assert_eq!(
            store.get_camera("cam-a").await.unwrap(),
            Some(cam_a.clone())
        );
        assert_eq!(
            store.list_cameras().await.unwrap(),
            vec![cam_a, cam_b.clone()]
        );
        assert!(store.delete_camera("cam-a").await.unwrap());
        assert!(!store.delete_camera("cam-a").await.unwrap());
        assert_eq!(store.list_cameras().await.unwrap(), vec![cam_b]);
    }

    #[test]
    fn normalizes_bare_hex_and_preserves_strong_and_weak_etags() {
        for (raw, expected) in [
            (" 0123456789abcdef\t", "\"0123456789abcdef\""),
            ("\"strong-tag\"", "\"strong-tag\""),
            ("W/\"weak-tag\"", "W/\"weak-tag\""),
            ("\"café\"", "\"café\""),
            ("W/\"東京\"", "W/\"東京\""),
            ("W/\"\"", "W/\"\""),
        ] {
            assert_eq!(normalize_http_etag(raw).as_deref(), Some(expected));
        }
        for raw in ["", " \t", "\"", "\"bad\"tag\"", "with spaces", "bad\u{7f}"] {
            assert_eq!(normalize_http_etag(raw), None, "{raw:?}");
        }
    }

    #[tokio::test]
    async fn snapshot_write_replaces_malformed_etag() {
        let store = HubStore::open_in_memory().unwrap();
        let cam = camera("cam-a");
        store.upsert_camera(cam.clone()).await.unwrap();
        let mut metadata = snapshot(&cam.id);
        metadata.etag = Some("W/\"malformed tag\"".into());

        let saved = store.put_snapshot(metadata, b"a".to_vec()).await.unwrap();
        assert_eq!(saved.etag.as_deref(), Some("\"1-100-af63dc4c8601ec8c\""));
        assert_eq!(
            store.get_snapshot_metadata(&cam.id).await.unwrap(),
            Some(saved)
        );
    }

    #[tokio::test]
    async fn snapshot_reads_normalize_legacy_etags() {
        let store = HubStore::open_in_memory().unwrap();
        let cam = camera("cam-a");
        store.upsert_camera(cam.clone()).await.unwrap();
        store
            .put_snapshot(snapshot(&cam.id), vec![1])
            .await
            .unwrap();

        for (raw, expected) in [
            ("old-digest", Some("\"old-digest\"")),
            ("W/\"invalid tag\"", None),
        ] {
            store
                .run(move |connection| {
                    connection
                        .execute("UPDATE snapshots SET etag = ?", [raw])
                        .map_err(sqlite_error)
                })
                .await
                .unwrap();

            let metadata = store.get_snapshot_metadata(&cam.id).await.unwrap().unwrap();
            let (cached, bytes) = store.get_snapshot(&cam.id).await.unwrap().unwrap();
            assert_eq!(metadata.etag.as_deref(), expected);
            assert_eq!(cached, metadata);
            assert_eq!(bytes, [1]);
        }
    }

    #[tokio::test]
    async fn snapshots_update_camera_metadata_and_cascade_on_camera_delete() {
        let store = HubStore::open_in_memory().unwrap();
        let cam = camera("cam-a");
        let metadata = snapshot(&cam.id);
        let image = b"a".to_vec();
        assert!(matches!(
            store.put_snapshot(metadata.clone(), image.clone()).await,
            Err(HubError::NotFound(_))
        ));
        assert!(store
            .get_snapshot_metadata(&cam.id)
            .await
            .unwrap()
            .is_none());
        store.upsert_camera(cam.clone()).await.unwrap();

        let mut saved = store.put_snapshot(metadata, image.clone()).await.unwrap();
        assert_eq!(saved.byte_len, 1);
        assert_eq!(saved.etag.as_deref(), Some("\"1-100-af63dc4c8601ec8c\""));
        assert_eq!(
            store.get_snapshot(&cam.id).await.unwrap(),
            Some((saved.clone(), image))
        );
        assert_eq!(
            store.get_snapshot_metadata(&cam.id).await.unwrap(),
            Some(saved.clone())
        );

        saved.captured_at_ms = 101;
        saved.etag = Some("\"provided\"".into());
        let replacement = store.put_snapshot(saved, vec![4, 5]).await.unwrap();
        assert_eq!(replacement.byte_len, 2);
        assert_eq!(replacement.etag.as_deref(), Some("\"provided\""));
        assert_eq!(
            store.get_snapshot(&cam.id).await.unwrap(),
            Some((replacement.clone(), vec![4, 5]))
        );
        assert_eq!(
            store
                .get_camera(&cam.id)
                .await
                .unwrap()
                .unwrap()
                .last_snapshot_at_ms,
            Some(101)
        );
        assert_eq!(
            store
                .upsert_camera(cam.clone())
                .await
                .unwrap()
                .last_snapshot_at_ms,
            Some(101)
        );

        assert!(store.delete_snapshot(&cam.id).await.unwrap());
        assert!(!store.delete_snapshot(&cam.id).await.unwrap());
        assert!(store.get_snapshot(&cam.id).await.unwrap().is_none());
        assert_eq!(
            store
                .get_camera(&cam.id)
                .await
                .unwrap()
                .unwrap()
                .last_snapshot_at_ms,
            None
        );

        store.put_snapshot(replacement, vec![4, 5]).await.unwrap();
        assert!(store.delete_camera(&cam.id).await.unwrap());
        assert!(store
            .get_snapshot_metadata(&cam.id)
            .await
            .unwrap()
            .is_none());
    }

    #[tokio::test]
    async fn event_crud_and_unknown_kind_fallback() {
        let store = HubStore::open_in_memory().unwrap();
        let mut record = event("evt-a", "cam-a", EventKind::CameraOffline, 50);
        assert_eq!(store.insert_event(record.clone()).await.unwrap(), record);
        assert_eq!(
            store.get_event("evt-a").await.unwrap(),
            Some(record.clone())
        );

        record.kind = EventKind::CameraOnline;
        assert_eq!(store.insert_event(record.clone()).await.unwrap(), record);
        assert!(store.acknowledge_event("evt-a", true).await.unwrap());
        record.acknowledged = true;
        assert_eq!(store.get_event("evt-a").await.unwrap(), Some(record));

        store
            .run(|connection| {
                let kind: String = connection
                    .query_row("SELECT kind FROM events WHERE id = 'evt-a'", [], |row| {
                        row.get(0)
                    })
                    .map_err(sqlite_error)?;
                assert_eq!(kind, "camera_online");
                connection
                    .execute(
                        "UPDATE events SET kind = 'future_kind' WHERE id = 'evt-a'",
                        [],
                    )
                    .map_err(sqlite_error)?;
                Ok(())
            })
            .await
            .unwrap();
        assert_eq!(
            store.get_event("evt-a").await.unwrap().unwrap().kind,
            EventKind::Unknown
        );
        assert!(store.delete_event("evt-a").await.unwrap());
        assert!(!store.delete_event("evt-a").await.unwrap());
        assert!(!store.acknowledge_event("evt-a", true).await.unwrap());
        assert!(store.get_event("evt-a").await.unwrap().is_none());
    }

    #[tokio::test]
    async fn event_filters_and_cursor_preserve_order_across_timestamp_ties() {
        let store = HubStore::open_in_memory().unwrap();
        let newest = event("evt-z", "cam-a", EventKind::Motion, 200);
        let tied_first = event("evt:c", "cam-a", EventKind::Motion, 150);
        let tied_second = event("evt:b", "cam-a", EventKind::Motion, 150);
        let oldest = event("evt-a", "cam-a", EventKind::Motion, 100);
        for record in [
            tied_second.clone(),
            event("evt-other-camera", "cam-b", EventKind::Motion, 150),
            event("evt-other-kind", "cam-a", EventKind::Person, 150),
            event("evt-too-early", "cam-a", EventKind::Motion, 99),
            event("evt-too-late", "cam-a", EventKind::Motion, 201),
            newest.clone(),
            oldest.clone(),
            tied_first.clone(),
        ] {
            store.insert_event(record).await.unwrap();
        }

        let mut query = EventQuery {
            camera_id: Some("cam-a".into()),
            kind: Some(EventKind::Motion),
            since_ms: Some(100),
            until_ms: Some(200),
            limit: Some(10),
            cursor: None,
        };
        let first = store.query_events(query.clone(), 1, 2).await.unwrap();
        assert_eq!(first.events, vec![newest, tied_first]);
        assert_eq!(first.next_cursor.as_deref(), Some("3135303a6576743a63"));
        query.cursor = first.next_cursor;
        query.limit = None;
        let second = store.query_events(query.clone(), 1, 2).await.unwrap();
        assert_eq!(second.events, vec![tied_second]);
        assert!(second.next_cursor.is_some());
        query.cursor = second.next_cursor;
        let last = store.query_events(query, 1, 2).await.unwrap();
        assert_eq!(last.events, vec![oldest]);
        assert!(last.next_cursor.is_none());
    }

    #[tokio::test]
    async fn invalid_filters_cursors_and_timestamps_return_invalid_request() {
        let store = HubStore::open_in_memory().unwrap();
        let invalid_queries = [
            EventQuery {
                limit: Some(0),
                ..EventQuery::default()
            },
            EventQuery {
                since_ms: Some(2),
                until_ms: Some(1),
                ..EventQuery::default()
            },
            EventQuery {
                until_ms: Some(u64::MAX),
                ..EventQuery::default()
            },
        ];
        for query in invalid_queries.into_iter().chain(
            [
                "0",
                "xyz!",
                "ff",
                "3130",
                "313a",
                "2d313a65",
                "393232333337323033363835343737353830383a65",
            ]
            .map(|cursor| EventQuery {
                cursor: Some(cursor.into()),
                ..EventQuery::default()
            }),
        ) {
            assert!(matches!(
                store.query_events(query, 1, 2).await,
                Err(HubError::InvalidRequest(_))
            ));
        }
        let record = event("evt-a", "cam-a", EventKind::Motion, u64::MAX);
        assert!(matches!(
            store.insert_event(record).await,
            Err(HubError::InvalidRequest(_))
        ));
    }
}
