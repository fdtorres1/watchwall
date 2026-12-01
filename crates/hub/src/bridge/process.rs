use std::io;
use std::net::SocketAddr;
use std::path::Path;
use std::process::{ExitStatus, Stdio};
use std::time::Duration;

use tokio::io::{AsyncBufReadExt, AsyncRead, BufReader};
use tokio::process::{Child, Command};
use tokio::task::JoinHandle;

use crate::config::BridgeSupervisorConfig;
use crate::error::HubError;

use super::client::ParsedBridgeEndpoint;

const MAX_LOG_LINE_BYTES: usize = 1024;

/// The managed sidecar child and its output drain tasks.
pub struct BridgeProcess {
    child: Child,
    #[cfg(unix)]
    pgid: Option<i32>,
    log_tasks: [JoinHandle<()>; 2],
}

impl BridgeProcess {
    /// Launch the configured command directly with the bridge endpoint in its environment.
    pub fn spawn(
        config: &BridgeSupervisorConfig,
        endpoint: &ParsedBridgeEndpoint,
        data_dir: &Path,
    ) -> Result<Self, HubError> {
        let mut child = sidecar_command(config, endpoint, data_dir)
            .spawn()
            .map_err(|err| {
                HubError::BridgeUnavailable(format!("could not start bridge sidecar: {err}"))
            })?;
        let stdout = child.stdout.take().expect("piped bridge stdout");
        let stderr = child.stderr.take().expect("piped bridge stderr");
        Ok(Self {
            #[cfg(unix)]
            pgid: child
                .id()
                .and_then(|pid| i32::try_from(pid).ok())
                .filter(|&pid| pid > 0),
            child,
            log_tasks: [
                tokio::spawn(drain_output(stdout, false)),
                tokio::spawn(drain_output(stderr, true)),
            ],
        })
    }

    /// Check whether the child has exited without blocking.
    pub fn try_wait(&mut self) -> io::Result<Option<ExitStatus>> {
        self.child.try_wait()
    }

    /// PID of the managed child while it can still be waited on.
    pub fn pid(&self) -> Option<u32> {
        self.child.id()
    }

    /// Wait for the child without preventing subsequent waits if cancelled.
    pub async fn wait(&mut self) -> io::Result<ExitStatus> {
        self.child.wait().await
    }

    /// Stop the sidecar process group and reap the direct child.
    pub async fn terminate(&mut self, grace: Duration) {
        #[cfg(unix)]
        if let Some(pgid) = self.pgid {
            let cleared = if process_group_exists(pgid) {
                signal_process_group(pgid, libc::SIGTERM);
                if self.wait_for_group_exit(pgid, grace).await {
                    true
                } else {
                    if process_group_exists(pgid) {
                        signal_process_group(pgid, libc::SIGKILL);
                    }
                    let _ = self.child.kill().await;
                    self.wait_for_group_exit(pgid, Duration::from_millis(200))
                        .await
                }
            } else {
                if !matches!(self.try_wait(), Ok(Some(_))) {
                    let _ = self.child.kill().await;
                    let _ = self.child.wait().await;
                }
                !process_group_exists(pgid)
            };
            // Clear the PGID only after ESRCH confirms the group is gone; otherwise
            // Drop retains it to issue a fallback group SIGKILL.
            if cleared {
                self.pgid = None;
            }
            self.abort_log_tasks();
            return;
        }

        #[cfg(not(unix))]
        let _ = grace;
        if !matches!(self.try_wait(), Ok(Some(_))) {
            let _ = self.child.kill().await;
            let _ = self.child.wait().await;
        }
        self.abort_log_tasks();
    }

    #[cfg(unix)]
    async fn wait_for_group_exit(&mut self, pgid: i32, grace: Duration) -> bool {
        use tokio::time::{sleep_until, timeout_at, Instant};

        let deadline = Instant::now() + grace;
        if !matches!(timeout_at(deadline, self.child.wait()).await, Ok(Ok(_))) {
            return false;
        }
        while process_group_exists(pgid) {
            let now = Instant::now();
            if now >= deadline {
                return false;
            }
            sleep_until((now + Duration::from_millis(10)).min(deadline)).await;
        }
        true
    }

    fn abort_log_tasks(&self) {
        for task in &self.log_tasks {
            task.abort();
        }
    }
}

impl Drop for BridgeProcess {
    fn drop(&mut self) {
        #[cfg(unix)]
        if let Some(pgid) = self.pgid.take() {
            signal_process_group(pgid, libc::SIGKILL);
        }
        self.abort_log_tasks();
    }
}

#[cfg(unix)]
fn process_group_exists(pgid: i32) -> bool {
    // SAFETY: The stored PGID is positive and signal zero only queries the group.
    let result = unsafe { libc::kill(-pgid, 0) };
    result != -1 || io::Error::last_os_error().raw_os_error() != Some(libc::ESRCH)
}

#[cfg(unix)]
fn signal_process_group(pgid: i32, signal: i32) {
    // SAFETY: Negating this positive PGID targets the sidecar's isolated group.
    unsafe { libc::kill(-pgid, signal) };
}

/// Verify the managed process tree holds the exact server-side TCP connection.
pub fn process_tree_owns_connection(root_pid: u32, local: SocketAddr, peer: SocketAddr) -> bool {
    #[cfg(any(target_os = "macos", target_os = "linux"))]
    {
        ownership::owns(root_pid, local, peer)
    }
    #[cfg(not(any(target_os = "macos", target_os = "linux")))]
    {
        let _ = (root_pid, local, peer);
        false
    }
}

#[cfg(any(target_os = "macos", target_os = "linux"))]
mod ownership {
    use std::net::{IpAddr, Ipv4Addr, Ipv6Addr, SocketAddr};

    const MAX_PIDS: usize = 64;

    struct TcpSocket {
        local: SocketAddr,
        peer: SocketAddr,
    }

    fn normalize_ip(ip: IpAddr) -> IpAddr {
        match ip {
            IpAddr::V4(_) => ip,
            IpAddr::V6(v6) => v6
                .to_ipv4_mapped()
                .map(IpAddr::V4)
                .unwrap_or(IpAddr::V6(v6)),
        }
    }

    pub(super) fn owns(root_pid: u32, local: SocketAddr, peer: SocketAddr) -> bool {
        root_pid > 0
            && platform::any_socket(&process_tree(root_pid), |socket| {
                socket.local.port() == peer.port()
                    && normalize_ip(socket.local.ip()) == normalize_ip(peer.ip())
                    && socket.peer.port() == local.port()
                    && normalize_ip(socket.peer.ip()) == normalize_ip(local.ip())
            })
    }

    fn process_tree(root_pid: u32) -> Vec<u32> {
        let mut pids = vec![root_pid];
        let mut index = 0;
        while index < pids.len() && pids.len() < MAX_PIDS {
            for child in platform::children(pids[index]) {
                if child > 0 && !pids.contains(&child) {
                    pids.push(child);
                    if pids.len() == MAX_PIDS {
                        break;
                    }
                }
            }
            index += 1;
        }
        pids
    }

    #[cfg(target_os = "macos")]
    mod platform {
        use std::{mem::size_of, ptr};

        use super::*;

        const PROC_PIDFDSOCKETINFO: i32 = 3;
        const SOCKET_FDINFO_SIZE: usize = 792;

        #[repr(C, align(8))]
        struct SocketFdInfoBuf([u8; SOCKET_FDINFO_SIZE]);

        pub(super) fn children(pid: u32) -> impl Iterator<Item = u32> {
            let mut pids = vec![0i32; 8];
            loop {
                let size = (pids.len() * size_of::<libc::pid_t>()) as i32;
                // SAFETY: The buffer is writable for the supplied byte count.
                let count =
                    unsafe { libc::proc_listchildpids(pid as i32, pids.as_mut_ptr().cast(), size) };
                let count = count.max(0) as usize;
                if count < pids.len() || pids.len() == MAX_PIDS {
                    pids.truncate(count);
                    return pids.into_iter().filter_map(|pid| u32::try_from(pid).ok());
                }
                pids.resize((pids.len() * 2).min(MAX_PIDS), 0);
            }
        }

        pub(super) fn any_socket(pids: &[u32], matches: impl Fn(TcpSocket) -> bool) -> bool {
            pids.iter().any(|&pid| {
                file_descriptors(pid as i32)
                    .into_iter()
                    .filter(|fd| fd.proc_fdtype == libc::PROX_FDTYPE_SOCKET as u32)
                    .filter_map(|fd| tcp_socket(pid as i32, fd.proc_fd))
                    .any(&matches)
            })
        }

        fn file_descriptors(pid: i32) -> Vec<libc::proc_fdinfo> {
            const FD_SIZE: usize = size_of::<libc::proc_fdinfo>();
            // SAFETY: A null buffer queries the size without writing any entries.
            let size =
                unsafe { libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, ptr::null_mut(), 0) };
            if size <= 0 {
                return Vec::new();
            }
            let mut capacity = size as usize / FD_SIZE + 1;
            while let Ok(size) = i32::try_from(capacity * FD_SIZE) {
                let mut fds = Vec::<libc::proc_fdinfo>::with_capacity(capacity);
                // SAFETY: The uninitialized allocation has space for at least size bytes.
                let written = unsafe {
                    libc::proc_pidinfo(pid, libc::PROC_PIDLISTFDS, 0, fds.as_mut_ptr().cast(), size)
                };
                if written < size {
                    // SAFETY: Each reported complete entry is initialized by the kernel.
                    unsafe { fds.set_len(written.max(0) as usize / FD_SIZE) };
                    return fds;
                }
                capacity *= 2;
            }
            Vec::new()
        }

        fn tcp_socket(pid: i32, fd: i32) -> Option<TcpSocket> {
            let mut info = SocketFdInfoBuf([0; SOCKET_FDINFO_SIZE]);
            // SAFETY: The buffer has the size and alignment of the macOS socket_fdinfo ABI.
            let written = unsafe {
                libc::proc_pidfdinfo(
                    pid,
                    fd,
                    PROC_PIDFDSOCKETINFO,
                    info.0.as_mut_ptr().cast(),
                    SOCKET_FDINFO_SIZE as i32,
                )
            };
            let bytes = &info.0;
            // Offsets in sys/proc_info.h are identical on arm64 and x86_64 macOS.
            if written != SOCKET_FDINFO_SIZE as i32 || read_i32_ne(bytes, 256) != 2 {
                return None;
            }
            if read_i32_ne(bytes, 344) != 4 {
                return None; // TCPS_ESTABLISHED
            }
            let address = |offset: usize| match bytes[288] {
                flag if flag & 2 != 0 => {
                    let octets: [u8; 16] = bytes[offset..offset + 16].try_into().unwrap();
                    Some(IpAddr::V6(Ipv6Addr::from(octets)))
                }
                1 => {
                    let octets: [u8; 4] = bytes[offset + 12..offset + 16].try_into().unwrap();
                    Some(IpAddr::V4(Ipv4Addr::from(octets)))
                }
                _ => None,
            };
            let port = |offset| u16::from_be(read_i32_ne(bytes, offset) as u16);
            Some(TcpSocket {
                local: SocketAddr::new(address(312)?, port(268)),
                peer: SocketAddr::new(address(296)?, port(264)),
            })
        }

        fn read_i32_ne(bytes: &[u8], offset: usize) -> i32 {
            i32::from_ne_bytes(bytes[offset..offset + 4].try_into().unwrap())
        }
    }

    #[cfg(target_os = "linux")]
    mod platform {
        use std::{collections::HashSet, fs};

        use super::*;

        pub(super) fn children(pid: u32) -> impl Iterator<Item = u32> {
            fs::read_dir(format!("/proc/{pid}/task"))
                .into_iter()
                .flatten()
                .filter_map(Result::ok)
                .filter_map(|task| fs::read_to_string(task.path().join("children")).ok())
                .flat_map(|pids| {
                    pids.split_whitespace()
                        .filter_map(|pid| pid.parse().ok())
                        .collect::<Vec<_>>()
                })
        }

        pub(super) fn any_socket(pids: &[u32], matches: impl Fn(TcpSocket) -> bool) -> bool {
            let inodes: HashSet<u64> = pids
                .iter()
                .filter_map(|pid| fs::read_dir(format!("/proc/{pid}/fd")).ok())
                .flatten()
                .filter_map(Result::ok)
                .filter_map(|fd| {
                    let target = fs::read_link(fd.path()).ok()?;
                    target
                        .to_str()?
                        .strip_prefix("socket:[")?
                        .strip_suffix(']')?
                        .parse()
                        .ok()
                })
                .collect();
            !inodes.is_empty()
                && ["/proc/net/tcp", "/proc/net/tcp6"]
                    .into_iter()
                    .filter_map(|path| fs::read_to_string(path).ok())
                    .any(|table| {
                        table
                            .lines()
                            .skip(1)
                            .filter_map(|row| tcp_socket(row, &inodes))
                            .any(&matches)
                    })
        }

        fn tcp_socket(row: &str, inodes: &HashSet<u64>) -> Option<TcpSocket> {
            let mut fields = row.split_ascii_whitespace();
            let local = fields.nth(1)?;
            let peer = fields.next()?;
            if fields.next()? != "01" {
                return None; // TCP_ESTABLISHED
            }
            let inode = fields.nth(5)?.parse().ok()?;
            if !inodes.contains(&inode) {
                return None;
            }
            Some(TcpSocket {
                local: parse_address(local)?,
                peer: parse_address(peer)?,
            })
        }

        fn parse_address(value: &str) -> Option<SocketAddr> {
            let (hex, port) = value.split_once(':')?;
            let word = |hex| u32::from_str_radix(hex, 16).ok().map(u32::to_ne_bytes);
            let ip = match hex.len() {
                8 => IpAddr::V4(Ipv4Addr::from(word(hex)?)),
                32 => {
                    let mut octets = [0; 16];
                    for (index, chunk) in octets.chunks_exact_mut(4).enumerate() {
                        let start = index * 8;
                        chunk.copy_from_slice(&word(hex.get(start..start + 8)?)?);
                    }
                    IpAddr::V6(Ipv6Addr::from(octets))
                }
                _ => return None,
            };
            Some(SocketAddr::new(ip, u16::from_str_radix(port, 16).ok()?))
        }
    }
}

fn sidecar_command(
    config: &BridgeSupervisorConfig,
    endpoint: &ParsedBridgeEndpoint,
    data_dir: &Path,
) -> Command {
    let mut command = Command::new(&config.command);
    command
        .args(&config.args)
        .env_remove("WATCHWALL_AUTH_TOKEN")
        .env_remove("WATCHWALL_RTSP_CAMERAS_JSON")
        .env_remove("WATCHWALL_RTSP_CAMERAS_FILE")
        .env("WATCHWALL_BRIDGE_HOST", &endpoint.host)
        .env("WATCHWALL_BRIDGE_PORT", endpoint.port.to_string())
        .env("WATCHWALL_BRIDGE_PATH", &endpoint.path)
        .stdin(Stdio::null())
        .stdout(Stdio::piped())
        .stderr(Stdio::piped())
        .kill_on_drop(true);
    #[cfg(unix)]
    command.process_group(0);
    if let Some(dir) = &config.working_dir {
        command.current_dir(dir);
    }
    if std::env::var_os("WATCHWALL_BRIDGE_DATA_DIR").is_none() {
        command.env("WATCHWALL_BRIDGE_DATA_DIR", data_dir.join("bridge"));
    }
    command
}

async fn drain_output(output: impl AsyncRead + Unpin, stderr: bool) {
    let mut reader = BufReader::new(output);
    let mut line = Vec::with_capacity(MAX_LOG_LINE_BYTES);
    while let Ok(chunk) = reader.fill_buf().await {
        if chunk.is_empty() {
            break;
        }
        let newline = chunk.iter().position(|&byte| byte == b'\n');
        let end = newline.unwrap_or(chunk.len());
        let remaining = MAX_LOG_LINE_BYTES - line.len();
        line.extend_from_slice(&chunk[..end.min(remaining)]);
        reader.consume(end + usize::from(newline.is_some()));
        if newline.is_some() {
            log_line(&line, stderr);
            line.clear();
        }
    }
    log_line(&line, stderr);
}

fn log_line(line: &[u8], stderr: bool) {
    let line = String::from_utf8_lossy(line);
    let line = line.trim_end_matches('\r');
    if line.is_empty() {
        return;
    }
    // The bundled sidecar redacts its diagnostic output before writing it.
    if stderr {
        tracing::warn!(target: "watchwall_hub::bridge_sidecar", "{line}");
    } else {
        tracing::info!(target: "watchwall_hub::bridge_sidecar", "{line}");
    }
}

#[cfg(all(test, unix))]
mod tests {
    use std::ffi::OsStr;

    use tokio::time::timeout;

    use super::*;
    use crate::bridge::client::validate_loopback_ipc_url;

    #[tokio::test]
    async fn sidecar_receives_bridge_settings_without_hub_token() {
        let config = BridgeSupervisorConfig {
            command: "sh".into(),
            args: vec![
                "-c".into(),
                r#"test "${WATCHWALL_AUTH_TOKEN+x}" = "" &&
                   test "$WATCHWALL_BRIDGE_HOST" = '::1' &&
                   test "$WATCHWALL_BRIDGE_PORT" = '9876' &&
                   test "$WATCHWALL_BRIDGE_PATH" = '/test-ipc' &&
                   test "$WATCHWALL_BRIDGE_DATA_DIR" = "$1""#
                    .into(),
                "test-sidecar".into(),
                std::env::var("WATCHWALL_BRIDGE_DATA_DIR")
                    .unwrap_or_else(|_| "state/bridge".into()),
            ],
            ..BridgeSupervisorConfig::default()
        };
        let endpoint = validate_loopback_ipc_url("ws://[::1]:9876/test-ipc").unwrap();
        let data_dir = Path::new("state");
        let command = sidecar_command(&config, &endpoint, data_dir);
        for name in [
            "WATCHWALL_AUTH_TOKEN",
            "WATCHWALL_RTSP_CAMERAS_JSON",
            "WATCHWALL_RTSP_CAMERAS_FILE",
        ] {
            assert!(command
                .as_std()
                .get_envs()
                .any(|(key, value)| key == OsStr::new(name) && value.is_none()));
        }
        let mut process = BridgeProcess::spawn(&config, &endpoint, data_dir).unwrap();
        assert!(timeout(Duration::from_secs(3), process.wait())
            .await
            .unwrap()
            .unwrap()
            .success());
        process.terminate(Duration::ZERO).await;
    }

    #[tokio::test]
    async fn terminate_reaps_sleeping_child() {
        let config = BridgeSupervisorConfig {
            command: "sh".into(),
            args: vec!["-c".into(), "exec sleep 30".into()],
            ..BridgeSupervisorConfig::default()
        };
        let endpoint = validate_loopback_ipc_url(&config.ipc_url).unwrap();
        let mut process = BridgeProcess::spawn(&config, &endpoint, Path::new("state")).unwrap();
        assert!(process.try_wait().unwrap().is_none());
        timeout(
            Duration::from_secs(3),
            process.terminate(Duration::from_millis(200)),
        )
        .await
        .unwrap();
        assert!(!process.try_wait().unwrap().unwrap().success());
    }

    #[tokio::test]
    async fn terminate_stops_descendant_after_launcher_has_exited() {
        let dir = tempfile::tempdir().unwrap();
        let config = BridgeSupervisorConfig {
            command: "sh".into(),
            args: vec![
                "-c".into(),
                "sleep 30 >/dev/null 2>&1 & echo $! > descendant.pid; exit 0".into(),
            ],
            working_dir: Some(dir.path().into()),
            ..BridgeSupervisorConfig::default()
        };
        let endpoint = validate_loopback_ipc_url(&config.ipc_url).unwrap();
        let mut process = BridgeProcess::spawn(&config, &endpoint, dir.path()).unwrap();
        let launcher_pid = process.pid().unwrap() as i32;
        assert!(timeout(Duration::from_secs(3), process.wait())
            .await
            .unwrap()
            .unwrap()
            .success());

        let descendant_pid: i32 = std::fs::read_to_string(dir.path().join("descendant.pid"))
            .unwrap()
            .trim()
            .parse()
            .unwrap();
        assert!(descendant_pid > 0);
        // SAFETY: This queries the test descendant's process group without signalling it.
        let descendant_pgid = unsafe { libc::getpgid(descendant_pid) };
        process.terminate(Duration::from_millis(200)).await;
        assert_eq!(descendant_pgid, launcher_pid);
        // SAFETY: Signal zero only tests whether the positive PID still exists.
        assert_eq!(unsafe { libc::kill(descendant_pid, 0) }, -1);
        assert_eq!(io::Error::last_os_error().raw_os_error(), Some(libc::ESRCH));
        assert!(process.pgid.is_none());
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn verifies_only_established_socket_ownership() {
        use std::net::{TcpListener, TcpStream};

        let mut unrelated = Command::new("sh")
            .args(["-c", "exec sleep 30"])
            .kill_on_drop(true)
            .spawn()
            .unwrap();
        let unrelated_pid = unrelated.id().unwrap();
        let own_pid = std::process::id();
        for bind_addr in ["127.0.0.1:0", "[::1]:0", "0.0.0.0:0"] {
            let listener = TcpListener::bind(bind_addr).unwrap();
            let bound = listener.local_addr().unwrap();
            let peer = if bound.ip().is_unspecified() {
                SocketAddr::from(([127, 0, 0, 1], bound.port()))
            } else {
                bound
            };
            let client = TcpStream::connect(peer).unwrap();
            let local = client.local_addr().unwrap();

            assert!(!process_tree_owns_connection(own_pid, local, peer));

            let (_accepted, _) = listener.accept().unwrap();
            assert!(process_tree_owns_connection(own_pid, local, peer));
            assert!(!process_tree_owns_connection(unrelated_pid, local, peer));

            drop(listener);
            assert!(process_tree_owns_connection(own_pid, local, peer));
        }
        unrelated.kill().await.unwrap();
    }

    #[cfg(any(target_os = "macos", target_os = "linux"))]
    #[tokio::test]
    async fn ipv6_wildcard_listener_does_not_own_ipv4_connection() {
        use std::net::{TcpListener, TcpStream};
        use std::os::fd::AsRawFd;

        let Ok(wildcard) = tokio::net::TcpSocket::new_v6() else {
            return;
        };
        let v6_only: libc::c_int = 1;
        // SAFETY: The live socket and integer match the IPV6_V6ONLY option ABI.
        let result = unsafe {
            libc::setsockopt(
                wildcard.as_raw_fd(),
                libc::IPPROTO_IPV6,
                libc::IPV6_V6ONLY,
                std::ptr::from_ref(&v6_only).cast(),
                std::mem::size_of_val(&v6_only) as libc::socklen_t,
            )
        };
        assert_eq!(result, 0, "{}", io::Error::last_os_error());

        let ipv4 = TcpListener::bind("127.0.0.1:0").unwrap();
        let peer = ipv4.local_addr().unwrap();
        wildcard
            .bind(SocketAddr::from(([0; 8], peer.port())))
            .unwrap();
        let _wildcard = wildcard.listen(1).unwrap();
        let client = TcpStream::connect(peer).unwrap();
        assert!(!process_tree_owns_connection(
            std::process::id(),
            client.local_addr().unwrap(),
            peer,
        ));
    }
}
