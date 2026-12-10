//! Desktop OS media controls:
//! - Linux: Full native MPRIS2 D-Bus server (`org.mpris.MediaPlayer2.Saturn`)
//!   with live interpolated `Position` + `Seeked`, `Shuffle`, `LoopStatus`,
//!   `Volume`, `Metadata`, `Raise`, and `Quit`!
//! - Windows: `souvlaki` (SMTC)
//! - macOS: `souvlaki` (MPNowPlayingInfoCenter / MPRemoteCommandCenter)
//! - Android: No-op here (handled by thin AndroidX Media3 `SaturnMediaSessionService`).

#[cfg(any(target_os = "windows", target_os = "macos"))]
use std::collections::VecDeque;
#[cfg(any(target_os = "windows", target_os = "macos"))]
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
    SetShuffle = 10,
    SetRepeat = 11,
    SetVolume = 12,
}

/// Repeat mode encoding shared with Dart (`0 = none`, `1 = one/Track`, `2 = all/Playlist`).
#[derive(Clone, Copy, Debug)]
pub struct OsControlEvent {
    pub code: OsControlCode,
    /// Used for `Seek` (ms), `SetShuffle` (0/1), `SetRepeat` (0/1/2), `SetVolume` (0..1000).
    pub value: i64,
}

// ============================================================================
// Linux: Full Native MPRIS2 D-Bus Server
// ============================================================================

#[cfg(target_os = "linux")]
mod linux_mpris {
    use super::{OsControlCode, OsControlEvent};
    use dbus::arg::{RefArg, Variant};
    use dbus::blocking::Connection;
    use dbus::channel::MatchingReceiver;
    use dbus::message::MatchRule;
    use dbus::Path;
    use dbus_crossroads::Crossroads;
    use std::collections::{HashMap, VecDeque};
    use std::sync::atomic::{AtomicBool, Ordering};
    use std::sync::{Arc, Mutex};
    use std::thread::{self, JoinHandle};
    use std::time::{Duration, Instant};

    #[derive(Clone)]
    struct MprisState {
        identity: String,
        desktop_entry: String,
        playing: bool,
        stopped: bool,
        base_position_us: i64,
        position_updated_at: Instant,
        duration_us: i64,
        title: String,
        artist: String,
        album: String,
        art_url: String,
        track_seq: u64,
        shuffle: bool,
        repeat_mode: u32, // 0 = None, 1 = Track, 2 = Playlist
        volume: f64,
        dirty_props: Vec<String>,
        seeked_us: Option<i64>,
    }

    impl MprisState {
        fn current_position_us(&self) -> i64 {
            if self.playing && !self.stopped {
                let elapsed = self.position_updated_at.elapsed().as_micros() as i64;
                let pos = self.base_position_us.saturating_add(elapsed);
                if self.duration_us > 0 {
                    pos.min(self.duration_us)
                } else {
                    pos
                }
            } else {
                self.base_position_us
            }
        }

        fn playback_status(&self) -> String {
            if self.stopped {
                "Stopped".to_string()
            } else if self.playing {
                "Playing".to_string()
            } else {
                "Paused".to_string()
            }
        }

        fn loop_status(&self) -> String {
            match self.repeat_mode {
                1 => "Track".to_string(),
                2 => "Playlist".to_string(),
                _ => "None".to_string(),
            }
        }

        fn metadata_map(&self) -> HashMap<String, Variant<Box<dyn RefArg>>> {
            let mut map: HashMap<String, Variant<Box<dyn RefArg>>> = HashMap::new();
            let track_id = Path::from(format!("/s/s/saturn/track/{}", self.track_seq.max(1)));
            map.insert("mpris:trackid".to_string(), Variant(Box::new(track_id)));
            if self.duration_us > 0 {
                map.insert(
                    "mpris:length".to_string(),
                    Variant(Box::new(self.duration_us)),
                );
            }
            if !self.title.is_empty() {
                map.insert(
                    "xesam:title".to_string(),
                    Variant(Box::new(self.title.clone())),
                );
            }
            if !self.artist.is_empty() {
                map.insert(
                    "xesam:artist".to_string(),
                    Variant(Box::new(vec![self.artist.clone()])),
                );
            }
            if !self.album.is_empty() {
                map.insert(
                    "xesam:album".to_string(),
                    Variant(Box::new(self.album.clone())),
                );
            }
            if !self.art_url.is_empty() {
                map.insert(
                    "mpris:artUrl".to_string(),
                    Variant(Box::new(self.art_url.clone())),
                );
            }
            map
        }
    }

    pub struct OsMediaControls {
        state: Arc<Mutex<MprisState>>,
        events: Arc<Mutex<VecDeque<OsControlEvent>>>,
        stop_flag: Arc<AtomicBool>,
        worker: Option<JoinHandle<()>>,
    }

    impl OsMediaControls {
        pub fn new(dbus_name: &str, display_name: &str) -> Result<Self, String> {
            let state = Arc::new(Mutex::new(MprisState {
                identity: display_name.to_string(),
                desktop_entry: dbus_name.to_string(),
                playing: false,
                stopped: true,
                base_position_us: 0,
                position_updated_at: Instant::now(),
                duration_us: 0,
                title: String::new(),
                artist: String::new(),
                album: String::new(),
                art_url: String::new(),
                track_seq: 1,
                shuffle: false,
                repeat_mode: 0,
                volume: 1.0,
                dirty_props: Vec::new(),
                seeked_us: None,
            }));
            let events = Arc::new(Mutex::new(VecDeque::new()));
            let stop_flag = Arc::new(AtomicBool::new(false));

            let t_state = Arc::clone(&state);
            let t_events = Arc::clone(&events);
            let t_stop = Arc::clone(&stop_flag);
            let bus_suffix = display_name
                .chars()
                .filter(|c| c.is_ascii_alphanumeric() || *c == '_')
                .collect::<String>();
            let bus_name = format!(
                "org.mpris.MediaPlayer2.{}.instance{}",
                if bus_suffix.is_empty() {
                    "Saturn"
                } else {
                    &bus_suffix
                },
                std::process::id()
            );

            let worker = thread::Builder::new()
                .name("saturn-mpris".into())
                .spawn(move || {
                    let Ok(conn) = Connection::new_session() else {
                        return;
                    };
                    if conn.request_name(&bus_name, false, true, false).is_err() {
                        return;
                    }

                    let mut cr = Crossroads::new();

                    // org.mpris.MediaPlayer2
                    let app_state = Arc::clone(&t_state);
                    let app_events = Arc::clone(&t_events);
                    let app_iface = cr.register("org.mpris.MediaPlayer2", move |b| {
                        let s = Arc::clone(&app_state);
                        b.property("Identity")
                            .get(move |_, _| Ok(s.lock().unwrap().identity.clone()));
                        let s = Arc::clone(&app_state);
                        b.property("DesktopEntry")
                            .get(move |_, _| Ok(s.lock().unwrap().desktop_entry.clone()));
                        b.property("CanQuit").get(|_, _| Ok(true));
                        b.property("CanRaise").get(|_, _| Ok(true));
                        b.property("HasTrackList").get(|_, _| Ok(false));
                        b.property("SupportedUriSchemes")
                            .get(|_, _| Ok(Vec::<String>::new()));
                        b.property("SupportedMimeTypes")
                            .get(|_, _| Ok(Vec::<String>::new()));

                        let ev = Arc::clone(&app_events);
                        b.method("Raise", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::RaiseWindow,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&app_events);
                        b.method("Quit", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Quit,
                                value: 0,
                            });
                            Ok(())
                        });
                    });

                    // org.mpris.MediaPlayer2.Player
                    let p_state = Arc::clone(&t_state);
                    let p_events = Arc::clone(&t_events);
                    let player_iface = cr.register("org.mpris.MediaPlayer2.Player", move |b| {
                        let ev = Arc::clone(&p_events);
                        b.method("Play", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Play,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method("Pause", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Pause,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method("PlayPause", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Toggle,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method("Stop", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Stop,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method("Next", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Next,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method("Previous", (), (), move |_, _, (): ()| {
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Previous,
                                value: 0,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        let st = Arc::clone(&p_state);
                        b.method("Seek", ("Offset",), (), move |_, _, (offset_us,): (i64,)| {
                            let cur_us = st.lock().unwrap().current_position_us();
                            let target_ms = (cur_us.saturating_add(offset_us).max(0)) / 1000;
                            ev.lock().unwrap().push_back(OsControlEvent {
                                code: OsControlCode::Seek,
                                value: target_ms,
                            });
                            Ok(())
                        });
                        let ev = Arc::clone(&p_events);
                        b.method(
                            "SetPosition",
                            ("TrackId", "Position"),
                            (),
                            move |_, _, (_track_id, pos_us): (Path<'static>, i64)| {
                                if pos_us >= 0 {
                                    ev.lock().unwrap().push_back(OsControlEvent {
                                        code: OsControlCode::Seek,
                                        value: pos_us / 1000,
                                    });
                                }
                                Ok(())
                            },
                        );

                        // Properties
                        let s = Arc::clone(&p_state);
                        b.property("PlaybackStatus")
                            .get(move |_, _| Ok(s.lock().unwrap().playback_status()))
                            .emits_changed_true();

                        let s = Arc::clone(&p_state);
                        let ev = Arc::clone(&p_events);
                        b.property("LoopStatus")
                            .get(move |_, _| Ok(s.lock().unwrap().loop_status()))
                            .set(move |_, _, val: String| {
                                let mode = match val.as_str() {
                                    "Track" => 1,
                                    "Playlist" => 2,
                                    _ => 0,
                                };
                                ev.lock().unwrap().push_back(OsControlEvent {
                                    code: OsControlCode::SetRepeat,
                                    value: mode,
                                });
                                Ok(Some(val))
                            })
                            .emits_changed_true();

                        let s = Arc::clone(&p_state);
                        let ev = Arc::clone(&p_events);
                        b.property("Shuffle")
                            .get(move |_, _| Ok(s.lock().unwrap().shuffle))
                            .set(move |_, _, val: bool| {
                                ev.lock().unwrap().push_back(OsControlEvent {
                                    code: OsControlCode::SetShuffle,
                                    value: if val { 1 } else { 0 },
                                });
                                Ok(Some(val))
                            })
                            .emits_changed_true();

                        let s = Arc::clone(&p_state);
                        let ev = Arc::clone(&p_events);
                        b.property("Volume")
                            .get(move |_, _| Ok(s.lock().unwrap().volume))
                            .set(move |_, _, val: f64| {
                                let clamped = val.clamp(0.0, 1.0);
                                ev.lock().unwrap().push_back(OsControlEvent {
                                    code: OsControlCode::SetVolume,
                                    value: (clamped * 1000.0).round() as i64,
                                });
                                Ok(Some(clamped))
                            })
                            .emits_changed_true();

                        let s = Arc::clone(&p_state);
                        b.property("Metadata")
                            .get(move |_, _| Ok(s.lock().unwrap().metadata_map()))
                            .emits_changed_true();

                        let s = Arc::clone(&p_state);
                        b.property("Position")
                            .get(move |_, _| Ok(s.lock().unwrap().current_position_us()));

                        b.property("Rate").get(|_, _| Ok(1.0_f64));
                        b.property("MinimumRate").get(|_, _| Ok(1.0_f64));
                        b.property("MaximumRate").get(|_, _| Ok(1.0_f64));
                        b.property("CanGoNext").get(|_, _| Ok(true));
                        b.property("CanGoPrevious").get(|_, _| Ok(true));
                        b.property("CanPlay").get(|_, _| Ok(true));
                        b.property("CanPause").get(|_, _| Ok(true));
                        b.property("CanSeek").get(|_, _| Ok(true));
                        b.property("CanControl").get(|_, _| Ok(true));
                    });

                    cr.insert("/org/mpris/MediaPlayer2", &[app_iface, player_iface], ());

                    conn.start_receive(
                        MatchRule::new_method_call(),
                        Box::new(move |msg, conn| {
                            cr.handle_message(msg, conn).unwrap();
                            true
                        }),
                    );

                    while !t_stop.load(Ordering::Acquire) {
                        let _ = conn.process(Duration::from_millis(150));

                        // Emit queued PropertiesChanged & Seeked signals on D-Bus
                        let (dirty, seeked, snapshot) = {
                            let mut st = t_state.lock().unwrap();
                            let d = std::mem::take(&mut st.dirty_props);
                            let sk = st.seeked_us.take();
                            let snap = if !d.is_empty() { Some(st.clone()) } else { None };
                            (d, sk, snap)
                        };

                        if let Some(snap) = snapshot {
                            let mut changed: HashMap<String, Variant<Box<dyn RefArg>>> =
                                HashMap::new();
                            for prop in dirty {
                                match prop.as_str() {
                                    "PlaybackStatus" => {
                                        changed.insert(
                                            prop,
                                            Variant(Box::new(snap.playback_status())),
                                        );
                                    }
                                    "Metadata" => {
                                        changed.insert(
                                            prop,
                                            Variant(Box::new(snap.metadata_map())),
                                        );
                                    }
                                    "Shuffle" => {
                                        changed.insert(prop, Variant(Box::new(snap.shuffle)));
                                    }
                                    "LoopStatus" => {
                                        changed.insert(prop, Variant(Box::new(snap.loop_status())));
                                    }
                                    "Volume" => {
                                        changed.insert(prop, Variant(Box::new(snap.volume)));
                                    }
                                    _ => {}
                                }
                            }
                            if !changed.is_empty() {
                                let msg = dbus::Message::new_signal(
                                    "/org/mpris/MediaPlayer2",
                                    "org.freedesktop.DBus.Properties",
                                    "PropertiesChanged",
                                )
                                .unwrap()
                                .append3(
                                    "org.mpris.MediaPlayer2.Player",
                                    changed,
                                    Vec::<String>::new(),
                                );
                                let _ = dbus::channel::Sender::send(&conn, msg);
                            }
                        }

                        if let Some(pos_us) = seeked {
                            let msg = dbus::Message::new_signal(
                                "/org/mpris/MediaPlayer2",
                                "org.mpris.MediaPlayer2.Player",
                                "Seeked",
                            )
                            .unwrap()
                            .append1(pos_us);
                            let _ = dbus::channel::Sender::send(&conn, msg);
                        }
                    }

                    let _ = conn.release_name(&bus_name);
                })
                .map_err(|e| format!("Failed to spawn MPRIS thread: {e}"))?;

            Ok(Self {
                state,
                events,
                stop_flag,
                worker: Some(worker),
            })
        }

        pub fn set_metadata(
            &mut self,
            title: Option<&str>,
            artist: Option<&str>,
            album: Option<&str>,
            cover_url: Option<&str>,
            duration_ms: u64,
        ) {
            let mut st = self.state.lock().unwrap();
            let next_title = title.unwrap_or("").to_string();
            let next_artist = artist.unwrap_or("").to_string();
            let next_album = album.unwrap_or("").to_string();
            let next_art = cover_url.unwrap_or("").to_string();
            let next_dur_us = (duration_ms as i64).saturating_mul(1000);

            if st.title != next_title
                || st.artist != next_artist
                || st.album != next_album
                || st.art_url != next_art
                || st.duration_us != next_dur_us
            {
                if st.title != next_title || st.artist != next_artist {
                    st.track_seq += 1;
                }
                st.title = next_title;
                st.artist = next_artist;
                st.album = next_album;
                st.art_url = next_art;
                st.duration_us = next_dur_us;
                st.stopped = false;
                st.dirty_props.push("Metadata".to_string());
                st.dirty_props.push("PlaybackStatus".to_string());
            }
        }

        pub fn set_playback(&mut self, playing: bool, position_ms: u64) {
            let mut st = self.state.lock().unwrap();
            let pos_us = (position_ms as i64).saturating_mul(1000);
            let prev_est_us = st.current_position_us();
            let status_changed = st.playing != playing || st.stopped;
            st.playing = playing;
            st.stopped = false;
            st.base_position_us = pos_us;
            st.position_updated_at = Instant::now();
            if status_changed {
                st.dirty_props.push("PlaybackStatus".to_string());
            }
            if (pos_us - prev_est_us).abs() > 1_200_000 || status_changed {
                st.seeked_us = Some(pos_us);
            }
        }

        pub fn set_shuffle_repeat_volume(
            &mut self,
            shuffle: bool,
            repeat_mode: u32,
            volume: f64,
        ) {
            let mut st = self.state.lock().unwrap();
            if st.shuffle != shuffle {
                st.shuffle = shuffle;
                st.dirty_props.push("Shuffle".to_string());
            }
            if st.repeat_mode != repeat_mode {
                st.repeat_mode = repeat_mode;
                st.dirty_props.push("LoopStatus".to_string());
            }
            let clamped_vol = volume.clamp(0.0, 1.0);
            if (st.volume - clamped_vol).abs() > 0.005 {
                st.volume = clamped_vol;
                st.dirty_props.push("Volume".to_string());
            }
        }

        pub fn poll_event(&self) -> Option<OsControlEvent> {
            self.events.lock().ok()?.pop_front()
        }
    }

    impl Drop for OsMediaControls {
        fn drop(&mut self) {
            self.stop_flag.store(true, Ordering::Release);
            // Detach instead of blocking the UI thread for up to 150ms in `join()`.
            let _ = self.worker.take();
        }
    }
}

#[cfg(target_os = "linux")]
pub use linux_mpris::OsMediaControls;

// ============================================================================
// Windows & macOS: souvlaki (SMTC / NowPlaying)
// ============================================================================

#[cfg(target_os = "windows")]
enum SmtcCmd {
    SetMetadata {
        title: Option<String>,
        artist: Option<String>,
        album: Option<String>,
        cover_url: Option<String>,
        duration_ms: u64,
    },
    SetPlayback {
        playing: bool,
        position_ms: u64,
    },
    Shutdown,
}

#[cfg(target_os = "windows")]
pub struct OsMediaControls {
    tx: std::sync::mpsc::Sender<SmtcCmd>,
    events: Arc<Mutex<VecDeque<OsControlEvent>>>,
}

#[cfg(target_os = "windows")]
impl Drop for OsMediaControls {
    fn drop(&mut self) {
        let _ = self.tx.send(SmtcCmd::Shutdown);
    }
}

#[cfg(target_os = "macos")]
pub struct OsMediaControls {
    controls: souvlaki::MediaControls,
    events: Arc<Mutex<VecDeque<OsControlEvent>>>,
    last_playing: Option<bool>,
    last_playback_update: Option<std::time::Instant>,
}

#[cfg(target_os = "windows")]
fn find_process_hwnd() -> Option<*mut std::ffi::c_void> {
    use std::ffi::c_void;

    #[link(name = "kernel32")]
    extern "system" {
        fn GetCurrentProcessId() -> u32;
    }

    #[link(name = "user32")]
    extern "system" {
        fn GetWindowThreadProcessId(hwnd: *mut c_void, lpdw_process_id: *mut u32) -> u32;
        fn IsWindowVisible(hwnd: *mut c_void) -> i32;
        fn EnumWindows(
            lp_enum_func: unsafe extern "system" fn(*mut c_void, isize) -> i32,
            lparam: isize,
        ) -> i32;
    }

    struct SearchState {
        pid: u32,
        found: *mut c_void,
    }

    unsafe extern "system" fn enum_cb(hwnd: *mut c_void, lparam: isize) -> i32 {
        let state = &mut *(lparam as *mut SearchState);
        let mut win_pid: u32 = 0;
        GetWindowThreadProcessId(hwnd, &mut win_pid);
        if win_pid == state.pid && IsWindowVisible(hwnd) != 0 {
            state.found = hwnd;
            return 0; // stop enumeration
        }
        1
    }

    unsafe {
        let mut state = SearchState {
            pid: GetCurrentProcessId(),
            found: std::ptr::null_mut(),
        };
        EnumWindows(enum_cb, (&mut state as *mut SearchState) as isize);
        if state.found.is_null() {
            None
        } else {
            Some(state.found)
        }
    }
}

#[cfg(target_os = "windows")]
impl OsMediaControls {
    pub fn new(dbus_name: &str, display_name: &str) -> Result<Self, String> {
        let hwnd_addr = find_process_hwnd()
            .ok_or_else(|| "Windows SMTC requires a visible top-level HWND".to_string())?
            as usize;
        let events = Arc::new(Mutex::new(VecDeque::new()));
        let q = Arc::clone(&events);
        let dbus_owned = dbus_name.to_owned();
        let display_owned = display_name.to_owned();
        let (tx, rx) = std::sync::mpsc::channel::<SmtcCmd>();
        let (init_tx, init_rx) = std::sync::mpsc::sync_channel::<Result<(), String>>(1);

        std::thread::Builder::new()
            .name("saturn-smtc".into())
            .spawn(move || {
                let config = souvlaki::PlatformConfig {
                    dbus_name: &dbus_owned,
                    display_name: &display_owned,
                    hwnd: Some(hwnd_addr as *mut std::ffi::c_void),
                };
                let mut controls = match souvlaki::MediaControls::new(config) {
                    Ok(c) => c,
                    Err(e) => {
                        let _ = init_tx.send(Err(format!("souvlaki init failed: {e:?}")));
                        return;
                    }
                };
                if let Err(e) = controls.attach(move |event: souvlaki::MediaControlEvent| {
                    let mapped = match event {
                        souvlaki::MediaControlEvent::Play => Some(OsControlEvent {
                            code: OsControlCode::Play,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Pause => Some(OsControlEvent {
                            code: OsControlCode::Pause,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Toggle => Some(OsControlEvent {
                            code: OsControlCode::Toggle,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Stop => Some(OsControlEvent {
                            code: OsControlCode::Stop,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Next => Some(OsControlEvent {
                            code: OsControlCode::Next,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Previous => Some(OsControlEvent {
                            code: OsControlCode::Previous,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::SetPosition(pos) => Some(OsControlEvent {
                            code: OsControlCode::Seek,
                            value: pos.0.as_millis() as i64,
                        }),
                        souvlaki::MediaControlEvent::Raise => Some(OsControlEvent {
                            code: OsControlCode::RaiseWindow,
                            value: 0,
                        }),
                        souvlaki::MediaControlEvent::Quit => Some(OsControlEvent {
                            code: OsControlCode::Quit,
                            value: 0,
                        }),
                        _ => None,
                    };
                    if let Some(ev) = mapped {
                        if let Ok(mut guard) = q.lock() {
                            guard.push_back(ev);
                        }
                    }
                }) {
                    let _ = init_tx.send(Err(format!("souvlaki attach failed: {e:?}")));
                    return;
                }
                let _ = init_tx.send(Ok(()));

                // Drain & coalesce burst SMTC commands off the Flutter UI thread.
                while let Ok(first) = rx.recv() {
                    let mut latest_meta = None;
                    let mut latest_pb = None;
                    let mut shutdown = false;

                    let mut apply_cmd = |cmd: SmtcCmd| match cmd {
                        SmtcCmd::SetMetadata {
                            title,
                            artist,
                            album,
                            cover_url,
                            duration_ms,
                        } => {
                            latest_meta = Some((title, artist, album, cover_url, duration_ms));
                        }
                        SmtcCmd::SetPlayback {
                            playing,
                            position_ms,
                        } => {
                            latest_pb = Some((playing, position_ms));
                        }
                        SmtcCmd::Shutdown => {
                            shutdown = true;
                        }
                    };

                    apply_cmd(first);
                    while let Ok(next) = rx.try_recv() {
                        apply_cmd(next);
                    }
                    if shutdown {
                        break;
                    }
                    if let Some((title, artist, album, cover_url, duration_ms)) = latest_meta {
                        let _ = controls.set_metadata(souvlaki::MediaMetadata {
                            title: title.as_deref(),
                            artist: artist.as_deref(),
                            album: album.as_deref(),
                            cover_url: cover_url.as_deref(),
                            duration: if duration_ms > 0 {
                                Some(std::time::Duration::from_millis(duration_ms))
                            } else {
                                None
                            },
                        });
                    }
                    if let Some((playing, position_ms)) = latest_pb {
                        let progress = Some(souvlaki::MediaPosition(
                            std::time::Duration::from_millis(position_ms),
                        ));
                        let pb = if playing {
                            souvlaki::MediaPlayback::Playing { progress }
                        } else {
                            souvlaki::MediaPlayback::Paused { progress }
                        };
                        let _ = controls.set_playback(pb);
                    }
                }
            })
            .map_err(|e| format!("Failed to spawn Windows SMTC thread: {e}"))?;

        match init_rx.recv() {
            Ok(Ok(())) => Ok(Self { tx, events }),
            Ok(Err(e)) => Err(e),
            Err(_) => Err("Windows SMTC worker exited during init".into()),
        }
    }

    pub fn set_metadata(
        &mut self,
        title: Option<&str>,
        artist: Option<&str>,
        album: Option<&str>,
        cover_url: Option<&str>,
        duration_ms: u64,
    ) {
        let _ = self.tx.send(SmtcCmd::SetMetadata {
            title: title.map(str::to_owned),
            artist: artist.map(str::to_owned),
            album: album.map(str::to_owned),
            cover_url: cover_url.map(str::to_owned),
            duration_ms,
        });
    }

    pub fn set_playback(&mut self, playing: bool, position_ms: u64) {
        let _ = self.tx.send(SmtcCmd::SetPlayback {
            playing,
            position_ms,
        });
    }

    pub fn set_shuffle_repeat_volume(&mut self, _shuffle: bool, _repeat_mode: u32, _volume: f64) {}

    pub fn poll_event(&self) -> Option<OsControlEvent> {
        self.events.lock().ok()?.pop_front()
    }
}

#[cfg(target_os = "macos")]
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
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Pause => Some(OsControlEvent {
                        code: OsControlCode::Pause,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Toggle => Some(OsControlEvent {
                        code: OsControlCode::Toggle,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Stop => Some(OsControlEvent {
                        code: OsControlCode::Stop,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Next => Some(OsControlEvent {
                        code: OsControlCode::Next,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Previous => Some(OsControlEvent {
                        code: OsControlCode::Previous,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::SetPosition(pos) => Some(OsControlEvent {
                        code: OsControlCode::Seek,
                        value: pos.0.as_millis() as i64,
                    }),
                    souvlaki::MediaControlEvent::Raise => Some(OsControlEvent {
                        code: OsControlCode::RaiseWindow,
                        value: 0,
                    }),
                    souvlaki::MediaControlEvent::Quit => Some(OsControlEvent {
                        code: OsControlCode::Quit,
                        value: 0,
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

        Ok(Self {
            controls,
            events,
            last_playing: None,
            last_playback_update: None,
        })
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
        let now = std::time::Instant::now();
        if self.last_playing == Some(playing) {
            if let Some(prev) = self.last_playback_update {
                if now.duration_since(prev) < std::time::Duration::from_millis(150) {
                    return;
                }
            }
        }
        self.last_playing = Some(playing);
        self.last_playback_update = Some(now);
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

    pub fn set_shuffle_repeat_volume(&mut self, _shuffle: bool, _repeat_mode: u32, _volume: f64) {}

    pub fn poll_event(&self) -> Option<OsControlEvent> {
        self.events.lock().ok()?.pop_front()
    }
}

// ============================================================================
// Android / Other: No-op stub (handled by Android Media3 MediaSessionService)
// ============================================================================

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

    pub fn set_shuffle_repeat_volume(&mut self, _shuffle: bool, _repeat_mode: u32, _volume: f64) {}

    pub fn poll_event(&self) -> Option<OsControlEvent> {
        None
    }
}
