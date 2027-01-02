package s.s.saturn;

import android.content.Context;
import android.content.Intent;
import android.content.pm.ActivityInfo;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.provider.Settings;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.core.content.ContextCompat;
import androidx.core.content.FileProvider;
import androidx.webkit.ProxyConfig;
import androidx.webkit.ProxyController;
import androidx.webkit.WebViewFeature;

import java.io.File;
import java.util.HashMap;
import java.util.Map;

import io.flutter.embedding.android.FlutterActivity;
import io.flutter.embedding.engine.FlutterEngine;
import io.flutter.embedding.engine.FlutterEngineCache;
import io.flutter.embedding.engine.dart.DartExecutor;
import io.flutter.plugin.common.MethodChannel;
import io.flutter.plugins.GeneratedPluginRegistrant;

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

    private static native void nativeInitAndroidContext(Context context);

    private static final String ENGINE_ID = "saturn_engine";
    private static final String CHANNEL = "s.s.saturn/native";
    private static final String FORM_FACTOR_CHANNEL = "s.s.saturn/form_factor";
    private static final String WEBVIEW_PROXY_CHANNEL = "s.s.saturn/webview_proxy";
    private static final String AUDIO_BRIDGE_CHANNEL = "s.s.saturn/audio_bridge";
    private static final String MIC_CAPTURE_CHANNEL = "s.s.saturn/mic_capture";
    private static final String VOLUME_KEYS_CHANNEL = "s.s.saturn/volume_keys";
    private static volatile MethodChannel sharedVolumeKeys;
    // When true, hardware volume keys are forwarded to Dart (Saturn Connect
    // host volume) instead of changing this phone's own volume.
    private static volatile boolean captureVolumeKeys = false;
    private static final String DISCORD_SOCIAL_CHANNEL = "s.s.saturn/discord_social";
    private static final String UPDATER_CHANNEL = "s.s.saturn/updater";

    private static final Handler mainHandler = new Handler(Looper.getMainLooper());
    private static volatile String pendingIntentPreload;
    private static volatile boolean pendingAutoResume = false;
    private static volatile MethodChannel sharedAudioBridge;
    private static volatile SaturnDrmPlayer sharedDrmPlayer;
    private static volatile SaturnDiscordSocialBridge sharedDiscordBridge;
    private static final SaturnMicRecorder sharedMicRecorder = new SaturnMicRecorder();

    private boolean flutterUiDisplayed = false;
    private boolean attachedToRunningCachedEngine = false;
    private final Runnable cachedEngineRedrawNudge = new Runnable() {
        @Override
        public void run() {
            nudgeCachedEngineRender();
        }
    };

    @Override
    public void onCreate(Bundle savedInstanceState) {
        // Lock phones (smallestScreenWidthDp < 600) to portrait natively so
        // orientation is enforced immediately even with a cached FlutterEngine,
        // while tablets and unfolded foldables rotate freely to landscape.
        boolean isPhone = getResources().getConfiguration().smallestScreenWidthDp < 600;
        int desiredOrientation = isPhone
                ? ActivityInfo.SCREEN_ORIENTATION_PORTRAIT
                : ActivityInfo.SCREEN_ORIENTATION_UNSPECIFIED;
        if (getRequestedOrientation() != desiredOrientation) {
            setRequestedOrientation(desiredOrientation);
        }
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
        handleIncomingIntent(getIntent());
        flutterUiDisplayed = false;
        FlutterEngine cached = FlutterEngineCache.getInstance().get(ENGINE_ID);
        attachedToRunningCachedEngine =
                cached != null && cached.getDartExecutor().isExecutingDart();
        super.onCreate(savedInstanceState);
    }

    @Override
    protected void onNewIntent(@NonNull Intent intent) {
        super.onNewIntent(intent);
        setIntent(intent);
        handleIncomingIntent(intent);
    }

    private void handleIncomingIntent(@Nullable Intent intent) {
        if (intent == null) return;
        String preload = intent.getStringExtra("preload");
        if (preload != null) {
            pendingIntentPreload = preload;
        }
        if (intent.getBooleanExtra(SaturnMediaSessionService.EXTRA_AUTO_RESUME, false)) {
            intent.removeExtra(SaturnMediaSessionService.EXTRA_AUTO_RESUME);
            MethodChannel bridge = sharedAudioBridge;
            if (bridge != null && FlutterEngineCache.getInstance().contains(ENGINE_ID)) {
                mainHandler.post(() -> {
                    Map<String, Object> payload = new HashMap<>();
                    payload.put("action", "play");
                    payload.put("seekMs", 0L);
                    bridge.invokeMethod("onMediaControl", payload);
                });
            } else {
                pendingAutoResume = true;
            }
        }
    }

    @Override
    public boolean onKeyDown(int keyCode, android.view.KeyEvent event) {
        MethodChannel ch = sharedVolumeKeys;
        if (captureVolumeKeys && ch != null
                && (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP
                || keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN)) {
            Map<String, Object> payload = new HashMap<>();
            payload.put("direction", keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP ? "up" : "down");
            ch.invokeMethod("onVolumeKey", payload);
            return true;
        }
        return super.onKeyDown(keyCode, event);
    }

    @Override
    public boolean onKeyUp(int keyCode, android.view.KeyEvent event) {
        if (captureVolumeKeys
                && (keyCode == android.view.KeyEvent.KEYCODE_VOLUME_UP
                || keyCode == android.view.KeyEvent.KEYCODE_VOLUME_DOWN)) {
            return true;
        }
        return super.onKeyUp(keyCode, event);
    }

    @Override
    protected void onResume() {
        super.onResume();
        ensureMediaSessionServiceStarted(getApplicationContext());
        if (attachedToRunningCachedEngine && !flutterUiDisplayed) {
            scheduleCachedEngineRedrawNudges();
        } else {
            FlutterEngine engine = getFlutterEngine();
            if (engine != null && engine.getDartExecutor().isExecutingDart()) {
                engine.getLifecycleChannel().appIsResumed();
            }
        }
    }

    @Override
    public void onWindowFocusChanged(boolean hasFocus) {
        super.onWindowFocusChanged(hasFocus);
        if (hasFocus && !flutterUiDisplayed) {
            FlutterEngine engine = getFlutterEngine();
            if (engine != null && engine.getDartExecutor().isExecutingDart()) {
                nudgeCachedEngineRender();
            }
        }
    }

    @Override
    public void onFlutterUiDisplayed() {
        super.onFlutterUiDisplayed();
        flutterUiDisplayed = true;
        mainHandler.removeCallbacks(cachedEngineRedrawNudge);
    }

    @Override
    protected void onPause() {
        mainHandler.removeCallbacks(cachedEngineRedrawNudge);
        super.onPause();
    }

    @Override
    protected void onDestroy() {
        mainHandler.removeCallbacks(cachedEngineRedrawNudge);
        flutterUiDisplayed = false;
        super.onDestroy();
    }

    private void scheduleCachedEngineRedrawNudges() {
        mainHandler.removeCallbacks(cachedEngineRedrawNudge);
        nudgeCachedEngineRender();
        mainHandler.postDelayed(cachedEngineRedrawNudge, 120);
        mainHandler.postDelayed(cachedEngineRedrawNudge, 400);
        mainHandler.postDelayed(cachedEngineRedrawNudge, 900);
    }

    private void nudgeCachedEngineRender() {
        if (flutterUiDisplayed || isFinishing() || isDestroyed()) {
            return;
        }
        FlutterEngine engine = getFlutterEngine();
        if (engine == null || !engine.getDartExecutor().isExecutingDart()) {
            return;
        }
        // Toggle inactive -> resumed so WidgetsBinding never treats the wake
        // as a no-op after a headless Media Resumption / Android Auto boot,
        // then ask Dart to re-read view metrics and force a fresh frame onto
        // the newly attached FlutterSurfaceView.
        engine.getLifecycleChannel().appIsInactive();
        engine.getLifecycleChannel().appIsResumed();
        MethodChannel bridge = sharedAudioBridge;
        if (bridge != null) {
            bridge.invokeMethod("onForceRedraw", null);
        }
    }

    private static void ensureMediaSessionServiceStarted(Context appContext) {
        if (SaturnMediaSessionService.isRunning()) return;
        try {
            appContext.startService(new Intent(appContext, SaturnMediaSessionService.class));
        } catch (IllegalStateException e) {
            android.util.Log.w("SaturnAudio", "Deferred SaturnMediaSessionService start while in background: " + e.getMessage());
        }
    }

    /**
     * Keep a single process-wide FlutterEngine in FlutterEngineCache so swiping
     * Saturn from Android recents destroys only the UI Activity while keeping
     * Dart's AudioPlayerHandler, queue advancement, audio focus interruptions,
     * WearOS/Bluetooth controls, and Media3 notification state 100% alive.
     *
     * Also callable directly from {@link SaturnMediaSessionService} during
     * Android Media Resumption or detached notification Play taps so Flutter
     * boots headlessly in-process without violating Android 10+ Background
     * Activity Launch restrictions.
     */
    @Nullable
    public static FlutterEngine ensureBackgroundFlutterEngine(
            @NonNull Context context,
            boolean autoResume
    ) {
        if (Looper.myLooper() != Looper.getMainLooper()) {
            // FlutterEngine must only be created on the Android main thread.
            // Media3/Binder callbacks (Android Auto / Media Resumption) can run
            // on worker threads, so hop onto mainHandler safely.
            Context appCtx = context.getApplicationContext();
            mainHandler.post(() -> ensureBackgroundFlutterEngine(appCtx, autoResume));
            return FlutterEngineCache.getInstance().get(ENGINE_ID);
        }
        return getOrCreateCachedEngine(context, /* startDartImmediately */ true, autoResume);
    }

    @NonNull
    private static FlutterEngine getOrCreateCachedEngine(
            @NonNull Context context,
            boolean startDartImmediately,
            boolean autoResume
    ) {
        Context appContext = context.getApplicationContext();
        SaturnMediaSessionService.setAppContext(appContext);
        try {
            nativeInitAndroidContext(appContext);
        } catch (Throwable t) {
            android.util.Log.e("SaturnAudio", "Failed to init Rust Android context", t);
        }

        FlutterEngineCache cache = FlutterEngineCache.getInstance();
        FlutterEngine engine = cache.get(ENGINE_ID);
        if (engine == null) {
            if (autoResume) {
                pendingAutoResume = true;
            }
            engine = new FlutterEngine(appContext);
            GeneratedPluginRegistrant.registerWith(engine);
            registerSaturnChannels(appContext, engine);
            if (startDartImmediately) {
                engine.getDartExecutor().executeDartEntrypoint(
                        DartExecutor.DartEntrypoint.createDefault()
                );
            }
            cache.put(ENGINE_ID, engine);
        } else {
            if (startDartImmediately && !engine.getDartExecutor().isExecutingDart()) {
                engine.getDartExecutor().executeDartEntrypoint(
                        DartExecutor.DartEntrypoint.createDefault()
                );
            }
            if (autoResume) {
                MethodChannel bridge = sharedAudioBridge;
                if (bridge != null) {
                    mainHandler.post(() -> {
                        Map<String, Object> payload = new HashMap<>();
                        payload.put("action", "play");
                        payload.put("seekMs", 0L);
                        bridge.invokeMethod("onMediaControl", payload);
                    });
                } else {
                    pendingAutoResume = true;
                }
            }
        }
        return engine;
    }

    @Nullable
    @Override
    public FlutterEngine provideFlutterEngine(@NonNull Context context) {
        // When launching MainActivity normally, let FlutterActivity attach the
        // Activity & FlutterSurfaceView BEFORE executing the Dart entrypoint so
        // the first frame never races Vulkan/Impeller surface creation.
        return getOrCreateCachedEngine(context, /* startDartImmediately */ false, false);
    }

    @Override
    public boolean shouldDestroyEngineWithHost() {
        return false;
    }

    @Override
    public void configureFlutterEngine(@NonNull FlutterEngine flutterEngine) {
        // Plugins and Saturn MethodChannels are registered once on the cached
        // FlutterEngine in provideFlutterEngine() using applicationContext.
    }

    private static void registerSaturnChannels(Context appContext, FlutterEngine flutterEngine) {
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), FORM_FACTOR_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (!call.method.equals("isPhone")) {
                        result.notImplemented();
                        return;
                    }
                    result.success(appContext.getResources().getConfiguration().smallestScreenWidthDp < 600);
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
                                    ContextCompat.getMainExecutor(appContext), () -> result.success(null));
                        } else {
                            ProxyConfig config = new ProxyConfig.Builder()
                                    .addProxyRule("http://" + address)
                                    .addBypassRule("localhost")
                                    .addBypassRule("127.0.0.1")
                                    .addBypassRule("::1")
                                    .build();
                            ProxyController.getInstance().setProxyOverride(
                                    config, ContextCompat.getMainExecutor(appContext), () -> result.success(null));
                        }
                    } catch (RuntimeException error) {
                        result.error("PROXY_ERROR", error.getMessage(), null);
                    }
                });

        MethodChannel volumeKeys = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                VOLUME_KEYS_CHANNEL
        );
        sharedVolumeKeys = volumeKeys;
        volumeKeys.setMethodCallHandler((call, result) -> {
            if (call.method.equals("setCapture")) {
                Boolean on = call.argument("enabled");
                captureVolumeKeys = on != null && on;
                result.success(null);
            } else {
                result.notImplemented();
            }
        });

        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (call.method.equals("getPreloadInfo")) {
                        result.success(pendingIntentPreload);
                        pendingIntentPreload = null;
                    } else {
                        result.notImplemented();
                    }
                });

        // Saturn unified Android Media3 + Widevine DRM + API 34 Bit-Perfect bridge
        MethodChannel micChannel = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                MIC_CAPTURE_CHANNEL
        );
        micChannel.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "start": {
                    try {
                        sharedMicRecorder.start();
                        result.success(true);
                    } catch (Throwable t) {
                        result.error("MIC_START_ERROR", t.getMessage(), null);
                    }
                    break;
                }
                case "snapshot": {
                    result.success(sharedMicRecorder.snapshot());
                    break;
                }
                case "getAmplitude": {
                    result.success(sharedMicRecorder.getAmplitude());
                    break;
                }
                case "stop": {
                    result.success(sharedMicRecorder.stop());
                    break;
                }
                default:
                    result.notImplemented();
                    break;
            }
        });

        MethodChannel audioBridge = new MethodChannel(
                flutterEngine.getDartExecutor().getBinaryMessenger(),
                AUDIO_BRIDGE_CHANNEL
        );
        sharedAudioBridge = audioBridge;

        SaturnDrmPlayer drmPlayer = new SaturnDrmPlayer(appContext, new SaturnDrmPlayer.Listener() {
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
        sharedDrmPlayer = drmPlayer;

        SaturnMediaSessionService.setControlCallback((action, seekMs) -> mainHandler.post(() -> {
            Map<String, Object> payload = new HashMap<>();
            payload.put("action", action);
            payload.put("seekMs", seekMs);
            audioBridge.invokeMethod("onMediaControl", payload);
        }));

        audioBridge.setMethodCallHandler((call, result) -> {
            switch (call.method) {
                case "initialize": {
                    ensureMediaSessionServiceStarted(appContext);
                    if (pendingAutoResume) {
                        pendingAutoResume = false;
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
                case "setPauseOnTaskRemoved": {
                    Boolean enabled = call.argument("enabled");
                    appContext.getSharedPreferences("saturn_playback_behavior", Context.MODE_PRIVATE)
                            .edit()
                            .putBoolean("pauseOnTaskRemoved", Boolean.TRUE.equals(enabled))
                            .apply();
                    result.success(null);
                    break;
                }
                case "getSystemVolume": {
                    android.media.AudioManager am =
                            (android.media.AudioManager) appContext.getSystemService(Context.AUDIO_SERVICE);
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
                    try {
                        android.media.AudioManager am =
                                (android.media.AudioManager) appContext.getSystemService(Context.AUDIO_SERVICE);
                        if (am != null && vol != null) {
                            int max = am.getStreamMaxVolume(android.media.AudioManager.STREAM_MUSIC);
                            int target = (int) Math.round(Math.max(0.0, Math.min(1.0, vol.doubleValue())) * max);
                            am.setStreamVolume(android.media.AudioManager.STREAM_MUSIC, target, 0);
                        }
                    } catch (Throwable t) {
                        android.util.Log.w("SaturnAudio", "setSystemVolume failed: " + t.getMessage());
                    }
                    result.success(null);
                    break;
                }
                case "updateMetadata": {
                    ensureMediaSessionServiceStarted(appContext);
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
                    ensureMediaSessionServiceStarted(appContext);
                    Boolean playing = call.argument("playing");
                    Number pos = call.argument("positionMs");
                    Boolean isRemote = call.argument("isRemote");
                    Boolean buffering = call.argument("buffering");
                    SaturnMediaSessionService.updatePlaybackState(
                            Boolean.TRUE.equals(playing),
                            pos != null ? pos.longValue() : 0L,
                            Boolean.TRUE.equals(isRemote),
                            Boolean.TRUE.equals(buffering)
                    );
                    result.success(null);
                    break;
                }
                case "updateQueue": {
                    ensureMediaSessionServiceStarted(appContext);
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
                case "setBrowseReady": {
                    SaturnMediaSessionService.setBrowseCallback(new SaturnMediaSessionService.BrowseCallback() {
                        @Override
                        public void onGetChildren(
                                @NonNull String parentId,
                                @NonNull SaturnMediaSessionService.ChildrenResultCallback callback
                        ) {
                            mainHandler.post(() -> {
                                Map<String, Object> args = new HashMap<>();
                                args.put("parentMediaId", parentId);
                                audioBridge.invokeMethod("getChildren", args, new MethodChannel.Result() {
                                    @Override
                                    @SuppressWarnings("unchecked")
                                    public void success(@Nullable Object res) {
                                        if (res instanceof java.util.List) {
                                            callback.onResult((java.util.List<Map<String, Object>>) res);
                                        } else {
                                            callback.onResult(null);
                                        }
                                    }

                                    @Override
                                    public void error(@NonNull String code, @Nullable String msg, @Nullable Object details) {
                                        android.util.Log.w("SaturnAudio", "getChildren(" + parentId + ") failed: " + code + " " + msg);
                                        callback.onResult(null);
                                    }

                                    @Override
                                    public void notImplemented() {
                                        callback.onResult(null);
                                    }
                                });
                            });
                        }

                        @Override
                        public void onPlayFromMediaId(@NonNull String mediaId) {
                            mainHandler.post(() -> {
                                Map<String, Object> args = new HashMap<>();
                                args.put("mediaId", mediaId);
                                audioBridge.invokeMethod("playFromMediaId", args);
                            });
                        }

                        @Override
                        public void onSearch(
                                @NonNull String query,
                                @NonNull SaturnMediaSessionService.ChildrenResultCallback callback
                        ) {
                            mainHandler.post(() -> {
                                Map<String, Object> args = new HashMap<>();
                                args.put("query", query);
                                audioBridge.invokeMethod("searchMedia", args, new MethodChannel.Result() {
                                    @Override
                                    @SuppressWarnings("unchecked")
                                    public void success(@Nullable Object res) {
                                        if (res instanceof java.util.List) {
                                            callback.onResult((java.util.List<Map<String, Object>>) res);
                                        } else {
                                            callback.onResult(null);
                                        }
                                    }

                                    @Override
                                    public void error(@NonNull String code, @Nullable String msg, @Nullable Object details) {
                                        android.util.Log.w("SaturnAudio", "searchMedia(" + query + ") failed: " + code + " " + msg);
                                        callback.onResult(null);
                                    }

                                    @Override
                                    public void notImplemented() {
                                        callback.onResult(null);
                                    }
                                });
                            });
                        }
                    });
                    result.success(null);
                    break;
                }
                case "notifyChildrenChanged": {
                    String parentId = call.argument("parentMediaId");
                    SaturnMediaSessionService.notifyChildrenChanged(parentId);
                    result.success(null);
                    break;
                }
                case "updateQueueIndex": {
                    ensureMediaSessionServiceStarted(appContext);
                    Number curIdx = call.argument("currentIndex");
                    SaturnMediaSessionService.updateQueueIndex(
                            curIdx != null ? curIdx.intValue() : 0
                    );
                    result.success(null);
                    break;
                }
                case "setBitPerfectUsbDac": {
                    Boolean enabled = call.argument("enabled");
                    boolean ok = SaturnBitPerfectAudioSink.configureUsbDacBitPerfect(
                            appContext, Boolean.TRUE.equals(enabled)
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
                    if (sharedDrmPlayer != null) sharedDrmPlayer.release();
                    result.success(null);
                    break;
                default:
                    result.notImplemented();
                    break;
            }
        });

        // Android Discord Social SDK presence bridge (zero-OAuth)
        SaturnDiscordSocialBridge discordBridge = new SaturnDiscordSocialBridge(appContext);
        sharedDiscordBridge = discordBridge;
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), DISCORD_SOCIAL_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    switch (call.method) {
                        case "hasSdkContext":
                            result.success(discordBridge.hasSdkContext());
                            break;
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

        // In-app APK installer for Android updates
        new MethodChannel(flutterEngine.getDartExecutor().getBinaryMessenger(), UPDATER_CHANNEL)
                .setMethodCallHandler((call, result) -> {
                    if (!"installApk".equals(call.method)) {
                        result.notImplemented();
                        return;
                    }
                    String apkPath = call.argument("path");
                    if (apkPath == null || apkPath.isEmpty()) {
                        result.error("INVALID_ARGS", "Missing APK path", null);
                        return;
                    }
                    File apkFile = new File(apkPath);
                    if (!apkFile.exists()) {
                        result.error("NOT_FOUND", "APK file not found: " + apkPath, null);
                        return;
                    }
                    try {
                        if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O
                                && !appContext.getPackageManager().canRequestPackageInstalls()) {
                            Intent settingsIntent = new Intent(
                                    Settings.ACTION_MANAGE_UNKNOWN_APP_SOURCES,
                                    Uri.parse("package:" + appContext.getPackageName())
                            );
                            settingsIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK);
                            appContext.startActivity(settingsIntent);
                            result.success("permission_required");
                            return;
                        }
                        Uri apkUri = FileProvider.getUriForFile(
                                appContext,
                                appContext.getPackageName() + ".updater.fileprovider",
                                apkFile
                        );
                        Intent installIntent = new Intent(Intent.ACTION_VIEW);
                        installIntent.setDataAndType(apkUri, "application/vnd.android.package-archive");
                        installIntent.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK | Intent.FLAG_GRANT_READ_URI_PERMISSION);
                        appContext.startActivity(installIntent);
                        result.success("started");
                    } catch (Throwable t) {
                        android.util.Log.e("SaturnUpdater", "Failed to launch APK installer", t);
                        result.error("INSTALL_FAILED", t.getMessage(), null);
                    }
                });
    }
}
