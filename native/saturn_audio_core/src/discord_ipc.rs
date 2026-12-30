//! Native lightweight Discord Local IPC client (`discord-ipc-0..9`).
//!
//! Runs ALL socket I/O (`UnixStream::connect`, handshake, `SET_ACTIVITY`,
//! reconnect) on a dedicated background Rust worker thread via an `mpsc`
//! channel so FFI calls from Flutter's UI thread NEVER block (< 1 µs).

use serde_json::{json, Value};
use std::collections::VecDeque;
use std::io::{self, Read, Write};
use std::sync::atomic::{AtomicBool, Ordering};
use std::sync::mpsc::{self, RecvTimeoutError, Sender};
use std::sync::{Arc, Mutex};
use std::thread;
use std::time::Duration;

#[cfg(unix)]
use std::os::unix::net::UnixStream;

#[cfg(windows)]
use std::fs::{File, OpenOptions};

const OP_HANDSHAKE: u32 = 0;
const OP_FRAME: u32 = 1;
const OP_CLOSE: u32 = 2;

#[cfg(unix)]
type IpcTransport = UnixStream;

#[cfg(windows)]
type IpcTransport = File;

#[cfg(not(any(unix, windows)))]
struct IpcTransport;

enum DiscordCmd {
    Connect(String),
    SetActivity(String),
    ClearActivity,
    SendJoinInvite(String),
    CloseJoinRequest(String),
    Disconnect,
}

struct DiscordWorkerHandle {
    tx: Sender<DiscordCmd>,
    connected: Arc<AtomicBool>,
}

static WORKER: Mutex<Option<DiscordWorkerHandle>> = Mutex::new(None);
static JOIN_SECRETS: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());
static JOIN_REQUESTS: Mutex<VecDeque<String>> = Mutex::new(VecDeque::new());

fn record_incoming_frame(raw: &str) {
    let Ok(val) = serde_json::from_str::<Value>(raw) else {
        return;
    };
    let evt = val.get("evt").and_then(|v| v.as_str());
    if evt == Some("ACTIVITY_JOIN") {
        if let Some(secret) = val
            .get("data")
            .and_then(|d| d.get("secret"))
            .and_then(|s| s.as_str())
        {
            let trimmed = secret.trim();
            if !trimmed.is_empty() {
                if let Ok(mut q) = JOIN_SECRETS.lock() {
                    if q.len() < 16 {
                        q.push_back(trimmed.to_string());
                    }
                }
            }
        }
    } else if evt == Some("ACTIVITY_JOIN_REQUEST") {
        if let Some(user) = val.get("data").and_then(|d| d.get("user")) {
            let id = user.get("id").and_then(|v| v.as_str()).unwrap_or("");
            if !id.is_empty() {
                let compact = json!({
                    "id": id,
                    "username": user.get("username").and_then(|v| v.as_str()).unwrap_or("Discord User"),
                    "global_name": user.get("global_name").and_then(|v| v.as_str()),
                    "avatar": user.get("avatar").and_then(|v| v.as_str()),
                });
                if let Ok(mut q) = JOIN_REQUESTS.lock() {
                    if q.len() < 16 {
                        q.push_back(compact.to_string());
                    }
                }
            }
        }
    }
}

fn ensure_worker() -> (Sender<DiscordCmd>, Arc<AtomicBool>) {
    let mut guard = WORKER.lock().unwrap();
    if let Some(ref w) = *guard {
        return (w.tx.clone(), Arc::clone(&w.connected));
    }
    let (tx, rx) = mpsc::channel::<DiscordCmd>();
    let connected = Arc::new(AtomicBool::new(false));
    let t_connected = Arc::clone(&connected);

    let _ = thread::Builder::new()
        .name("saturn-discord-ipc".into())
        .spawn(move || {
            let mut client = DiscordIpcClient::new(String::new());
            loop {
                match rx.recv_timeout(Duration::from_millis(200)) {
                    Ok(cmd) => match cmd {
                        DiscordCmd::Connect(app_id) => {
                            client.app_id = app_id;
                            let ok = client.connect().is_ok();
                            t_connected.store(ok, Ordering::Relaxed);
                        }
                        DiscordCmd::SetActivity(json_str) => {
                            let ok = client.set_activity(&json_str).is_ok();
                            t_connected.store(client.is_connected(), Ordering::Relaxed);
                            let _ = ok;
                        }
                        DiscordCmd::ClearActivity => {
                            let _ = client.clear_activity();
                            t_connected.store(client.is_connected(), Ordering::Relaxed);
                        }
                        DiscordCmd::SendJoinInvite(user_id) => {
                            let _ = client.send_join_invite(&user_id);
                            t_connected.store(client.is_connected(), Ordering::Relaxed);
                        }
                        DiscordCmd::CloseJoinRequest(user_id) => {
                            let _ = client.close_join_request(&user_id);
                            t_connected.store(client.is_connected(), Ordering::Relaxed);
                        }
                        DiscordCmd::Disconnect => {
                            client.disconnect();
                            t_connected.store(false, Ordering::Relaxed);
                        }
                    },
                    Err(RecvTimeoutError::Timeout) => {
                        client.poll_incoming();
                        t_connected.store(client.is_connected(), Ordering::Relaxed);
                    }
                    Err(RecvTimeoutError::Disconnected) => break,
                }
            }
        });

    *guard = Some(DiscordWorkerHandle {
        tx: tx.clone(),
        connected: Arc::clone(&connected),
    });
    (tx, connected)
}

pub struct DiscordIpcClient {
    app_id: String,
    transport: Option<IpcTransport>,
    nonce: u64,
}

impl DiscordIpcClient {
    pub fn new(app_id: String) -> Self {
        Self {
            app_id,
            transport: None,
            nonce: 1,
        }
    }

    pub fn is_connected(&self) -> bool {
        self.transport.is_some()
    }

    pub fn connect(&mut self) -> io::Result<()> {
        if self.app_id.is_empty() {
            return Err(io::Error::new(io::ErrorKind::InvalidInput, "Empty app_id"));
        }
        self.transport = None;
        let mut stream = open_discord_socket()?;
        let handshake = json!({
            "v": 1,
            "client_id": self.app_id,
        });
        write_packet(&mut stream, OP_HANDSHAKE, &handshake.to_string())?;
        if let Ok((_, raw)) = read_packet(&mut stream) {
            record_incoming_frame(&raw);
        }
        self.transport = Some(stream);
        // Subscribe to Discord ACTIVITY_JOIN and ACTIVITY_JOIN_REQUEST events.
        for evt in ["ACTIVITY_JOIN", "ACTIVITY_JOIN_REQUEST"] {
            self.nonce += 1;
            let sub = json!({
                "cmd": "SUBSCRIBE",
                "evt": evt,
                "nonce": format!("saturn-sub-{}", self.nonce),
            });
            let _ = self.send_frame(&sub.to_string());
        }
        Ok(())
    }

    pub fn set_activity(&mut self, activity_json: &str) -> io::Result<()> {
        if self.transport.is_none() {
            self.connect()?;
        }
        let activity: Value = serde_json::from_str(activity_json)
            .map_err(|e| io::Error::new(io::ErrorKind::InvalidInput, e))?;
        self.nonce += 1;
        let payload = json!({
            "cmd": "SET_ACTIVITY",
            "args": {
                "pid": std::process::id(),
                "activity": activity,
            },
            "nonce": format!("saturn-{}", self.nonce),
        });
        if let Err(e) = self.send_frame(&payload.to_string()) {
            self.transport = None;
            self.connect()?;
            self.send_frame(&payload.to_string()).map_err(|_| e)?;
        }
        Ok(())
    }

    pub fn clear_activity(&mut self) -> io::Result<()> {
        if self.transport.is_none() {
            return Ok(());
        }
        self.nonce += 1;
        let payload = json!({
            "cmd": "SET_ACTIVITY",
            "args": {
                "pid": std::process::id(),
            },
            "nonce": format!("saturn-clear-{}", self.nonce),
        });
        if self.send_frame(&payload.to_string()).is_err() {
            self.transport = None;
        }
        Ok(())
    }

    pub fn send_join_invite(&mut self, user_id: &str) -> io::Result<()> {
        if self.transport.is_none() {
            return Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "Discord IPC not connected",
            ));
        }
        self.nonce += 1;
        let payload = json!({
            "cmd": "SEND_ACTIVITY_JOIN_INVITE",
            "args": { "user_id": user_id },
            "nonce": format!("saturn-invite-{}", self.nonce),
        });
        if self.send_frame(&payload.to_string()).is_err() {
            self.transport = None;
        }
        Ok(())
    }

    pub fn close_join_request(&mut self, user_id: &str) -> io::Result<()> {
        if self.transport.is_none() {
            return Err(io::Error::new(
                io::ErrorKind::NotConnected,
                "Discord IPC not connected",
            ));
        }
        self.nonce += 1;
        let payload = json!({
            "cmd": "CLOSE_ACTIVITY_REQUEST",
            "args": { "user_id": user_id },
            "nonce": format!("saturn-decline-{}", self.nonce),
        });
        if self.send_frame(&payload.to_string()).is_err() {
            self.transport = None;
        }
        Ok(())
    }

    pub fn disconnect(&mut self) {
        if let Some(mut stream) = self.transport.take() {
            let _ = write_packet(&mut stream, OP_CLOSE, "{}");
        }
    }

    fn send_frame(&mut self, body: &str) -> io::Result<()> {
        let stream = self.transport.as_mut().ok_or_else(|| {
            io::Error::new(io::ErrorKind::NotConnected, "Discord IPC not connected")
        })?;
        write_packet(stream, OP_FRAME, body)?;
        if let Ok((_, raw)) = read_packet(stream) {
            record_incoming_frame(&raw);
        }
        Ok(())
    }

    #[cfg(unix)]
    pub fn poll_incoming(&mut self) {
        let mut disconnected = false;
        if let Some(ref mut stream) = self.transport {
            let _ = stream.set_nonblocking(true);
            for _ in 0..8 {
                match read_packet(stream) {
                    Ok((opcode, raw)) => {
                        if opcode == OP_CLOSE {
                            disconnected = true;
                            break;
                        }
                        record_incoming_frame(&raw);
                    }
                    Err(e) if e.kind() == io::ErrorKind::WouldBlock => break,
                    Err(e)
                        if matches!(
                            e.kind(),
                            io::ErrorKind::UnexpectedEof
                                | io::ErrorKind::BrokenPipe
                                | io::ErrorKind::ConnectionReset
                        ) =>
                    {
                        disconnected = true;
                        break;
                    }
                    Err(_) => break,
                }
            }
            let _ = stream.set_nonblocking(false);
        }
        if disconnected {
            self.transport = None;
        }
    }

    #[cfg(windows)]
    pub fn poll_incoming(&mut self) {
        use std::os::windows::io::AsRawHandle;

        #[link(name = "kernel32")]
        unsafe extern "system" {
            fn PeekNamedPipe(
                h_named_pipe: *mut std::ffi::c_void,
                lp_buffer: *mut std::ffi::c_void,
                n_buffer_size: u32,
                lp_bytes_read: *mut u32,
                lp_total_bytes_avail: *mut u32,
                lp_bytes_left_this_message: *mut u32,
            ) -> i32;
        }

        let mut disconnected = false;
        if let Some(ref mut file) = self.transport {
            let handle = file.as_raw_handle();
            for _ in 0..8 {
                let mut avail: u32 = 0;
                let ok = unsafe {
                    PeekNamedPipe(
                        handle,
                        std::ptr::null_mut(),
                        0,
                        std::ptr::null_mut(),
                        &mut avail,
                        std::ptr::null_mut(),
                    )
                };
                if ok == 0 {
                    disconnected = true;
                    break;
                }
                if avail < 8 {
                    break;
                }
                match read_packet(file) {
                    Ok((opcode, raw)) => {
                        if opcode == OP_CLOSE {
                            disconnected = true;
                            break;
                        }
                        record_incoming_frame(&raw);
                    }
                    Err(_) => {
                        disconnected = true;
                        break;
                    }
                }
            }
        }
        if disconnected {
            self.transport = None;
        }
    }

    #[cfg(not(any(unix, windows)))]
    pub fn poll_incoming(&mut self) {}
}

pub fn encode_packet(opcode: u32, payload: &str) -> Vec<u8> {
    let bytes = payload.as_bytes();
    let mut out = Vec::with_capacity(8 + bytes.len());
    out.extend_from_slice(&opcode.to_le_bytes());
    out.extend_from_slice(&(bytes.len() as u32).to_le_bytes());
    out.extend_from_slice(bytes);
    out
}

#[cfg(any(unix, windows))]
fn write_packet<W: Write>(writer: &mut W, opcode: u32, payload: &str) -> io::Result<()> {
    let packet = encode_packet(opcode, payload);
    writer.write_all(&packet)?;
    writer.flush()
}

#[cfg(any(unix, windows))]
fn read_packet<R: Read>(reader: &mut R) -> io::Result<(u32, String)> {
    let mut header = [0u8; 8];
    reader.read_exact(&mut header)?;
    let opcode = u32::from_le_bytes([header[0], header[1], header[2], header[3]]);
    let len = u32::from_le_bytes([header[4], header[5], header[6], header[7]]) as usize;
    if len > 1024 * 1024 {
        return Err(io::Error::new(
            io::ErrorKind::InvalidData,
            "Discord IPC frame too large",
        ));
    }
    let mut buf = vec![0u8; len];
    reader.read_exact(&mut buf)?;
    Ok((opcode, String::from_utf8_lossy(&buf).into_owned()))
}

#[cfg(unix)]
fn open_discord_socket() -> io::Result<UnixStream> {
    let mut dirs = Vec::new();
    for var in ["XDG_RUNTIME_DIR", "TMPDIR", "TMP", "TEMP"] {
        if let Ok(val) = std::env::var(var) {
            if !val.is_empty() {
                dirs.push(val);
            }
        }
    }
    dirs.push("/tmp".to_string());

    let subdirs = [
        "",
        "app/com.discordapp.Discord",
        "app/com.discordapp.DiscordCanary",
        "app/com.discordapp.DiscordPTB",
        "app/dev.vencord.Vesktop",
        "app/io.github.equicord.equibop",
        "snap.discord",
        "snap.discord-canary",
    ];

    for dir in &dirs {
        for sub in &subdirs {
            for i in 0..10 {
                let path = if sub.is_empty() {
                    format!("{dir}/discord-ipc-{i}")
                } else {
                    format!("{dir}/{sub}/discord-ipc-{i}")
                };
                if let Ok(stream) = UnixStream::connect(&path) {
                    let _ = stream.set_read_timeout(Some(std::time::Duration::from_millis(750)));
                    let _ = stream.set_write_timeout(Some(std::time::Duration::from_millis(750)));
                    return Ok(stream);
                }
            }
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "No Discord IPC socket found",
    ))
}

#[cfg(windows)]
fn open_discord_socket() -> io::Result<File> {
    for i in 0..10 {
        let path = format!(r"\\.\pipe\discord-ipc-{i}");
        if let Ok(file) = OpenOptions::new().read(true).write(true).open(&path) {
            return Ok(file);
        }
    }
    Err(io::Error::new(
        io::ErrorKind::NotFound,
        "No Discord IPC named pipe found",
    ))
}

#[cfg(not(any(unix, windows)))]
fn open_discord_socket() -> io::Result<IpcTransport> {
    Err(io::Error::new(
        io::ErrorKind::Unsupported,
        "Discord IPC is not supported on this platform",
    ))
}

/// Non-blocking connect dispatch to background worker thread.
pub fn global_connect(app_id: &str) -> bool {
    let (tx, _) = ensure_worker();
    tx.send(DiscordCmd::Connect(app_id.to_string())).is_ok()
}

pub fn global_is_connected() -> bool {
    let (_, connected) = ensure_worker();
    connected.load(Ordering::Relaxed)
}

/// Non-blocking SET_ACTIVITY dispatch to background worker thread.
pub fn global_set_activity(activity_json: &str) -> bool {
    let (tx, _) = ensure_worker();
    tx.send(DiscordCmd::SetActivity(activity_json.to_string()))
        .is_ok()
}

pub fn global_clear_activity() -> bool {
    let (tx, _) = ensure_worker();
    tx.send(DiscordCmd::ClearActivity).is_ok()
}

pub fn global_disconnect() {
    let (tx, _) = ensure_worker();
    let _ = tx.send(DiscordCmd::Disconnect);
}

pub fn global_poll_join_secret() -> Option<String> {
    JOIN_SECRETS.lock().ok()?.pop_front()
}

pub fn global_poll_join_request() -> Option<String> {
    JOIN_REQUESTS.lock().ok()?.pop_front()
}

pub fn global_send_join_invite(user_id: &str) -> bool {
    let (tx, _) = ensure_worker();
    tx.send(DiscordCmd::SendJoinInvite(user_id.to_string()))
        .is_ok()
}

pub fn global_close_join_request(user_id: &str) -> bool {
    let (tx, _) = ensure_worker();
    tx.send(DiscordCmd::CloseJoinRequest(user_id.to_string()))
        .is_ok()
}

#[cfg(test)]
mod tests {
    use super::*;

    #[test]
    fn encodes_ipc_frame_correctly() {
        let pkt = encode_packet(OP_HANDSHAKE, r#"{"v":1}"#);
        assert_eq!(&pkt[0..4], &0u32.to_le_bytes());
        assert_eq!(&pkt[4..8], &7u32.to_le_bytes());
        assert_eq!(&pkt[8..], br#"{"v":1}"#);
    }
}
