/// Desktop audio initialization hook.
///
/// Saturn's native Rust `saturn_audio_core` engine handles desktop playback,
/// DSP, exclusive mode, and `souvlaki` OS media controls directly — no
/// `just_audio_media_kit` / `libmpv` bootstrap is required.
void configureDesktopAudioPlayer() {}
