//! Client <-> Hub multiplexed WebSocket (`GET /ws`).
//!
//! Text frames carry JSON control/event envelopes; binary frames carry media frames. Each
//! connection runs a **writer task** (sole owner of the socket sink) and a **reader loop** (owner of
//! the socket stream). The reader never writes to the socket directly: it enqueues [`WriterCmd`]s
//! on a bounded channel. The writer uses a biased `select!` (commands, then control bus, then media)
//! so `StreamSubscribed` is always written before any binary GOP replay frames, and so a stalled
//! client only stops polling its *own* media subscribers (the media hub then drops/resyncs frames
//! for that client without affecting anyone else).

use std::collections::{HashMap, HashSet, VecDeque};
use std::sync::{Arc, Mutex, MutexGuard, PoisonError};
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
use tokio::task::{AbortHandle, Id, JoinHandle, JoinSet};
use watchwall_protocol::{
    ApiError, ApiErrorCode, AuthStatusResponse, CameraCapability, CameraId, CameraInfo,
    StreamProfile, WsClientEnvelope, WsClientMessage, WsServerEnvelope, WsServerMessage,
    PROTOCOL_VERSION,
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
const MAX_IN_FLIGHT_WS_OPS: usize = 16;
const CLOSED_PLAYBACK_HISTORY: usize = 64;
const PLAYBACK_DRAIN_TIMEOUT: Duration = Duration::from_millis(50);

type WsSink = SplitSink<WebSocket, Message>;
type PlaybackKey = (String, String);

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
    /// Read the current bridge auth state when the writer sends the reply.
    ReplyAuthStatus { request_id: Option<String> },
    /// Send the correlated reply and attach media in the same writer command.
    AttachSubscription {
        envelope: Box<WsServerEnvelope>,
        attachment: SubscriptionAttachment,
    },
    /// Stop forwarding media for `camera_id`; replies with the removed stream id, if any.
    RemoveSubscription {
        camera_id: String,
        stream_id: Option<u32>,
        reply: oneshot::Sender<Option<u32>>,
    },
    BeginPlaybackStop {
        key: PlaybackKey,
        reply: oneshot::Sender<bool>,
    },
    CompleteStopPlayback {
        key: PlaybackKey,
        request_id: Option<String>,
        stream_id: u32,
    },
    FailPlaybackStop {
        key: PlaybackKey,
        request_id: Option<String>,
        error: HubError,
    },
    /// `None` unsubscribes from the control bus; `Some(set)` subscribes (empty set = all cameras).
    SetEventFilter(Option<HashSet<String>>),
    /// Flush earlier commands, send a close frame and exit.
    Close,
}

enum SubscriptionAttachment {
    Ready(Subscription),
    Pending {
        live: Arc<LiveAttachment>,
        applied: oneshot::Sender<()>,
    },
}

#[derive(Default)]
struct LiveAttachment(Mutex<LiveAttachmentState>);

#[derive(Default)]
enum LiveAttachmentState {
    #[default]
    Waiting,
    Queued(Subscription),
    Consumed,
}

impl LiveAttachment {
    fn lock(&self) -> MutexGuard<'_, LiveAttachmentState> {
        self.0.lock().unwrap_or_else(PoisonError::into_inner)
    }

    fn queue(&self, subscription: Subscription) -> bool {
        let mut slot = self.lock();
        if !matches!(*slot, LiveAttachmentState::Waiting) {
            return false;
        }
        *slot = LiveAttachmentState::Queued(subscription);
        true
    }

    fn take(&self) -> Option<Subscription> {
        match std::mem::replace(&mut *self.lock(), LiveAttachmentState::Consumed) {
            LiveAttachmentState::Queued(subscription) => Some(subscription),
            LiveAttachmentState::Waiting | LiveAttachmentState::Consumed => None,
        }
    }
}

struct Subscription {
    kind: SubscriptionKind,
    stream_id: u32,
    subscriber: MediaSubscriber,
}

#[derive(PartialEq, Eq)]
enum SubscriptionKind {
    Live { camera_id: String },
    Playback(PlaybackKey),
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
    stopping_playback: &HashMap<PlaybackKey, Option<WsServerMessage>>,
    cx: &mut Context<'_>,
) -> Poll<MediaPoll> {
    let len = subs.len();
    if len == 0 {
        return Poll::Pending;
    }
    let start = *cursor % len;
    for offset in 0..len {
        let idx = (start + offset) % len;
        if matches!(&subs[idx].kind, SubscriptionKind::Playback(key) if stopping_playback.contains_key(key))
        {
            continue;
        }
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

fn auth_notice(status: AuthStatusResponse) -> WsServerMessage {
    WsServerMessage::AuthStateChanged {
        auth: status.auth,
        bridge_connected: status.bridge_connected,
        updated_at_ms: status.updated_at_ms,
    }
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

async fn send_envelope(sink: &mut WsSink, envelope: &WsServerEnvelope, close: &Notify) -> bool {
    match encode_envelope(envelope) {
        Some(msg) => send_or_close(sink, msg, close).await,
        None => true,
    }
}

fn remember_playback_close(closed: &mut VecDeque<u32>, stream_id: u32) {
    if closed.contains(&stream_id) {
        return;
    }
    if closed.len() == CLOSED_PLAYBACK_HISTORY {
        closed.pop_front();
    }
    closed.push_back(stream_id);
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
    let mut stopping_playback = HashMap::new();
    let mut closed_playback = VecDeque::with_capacity(CLOSED_PLAYBACK_HISTORY);

    'writer: loop {
        tokio::select! {
            biased;

            cmd = cmd_rx.recv() => {
                let Some(cmd) = cmd else { break };
                match cmd {
                    WriterCmd::SendEnvelope(envelope) => {
                        if !send_envelope(&mut sink, &envelope, &close).await {
                            break;
                        }
                    }
                    WriterCmd::ReplyAuthStatus { request_id } => {
                        let status = state.auth_status().await;
                        let envelope = WsServerEnvelope::new(request_id, auth_notice(status));
                        if !send_envelope(&mut sink, &envelope, &close).await {
                            break;
                        }
                    }
                    WriterCmd::AttachSubscription { envelope, attachment } => {
                        let (subscription, applied) = match attachment {
                            SubscriptionAttachment::Ready(subscription) => (subscription, None),
                            SubscriptionAttachment::Pending { live, applied } => {
                                let Some(subscription) = live.take() else { continue };
                                (subscription, Some(applied))
                            }
                        };
                        if !send_envelope(&mut sink, &envelope, &close).await {
                            break;
                        }
                        subscriptions.retain(|s| s.kind != subscription.kind);
                        subscriptions.push(subscription);
                        if let Some(applied) = applied {
                            let _ = applied.send(());
                        }
                    }
                    WriterCmd::RemoveSubscription { camera_id, stream_id, reply } => {
                        let removed = subscriptions.iter().position(|s| {
                            match &s.kind {
                                SubscriptionKind::Live { camera_id: id } => {
                                    id == &camera_id && stream_id.is_none_or(|id| id == s.stream_id)
                                }
                                SubscriptionKind::Playback((id, _)) => {
                                    id == &camera_id && stream_id == Some(s.stream_id)
                                }
                            }
                        });
                        let removed = removed.map(|idx| subscriptions.remove(idx).stream_id);
                        let _ = reply.send(removed);
                    }
                    WriterCmd::BeginPlaybackStop { key, reply } => {
                        let begun = !stopping_playback.contains_key(&key);
                        if reply.send(begun).is_ok() && begun {
                            stopping_playback.insert(key, None);
                        }
                    }
                    WriterCmd::CompleteStopPlayback { key, request_id, stream_id } => {
                        stopping_playback.remove(&key);
                        if let Some(idx) = subscriptions.iter().position(|sub| {
                            sub.stream_id == stream_id
                                && matches!(&sub.kind, SubscriptionKind::Playback(other) if other == &key)
                        }) {
                            let mut subscription = subscriptions.remove(idx);
                            let drain_deadline = tokio::time::Instant::now() + PLAYBACK_DRAIN_TIMEOUT;
                            while let Ok(Some(frame)) =
                                tokio::time::timeout_at(drain_deadline, subscription.subscriber.recv()).await
                            {
                                if !send_or_close(&mut sink, Message::Binary(frame.encoded), &close).await {
                                    break 'writer;
                                }
                            }
                        }
                        remember_playback_close(&mut closed_playback, stream_id);
                        let (camera_id, session_id) = key;
                        let message = WsServerMessage::SdPlaybackStopped { camera_id, session_id, stream_id };
                        if !send_envelope(&mut sink, &WsServerEnvelope::new(request_id, message), &close).await {
                            break;
                        }
                    }
                    WriterCmd::FailPlaybackStop { key, request_id, error } => {
                        let deferred = stopping_playback.remove(&key).flatten();
                        let envelope = WsServerEnvelope::new(request_id, ws_error(error));
                        if !send_envelope(&mut sink, &envelope, &close).await {
                            break;
                        }
                        if let Some(message) = deferred {
                            let WsServerMessage::SdPlaybackStopped { stream_id, .. } = &message else {
                                continue;
                            };
                            if bus_rx.is_some()
                                && (filter.is_empty() || filter.contains(&key.0))
                                && !closed_playback.contains(stream_id)
                                && !subscriptions.iter().any(|sub| {
                                    sub.stream_id == *stream_id && matches!(sub.kind, SubscriptionKind::Playback(_))
                                })
                            {
                                remember_playback_close(&mut closed_playback, *stream_id);
                                if !send_envelope(&mut sink, &WsServerEnvelope::new(None, message), &close).await {
                                    break;
                                }
                            }
                        }
                    }
                    WriterCmd::SetEventFilter(new_filter) => match new_filter {
                        None => {
                            bus_rx = None;
                            filter.clear();
                            for slot in stopping_playback.values_mut() {
                                *slot = None;
                            }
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
                            if let WsServerMessage::SdPlaybackStopped { camera_id, session_id, stream_id } = &notice.message {
                                if closed_playback.contains(stream_id)
                                    || subscriptions.iter().any(|sub| {
                                        sub.stream_id == *stream_id && matches!(sub.kind, SubscriptionKind::Playback(_))
                                    })
                                {
                                    continue;
                                }
                                if let Some(slot) = stopping_playback.get_mut(&(camera_id.clone(), session_id.clone())) {
                                    *slot = Some(notice.message);
                                    continue;
                                }
                            }
                            if state.bridge_controller().is_some() {
                                if let WsServerMessage::AuthStateChanged { auth, bridge_connected, updated_at_ms } = &notice.message {
                                    // A correlated reply can overtake older notices queued on the bus.
                                    let current = state.auth_status().await;
                                    if current.auth != *auth || current.bridge_connected != *bridge_connected
                                        || current.updated_at_ms != *updated_at_ms
                                    {
                                        continue;
                                    }
                                }
                            }
                            let envelope = WsServerEnvelope::new(None, notice.message);
                            if !send_envelope(&mut sink, &envelope, &close).await {
                                break;
                            }
                        }
                    }
                    Err(RecvError::Lagged(skipped)) => {
                        tracing::warn!(skipped, "ws event subscriber lagged; continuing");
                    }
                    Err(RecvError::Closed) => bus_rx = None,
                }
            }

            polled = std::future::poll_fn(|cx| poll_round_robin(&mut subscriptions, &mut cursor, &stopping_playback, cx)),
                if !subscriptions.is_empty() =>
            {
                match polled {
                    MediaPoll::Frame(frame) => {
                        if !send_or_close(&mut sink, Message::Binary(frame.encoded), &close).await {
                            break;
                        }
                    }
                    MediaPoll::Closed(idx) => {
                        let subscription = subscriptions.remove(idx);
                        if let SubscriptionKind::Playback((camera_id, session_id)) = subscription.kind {
                            let stream_id = subscription.stream_id;
                            if closed_playback.contains(&stream_id) {
                                continue;
                            }
                            remember_playback_close(&mut closed_playback, stream_id);
                            let message = WsServerMessage::SdPlaybackStopped { camera_id, session_id, stream_id };
                            if !send_envelope(&mut sink, &WsServerEnvelope::new(None, message), &close).await {
                                break;
                            }
                        }
                    }
                }
            }

            _ = close.notified() => break,
        }
    }
    // Dropping `subscriptions` detaches every MediaSubscriber (viewer_count decrements).
    drop(subscriptions);
    drop(cmd_rx);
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
    let mut ops = ConnectionOps::default();

    loop {
        let incoming = tokio::select! {
            biased;
            _ = &mut writer => {
                writer_done = true;
                break;
            }
            joined = ops.tasks.join_next_with_id(), if !ops.tasks.is_empty() => {
                if let Some(result) = joined {
                    let id = match result {
                        Ok((id, ())) => id,
                        Err(err) => {
                            if err.is_panic() {
                                tracing::error!("WebSocket bridge operation panicked");
                            }
                            err.id()
                        }
                    };
                    ops.finished(id);
                }
                continue;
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
            Message::Text(raw) => match conn.handle_text(raw.as_str(), &mut ops).await {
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

    ops.abort_all();
    drop(conn);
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

#[derive(Default)]
struct ConnectionOps {
    tasks: JoinSet<()>,
    live: HashMap<String, (AbortHandle, Arc<LiveAttachment>)>,
    op_tails: HashMap<OpQueueKey, oneshot::Receiver<()>>,
}

#[derive(Hash, PartialEq, Eq)]
enum OpQueueKey {
    Camera(CameraId),
    Auth,
}

struct OpDone(Option<oneshot::Sender<()>>);

impl Drop for OpDone {
    fn drop(&mut self) {
        if let Some(done) = self.0.take() {
            let _ = done.send(());
        }
    }
}

impl ConnectionOps {
    fn chain_op(
        &mut self,
        key: OpQueueKey,
        done: oneshot::Receiver<()>,
    ) -> Option<oneshot::Receiver<()>> {
        self.op_tails
            .retain(|_, tail| matches!(tail.try_recv(), Err(oneshot::error::TryRecvError::Empty)));
        self.op_tails.insert(key, done)
    }

    fn supersede_live(&mut self, camera_id: &str) {
        if let Some((task, attachment)) = self.live.remove(camera_id) {
            // Drop any subscriber queued for the writer immediately.
            drop(attachment.take());
            task.abort();
        }
    }

    fn finished(&mut self, generation: Id) {
        self.live.retain(|_, (task, _)| task.id() != generation);
    }

    fn abort_all(&mut self) {
        for (_, attachment) in self.live.values() {
            drop(attachment.take());
        }
        self.tasks.abort_all();
    }
}

enum Flow {
    Continue,
    /// Close was enqueued; let the writer flush it.
    Close,
    /// The writer task is gone; stop reading.
    WriterGone,
}

#[derive(Clone)]
struct Conn {
    state: Arc<AppState>,
    cmd_tx: mpsc::Sender<WriterCmd>,
}

fn ws_error(err: HubError) -> WsServerMessage {
    if let HubError::Internal(details) = &err {
        tracing::error!(error = %details, "ws internal error");
    }
    WsServerMessage::Error {
        error: err.to_api_error(),
    }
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
        let sent = self
            .reply(request_id, result.unwrap_or_else(ws_error))
            .await;
        match sent {
            Ok(()) => Flow::Continue,
            Err(()) => Flow::WriterGone,
        }
    }

    async fn handle_text(&self, raw: &str, ops: &mut ConnectionOps) -> Flow {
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
        self.dispatch(request_id, envelope.message, ops).await
    }

    async fn dispatch(
        &self,
        request_id: Option<String>,
        message: WsClientMessage,
        ops: &mut ConnectionOps,
    ) -> Flow {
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
                idle_timeout_secs,
            } => {
                let camera = match self.state.require_camera(&camera_id).await {
                    Ok(camera) => camera,
                    Err(err) => return self.reply_result(request_id, Err(err)).await,
                };
                let wanted = profile.unwrap_or(camera.preferred_profile);
                if !camera.has_capability(capability_for_profile(wanted)) {
                    let err = HubError::UnsupportedCapability(format!(
                        "camera {camera_id} does not support profile {wanted:?}"
                    ));
                    return self.reply_result(request_id, Err(err)).await;
                }
                if wanted != StreamProfile::SdPlayback {
                    if let Err(err) = self.state.validate_live_profile(&camera.id, wanted) {
                        return self.reply_result(request_id, Err(err)).await;
                    }
                }
                if matches!(wanted, StreamProfile::P2P | StreamProfile::P2PHd) {
                    if ops.tasks.len() >= MAX_IN_FLIGHT_WS_OPS {
                        return self.too_many_operations(request_id).await;
                    }
                    ops.supersede_live(&camera_id);
                    let conn = self.clone();
                    let attachment = Arc::new(LiveAttachment::default());
                    let pending = Arc::clone(&attachment);
                    let task = ops.tasks.spawn(async move {
                        conn.subscribe_stream(
                            request_id,
                            camera,
                            wanted,
                            idle_timeout_secs,
                            Some(pending),
                        )
                        .await;
                    });
                    ops.live.insert(camera_id, (task, attachment));
                    Flow::Continue
                } else {
                    if wanted == StreamProfile::Rtsp {
                        ops.supersede_live(&camera_id);
                    }
                    self.subscribe_stream(request_id, camera, wanted, idle_timeout_secs, None)
                        .await
                }
            }
            WsClientMessage::UnsubscribeStream {
                camera_id,
                stream_id,
            } => {
                if stream_id.is_none() {
                    ops.supersede_live(&camera_id);
                }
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
            operation @ (WsClientMessage::PtzCommand { .. }
            | WsClientMessage::StartSdPlayback { .. }
            | WsClientMessage::StopSdPlayback { .. }
            | WsClientMessage::SubmitAuthChallenge { .. }) => {
                if ops.tasks.len() >= MAX_IN_FLIGHT_WS_OPS {
                    return self.too_many_operations(request_id).await;
                }
                let key = match &operation {
                    WsClientMessage::PtzCommand { camera_id, .. } => {
                        OpQueueKey::Camera(camera_id.clone())
                    }
                    WsClientMessage::StartSdPlayback { request } => {
                        OpQueueKey::Camera(request.camera_id.clone())
                    }
                    WsClientMessage::StopSdPlayback { request } => {
                        OpQueueKey::Camera(request.camera_id.clone())
                    }
                    WsClientMessage::SubmitAuthChallenge { .. } => OpQueueKey::Auth,
                    _ => unreachable!("only queued bridge operations reach this arm"),
                };
                let (done_tx, done_rx) = oneshot::channel();
                let prev = ops.chain_op(key, done_rx);
                let done = OpDone(Some(done_tx));
                let conn = self.clone();
                ops.tasks.spawn(async move {
                    let _done = done;
                    if let Some(prev) = prev {
                        let _ = prev.await;
                    }
                    conn.dispatch_bridge(request_id, operation).await;
                });
                Flow::Continue
            }
        }
    }

    async fn too_many_operations(&self, request_id: Option<String>) -> Flow {
        self.reply_result(
            request_id,
            Err(HubError::Conflict(
                "too many WebSocket operations in flight".into(),
            )),
        )
        .await
    }

    async fn dispatch_bridge(&self, request_id: Option<String>, message: WsClientMessage) -> Flow {
        match message {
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
                    self.state
                        .start_sd_playback_session(&camera, request, true)
                        .await
                }
                .await;
                let (session, subscriber) = match result {
                    Ok((session, Some(subscriber))) => (session, subscriber),
                    Ok(_) => {
                        return self
                            .reply_result(
                                request_id,
                                Err(HubError::Internal(
                                    "SD playback started without a subscriber".into(),
                                )),
                            )
                            .await
                    }
                    Err(err) => return self.reply_result(request_id, Err(err)).await,
                };
                let subscription = Subscription {
                    kind: SubscriptionKind::Playback((
                        session.camera_id.clone(),
                        session.session_id.clone(),
                    )),
                    stream_id: session.stream_id,
                    subscriber,
                };
                self.attach(
                    request_id,
                    WsServerMessage::SdPlaybackStarted { session },
                    subscription,
                    None,
                )
                .await
            }
            WsClientMessage::StopSdPlayback { request } => {
                let camera = match self
                    .camera_with(&request.camera_id, CameraCapability::SdPlayback)
                    .await
                {
                    Ok(camera) => camera,
                    Err(err) => return self.reply_result(request_id, Err(err)).await,
                };
                let key = (request.camera_id.clone(), request.session_id.clone());
                let (reply, reply_rx) = oneshot::channel();
                if self
                    .cmd(WriterCmd::BeginPlaybackStop {
                        key: key.clone(),
                        reply,
                    })
                    .await
                    .is_err()
                {
                    return Flow::WriterGone;
                }
                let Ok(begun) = reply_rx.await else {
                    return Flow::WriterGone;
                };
                if !begun {
                    return self
                        .reply_result(
                            request_id,
                            Err(HubError::Conflict("SD playback is already stopping".into())),
                        )
                        .await;
                }
                let result = self.state.stop_sd_playback_session(&camera, request).await;
                let cmd = match result {
                    Ok(stream_id) => WriterCmd::CompleteStopPlayback {
                        key,
                        request_id,
                        stream_id,
                    },
                    Err(error) => WriterCmd::FailPlaybackStop {
                        key,
                        request_id,
                        error,
                    },
                };
                self.flow(self.cmd(cmd).await)
            }
            WsClientMessage::SubmitAuthChallenge { submission } => {
                // Never log `submission`: it may contain passwords / 2FA codes.
                let resp = match self.state.backend.submit_auth_challenge(submission).await {
                    Ok(resp) => resp,
                    Err(err) => return self.reply_result(request_id, Err(err)).await,
                };
                if self.state.bridge_controller().is_some() {
                    return self.flow(self.cmd(WriterCmd::ReplyAuthStatus { request_id }).await);
                }
                let status = self.state.auth_status().await;
                let applied = self
                    .state
                    .set_auth_status(resp.auth, status.bridge_connected)
                    .await;
                self.reply_result(request_id, Ok(auth_notice(applied)))
                    .await
            }
            _ => {
                self.reply_result(
                    request_id,
                    Err(HubError::Internal(
                        "unexpected background WebSocket command".into(),
                    )),
                )
                .await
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
        camera: CameraInfo,
        wanted: StreamProfile,
        idle_timeout_secs: Option<u32>,
        pending: Option<Arc<LiveAttachment>>,
    ) -> Flow {
        let camera_id = camera.id.clone();
        let (start, subscriber) = match self
            .state
            .subscribe_camera_stream(&camera, wanted, idle_timeout_secs)
            .await
        {
            Ok(subscription) => subscription,
            Err(err) => return self.reply_result(request_id, Err(err)).await,
        };
        let stream_id = start.stream_id;
        let kind = if wanted == StreamProfile::SdPlayback {
            let Some(session_id) = self
                .state
                .bridge_controller()
                .and_then(|bridge| bridge.playback_session_id(stream_id))
            else {
                return self
                    .reply_result(
                        request_id,
                        Err(HubError::NotFound(
                            "no active SD playback for camera".into(),
                        )),
                    )
                    .await;
            };
            SubscriptionKind::Playback((camera_id, session_id))
        } else {
            SubscriptionKind::Live { camera_id }
        };
        let subscribed = WsServerMessage::StreamSubscribed {
            camera_id: start.camera_id,
            stream_id,
            profile: start.profile,
            state: start.state,
        };
        let subscription = Subscription {
            kind,
            stream_id,
            subscriber,
        };
        self.attach(request_id, subscribed, subscription, pending)
            .await
    }

    async fn attach(
        &self,
        request_id: Option<String>,
        message: WsServerMessage,
        subscription: Subscription,
        pending: Option<Arc<LiveAttachment>>,
    ) -> Flow {
        // A pending live generation stays tracked until the writer consumes its attachment.
        let (attachment, applied) = match pending {
            Some(live) => {
                if !live.queue(subscription) {
                    return Flow::Continue;
                }
                let (applied, rx) = oneshot::channel();
                (SubscriptionAttachment::Pending { live, applied }, Some(rx))
            }
            None => (SubscriptionAttachment::Ready(subscription), None),
        };
        let envelope = Box::new(WsServerEnvelope::new(request_id, message));
        if self
            .cmd(WriterCmd::AttachSubscription {
                envelope,
                attachment,
            })
            .await
            .is_err()
        {
            return Flow::WriterGone;
        }
        if let Some(applied) = applied {
            let _ = applied.await;
        }
        Flow::Continue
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
            kind: SubscriptionKind::Live {
                camera_id: camera.into(),
            },
            stream_id: resp.stream_id,
            subscriber,
        }
    }

    async fn next_media(subs: &mut [Subscription], cursor: &mut usize) -> MediaPoll {
        let stopping = HashMap::new();
        tokio::time::timeout(
            Duration::from_secs(1),
            std::future::poll_fn(|cx| poll_round_robin(subs, cursor, &stopping, cx)),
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
        let stopping = HashMap::new();
        let res = tokio::time::timeout(
            Duration::from_millis(20),
            std::future::poll_fn(|cx| poll_round_robin(&mut subs, &mut cursor, &stopping, cx)),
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

    #[test]
    fn superseded_attachment_releases_its_viewer_before_the_writer_reads_it() {
        let hub = hub();
        let queued = LiveAttachment::default();
        assert!(queued.queue(subscription(&hub, "cam-a")));
        assert_eq!(hub.camera_metrics("cam-a").viewer_count, 1);
        drop(queued.take());
        assert_eq!(hub.camera_metrics("cam-a").viewer_count, 0);
        assert!(queued.take().is_none());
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
