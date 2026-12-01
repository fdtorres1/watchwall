use std::collections::{hash_map::RandomState, HashMap};
use std::fmt::Write as _;
use std::hash::BuildHasher;
use std::net::SocketAddr;
use std::sync::atomic::{AtomicBool, AtomicU64, Ordering};
use std::sync::{Arc, Mutex};
use std::time::{Duration, SystemTime};

use futures_util::{SinkExt, StreamExt};
use tokio::net::{lookup_host, TcpStream};
use tokio::sync::{mpsc, oneshot, watch, Notify};
use tokio::time::{sleep_until, timeout, Instant};
use tokio_tungstenite::tungstenite::{
    client::IntoClientRequest, protocol::WebSocketConfig, Message,
};
use tokio_tungstenite::{client_async_with_config, WebSocketStream};
use url::Url;
use watchwall_protocol::{
    AuthState, BridgeCameraDescriptor, BridgeError, BridgeErrorCode, BridgeToHubEnvelope,
    BridgeToHubMessage, HubToBridgeEnvelope, HubToBridgeMessage, MediaFrameRef, PROTOCOL_VERSION,
};

use crate::error::HubError;

use super::lock;
use super::process::process_tree_owns_connection;

const CHANNEL_CAPACITY: usize = 256;
const MAX_MESSAGE_BYTES: usize = 32 * 1024 * 1024;
const WRITE_TIMEOUT: Duration = Duration::from_secs(5);
const CLOSE_TIMEOUT: Duration = Duration::from_millis(500);

/// Canonical WebSocket URL and the matching sidecar listen settings.
#[derive(Debug, Clone, PartialEq, Eq)]
pub struct ParsedBridgeEndpoint {
    pub url: String,
    pub host: String,
    pub port: u16,
    pub path: String,
}

impl ParsedBridgeEndpoint {
    /// Match the sidecar's bind host and give the child a fresh IPC path.
    pub fn for_managed_spawn(&self) -> Self {
        let mut bytes = [0; 16];
        fill_spawn_nonce(&mut bytes);
        let mut nonce = String::with_capacity(32);
        for byte in bytes {
            write!(&mut nonce, "{byte:02x}").expect("writing to a String cannot fail");
        }

        let base = self.path.trim_end_matches('/');
        let path = format!("{base}/{nonce}");
        let mut url = Url::parse(&self.url).expect("validated loopback endpoint URL");
        let host = if self.host.eq_ignore_ascii_case("localhost") {
            url.set_host(Some("127.0.0.1")).expect("IPv4 loopback host");
            "127.0.0.1".to_owned()
        } else {
            self.host.clone()
        };
        url.set_path(&path);
        Self {
            url: url.into(),
            host,
            port: self.port,
            path,
        }
    }
}

fn fill_spawn_nonce(bytes: &mut [u8; 16]) {
    #[cfg(unix)]
    {
        use std::{fs::File, io::Read};

        if File::open("/dev/urandom")
            .and_then(|mut file| file.read_exact(bytes))
            .is_ok()
        {
            return;
        }
    }

    static COUNTER: AtomicU64 = AtomicU64::new(0);
    let seed = (
        SystemTime::now(),
        std::process::id(),
        COUNTER.fetch_add(1, Ordering::Relaxed),
    );
    let random = RandomState::new();
    for (index, chunk) in bytes.chunks_exact_mut(8).enumerate() {
        chunk.copy_from_slice(&random.hash_one((seed, index)).to_ne_bytes());
    }
}

/// Validate the bridge endpoint without exposing raw configuration in errors.
pub fn validate_loopback_ipc_url(raw: &str) -> Result<ParsedBridgeEndpoint, String> {
    let url = Url::parse(raw).map_err(|_| "must be a valid WebSocket URL")?;
    if url.scheme() != "ws" {
        return Err("must use the ws scheme".into());
    }

    // Check the authority before URL normalization hides empty userinfo or aliases.
    let authority = raw
        .trim()
        .split_once("://")
        .map(|(_, rest)| rest.split(['/', '?', '#']).next().unwrap_or_default())
        .ok_or("must include a WebSocket authority")?;
    if authority.contains('@') || url.query().is_some() || url.fragment().is_some() {
        return Err("must not contain userinfo, a query, or a fragment".into());
    }
    let host = url.host_str().ok_or("must have a loopback host")?;
    if !matches!(host, "127.0.0.1" | "localhost" | "[::1]")
        || !authority
            .get(..host.len())
            .is_some_and(|prefix| prefix.eq_ignore_ascii_case(host))
        || !matches!(authority.as_bytes().get(host.len()), None | Some(b':'))
    {
        return Err("must have a loopback host".into());
    }
    let port = url
        .port_or_known_default()
        .filter(|port| *port != 0)
        .ok_or("must have a non-zero port")?;
    if !url.path().starts_with('/') || url.path().starts_with("//") {
        return Err("path must start with a single /".into());
    }
    Ok(ParsedBridgeEndpoint {
        host: host.trim_matches(['[', ']']).to_owned(),
        port,
        path: url.path().to_owned(),
        url: url.into(),
    })
}

/// Convert sidecar errors into their public hub error categories.
pub fn map_bridge_error(err: BridgeError) -> HubError {
    match err.code {
        BridgeErrorCode::NotAuthenticated | BridgeErrorCode::UpstreamError => {
            HubError::BridgeUnavailable(err.message)
        }
        BridgeErrorCode::ChallengeRequired | BridgeErrorCode::StreamBusy => {
            HubError::Conflict(err.message)
        }
        BridgeErrorCode::CameraNotFound => HubError::NotFound(err.message),
        BridgeErrorCode::UnsupportedOperation => HubError::UnsupportedCapability(err.message),
        BridgeErrorCode::Timeout => HubError::Timeout(err.message),
        BridgeErrorCode::Internal | BridgeErrorCode::Unknown => HubError::Internal(err.message),
    }
}

/// Initial state announced by the sidecar after the WebSocket upgrade.
#[derive(Debug, Clone)]
pub struct ReadyPayload {
    pub bridge_version: String,
    pub protocol_version: u32,
    pub auth: AuthState,
    pub cameras: Vec<BridgeCameraDescriptor>,
}

enum Outbound {
    Text(String),
    Close,
}

type SequencedReply = (u64, Result<BridgeToHubMessage, BridgeError>);
struct PendingReply {
    wire_seq: u64,
    snapshot_push_barrier: u64,
    reply: Result<BridgeToHubMessage, BridgeError>,
}

type Reply = oneshot::Sender<Result<PendingReply, HubError>>;
type PendingMap = Arc<Mutex<HashMap<String, Reply>>>;

/// Cloneable sender for correlated requests and one-way commands.
#[derive(Clone)]
pub struct IpcClient {
    outbound: mpsc::Sender<Outbound>,
    pending: PendingMap,
    closed: Arc<AtomicBool>,
    cancel: watch::Sender<bool>,
    done: Arc<Notify>,
    next_request_id: Arc<AtomicU64>,
}

/// A connected bridge with its receiver for messages that have no pending caller.
pub struct IpcSession {
    pub client: IpcClient,
    pub unsolicited_rx: mpsc::Receiver<UnsolicitedMessage>,
}

/// A bridge message routed without a waiting caller, retaining its wire order and correlation.
#[derive(Debug)]
pub struct UnsolicitedMessage {
    pub seq: u64,
    pub correlated: bool,
    pub message: BridgeToHubMessage,
}

struct PendingRequest<'a> {
    pending: &'a PendingMap,
    id: String,
}

impl Drop for PendingRequest<'_> {
    fn drop(&mut self) {
        lock(self.pending).remove(&self.id);
    }
}

impl IpcClient {
    /// Send a request and wait for its correlated reply, including enqueue time.
    pub async fn request(
        &self,
        msg: HubToBridgeMessage,
        request_timeout: Duration,
    ) -> Result<BridgeToHubMessage, HubError> {
        self.request_sequenced(msg, request_timeout)
            .await
            .map(|(_, reply)| reply)
    }

    /// Send a request and return its reply's position in the inbound IPC stream.
    pub async fn request_sequenced(
        &self,
        msg: HubToBridgeMessage,
        request_timeout: Duration,
    ) -> Result<(u64, BridgeToHubMessage), HubError> {
        let (seq, reply) = self.request_raw(msg, request_timeout).await?;
        reply
            .map(|message| (seq, message))
            .map_err(map_bridge_error)
    }

    /// Preserve the sidecar's error code for callers that handle specific wire errors.
    pub(crate) async fn request_raw(
        &self,
        msg: HubToBridgeMessage,
        request_timeout: Duration,
    ) -> Result<SequencedReply, HubError> {
        let reply = self.request_pending(msg, request_timeout).await?;
        Ok((reply.wire_seq, reply.reply))
    }

    /// Return the latest preceding snapshot push sequence (or zero) and the reply.
    pub async fn request_with_snapshot_barrier(
        &self,
        msg: HubToBridgeMessage,
        request_timeout: Duration,
    ) -> Result<(u64, BridgeToHubMessage), HubError> {
        let reply = self.request_pending(msg, request_timeout).await?;
        reply
            .reply
            .map(|message| (reply.snapshot_push_barrier, message))
            .map_err(map_bridge_error)
    }

    async fn request_pending(
        &self,
        msg: HubToBridgeMessage,
        request_timeout: Duration,
    ) -> Result<PendingReply, HubError> {
        let sequence = self.next_request_id.fetch_add(1, Ordering::Relaxed);
        let id = format!("hub-ipc-{sequence}");
        let (tx, rx) = oneshot::channel();
        {
            let mut pending = lock(&self.pending);
            if self.is_closed() {
                return Err(connection_closed());
            }
            pending.insert(id.clone(), tx);
        }
        let pending_request = PendingRequest {
            pending: &self.pending,
            id,
        };

        timeout(request_timeout, async {
            self.send(Some(pending_request.id.clone()), msg).await?;
            rx.await.map_err(|_| connection_closed())?
        })
        .await
        .map_err(|_| HubError::Timeout("bridge IPC request timed out".into()))?
    }

    /// Enqueue a command that has no correlated reply.
    pub async fn send_fire_and_forget(&self, msg: HubToBridgeMessage) -> Result<(), HubError> {
        self.send(None, msg).await
    }

    async fn send(
        &self,
        request_id: Option<String>,
        msg: HubToBridgeMessage,
    ) -> Result<(), HubError> {
        let text = serde_json::to_string(&HubToBridgeEnvelope::new(request_id, msg))
            .map_err(|_| HubError::Internal("could not encode bridge IPC command".into()))?;
        self.outbound
            .send(Outbound::Text(text))
            .await
            .map_err(|_| connection_closed())
    }

    /// Enqueue a close after previously queued commands, with a bounded grace period.
    pub async fn close(&self) {
        let done = self.done.notified();
        if !self.is_closed() {
            let _ = timeout(CLOSE_TIMEOUT, async {
                if self.outbound.send(Outbound::Close).await.is_ok() {
                    done.await;
                }
            })
            .await;
        }
        self.force_close();
    }

    /// Cancel socket I/O, including any write blocked on the peer.
    pub fn force_close(&self) {
        self.cancel.send_replace(true);
    }

    /// Whether socket shutdown has been requested or completed.
    pub fn is_closed(&self) -> bool {
        self.closed.load(Ordering::Acquire) || *self.cancel.borrow()
    }

    /// Connect and validate the Ready handshake under one deadline. For a managed
    /// child, verify TCP ownership before upgrading and before consuming Ready.
    /// The frame callback runs synchronously on the I/O task and must return promptly.
    pub async fn connect(
        endpoint: &ParsedBridgeEndpoint,
        connect_timeout: Duration,
        on_binary_frame: Arc<dyn Fn(MediaFrameRef<'_>) + Send + Sync>,
        expected_child_pid: Option<u32>,
    ) -> Result<(IpcSession, ReadyPayload), HubError> {
        // Fields are public for the supervisor. Revalidate before opening a socket.
        let endpoint =
            validate_loopback_ipc_url(&endpoint.url).map_err(HubError::InvalidRequest)?;
        let (socket, ready) = timeout(
            connect_timeout,
            connect_ready(&endpoint, expected_child_pid),
        )
        .await
        .map_err(|_| HubError::Timeout("bridge IPC handshake timed out".into()))??;

        let (outbound, outbound_rx) = mpsc::channel(CHANNEL_CAPACITY);
        let (unsolicited_tx, unsolicited_rx) = mpsc::channel(CHANNEL_CAPACITY);
        let (cancel, cancel_rx) = watch::channel(false);
        let client = Self {
            outbound,
            pending: Arc::default(),
            closed: Arc::default(),
            cancel,
            done: Arc::default(),
            next_request_id: Arc::new(AtomicU64::new(1)),
        };
        let connection = ConnectionState {
            pending: Arc::clone(&client.pending),
            closed: Arc::clone(&client.closed),
            done: Arc::clone(&client.done),
        };
        tokio::spawn(run_io(
            socket,
            outbound_rx,
            unsolicited_tx,
            connection,
            on_binary_frame,
            cancel_rx,
        ));
        Ok((
            IpcSession {
                client,
                unsolicited_rx,
            },
            ready,
        ))
    }
}

impl IpcSession {
    /// Connect to an externally managed sidecar under one deadline.
    pub async fn connect(
        endpoint: &ParsedBridgeEndpoint,
        connect_timeout: Duration,
        on_binary_frame: Arc<dyn Fn(MediaFrameRef<'_>) + Send + Sync>,
    ) -> Result<(Self, ReadyPayload), HubError> {
        IpcClient::connect(endpoint, connect_timeout, on_binary_frame, None).await
    }
}

async fn connect_ready(
    endpoint: &ParsedBridgeEndpoint,
    expected_child_pid: Option<u32>,
) -> Result<(WebSocketStream<TcpStream>, ReadyPayload), HubError> {
    // Filter resolved localhost addresses too. The WebSocket handshake uses the
    // connected TCP stream directly and cannot follow redirects.
    let addresses = lookup_host((endpoint.host.as_str(), endpoint.port))
        .await
        .map_err(|_| HubError::BridgeUnavailable("could not resolve bridge IPC host".into()))?
        .filter(|addr| addr.ip().is_loopback())
        .collect::<Vec<_>>();
    let stream = TcpStream::connect(addresses.as_slice())
        .await
        .map_err(|_| HubError::BridgeUnavailable("could not connect to bridge IPC host".into()))?;
    let managed_peer = if let Some(pid) = expected_child_pid {
        let local = stream.local_addr().map_err(|_| {
            HubError::BridgeUnavailable("could not read bridge IPC local address".into())
        })?;
        let peer = stream.peer_addr().map_err(|_| {
            HubError::BridgeUnavailable("could not read bridge IPC peer address".into())
        })?;
        if !wait_for_managed_connection(pid, local, peer, Duration::from_millis(200)).await {
            drop(stream);
            return Err(HubError::BridgeUnavailable(
                "bridge connection is not owned by the managed child".into(),
            ));
        }
        Some((pid, local, peer))
    } else {
        None
    };
    let request = endpoint
        .url
        .as_str()
        .into_client_request()
        .map_err(|_| HubError::InvalidRequest("invalid bridge IPC request URL".into()))?;
    let config = WebSocketConfig::default()
        .max_message_size(Some(MAX_MESSAGE_BYTES))
        .max_frame_size(Some(MAX_MESSAGE_BYTES));
    let (mut socket, _) = client_async_with_config(request, stream, Some(config))
        .await
        .map_err(|_| HubError::BridgeUnavailable("bridge IPC WebSocket upgrade failed".into()))?;
    if let Some((pid, local, peer)) = managed_peer {
        if !process_tree_owns_connection(pid, local, peer) {
            return Err(HubError::BridgeUnavailable(
                "bridge connection is not owned by the managed child".into(),
            ));
        }
    }

    let Some(Ok(Message::Text(text))) = socket.next().await else {
        return Err(HubError::BridgeUnavailable(
            "expected bridge IPC Ready message".into(),
        ));
    };
    let envelope = serde_json::from_str::<BridgeToHubEnvelope>(&text)
        .map_err(|_| HubError::BridgeUnavailable("invalid bridge IPC Ready envelope".into()))?;
    let BridgeToHubMessage::Ready {
        bridge_version,
        protocol_version,
        auth,
        cameras,
    } = envelope.message
    else {
        return Err(HubError::BridgeUnavailable(
            "expected bridge IPC Ready message".into(),
        ));
    };
    if envelope.protocol_version != PROTOCOL_VERSION || protocol_version != PROTOCOL_VERSION {
        return Err(HubError::BridgeUnavailable(
            "bridge IPC protocol version mismatch".into(),
        ));
    }
    Ok((
        socket,
        ReadyPayload {
            bridge_version,
            protocol_version,
            auth,
            cameras,
        },
    ))
}

async fn wait_for_managed_connection(
    pid: u32,
    local: SocketAddr,
    peer: SocketAddr,
    max_wait: Duration,
) -> bool {
    let deadline = Instant::now() + max_wait;
    let mut delay = Duration::from_millis(1);
    // The TCP handshake can finish before the sidecar accepts its socket.
    while !process_tree_owns_connection(pid, local, peer) {
        let now = Instant::now();
        if now >= deadline {
            return false;
        }
        sleep_until((now + delay).min(deadline)).await;
        delay = (delay * 2).min(Duration::from_millis(10));
    }
    true
}

struct ConnectionState {
    pending: PendingMap,
    closed: Arc<AtomicBool>,
    done: Arc<Notify>,
}

impl Drop for ConnectionState {
    fn drop(&mut self) {
        self.closed.store(true, Ordering::Release);
        for (_, caller) in lock(&self.pending).drain() {
            let _ = caller.send(Err(connection_closed()));
        }
        self.done.notify_waiters();
    }
}

async fn run_io(
    socket: WebSocketStream<TcpStream>,
    mut outbound: mpsc::Receiver<Outbound>,
    unsolicited: mpsc::Sender<UnsolicitedMessage>,
    connection: ConnectionState,
    on_binary_frame: Arc<dyn Fn(MediaFrameRef<'_>) + Send + Sync>,
    mut cancel_rx: watch::Receiver<bool>,
) {
    let (mut writer, mut reader) = socket.split();
    let write = async {
        while let Some(Outbound::Text(text)) = outbound.recv().await {
            if !matches!(
                timeout(WRITE_TIMEOUT, writer.send(Message::Text(text.into()))).await,
                Ok(Ok(()))
            ) {
                return;
            }
        }
        let _ = timeout(WRITE_TIMEOUT, writer.send(Message::Close(None))).await;
    };
    let read = async {
        let mut wire_seq: u64 = 0;
        let mut last_snapshot_push_seq: u64 = 0;
        while let Some(Ok(message)) = reader.next().await {
            match message {
                Message::Text(text) => {
                    if !dispatch_text(
                        &text,
                        &mut wire_seq,
                        &mut last_snapshot_push_seq,
                        &connection.pending,
                        &unsolicited,
                    ) {
                        break;
                    }
                }
                Message::Binary(bytes) => match MediaFrameRef::decode(&bytes) {
                    Ok(frame) => on_binary_frame(frame),
                    Err(_) => tracing::warn!("ignoring invalid bridge IPC media frame"),
                },
                Message::Close(_) => break,
                _ => {}
            }
        }
    };
    tokio::select! {
        biased;
        () = wait_cancel(&mut cancel_rx) => {},
        () = write => {},
        () = read => {},
    }
    drop(writer);
    drop(reader);
    drop(connection);
}

async fn wait_cancel(cancel_rx: &mut watch::Receiver<bool>) {
    let _ = cancel_rx.wait_for(|cancelled| *cancelled).await;
}

fn dispatch_text(
    text: &str,
    wire_seq: &mut u64,
    last_snapshot_push_seq: &mut u64,
    pending: &PendingMap,
    unsolicited: &mpsc::Sender<UnsolicitedMessage>,
) -> bool {
    *wire_seq += 1;
    let envelope: BridgeToHubEnvelope = match serde_json::from_str(text) {
        Ok(envelope) => envelope,
        Err(_) => {
            // A newer protocol may use an unknown message variant. Check its
            // version independently before treating it as a malformed frame.
            #[derive(serde::Deserialize)]
            struct Version {
                protocol_version: u32,
            }
            if serde_json::from_str::<Version>(text)
                .is_ok_and(|version| version.protocol_version != PROTOCOL_VERSION)
            {
                tracing::warn!("closing bridge IPC on protocol version mismatch");
                return false;
            }
            tracing::warn!("ignoring malformed bridge IPC text message");
            return true;
        }
    };
    if envelope.protocol_version != PROTOCOL_VERSION {
        tracing::warn!("closing bridge IPC on protocol version mismatch");
        return false;
    }

    let correlated = envelope.request_id.is_some();
    let caller = envelope
        .request_id
        .as_ref()
        .and_then(|id| lock(pending).remove(id));
    let message = if let Some(caller) = caller {
        let reply = match envelope.message {
            BridgeToHubMessage::Error { error } => Err(error),
            message => Ok(message),
        };
        match caller.send(Ok(PendingReply {
            wire_seq: *wire_seq,
            snapshot_push_barrier: *last_snapshot_push_seq,
            reply,
        })) {
            Err(Ok(PendingReply {
                reply: Ok(message), ..
            })) => message,
            _ => return true,
        }
    } else {
        envelope.message
    };

    if !correlated
        && (matches!(&message, BridgeToHubMessage::SnapshotCaptured { .. })
            || matches!(
                &message,
                BridgeToHubMessage::PushEvent {
                    thumbnail_base64: Some(encoded), ..
                } if !encoded.is_empty()
            ))
    {
        *last_snapshot_push_seq = *wire_seq;
    }

    // A stalled push consumer must not deadlock correlated RPCs or silently
    // lose control-plane messages. Disconnect so supervision can recover.
    match unsolicited.try_send(UnsolicitedMessage {
        seq: *wire_seq,
        correlated,
        message,
    }) {
        Ok(()) => true,
        Err(mpsc::error::TrySendError::Full(_)) => {
            tracing::warn!("closing bridge IPC because the unsolicited queue is full");
            false
        }
        Err(mpsc::error::TrySendError::Closed(_)) => false,
    }
}

fn connection_closed() -> HubError {
    HubError::BridgeUnavailable("bridge IPC connection closed".into())
}

#[cfg(test)]
mod tests {
    use std::future::Future;

    use tokio::net::TcpListener;
    use tokio::task::JoinHandle;
    use tokio_tungstenite::accept_hdr_async;
    use tokio_tungstenite::tungstenite::handshake::server::{Request, Response};
    use watchwall_protocol::{
        ApiErrorCode, EventKind, EventRecord, FrameFlags, MediaCodec, MediaFrame,
    };

    use super::*;

    const DEADLINE: Duration = Duration::from_secs(3);
    type Socket = WebSocketStream<TcpStream>;

    fn ready(envelope_version: u32, payload_version: u32) -> BridgeToHubEnvelope {
        let mut envelope = BridgeToHubEnvelope::new(
            None,
            BridgeToHubMessage::Ready {
                bridge_version: "0.1.0-test".into(),
                protocol_version: payload_version,
                auth: AuthState::Unconfigured,
                cameras: Vec::new(),
            },
        );
        envelope.protocol_version = envelope_version;
        envelope
    }

    async fn send(socket: &mut Socket, envelope: BridgeToHubEnvelope) {
        let text = serde_json::to_string(&envelope).unwrap();
        socket.send(Message::Text(text.into())).await.unwrap();
    }

    async fn recv(socket: &mut Socket) -> HubToBridgeEnvelope {
        let text = timeout(DEADLINE, socket.next())
            .await
            .unwrap()
            .unwrap()
            .unwrap()
            .into_text()
            .unwrap();
        serde_json::from_str(&text).unwrap()
    }

    #[allow(clippy::result_large_err)] // Tungstenite requires its ErrorResponse type.
    async fn server<F, Fut>(
        ready: BridgeToHubEnvelope,
        talk: F,
    ) -> (ParsedBridgeEndpoint, JoinHandle<()>)
    where
        F: FnOnce(Socket) -> Fut + Send + 'static,
        Fut: Future<Output = ()> + Send,
    {
        let listener = TcpListener::bind("127.0.0.1:0").await.unwrap();
        let endpoint =
            validate_loopback_ipc_url(&format!("ws://{}/ipc", listener.local_addr().unwrap()))
                .unwrap();
        let task = tokio::spawn(async move {
            let (stream, _) = listener.accept().await.unwrap();
            let mut socket = accept_hdr_async(stream, |request: &Request, response: Response| {
                assert!(!request.headers().contains_key("origin"));
                assert_eq!(request.uri().path(), "/ipc");
                Ok(response)
            })
            .await
            .unwrap();
            send(&mut socket, ready).await;
            talk(socket).await;
        });
        (endpoint, task)
    }

    fn current_ready() -> BridgeToHubEnvelope {
        ready(PROTOCOL_VERSION, PROTOCOL_VERSION)
    }

    #[test]
    fn sequenced_reply_is_routed_to_unsolicited_when_the_caller_has_gone() {
        let pending = PendingMap::default();
        let (unsolicited, mut received) = mpsc::channel(2);
        let (caller, dropped) = oneshot::channel();
        lock(&pending).insert("fixture".into(), caller);
        drop(dropped);
        let message = BridgeToHubMessage::AuthStateChanged {
            auth: AuthState::Connecting,
            updated_at_ms: 0,
        };
        let text = serde_json::to_string(&BridgeToHubEnvelope::new(
            Some("fixture".into()),
            message.clone(),
        ))
        .unwrap();
        let mut sequence = 0;
        let mut last_snapshot_push_seq = 0;
        assert!(dispatch_text(
            &text,
            &mut sequence,
            &mut last_snapshot_push_seq,
            &pending,
            &unsolicited,
        ));
        let routed = received.try_recv().unwrap();
        assert_eq!(routed.seq, 1);
        assert!(routed.correlated);
        assert_eq!(routed.message, message);
    }

    #[test]
    fn validates_only_loopback_ws_urls() {
        for (raw, host, port, path) in [
            ("ws://127.0.0.1:8792/ipc", "127.0.0.1", 8792, "/ipc"),
            ("ws://LOCALHOST:82/other", "localhost", 82, "/other"),
            ("ws://[::1]:8792/ipc", "::1", 8792, "/ipc"),
            ("ws://localhost:80/", "localhost", 80, "/"),
            ("ws://localhost", "localhost", 80, "/"),
        ] {
            let endpoint = validate_loopback_ipc_url(raw).unwrap();
            assert_eq!(
                (&*endpoint.host, endpoint.port, &*endpoint.path),
                (host, port, path)
            );
        }
        for raw in [
            "http://127.0.0.1:8792/ipc",
            "wss://127.0.0.1:8792/ipc",
            "ws://sidecar.example:8792/ipc",
            "ws://localhost.example:8792/ipc",
            "ws://127.0.0.2:8792/ipc",
            "ws://127.1:8792/ipc",
            "ws://127.0.0.1:0/ipc",
            "ws://[::1]:65536/ipc",
            "ws://test:fixture@localhost:8792/ipc",
            "ws://@localhost:8792/ipc",
            "ws://localhost:8792/ipc?",
            "ws://localhost:8792/ipc#",
            "ws://127.0.0.1:8792//ipc",
        ] {
            assert!(validate_loopback_ipc_url(raw).is_err(), "{raw}");
        }
    }

    #[test]
    fn managed_spawn_uses_the_sidecar_bind_host_and_extends_the_path() {
        for (raw, host, authority, prefix) in [
            (
                "ws://127.0.0.1:8792/ipc",
                "127.0.0.1",
                "127.0.0.1:8792",
                "/ipc/",
            ),
            ("ws://[::1]:8792/ipc///", "::1", "[::1]:8792", "/ipc/"),
            (
                "ws://localhost:8792/ipc",
                "127.0.0.1",
                "127.0.0.1:8792",
                "/ipc/",
            ),
            ("ws://LOCALHOST:82/", "127.0.0.1", "127.0.0.1:82", "/"),
        ] {
            let endpoint = validate_loopback_ipc_url(raw).unwrap();
            let first = endpoint.for_managed_spawn();
            let second = endpoint.for_managed_spawn();
            assert_ne!(first.path, second.path);
            for attempt in [first, second] {
                assert_eq!(attempt.host, host);
                assert_eq!(attempt.port, endpoint.port);
                assert!(attempt
                    .url
                    .starts_with(&format!("ws://{authority}{prefix}")));
                let nonce = attempt.path.strip_prefix(prefix).unwrap();
                assert_eq!(nonce.len(), 32);
                assert!(nonce
                    .bytes()
                    .all(|b| b.is_ascii_digit() || (b'a'..=b'f').contains(&b)));
                assert_eq!(validate_loopback_ipc_url(&attempt.url).unwrap(), attempt);
            }
        }
    }

    #[tokio::test]
    async fn ready_handshake_and_protocol_versions() {
        let (endpoint, server_task) = server(current_ready(), |_| async {}).await;
        let (_, payload) = IpcClient::connect(&endpoint, DEADLINE, Arc::new(|_| {}), None)
            .await
            .unwrap();
        assert_eq!(payload.bridge_version, "0.1.0-test");
        assert_eq!(payload.protocol_version, PROTOCOL_VERSION);
        assert_eq!(payload.auth, AuthState::Unconfigured);
        assert!(payload.cameras.is_empty());
        server_task.await.unwrap();

        for envelope in [
            ready(PROTOCOL_VERSION + 1, PROTOCOL_VERSION),
            ready(PROTOCOL_VERSION, PROTOCOL_VERSION + 1),
        ] {
            let (endpoint, server_task) = server(envelope, |_| async {}).await;
            assert!(matches!(
                IpcClient::connect(&endpoint, DEADLINE, Arc::new(|_| {}), None).await,
                Err(HubError::BridgeUnavailable(message)) if message.contains("version mismatch")
            ));
            server_task.await.unwrap();
        }
    }

    #[tokio::test]
    async fn concurrent_requests_correlate_out_of_order_replies_and_errors() {
        let (endpoint, server_task) = server(current_ready(), |mut socket| async move {
            let first = recv(&mut socket).await;
            let second = recv(&mut socket).await;
            assert_ne!(first.request_id, second.request_id);
            for envelope in [second, first] {
                let id = envelope.request_id.unwrap();
                assert!(id.starts_with("hub-ipc-"));
                let msg = match envelope.message {
                    HubToBridgeMessage::Ping { timestamp_ms } => BridgeToHubMessage::Pong {
                        timestamp_ms,
                        bridge_time_ms: 9,
                    },
                    HubToBridgeMessage::ListCameras => BridgeToHubMessage::Error {
                        error: BridgeError::new(
                            BridgeErrorCode::NotAuthenticated,
                            "test session unavailable",
                            true,
                        ),
                    },
                    _ => panic!("unexpected RPC"),
                };
                send(&mut socket, BridgeToHubEnvelope::new(Some(id), msg)).await;
            }
        })
        .await;
        let (session, _) = IpcClient::connect(&endpoint, DEADLINE, Arc::new(|_| {}), None)
            .await
            .unwrap();
        let peer = session.client.clone();
        let (pong, error) = tokio::join!(
            session
                .client
                .request(HubToBridgeMessage::Ping { timestamp_ms: 17 }, DEADLINE),
            peer.request(HubToBridgeMessage::ListCameras, DEADLINE),
        );
        assert_eq!(
            pong.unwrap(),
            BridgeToHubMessage::Pong {
                timestamp_ms: 17,
                bridge_time_ms: 9
            }
        );
        assert!(
            matches!(error, Err(HubError::BridgeUnavailable(msg)) if msg == "test session unavailable")
        );
        server_task.await.unwrap();
    }

    #[test]
    fn maps_each_bridge_error_code() {
        for (wire, api) in [
            (
                BridgeErrorCode::NotAuthenticated,
                ApiErrorCode::BridgeUnavailable,
            ),
            (BridgeErrorCode::ChallengeRequired, ApiErrorCode::Conflict),
            (BridgeErrorCode::CameraNotFound, ApiErrorCode::NotFound),
            (
                BridgeErrorCode::UnsupportedOperation,
                ApiErrorCode::UnsupportedCapability,
            ),
            (BridgeErrorCode::StreamBusy, ApiErrorCode::Conflict),
            (BridgeErrorCode::Timeout, ApiErrorCode::Timeout),
            (
                BridgeErrorCode::UpstreamError,
                ApiErrorCode::BridgeUnavailable,
            ),
            (BridgeErrorCode::Internal, ApiErrorCode::Internal),
            (BridgeErrorCode::Unknown, ApiErrorCode::Internal),
        ] {
            let error = map_bridge_error(BridgeError::new(wire, "synthetic failure", false));
            assert_eq!(error.error_code(), api);
            assert!(error.to_string().ends_with("synthetic failure"));
        }
    }

    #[tokio::test]
    async fn timeout_and_cancellation_remove_pending_entries() {
        let (arrived_tx, arrived_rx) = oneshot::channel();
        let (endpoint, server_task) = server(current_ready(), |mut socket| async move {
            let _ = recv(&mut socket).await;
            let _ = recv(&mut socket).await;
            arrived_tx.send(()).unwrap();
            let shutdown = recv(&mut socket).await;
            assert_eq!(shutdown.request_id, None);
            assert_eq!(shutdown.message, HubToBridgeMessage::Shutdown);
            assert!(matches!(socket.next().await, Some(Ok(Message::Close(_)))));
        })
        .await;
        let (mut session, _) = IpcClient::connect(&endpoint, DEADLINE, Arc::new(|_| {}), None)
            .await
            .unwrap();
        let client = &session.client;
        assert!(matches!(
            client
                .request(
                    HubToBridgeMessage::GetAuthStatus,
                    Duration::from_millis(100)
                )
                .await,
            Err(HubError::Timeout(_))
        ));
        assert!(lock(&client.pending).is_empty());

        {
            let rpc = client.request(HubToBridgeMessage::GetAuthStatus, DEADLINE);
            tokio::pin!(rpc);
            tokio::select! {
                result = &mut rpc => panic!("RPC completed early: {result:?}"),
                arrived = timeout(DEADLINE, arrived_rx) => arrived.unwrap().unwrap(),
            }
            assert_eq!(lock(&client.pending).len(), 1);
        }
        assert!(lock(&client.pending).is_empty());
        client
            .send_fire_and_forget(HubToBridgeMessage::Shutdown)
            .await
            .unwrap();
        client.close().await;
        assert!(timeout(DEADLINE, session.unsolicited_rx.recv())
            .await
            .unwrap()
            .is_none());
        assert!(client.is_closed());
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn forwards_push_events_and_binary_media_while_ignoring_malformed_messages() {
        let expected = BridgeToHubMessage::PushEvent {
            event: EventRecord {
                id: "test-event".into(),
                camera_id: "test-camera".into(),
                kind: EventKind::Person,
                occurred_at_ms: 100,
                duration_ms: None,
                label: None,
                confidence: None,
                thumbnail_url: None,
                recording_id: None,
                acknowledged: false,
            },
            thumbnail_base64: None,
            thumbnail_mime_type: None,
        };
        let push = expected.clone();
        let frame = MediaFrame::new(
            7,
            MediaCodec::H264,
            FrameFlags::KEYFRAME,
            35,
            vec![0, 0, 1, 5],
        )
        .unwrap();
        let bytes = frame.encode().unwrap();
        let (endpoint, server_task) = server(current_ready(), |mut socket| async move {
            socket
                .send(Message::Text("{malformed".into()))
                .await
                .unwrap();
            socket
                .send(Message::Binary(vec![1, 2, 3].into()))
                .await
                .unwrap();
            send(&mut socket, BridgeToHubEnvelope::new(None, push)).await;
            socket.send(Message::Binary(bytes.into())).await.unwrap();
        })
        .await;
        let (frames, mut received) = mpsc::unbounded_channel();
        let (mut session, _) = IpcClient::connect(
            &endpoint,
            DEADLINE,
            Arc::new(move |frame| {
                frames.send((frame.header, frame.payload.to_vec())).unwrap();
            }),
            None,
        )
        .await
        .unwrap();
        let routed = timeout(DEADLINE, session.unsolicited_rx.recv())
            .await
            .unwrap()
            .unwrap();
        assert_eq!(routed.seq, 2);
        assert!(!routed.correlated);
        assert_eq!(routed.message, expected);
        assert_eq!(
            timeout(DEADLINE, received.recv()).await.unwrap(),
            Some((frame.header, frame.payload))
        );
        server_task.await.unwrap();
    }

    #[tokio::test]
    async fn disconnect_and_protocol_mismatch_fail_inflight_requests() {
        for mismatch in [false, true] {
            let (endpoint, server_task) = server(current_ready(), move |mut socket| async move {
                let _ = recv(&mut socket).await;
                if mismatch {
                    let text = format!(
                        r#"{{"protocol_version":{},"message":{{"type":"future_message"}}}}"#,
                        PROTOCOL_VERSION + 1
                    );
                    socket.send(Message::Text(text.into())).await.unwrap();
                    assert!(timeout(DEADLINE, socket.next()).await.is_ok());
                } else {
                    socket.close(None).await.unwrap();
                }
            })
            .await;
            let (mut session, _) = IpcClient::connect(&endpoint, DEADLINE, Arc::new(|_| {}), None)
                .await
                .unwrap();
            assert!(matches!(
                session.client.request(HubToBridgeMessage::ListCameras, DEADLINE).await,
                Err(HubError::BridgeUnavailable(message)) if message == "bridge IPC connection closed"
            ));
            assert!(session.client.is_closed());
            assert!(lock(&session.client.pending).is_empty());
            assert!(timeout(DEADLINE, session.unsolicited_rx.recv())
                .await
                .unwrap()
                .is_none());
            server_task.await.unwrap();
        }
    }
}
