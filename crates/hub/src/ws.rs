//! Client <-> Hub multiplexed WebSocket (`GET /ws`).
//!
//! Text frames carry JSON control/event envelopes; binary frames carry media frames. Each
//! connection runs a **writer task** (sole owner of the socket sink) and a **reader loop** (owner of
//! the socket stream). The reader never writes to the socket directly: it enqueues [`WriterCmd`]s
//! on a bounded channel. The writer uses a biased `select!` (commands, then control bus, then media)
//! so `StreamSubscribed` is always written before any binary GOP replay frames, and so a stalled
//! client only stops polling its *own* media subscribers (the media hub then drops/resyncs frames
//! for that client without affecting anyone else).

use std::collections::HashSet;
use std::sync::Arc;
use std::task::{Context, Poll};
use std::time::Duration;

use axum::extract::ws::{Message, WebSocket, WebSocketUpgrade};
use axum::extract::State;
use axum::http::{header, HeaderMap};
use axum::response::{IntoResponse, Response};
use axum::routing::get;
use axum::Router;
use futures_util::stream::SplitSink;
use futures_util::{SinkExt, StreamExt};
use tokio::sync::broadcast::error::RecvError;
use tokio::sync::{broadcast, mpsc, oneshot, Notify};
use tokio::task::JoinHandle;
use watchwall_protocol::{
    ApiError, ApiErrorCode, CameraCapability, CameraInfo, StreamProfile, WsClientEnvelope,
    WsClientMessage, WsServerEnvelope, WsServerMessage, PROTOCOL_VERSION,
};

use crate::error::HubError;
use crate::media::{FanoutFrame, MediaSubscriber};
use crate::state::{AppState, BroadcastNotice};

/// Bounded capacity of the reader -> writer command channel.
const WRITER_CHANNEL_CAPACITY: usize = 64;
/// How long to wait for the writer to flush and exit before aborting it.
const WRITER_SHUTDOWN_TIMEOUT: Duration = Duration::from_secs(5);
/// Maximum time a single outbound WebSocket frame send may stall before evicting the client.
const WS_SEND_TIMEOUT: Duration = Duration::from_secs(15);
/// Maximum inbound client control message/frame size (64 KiB).
const MAX_CLIENT_WS_BYTES: usize = 64 * 1024;

type WsSink = SplitSink<WebSocket, Message>;

/// Router exposing `GET /ws`.
pub fn ws_router() -> Router<Arc<AppState>> {
    Router::new().route("/ws", get(ws_handler))
}

fn is_loopback_origin(origin: &str) -> bool {
    let Some((scheme, rest)) = origin.trim().split_once("://") else {
        return false;
    };
    if !scheme.eq_ignore_ascii_case("http") && !scheme.eq_ignore_ascii_case("https") {
        return false;
    }
    let authority = rest.split('/').next().unwrap_or("");
    if authority.is_empty() || authority.contains('@') {
        return false;
    }
    let valid_port = |port: &str| {
        !port.is_empty() && port.bytes().all(|b| b.is_ascii_digit()) && port.parse::<u16>().is_ok()
    };
    let host = if let Some(after_open) = authority.strip_prefix('[') {
        let Some((ipv6, port_part)) = after_open.split_once(']') else {
            return false;
        };
        if !port_part.is_empty() && !port_part.strip_prefix(':').is_some_and(valid_port) {
            return false;
        }
        ipv6
    } else if let Some((h, port)) = authority.split_once(':') {
        if !valid_port(port) {
            return false;
        }
        h
    } else {
        authority
    };
    host.eq_ignore_ascii_case("localhost") || host == "127.0.0.1" || host == "::1"
}

/// Upgrade handler for `GET /ws`.
pub async fn ws_handler(
    ws: WebSocketUpgrade,
    headers: HeaderMap,
    State(state): State<Arc<AppState>>,
) -> Response {
    if state.config.auth_token.is_none() {
        if let Some(origin) = headers.get(header::ORIGIN) {
            if !origin.to_str().is_ok_and(is_loopback_origin) {
                return HubError::Unauthorized("disallowed websocket origin".to_string())
                    .into_response();
            }
        }
    }
    let cameras = match state.list_cameras().await {
        Ok(cameras) => cameras,
        Err(err) => return err.into_response(),
    };
    let auth = state.auth_status().await;
    let hello = WsServerEnvelope::new(
        None,
        WsServerMessage::Hello {
            hub_version: env!("CARGO_PKG_VERSION").to_string(),
            protocol_version: PROTOCOL_VERSION,
            cameras,
            auth: auth.auth,
        },
    );
    ws.max_message_size(MAX_CLIENT_WS_BYTES)
        .max_frame_size(MAX_CLIENT_WS_BYTES)
        .on_upgrade(move |socket| handle_socket(socket, state, hello))
}

/// Commands sent from the reader to the writer task.
enum WriterCmd {
    /// Serialize and send a text envelope.
    SendEnvelope(Box<WsServerEnvelope>),
    /// Start forwarding media for `camera_id`, replacing any previous subscription for it.
    AddSubscription {
        camera_id: String,
        stream_id: u32,
        subscriber: MediaSubscriber,
    },
    /// Stop forwarding media for `camera_id`; replies with the removed stream id, if any.
    RemoveSubscription {
        camera_id: String,
        stream_id: Option<u32>,
        reply: oneshot::Sender<Option<u32>>,
    },
    /// `None` unsubscribes from the control bus; `Some(set)` subscribes (empty set = all cameras).
    SetEventFilter(Option<HashSet<String>>),
    /// Flush earlier commands, send a close frame and exit.
    Close,
}

struct Subscription {
    camera_id: String,
    stream_id: u32,
    subscriber: MediaSubscriber,
}

/// Result of polling the set of subscriptions once.
enum MediaPoll {
    Frame(FanoutFrame),
    /// The hub side of the subscription at this index is gone.
    Closed(usize),
}

/// Round-robin poll over `subs`, starting at `*cursor`.
fn poll_round_robin(
    subs: &mut [Subscription],
    cursor: &mut usize,
    cx: &mut Context<'_>,
) -> Poll<MediaPoll> {
    let len = subs.len();
    if len == 0 {
        return Poll::Pending;
    }
    let start = *cursor % len;
    for offset in 0..len {
        let idx = (start + offset) % len;
        match subs[idx].subscriber.poll_recv(cx) {
            Poll::Ready(Some(frame)) => {
                *cursor = idx + 1;
                return Poll::Ready(MediaPoll::Frame(frame));
            }
            Poll::Ready(None) => return Poll::Ready(MediaPoll::Closed(idx)),
            Poll::Pending => {}
        }
    }
    Poll::Pending
}

/// Whether a control-bus notice should be forwarded under `filter` (empty = all cameras).
/// Global notices (no camera id, e.g. auth state changes) always pass.
fn notice_matches(filter: &HashSet<String>, notice: &BroadcastNotice) -> bool {
    if filter.is_empty() {
        return true;
    }
    match &notice.camera_id {
        Some(id) => filter.contains(id),
        None => true,
    }
}

fn encode_envelope(envelope: &WsServerEnvelope) -> Option<Message> {
    match serde_json::to_string(envelope) {
        Ok(text) => Some(Message::Text(text.into())),
        Err(err) => {
            tracing::error!(error = %err, "failed to serialize ws envelope");
            None
        }
    }
}

/// Send `msg`, giving up early on reader close or send timeout so stalled clients are evicted.
/// Returns `false` if the writer should exit.
async fn send_or_close(sink: &mut WsSink, msg: Message, close: &Notify) -> bool {
    tokio::select! {
        biased;
        _ = close.notified() => false,
        res = tokio::time::timeout(WS_SEND_TIMEOUT, sink.send(msg)) => match res {
            Ok(Ok(())) => true,
            Ok(Err(err)) => {
                tracing::debug!(error = %err, "ws send failed; closing writer");
                false
            }
            Err(_) => {
                tracing::warn!("ws send timed out; evicting stalled client");
                false
            }
        },
    }
}

async fn writer_task(
    mut sink: WsSink,
    mut cmd_rx: mpsc::Receiver<WriterCmd>,
    state: Arc<AppState>,
    close: Arc<Notify>,
) {
    let mut subscriptions: Vec<Subscription> = Vec::new();
    let mut cursor = 0usize;
    let mut bus_rx: Option<broadcast::Receiver<BroadcastNotice>> = None;
    let mut filter: HashSet<String> = HashSet::new();

    loop {
        tokio::select! {
            biased;

            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { break };
                match cmd {
                    WriterCmd::SendEnvelope(envelope) => {
                        if let Some(msg) = encode_envelope(&envelope) {
                            if !send_or_close(&mut sink, msg, &close).await {
                                break;
                            }
                        }
                    }
                    WriterCmd::AddSubscription { camera_id, stream_id, subscriber } => {
                        subscriptions.retain(|s| s.camera_id != camera_id);
                        subscriptions.push(Subscription { camera_id, stream_id, subscriber });
                    }
                    WriterCmd::RemoveSubscription { camera_id, stream_id, reply } => {
                        let removed = subscriptions.iter().position(|s| {
                            s.camera_id == camera_id
                                && stream_id.map_or(true, |id| id == s.stream_id)
                        });
                        let removed = removed.map(|idx| subscriptions.remove(idx).stream_id);
                        let _ = reply.send(removed);
                    }
                    WriterCmd::SetEventFilter(new_filter) => match new_filter {
                        None => {
                            bus_rx = None;
                            filter.clear();
                        }
                        Some(set) => {
                            if bus_rx.is_none() {
                                bus_rx = Some(state.bus.subscribe());
                            }
                            filter = set;
                        }
                    },
                    WriterCmd::Close => {
                        let _ = send_or_close(&mut sink, Message::Close(None), &close).await;
                        break;
                    }
                }
            }

            notice = async { bus_rx.as_mut().expect("guarded").recv().await }, if bus_rx.is_some() => {
                match notice {
                    Ok(notice) => {
                        if notice_matches(&filter, &notice) {
                            let envelope = WsServerEnvelope::new(None, notice.message);
                            if let Some(msg) = encode_envelope(&envelope) {
                                if !send_or_close(&mut sink, msg, &close).await {
                                    break;
                                }
                            }
                        }
                    }
                    Err(RecvError::Lagged(skipped)) => {
                        tracing::warn!(skipped, "ws event subscriber lagged; continuing");
                    }
                    Err(RecvError::Closed) => bus_rx = None,
                }
            }

            polled = std::future::poll_fn(|cx| poll_round_robin(&mut subscriptions, &mut cursor, cx)),
                if !subscriptions.is_empty() =>
            {
                match polled {
                    MediaPoll::Frame(frame) => {
                        if !send_or_close(&mut sink, Message::Binary(frame.encoded), &close).await {
                            break;
                        }
                    }
                    MediaPoll::Closed(idx) => {
                        subscriptions.remove(idx);
                    }
                }
            }

            _ = close.notified() => break,
        }
    }
    // Dropping `subscriptions` detaches every MediaSubscriber (viewer_count decrements).
    drop(subscriptions);
    let _ = sink.close().await;
}

async fn handle_socket(socket: WebSocket, state: Arc<AppState>, hello: WsServerEnvelope) {
    let (sink, mut stream) = socket.split();
    let (cmd_tx, cmd_rx) = mpsc::channel(WRITER_CHANNEL_CAPACITY);
    let close = Arc::new(Notify::new());

    // Enqueue the greeting before the writer (or reader) starts so it is always first.
    let _ = cmd_tx.try_send(WriterCmd::SendEnvelope(Box::new(hello)));

    let mut writer: JoinHandle<()> = tokio::spawn(writer_task(
        sink,
        cmd_rx,
        Arc::clone(&state),
        Arc::clone(&close),
    ));
    let mut writer_done = false;
    let conn = Conn { state, cmd_tx };
    let mut closing_gracefully = false;

    loop {
        let incoming = tokio::select! {
            biased;
            _ = &mut writer => {
                writer_done = true;
                break;
            }
            msg = stream.next() => msg,
        };
        let msg = match incoming {
            Some(Ok(msg)) => msg,
            Some(Err(err)) => {
                tracing::debug!(error = %err, "ws read error");
                break;
            }
            None => break,
        };
        match msg {
            Message::Text(raw) => match conn.handle_text(raw.as_str()).await {
                Flow::Continue => {}
                Flow::Close => {
                    closing_gracefully = true;
                    break;
                }
                Flow::WriterGone => break,
            },
            Message::Binary(_) => {
                if conn
                    .reply_error(
                        None,
                        ApiError::new(
                            ApiErrorCode::InvalidRequest,
                            "binary frames from clients are not accepted",
                        ),
                    )
                    .await
                    .is_err()
                {
                    break;
                }
            }
            Message::Ping(_) | Message::Pong(_) => {}
            Message::Close(_) => break,
        }
    }

    if !writer_done {
        if !closing_gracefully {
            // Nothing worth flushing; unblock a writer possibly stalled on a full TCP buffer.
            close.notify_one();
        }
        match tokio::time::timeout(WRITER_SHUTDOWN_TIMEOUT, &mut writer).await {
            Ok(_) => {}
            Err(_) => writer.abort(),
        }
    }
}

enum Flow {
    Continue,
    /// Close was enqueued; let the writer flush it.
    Close,
    /// The writer task is gone; stop reading.
    WriterGone,
}

struct Conn {
    state: Arc<AppState>,
    cmd_tx: mpsc::Sender<WriterCmd>,
}

impl Conn {
    async fn cmd(&self, cmd: WriterCmd) -> Result<(), ()> {
        self.cmd_tx.send(cmd).await.map_err(|_| ())
    }

    async fn reply(&self, request_id: Option<String>, message: WsServerMessage) -> Result<(), ()> {
        self.cmd(WriterCmd::SendEnvelope(Box::new(WsServerEnvelope::new(
            request_id, message,
        ))))
        .await
    }

    async fn reply_error(&self, request_id: Option<String>, error: ApiError) -> Result<(), ()> {
        self.reply(request_id, WsServerMessage::Error { error })
            .await
    }

    async fn reply_result(
        &self,
        request_id: Option<String>,
        result: Result<WsServerMessage, HubError>,
    ) -> Flow {
        let sent = match result {
            Ok(message) => self.reply(request_id, message).await,
            Err(err) => {
                if let HubError::Internal(details) = &err {
                    tracing::error!(error = %details, "ws internal error");
                }
                self.reply_error(request_id, err.to_api_error()).await
            }
        };
        match sent {
            Ok(()) => Flow::Continue,
            Err(()) => Flow::WriterGone,
        }
    }

    async fn handle_text(&self, raw: &str) -> Flow {
        let envelope: WsClientEnvelope = match serde_json::from_str(raw) {
            Ok(envelope) => envelope,
            Err(err) => {
                let error = ApiError::new(
                    ApiErrorCode::InvalidRequest,
                    format!("invalid message: {err}"),
                );
                return match self.reply_error(None, error).await {
                    Ok(()) => Flow::Continue,
                    Err(()) => Flow::WriterGone,
                };
            }
        };
        let request_id = envelope.request_id;
        if envelope.protocol_version != PROTOCOL_VERSION {
            let error = ApiError::new(
                ApiErrorCode::InvalidRequest,
                format!(
                    "unsupported protocol_version {}; hub speaks {PROTOCOL_VERSION}",
                    envelope.protocol_version
                ),
            );
            if self.reply_error(request_id, error).await.is_err()
                || self.cmd(WriterCmd::Close).await.is_err()
            {
                return Flow::WriterGone;
            }
            return Flow::Close;
        }
        self.dispatch(request_id, envelope.message).await
    }

    async fn dispatch(&self, request_id: Option<String>, message: WsClientMessage) -> Flow {
        match message {
            WsClientMessage::Ping { timestamp_ms } => {
                let pong = WsServerMessage::Pong {
                    timestamp_ms,
                    server_time_ms: crate::now_unix_ms(),
                };
                self.reply_result(request_id, Ok(pong)).await
            }
            WsClientMessage::SubscribeStream {
                camera_id,
                profile,
                idle_timeout_secs: _,
            } => self.subscribe_stream(request_id, camera_id, profile).await,
            WsClientMessage::UnsubscribeStream {
                camera_id,
                stream_id,
            } => {
                self.unsubscribe_stream(request_id, camera_id, stream_id)
                    .await
            }
            WsClientMessage::SubscribeEvents { camera_ids } => {
                let set: HashSet<String> = camera_ids.into_iter().collect();
                self.flow(self.cmd(WriterCmd::SetEventFilter(Some(set))).await)
            }
            WsClientMessage::UnsubscribeEvents => {
                self.flow(self.cmd(WriterCmd::SetEventFilter(None)).await)
            }
            WsClientMessage::PtzCommand { camera_id, command } => {
                let result = async {
                    let camera = self.camera_with(&camera_id, CameraCapability::Ptz).await?;
                    let result = self.state.backend.send_ptz(&camera, command).await?;
                    Ok(WsServerMessage::PtzResult { result })
                }
                .await;
                self.reply_result(request_id, result).await
            }
            WsClientMessage::StartSdPlayback { request } => {
                let result = async {
                    let camera = self
                        .camera_with(&request.camera_id, CameraCapability::SdPlayback)
                        .await?;
                    let session = self
                        .state
                        .backend
                        .start_sd_playback(&camera, request)
                        .await?;
                    Ok(WsServerMessage::SdPlaybackStarted { session })
                }
                .await;
                self.reply_result(request_id, result).await
            }
            WsClientMessage::StopSdPlayback { request } => {
                let result = async {
                    let camera = self
                        .camera_with(&request.camera_id, CameraCapability::SdPlayback)
                        .await?;
                    self.state
                        .backend
                        .stop_sd_playback(&camera, request.clone())
                        .await?;
                    Ok(WsServerMessage::SdPlaybackStopped {
                        camera_id: request.camera_id,
                        session_id: request.session_id,
                        stream_id: 0,
                    })
                }
                .await;
                self.reply_result(request_id, result).await
            }
            WsClientMessage::SubmitAuthChallenge { submission } => {
                // Never log `submission`: it may contain passwords / 2FA codes.
                let result = async {
                    let resp = self.state.backend.submit_auth_challenge(submission).await?;
                    let current = self.state.auth_status().await;
                    let status = self
                        .state
                        .set_auth_status(resp.auth, current.bridge_connected)
                        .await;
                    Ok(WsServerMessage::AuthStateChanged {
                        auth: status.auth,
                        bridge_connected: status.bridge_connected,
                        updated_at_ms: status.updated_at_ms,
                    })
                }
                .await;
                self.reply_result(request_id, result).await
            }
        }
    }

    fn flow(&self, sent: Result<(), ()>) -> Flow {
        match sent {
            Ok(()) => Flow::Continue,
            Err(()) => Flow::WriterGone,
        }
    }

    async fn camera_with(
        &self,
        camera_id: &str,
        capability: CameraCapability,
    ) -> Result<CameraInfo, HubError> {
        let camera = self.state.require_camera(camera_id).await?;
        if !camera.has_capability(capability) {
            return Err(HubError::UnsupportedCapability(format!(
                "camera {camera_id} does not support {capability:?}"
            )));
        }
        Ok(camera)
    }

    async fn subscribe_stream(
        &self,
        request_id: Option<String>,
        camera_id: String,
        profile: Option<StreamProfile>,
    ) -> Flow {
        let camera = match self.state.require_camera(&camera_id).await {
            Ok(camera) => camera,
            Err(err) => return self.reply_result(request_id, Err(err)).await,
        };
        let wanted = profile.unwrap_or(camera.preferred_profile);
        let capability = capability_for_profile(wanted);
        if !camera.has_capability(capability) {
            let err = HubError::UnsupportedCapability(format!(
                "camera {camera_id} does not support profile {wanted:?}"
            ));
            return self.reply_result(request_id, Err(err)).await;
        }
        let (start, subscriber) =
            self.state
                .media
                .subscribe(&camera_id, wanted, camera.is_battery_solar());
        let stream_id = start.stream_id;
        // Ordering invariant: StreamSubscribed is enqueued BEFORE AddSubscription. The writer
        // drains commands before polling media, so no binary frame precedes this text frame.
        let subscribed = WsServerMessage::StreamSubscribed {
            camera_id: start.camera_id,
            stream_id,
            profile: start.profile,
            state: start.state,
        };
        if self.reply(request_id, subscribed).await.is_err() {
            return Flow::WriterGone;
        }
        self.flow(
            self.cmd(WriterCmd::AddSubscription {
                camera_id,
                stream_id,
                subscriber,
            })
            .await,
        )
    }

    async fn unsubscribe_stream(
        &self,
        request_id: Option<String>,
        camera_id: String,
        stream_id: Option<u32>,
    ) -> Flow {
        let (reply, reply_rx) = oneshot::channel();
        let sent = self
            .cmd(WriterCmd::RemoveSubscription {
                camera_id: camera_id.clone(),
                stream_id,
                reply,
            })
            .await;
        if sent.is_err() {
            return Flow::WriterGone;
        }
        let Ok(removed) = reply_rx.await else {
            return Flow::WriterGone;
        };
        let result = match removed {
            Some(removed_id) => Ok(WsServerMessage::StreamUnsubscribed {
                camera_id,
                stream_id: removed_id,
            }),
            None => Err(HubError::NotFound(format!(
                "no active stream subscription for camera {camera_id}"
            ))),
        };
        self.reply_result(request_id, result).await
    }
}

/// Camera capability required to serve a stream profile.
fn capability_for_profile(profile: StreamProfile) -> CameraCapability {
    match profile {
        StreamProfile::Rtsp => CameraCapability::Rtsp,
        StreamProfile::P2P | StreamProfile::P2PHd => CameraCapability::P2P,
        StreamProfile::SdPlayback => CameraCapability::SdPlayback,
    }
}

#[cfg(test)]
mod tests {
    use super::*;
    use crate::media::{MediaHub, MediaHubConfig};
    use watchwall_protocol::{FrameFlags, MediaCodec};

    fn hub() -> MediaHub {
        MediaHub::new(MediaHubConfig {
            subscriber_channel_capacity: 16,
            max_gop_frames: 16,
            max_gop_bytes: 1 << 20,
        })
    }

    fn subscription(hub: &MediaHub, camera: &str) -> Subscription {
        let (resp, subscriber) = hub.subscribe(camera, StreamProfile::Rtsp, false);
        Subscription {
            camera_id: camera.to_string(),
            stream_id: resp.stream_id,
            subscriber,
        }
    }

    async fn next_media(subs: &mut [Subscription], cursor: &mut usize) -> MediaPoll {
        tokio::time::timeout(
            Duration::from_secs(1),
            std::future::poll_fn(|cx| poll_round_robin(subs, cursor, cx)),
        )
        .await
        .expect("media within 1s")
    }

    #[tokio::test]
    async fn round_robin_alternates_between_subscriptions() {
        let hub = hub();
        let mut subs = vec![subscription(&hub, "cam-a"), subscription(&hub, "cam-b")];
        for pts in 0..3u64 {
            for cam in ["cam-a", "cam-b"] {
                hub.publish_frame(
                    cam,
                    MediaCodec::H264,
                    FrameFlags::NONE,
                    pts,
                    &[0, 0, 0, 1, 1],
                )
                .unwrap();
            }
        }
        let mut cursor = 0;
        let mut stream_ids = Vec::new();
        for _ in 0..6 {
            match next_media(&mut subs, &mut cursor).await {
                MediaPoll::Frame(frame) => stream_ids.push(frame.header.stream_id),
                MediaPoll::Closed(_) => panic!("unexpected close"),
            }
        }
        let (a, b) = (subs[0].stream_id, subs[1].stream_id);
        assert_eq!(stream_ids, vec![a, b, a, b, a, b]);
    }

    #[tokio::test]
    async fn empty_subscriptions_stay_pending() {
        let mut subs: Vec<Subscription> = Vec::new();
        let mut cursor = 0;
        let res = tokio::time::timeout(
            Duration::from_millis(20),
            std::future::poll_fn(|cx| poll_round_robin(&mut subs, &mut cursor, cx)),
        )
        .await;
        assert!(res.is_err());
    }

    #[tokio::test]
    async fn dropping_subscription_detaches_viewer() {
        let hub = hub();
        let subs = vec![subscription(&hub, "cam-a")];
        assert_eq!(hub.camera_metrics("cam-a").viewer_count, 1);
        drop(subs);
        assert_eq!(hub.camera_metrics("cam-a").viewer_count, 0);
    }

    fn notice(camera: Option<&str>) -> BroadcastNotice {
        BroadcastNotice {
            camera_id: camera.map(str::to_string),
            message: WsServerMessage::Pong {
                timestamp_ms: 0,
                server_time_ms: 0,
            },
        }
    }

    #[test]
    fn event_filter_matching() {
        let all = HashSet::new();
        assert!(notice_matches(&all, &notice(Some("cam-a"))));
        assert!(notice_matches(&all, &notice(None)));

        let only_a: HashSet<String> = ["cam-a".to_string()].into_iter().collect();
        assert!(notice_matches(&only_a, &notice(Some("cam-a"))));
        assert!(!notice_matches(&only_a, &notice(Some("cam-b"))));
        // Global notices (e.g. auth changes) are never filtered out.
        assert!(notice_matches(&only_a, &notice(None)));
    }

    #[test]
    fn profile_capability_mapping() {
        assert_eq!(
            capability_for_profile(StreamProfile::Rtsp),
            CameraCapability::Rtsp
        );
        assert_eq!(
            capability_for_profile(StreamProfile::P2P),
            CameraCapability::P2P
        );
        assert_eq!(
            capability_for_profile(StreamProfile::P2PHd),
            CameraCapability::P2P
        );
        assert_eq!(
            capability_for_profile(StreamProfile::SdPlayback),
            CameraCapability::SdPlayback
        );
    }

    #[test]
    fn loopback_origin_validation() {
        for allowed in [
            "http://localhost",
            "http://localhost:3000",
            "https://127.0.0.1:8791",
            "http://[::1]:5173",
            "https://[::1]",
        ] {
            assert!(is_loopback_origin(allowed), "expected allowed: {allowed}");
        }
        for rejected in [
            "https://example.com",
            "http://localhost.example.com",
            "http://user@127.0.0.1",
            "null",
            "file://localhost",
            "http://127.0.0.1:99999",
        ] {
            assert!(
                !is_loopback_origin(rejected),
                "expected rejected: {rejected}"
            );
        }
    }
}
