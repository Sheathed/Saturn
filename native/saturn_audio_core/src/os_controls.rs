//! Desktop OS media controls via `souvlaki`:
//! - Linux: MPRIS D-Bus
//! - Windows: SMTC (System Media Transport Controls)
//! - macOS: MPNowPlayingInfoCenter / MPRemoteCommandCenter
//!
//! Android uses our thin Media3 `MediaSessionService`, so this module is a clean no-op there.

use std::collections::VecDeque;
use std::sync::{Arc, Mutex};

#[repr(u32)]
#[derive(Clone, Copy, Debug, PartialEq, Eq)]
pub enum OsControlCode {
    None = 0,
    Play = 1,
    Pause = 2,
    Toggle = 3,
    Stop = 4,
    Next = 5,
    Previous = 6,
    Seek = 7,
    RaiseWindow = 8,
    Quit = 9,
}

#[derive(Clone, Copy, Debug)]
pub struct OsControlEvent {
    pub code: OsControlCode,
    pub seek_ms: i64,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
pub struct OsMediaControls {
    controls: souvlaki::MediaControls,
    events: Arc<Mutex<VecDeque<OsControlEvent>>>,
}

#[cfg(any(target_os = "linux", target_os = "windows", target_os = "macos"))]
impl OsMediaControls {
    pub fn new(dbus_name: &str, display_name: &str) -> Result<Self, String> {
        let config = souvlaki::PlatformConfig {
            dbus_name,
            display_name,
            hwnd: None,
        };
        let mut controls = souvlaki::MediaControls::new(config)
            .map_err(|e| format!("souvlaki init failed: {e:?}"))?;
        let events = Arc::new(Mutex::new(VecDeque::new()));
        let q = Arc::clone(&events);

        controls
            .attach(move |event: souvlaki::MediaControlEvent| {
                let mapped = match event {
                    souvlaki::MediaControlEvent::Play => Some(OsControlEvent {
                        code: OsControlCode::Play,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Pause => Some(OsControlEvent {
                        code: OsControlCode::Pause,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Toggle => Some(OsControlEvent {
                        code: OsControlCode::Toggle,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Stop => Some(OsControlEvent {
                        code: OsControlCode::Stop,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Next => Some(OsControlEvent {
                        code: OsControlCode::Next,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Previous => Some(OsControlEvent {
                        code: OsControlCode::Previous,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::SetPosition(pos) => Some(OsControlEvent {
                        code: OsControlCode::Seek,
                        seek_ms: pos.0.as_millis() as i64,
                    }),
                    souvlaki::MediaControlEvent::Raise => Some(OsControlEvent {
                        code: OsControlCode::RaiseWindow,
                        seek_ms: 0,
                    }),
                    souvlaki::MediaControlEvent::Quit => Some(OsControlEvent {
                        code: OsControlCode::Quit,
                        seek_ms: 0,
                    }),
                    _ => None,
                };
                if let Some(ev) = mapped {
                    if let Ok(mut guard) = q.lock() {
                        guard.push_back(ev);
                    }
                }
            })
            .map_err(|e| format!("souvlaki attach failed: {e:?}"))?;

        Ok(Self { controls, events })
    }

    pub fn set_metadata(
        &mut self,
        title: Option<&str>,
        artist: Option<&str>,
        album: Option<&str>,
        cover_url: Option<&str>,
        duration_ms: u64,
    ) {
        let _ = self.controls.set_metadata(souvlaki::MediaMetadata {
            title,
            artist,
            album,
            cover_url,
            duration: if duration_ms > 0 {
                Some(std::time::Duration::from_millis(duration_ms))
            } else {
                None
            },
        });
    }

    pub fn set_playback(&mut self, playing: bool, position_ms: u64) {
        let progress = Some(souvlaki::MediaPosition(std::time::Duration::from_millis(
            position_ms,
        )));
        let pb = if playing {
            souvlaki::MediaPlayback::Playing { progress }
        } else {
            souvlaki::MediaPlayback::Paused { progress }
        };
        let _ = self.controls.set_playback(pb);
    }

    pub fn poll_event(&self) -> Option<OsControlEvent> {
        self.events.lock().ok()?.pop_front()
    }
}

#[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
pub struct OsMediaControls;

#[cfg(not(any(target_os = "linux", target_os = "windows", target_os = "macos")))]
impl OsMediaControls {
    pub fn new(_dbus_name: &str, _display_name: &str) -> Result<Self, String> {
        Ok(Self)
    }

    pub fn set_metadata(
        &mut self,
        _title: Option<&str>,
        _artist: Option<&str>,
        _album: Option<&str>,
        _cover_url: Option<&str>,
        _duration_ms: u64,
    ) {
    }

    pub fn set_playback(&mut self, _playing: bool, _position_ms: u64) {}

    pub fn poll_event(&self) -> Option<OsControlEvent> {
        None
    }
}
