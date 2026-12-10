package s.s.saturn;

import android.content.Intent;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;
import androidx.webkit.ProxyConfig;
import androidx.webkit.ProxyController;
import androidx.webkit.WebViewFeature;

import java.util.HashMap;
import java.util.Map;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.plugin.common.MethodChannel;

public class MainActivity extends FlutterActivity {
    static {
        try {
            System.loadLibrary("saturn_audio_core");
        } catch (Throwable t) {
            android.util.Log.e("SaturnAudio", "Failed to preload libsaturn_audio_core.so", t);
        }
        try {
            System.loadLibrary("discord_partner_sdk");
        } catch (Throwable ignored) {
            // Optional: Discord Social SDK .aar not bundled
        }
    }

    private static native void nativeInitAndroidContext(android.content.Context context);

    private static final String CHANNEL = "s.s.saturn/native";
    private static final String FORM_FACTOR_CHANNEL = "s.s.saturn/form_factor";
    private static final String WEBVIEW_PROXY_CHANNEL = "s.s.saturn/webview_proxy";
    private static final String AUDIO_BRIDGE_CHANNEL = "s.s.saturn/audio_bridge";
    private static final String DISCORD_SOCIAL_CHANNEL = "s.s.saturn/discord_social";

    private String intentPreload;
    private SaturnDrmPlayer drmPlayer;
    private SaturnDiscordSocialBridge discordBridge;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());

    @Override
    public void onCreate(Bundle savedInstanceState) {
        SaturnMediaSessionService.setAppContext(getApplicationContext());
        try {
            Class<?> initCls = Class.forName("com.discord.socialsdk.DiscordSocialSdkInit");
            initCls.getMethod("setEngineActivity", android.app.Activity.class).invoke(null, this);
        } catch (Throwable ignored) {
            // Optional: Discord Social SDK .aar not bundled
        }
        try {
            nativeInitAndroidContext(getApplicationContext());
        } catch (Throwable t) {
            android.util.Log.e("SaturnAudio", "Failed to init Rust Android context", t);
        }
        Intent intent = getIntent();
        intentPreload = intent.getStringExtra("preload");
        super.onCreate(savedInstanceState);
    }

    @Override
    protected void onResume() {
        super.onResume();
        ensureMediaSessionServiceStarted();
    }

    private void ensureMediaSessionServiceStarted() {
        if (SaturnMediaSessionService.isRunning()) return;
        try {
            startService(new Intent(this, SaturnMediaSessionService.class));
        } catch (IllegalStateException e) {
            android.util.Log.w("SaturnAudio", "Deferred SaturnMediaSessionService start while in background: " + e.getMessage());
        }
    }

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        super.configureFlutterEngine(flutterEngine);

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), FORM_FACTOR_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (!call.method.equals("isPhone")) {
                        result.notImplemented();
                        return;
                    }
                    result.success(getResources().getConfiguration().smallestScreenWidthDp < 600);
                });

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), WEBVIEW_PROXY_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (!call.method.equals("configure")) {
                        result.notImplemented();
                        return;
                    }
                    String address = call.argument("address");
                    if (!WebViewFeature.isFeatureSupported(WebViewFeature.PROXY_OVERRIDE)) {
                        if (address == null || address.isEmpty()) {
                            result.success(null);
                        } else {
                            result.error("UNSUPPORTED", "Android WebView proxy override is unavailable", null);
                        }
                        return;
                    }
                    try {
                        if (address == null || address.isEmpty()) {
                            ProxyController.getInstance().clearProxyOverride(
                                    getMainExecutor(), () -> result.success(null));
                        } else {
                            ProxyConfig config = new ProxyConfig.Builder()
                                    .addProxyRule("http://" + address)
                                    .addBypassRule("localhost")
                                    .addBypassRule("127.0.0.1")
                                    .addBypassRule("::1")
                                    .build();
                            ProxyController.getInstance().setProxyOverride(
                                    config, getMainExecutor(), () -> result.success(null));
                        }
                    } catch (RuntimeException error) {
                        result.error("PROXY_ERROR", error.getMessage(), null);
                    }
                });

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (call.method.equals("getPreloadInfo")) {
                        result.success(intentPreload);
                        intentPreload = null;
                    } else {
                        result.notImplemented();
                    }
                });

        // Saturn unified Android Media3 + Widevine DRM + API 34 Bit-Perfect bridge
        MethodChannel audioBridge = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                AUDIO_BRIDGE_CHANNEL
        );
        drmPlayer = new SaturnDrmPlayer(this, new SaturnDrmPlayer.Listener() {
            @Override
            public void onState(int processingState, boolean playing, long positionMs, long bufferedMs, long durationMs, float speed, float volume) {
                mainHandler.post(() -> {
                    Map<String, Object> payload = new HashMap<>();
                    payload.put("processingState", processingState);
                    payload.put("playing", playing);
                    payload.put("positionMs", positionMs);
                    payload.put("bufferedMs", bufferedMs);
                    payload.put("durationMs", durationMs);
                    payload.put("speed", (double) speed);
                    payload.put("volume", (double) volume);
                    audioBridge.invokeMethod("onDrmState", payload);
                });
            }

            @Override
            public void onCompleted() {
                mainHandler.post(() -> audioBridge.invokeMethod("onDrmCompleted", null));
            }

            @Override
            public void onError(String message) {
                mainHandler.post(() -> audioBridge.invokeMethod("onDrmError", message));
            }
        });

        SaturnMediaSessionService.setControlCallback((action, seekMs) -> mainHandler.post(() -> {
            Map<String, Object> payload = new HashMap<>();
            payload.put("action", action);
            payload.put("seekMs", seekMs);
            audioBridge.invokeMethod("onMediaControl", payload);
        }));

        audioBridge.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "initialize": {
                    ensureMediaSessionServiceStarted();
                    boolean autoResume = getIntent() != null &&
                            getIntent().getBooleanExtra(SaturnMediaSessionService.EXTRA_AUTO_RESUME, false);
                    if (autoResume) {
                        getIntent().removeExtra(SaturnMediaSessionService.EXTRA_AUTO_RESUME);
                        mainHandler.postDelayed(() -> {
                            Map<String, Object> payload = new HashMap<>();
                            payload.put("action", "play");
                            payload.put("seekMs", 0L);
                            audioBridge.invokeMethod("onMediaControl", payload);
                        }, 400);
                    }
                    result.success(true);
                    break;
                }
                case "setIgnoreInterruptions": {
                    Boolean ignore = call.argument("ignore");
                    SaturnMediaSessionService.setIgnoreInterruptions(Boolean.TRUE.equals(ignore));
                    result.success(null);
                    break;
                }
                case "getSystemVolume": {
                    android.media.AudioManager am =
                            (android.media.AudioManager) getSystemService(android.content.Context.AUDIO_SERVICE);
                    if (am != null) {
                        int max = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC);
                        int cur = am.getStreamVolume(android.media.AudioManager.STREAM_MUSIC);
                        result.success(max > 0 ? ((double) cur / (double) max) : 1.0);
                    } else {
                        result.success(1.0);
                    }
                    break;
                }
                case "setSystemVolume": {
                    Number vol = call.argument("volume");
                    android.media.AudioManager am =
                            (android.media.AudioManager) getSystemService(android.content.Context.AUDIO_SERVICE);
                    if (am != null && vol != null) {
                        int max = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC);
                        int target = (int) Math.round(Math.max(0.0, Math.min(1.0, vol.doubleValue())) * max);
                        am.setStreamVolume(android.media.AudioManager.STREAM_MUSIC, target, 0);
                    }
                    result.success(null);
                    break;
                }
                case "updateMetadata": {
                    ensureMediaSessionServiceStarted();
                    String title = call.argument("title");
                    String artist = call.argument("artist");
                    String album = call.argument("album");
                    String artUrl = call.argument("artUrl");
                    Number dur = call.argument("durationMs");
                    SaturnMediaSessionService.updateMetadata(
                            title, artist, album, artUrl, dur != null ? dur.longValue() : 0L
                    );
                    result.success(null);
                    break;
                }
                case "updatePlaybackState": {
                    ensureMediaSessionServiceStarted();
                    Boolean playing = call.argument("playing");
                    Number pos = call.argument("positionMs");
                    SaturnMediaSessionService.updatePlaybackState(
                            Boolean.TRUE.equals(playing),
                            pos != null ? pos.longValue() : 0L
                    );
                    result.success(null);
                    break;
                }
                case "updateQueue": {
                    ensureMediaSessionServiceStarted();
                    @SuppressWarnings("unchecked")
                    java.util.List<Map<String, Object>> items = call.argument("items");
                    Number curIdx = call.argument("currentIndex");
                    Number baseOff = call.argument("baseOffset");
                    SaturnMediaSessionService.updateQueue(
                            items,
                            curIdx != null ? curIdx.intValue() : 0,
                            baseOff != null ? baseOff.intValue() : 0
                    );
                    result.success(null);
                    break;
                }
                case "setBitPerfectUsbDac": {
                    Boolean enabled = call.argument("enabled");
                    boolean ok = SaturnBitPerfectAudioSink.configureUsbDacBitPerfect(
                            this, Boolean.TRUE.equals(enabled)
                    );
                    result.success(ok);
                    break;
                }
                case "drmLoad": {
                    String uri = call.argument("uri");
                    String format = call.argument("format");
                    @SuppressWarnings("unchecked")
                    Map<String, String> headers = call.argument("headers");
                    String licenseUrl = call.argument("licenseUrl");
                    @SuppressWarnings("unchecked")
                    Map<String, String> licenseHeaders = call.argument("licenseHeaders");
                    Number initPos = call.argument("initialPositionMs");
                    Boolean autoPlay = call.argument("autoPlay");
                    drmPlayer.load(
                            uri,
                            format,
                            headers,
                            licenseUrl,
                            licenseHeaders,
                            initPos != null ? initPos.longValue() : 0L,
                            Boolean.TRUE.equals(autoPlay)
                    );
                    result.success(null);
                    break;
                }
                case "drmPlay":
                    drmPlayer.play();
                    result.success(null);
                    break;
                case "drmPause":
                    drmPlayer.pause();
                    result.success(null);
                    break;
                case "drmStop":
                    drmPlayer.stop();
                    result.success(null);
                    break;
                case "drmSeek": {
                    Number pos = call.argument("positionMs");
                    drmPlayer.seek(pos != null ? pos.longValue() : 0L);
                    result.success(null);
                    break;
                }
                case "drmSetVolume": {
                    Number vol = call.argument("volume");
                    drmPlayer.setVolume(vol != null ? vol.floatValue() : 1.0f);
                    result.success(null);
                    break;
                }
                case "drmSetSpeed": {
                    Number spd = call.argument("speed");
                    drmPlayer.setSpeed(spd != null ? spd.floatValue() : 1.0f);
                    result.success(null);
                    break;
                }
                case "dispose":
                    if (drmPlayer != null) drmPlayer.release();
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
                    break;
            }
        });

        // Android Discord Social SDK presence bridge (zero-OAuth)
        discordBridge = new SaturnDiscordSocialBridge(this);
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), DISCORD_SOCIAL_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    switch (call.method) {
                        case "initialize": {
                            String appId = call.argument("applicationId");
                            result.success(discordBridge.initialize(appId));
                            break;
                        }
                        case "setActivity": {
                            @SuppressWarnings("unchecked")
                            Map<String, Object> activity = (Map<String, Object>) call.arguments;
                            result.success(discordBridge.setActivity(activity));
                            break;
                        }
                        case "clearActivity":
                            discordBridge.clearActivity();
                            result.success(null);
                            break;
                        case "disconnect":
                            discordBridge.disconnect();
                            result.success(null);
                            break;
                        default:
                            result.notImplemented();
                            break;
                    }
                });
    }

    @Override
    protected void onDestroy() {
        SaturnMediaSessionService.setControlCallback(null);
        if (drmPlayer != null) {
            drmPlayer.release();
            drmPlayer = null;
        }
        if (discordBridge != null) {
            discordBridge.disconnect();
            discordBridge = null;
        }
        super.onDestroy();
    }
}
