//! Native lightweight Discord Local IPC client (`discord-ipc-0..9`).
//!
//! Replaces the forked `flutter_discord_rpc` crate on Linux, Windows, and macOS
//! with zero OAuth / zero external C++ SDK dependencies. Supports modern
//! `ActivityType.Listening` (`type: 2`), `status_display_type`, timestamps,
//! assets, buttons, and automatic reconnect.

use serde_json::{json, Value};
use std::io::{self, Read, Write};
use std::sync::Mutex;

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

pub struct DiscordIpcClient {
    app_id: String,
    transport: Option<IpcTransport>,
    nonce: u64,
}

static GLOBAL_IPC: Mutex<Option<DiscordIpcClient>> = Mutex::new(None);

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
        self.transport = None;
        let mut stream = open_discord_socket()?;
        let handshake = json!({
            "v": 1,
            "client_id": self.app_id,
        });
        write_packet(&mut stream, OP_HANDSHAKE, &handshake.to_string())?;
        // Read handshake response so Discord accepts subsequent SET_ACTIVITY frames
        let _ = read_packet(&mut stream)?;
        self.transport = Some(stream);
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
            // One automatic reconnect attempt on broken pipe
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

    pub fn disconnect(&mut self) {
        if let Some(mut stream) = self.transport.take() {
            let _ = write_packet(&mut stream, OP_CLOSE, "{}");
        }
    }

    fn send_frame(&mut self, body: &str) -> io::Result<()> {
        let stream = self
            .transport
            .as_mut()
            .ok_or_else(|| io::Error::new(io::ErrorKind::NotConnected, "Discord IPC not connected"))?;
        write_packet(stream, OP_FRAME, body)?;
        let _ = read_packet(stream);
        Ok(())
    }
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

pub fn global_connect(app_id: &str) -> bool {
    let mut guard = GLOBAL_IPC.lock().unwrap();
    let client = guard.get_or_insert_with(|| DiscordIpcClient::new(app_id.to_string()));
    client.app_id = app_id.to_string();
    client.connect().is_ok()
}

pub fn global_is_connected() -> bool {
    let guard = GLOBAL_IPC.lock().unwrap();
    guard.as_ref().map(|c| c.is_connected()).unwrap_or(false)
}

pub fn global_set_activity(activity_json: &str) -> bool {
    let mut guard = GLOBAL_IPC.lock().unwrap();
    if let Some(client) = guard.as_mut() {
        client.set_activity(activity_json).is_ok()
    } else {
        false
    }
}

pub fn global_clear_activity() -> bool {
    let mut guard = GLOBAL_IPC.lock().unwrap();
    if let Some(client) = guard.as_mut() {
        client.clear_activity().is_ok()
    } else {
        true
    }
}

pub fn global_disconnect() {
    let mut guard = GLOBAL_IPC.lock().unwrap();
    if let Some(mut client) = guard.take() {
        client.disconnect();
    }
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
