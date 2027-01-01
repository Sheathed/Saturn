package s.s.saturn;

import android.app.PendingIntent;
import android.content.BroadcastReceiver;
import android.content.Context;
import android.content.Intent;
import android.content.IntentFilter;
import android.graphics.Bitmap;
import android.graphics.BitmapFactory;
import android.media.AudioAttributes;
import android.media.AudioFocusRequest;
import android.media.AudioManager;
import android.media.audiofx.AudioEffect;
import android.net.Uri;
import android.os.Build;
import android.os.Bundle;
import android.os.Handler;
import android.os.Looper;
import android.os.PowerManager;
import android.os.SystemClock;
import android.util.LruCache;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.annotation.OptIn;
import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MediaMetadata;
import androidx.media3.common.Player;
import androidx.media3.common.SimpleBasePlayer;
import androidx.media3.common.util.UnstableApi;
import androidx.media3.session.DefaultMediaNotificationProvider;
import androidx.media3.session.LibraryResult;
import androidx.media3.session.MediaLibraryService;
import androidx.media3.session.MediaSession;

import com.google.common.collect.ImmutableList;
import com.google.common.util.concurrent.Futures;
import com.google.common.util.concurrent.ListenableFuture;
import com.google.common.util.concurrent.SettableFuture;

import java.io.ByteArrayOutputStream;
import java.io.File;
import java.io.FileInputStream;
import java.io.FileOutputStream;
import java.io.InputStream;
import java.net.HttpURLConnection;
import java.net.URL;
import java.util.ArrayList;
import java.util.Collections;
import java.util.List;
import java.util.Map;
import java.util.concurrent.ConcurrentHashMap;
import java.util.concurrent.ExecutorService;
import java.util.concurrent.Executors;

/**
 * AndroidX Media3 MediaSessionService for Saturn.
 *
 * Owns the foreground playback notification (with Saturn's custom icon and cached
 * embedded artwork bytes for WearOS/lockscreen), full browsable queue, Bluetooth /
 * WearOS / Android Auto media controls, WakeLock hygiene, and AudioEffect control
 * session broadcasts for external equalizers (Poweramp EQ, Wavelet, JamesDSP).
 */
@OptIn(markerClass = UnstableApi.class)
public class SaturnMediaSessionService extends MediaLibraryService {
    public static final String EXTRA_AUTO_RESUME = "saturn_auto_resume";
    private static final String RECENT_ROOT_ID = "saturn_recent_root";
    private static final String BROWSE_ROOT_ID = "root";
    private static final String CONTENT_STYLE_SUPPORTED =
            "android.media.browse.CONTENT_STYLE_SUPPORTED";
    private static final String CONTENT_STYLE_BROWSABLE_HINT =
            "android.media.browse.CONTENT_STYLE_BROWSABLE_HINT";
    private static final String CONTENT_STYLE_PLAYABLE_HINT =
            "android.media.browse.CONTENT_STYLE_PLAYABLE_HINT";
    private static final int CONTENT_STYLE_LIST_ITEM_HINT_VALUE = 1;
    private static final long BROWSE_COLD_START_TIMEOUT_MS = 12_000L;

    private static volatile SaturnMediaSessionService instance;
    private static volatile Context appContext;
    private static volatile int activeAudioSessionId = 0;
    private static volatile boolean ignoreInterruptions = false;

    private MediaLibrarySession mediaSession;
    private SaturnProxyPlayer proxyPlayer;
    private PowerManager.WakeLock wakeLock;
    private AudioManager audioManager;
    private AudioFocusRequest audioFocusRequest;
    private static final long PAUSE_FOREGROUND_GRACE_MS = 600_000L;

    private boolean hasAudioFocus = false;
    private boolean resumeOnFocusGain = false;
    private boolean awaitingTransientPause = false;
    private boolean isDucked = false;
    private boolean noisyReceiverRegistered = false;
    private boolean pausedForegroundGraceActive = false;

    private final Runnable pauseForegroundDetachRunnable = new Runnable() {
        @Override
        public void run() {
            pausedForegroundGraceActive = false;
            if (proxyPlayer != null && !proxyPlayer.playing) {
                try {
                    stopForeground(STOP_FOREGROUND_DETACH);
                } catch (Throwable ignored) {
                }
                safeUpdateNotification(false);
            }
        }
    };

    private void cancelPauseForegroundGrace() {
        mainHandler.removeCallbacks(pauseForegroundDetachRunnable);
        pausedForegroundGraceActive = false;
    }

    @Override
    public void onUpdateNotification(@NonNull MediaSession session, boolean startInForegroundRequired) {
        // Media3's internal Player.Listener invokes onUpdateNotification(session, false)
        // immediately on pause (EVENT_PLAY_WHEN_READY_CHANGED), which would drop the
        // foreground service immediately and let Android's Cached App Freezer freeze
        // the process before Saturn Connect can send a remote resume. Keep foreground
        // active throughout pausedForegroundGraceActive.
        boolean keepForeground = startInForegroundRequired || pausedForegroundGraceActive;
        try {
            super.onUpdateNotification(session, keepForeground);
        } catch (Throwable t) {
            android.util.Log.w("SaturnAudio", "onUpdateNotification(" + keepForeground + ") failed: " + t.getMessage());
            if (keepForeground) {
                try {
                    super.onUpdateNotification(session, false);
                } catch (Throwable ignored) {
                }
            }
        }
    }

    private void safeUpdateNotification(boolean startInForegroundRequired) {
        if (mediaSession == null) return;
        onUpdateNotification(mediaSession, startInForegroundRequired);
    }

    private final BroadcastReceiver becomingNoisyReceiver = new BroadcastReceiver() {
        @Override
        public void onReceive(Context context, Intent intent) {
            if (AudioManager.ACTION_AUDIO_BECOMING_NOISY.equals(intent.getAction())) {
                if (!ignoreInterruptions && !pendingRemote && proxyPlayer != null && proxyPlayer.playing) {
                    resumeOnFocusGain = false;
                    dispatchControl("pause", 0);
                }
            }
        }
    };

    private final AudioManager.OnAudioFocusChangeListener audioFocusChangeListener =
            new AudioManager.OnAudioFocusChangeListener() {
                @Override
                public void onAudioFocusChange(int focusChange) {
                    if (ignoreInterruptions || pendingRemote) {
                        return;
                    }
                    switch (focusChange) {
                        case AudioManager.AUDIOFOCUS_LOSS:
                            hasAudioFocus = false;
                            resumeOnFocusGain = false;
                            awaitingTransientPause = false;
                            if (isDucked) {
                                isDucked = false;
                                dispatchControl("unduck", 100);
                            }
                            if (proxyPlayer != null && proxyPlayer.playing) {
                                dispatchControl("pause", 0);
                            }
                            break;
                        case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT:
                            hasAudioFocus = false;
                            if (proxyPlayer != null && proxyPlayer.playing) {
                                resumeOnFocusGain = true;
                                awaitingTransientPause = true;
                                dispatchControl("pause", 0);
                            }
                            break;
                        case AudioManager.AUDIOFOCUS_LOSS_TRANSIENT_CAN_DUCK:
                            if (proxyPlayer != null && proxyPlayer.playing) {
                                isDucked = true;
                                dispatchControl("duck", 25);
                            }
                            break;
                        case AudioManager.AUDIOFOCUS_GAIN:
                            hasAudioFocus = true;
                            if (isDucked) {
                                isDucked = false;
                                dispatchControl("unduck", 100);
                            }
                            if (resumeOnFocusGain) {
                                resumeOnFocusGain = false;
                                dispatchControl("play", 0);
                            }
                            break;
                        default:
                            break;
                    }
                }
            };

    public static void setIgnoreInterruptions(boolean ignore) {
        ignoreInterruptions = ignore;
        SaturnMediaSessionService svc = instance;
        if (svc != null) {
            if (ignore) {
                svc.resumeOnFocusGain = false;
                if (svc.isDucked) {
                    svc.isDucked = false;
                    dispatchControl("unduck", 100);
                }
                svc.abandonAudioFocus();
            } else if (svc.proxyPlayer != null && svc.proxyPlayer.playing) {
                svc.requestAudioFocus();
            }
        }
    }

    private void requestAudioFocus() {
        if (ignoreInterruptions || pendingRemote || audioManager == null || hasAudioFocus) return;
        try {
            if (audioFocusRequest == null) {
                AudioAttributes attrs = new AudioAttributes.Builder()
                        .setUsage(AudioAttributes.USAGE_MEDIA)
                        .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                        .build();
                audioFocusRequest = new AudioFocusRequest.Builder(AudioManager.AUDIOFOCUS_GAIN)
                        .setAudioAttributes(attrs)
                        .setWillPauseWhenDucked(false)
                        .setOnAudioFocusChangeListener(audioFocusChangeListener, mainHandler)
                        .build();
            }
            int res = audioManager.requestAudioFocus(audioFocusRequest);
            hasAudioFocus = (res == AudioManager.AUDIOFOCUS_REQUEST_GRANTED);
        } catch (Throwable t) {
            android.util.Log.w("SaturnAudio", "requestAudioFocus failed: " + t.getMessage());
        }
    }

    private void abandonAudioFocus() {
        if (audioManager == null || !hasAudioFocus) return;
        try {
            if (audioFocusRequest != null) {
                audioManager.abandonAudioFocusRequest(audioFocusRequest);
            }
        } catch (Throwable ignored) {
        }
        hasAudioFocus = false;
    }

    private static final ExecutorService artExecutor = Executors.newSingleThreadExecutor();
    private static final Handler mainHandler = new Handler(Looper.getMainLooper());
    private static final LruCache<String, byte[]> artCache = new LruCache<>(32);

    public interface ControlCallback {
        void onControl(String action, long value);
    }

    public interface ChildrenResultCallback {
        void onResult(@Nullable List<Map<String, Object>> items);
    }

    public interface BrowseCallback {
        void onGetChildren(@NonNull String parentId, @NonNull ChildrenResultCallback callback);
        void onPlayFromMediaId(@NonNull String mediaId);
        void onSearch(@NonNull String query, @NonNull ChildrenResultCallback callback);
    }

    private static volatile ControlCallback controlCallback;
    private static volatile BrowseCallback browseCallback;
    private static final List<Runnable> pendingBrowseTasks = new ArrayList<>();
    private static final ConcurrentHashMap<String, ImmutableList<MediaItem>> searchResultsCache =
            new ConcurrentHashMap<>();
    private static final java.util.Set<String> subscribedParentIds =
            Collections.newSetFromMap(new ConcurrentHashMap<>());

    public static void setControlCallback(@Nullable ControlCallback cb) {
        controlCallback = cb;
    }

    public static void setBrowseCallback(@Nullable BrowseCallback cb) {
        List<Runnable> toRun = null;
        synchronized (pendingBrowseTasks) {
            browseCallback = cb;
            if (cb != null && !pendingBrowseTasks.isEmpty()) {
                toRun = new ArrayList<>(pendingBrowseTasks);
                pendingBrowseTasks.clear();
            }
        }
        if (toRun != null) {
            for (Runnable task : toRun) {
                mainHandler.post(task);
            }
        }
    }

    public static void notifyChildrenChanged(@Nullable String parentId) {
        SaturnMediaSessionService svc = instance;
        if (svc == null || svc.mediaSession == null) return;
        final String target = (parentId == null || parentId.isEmpty()) ? BROWSE_ROOT_ID : parentId;
        mainHandler.post(() -> {
            SaturnMediaSessionService s = instance;
            if (s != null && s.mediaSession != null) {
                try {
                    s.mediaSession.notifyChildrenChanged(target, Integer.MAX_VALUE, null);
                    if (BROWSE_ROOT_ID.equals(target)) {
                        for (String subId : subscribedParentIds) {
                            if (!target.equals(subId)) {
                                s.mediaSession.notifyChildrenChanged(subId, Integer.MAX_VALUE, null);
                            }
                        }
                    }
                } catch (Throwable t) {
                    android.util.Log.w("SaturnAudio", "notifyChildrenChanged failed: " + t.getMessage());
                }
            }
        });
    }

    private static void runWhenBrowseReady(@NonNull Runnable task, @Nullable Runnable onTimeout) {
        BrowseCallback cb = browseCallback;
        if (cb != null) {
            task.run();
            return;
        }
        final boolean[] completed = new boolean[] { false };
        final Runnable wrapped = () -> {
            synchronized (completed) {
                if (completed[0]) return;
                completed[0] = true;
            }
            task.run();
        };
        synchronized (pendingBrowseTasks) {
            if (browseCallback != null) {
                wrapped.run();
                return;
            }
            pendingBrowseTasks.add(wrapped);
        }
        Context ctx = appContext != null ? appContext : instance;
        if (ctx != null) {
            try {
                MainActivity.ensureBackgroundFlutterEngine(ctx, false);
            } catch (Throwable err) {
                android.util.Log.w("SaturnAudio", "Android Auto cold engine boot failed: " + err.getMessage());
            }
        }
        if (onTimeout != null) {
            mainHandler.postDelayed(() -> {
                synchronized (completed) {
                    if (completed[0]) return;
                    completed[0] = true;
                }
                synchronized (pendingBrowseTasks) {
                    pendingBrowseTasks.remove(wrapped);
                }
                onTimeout.run();
            }, BROWSE_COLD_START_TIMEOUT_MS);
        }
    }

    private static ImmutableList<MediaItem> convertBrowseItems(
            @Nullable List<Map<String, Object>> rawItems
    ) {
        if (rawItems == null || rawItems.isEmpty()) {
            return ImmutableList.of();
        }
        ImmutableList.Builder<MediaItem> builder = ImmutableList.builder();
        for (Map<String, Object> m : rawItems) {
            if (m == null) continue;
            Object idObj = m.get("id");
            if (idObj == null) continue;
            String id = String.valueOf(idObj);
            if (id.isEmpty()) continue;

            String title = m.get("displayTitle") != null
                    ? String.valueOf(m.get("displayTitle"))
                    : (m.get("title") != null ? String.valueOf(m.get("title")) : "");
            String subtitle = m.get("displaySubtitle") != null
                    ? String.valueOf(m.get("displaySubtitle"))
                    : null;
            String artist = m.get("artist") != null ? String.valueOf(m.get("artist")) : null;
            String album = m.get("album") != null ? String.valueOf(m.get("album")) : null;
            String artUri = m.get("artUri") != null ? String.valueOf(m.get("artUri")) : null;
            boolean playable = !Boolean.FALSE.equals(m.get("playable"));
            boolean browsable = !playable;

            MediaMetadata.Builder md = new MediaMetadata.Builder()
                    .setTitle(title)
                    .setDisplayTitle(title)
                    .setIsBrowsable(browsable)
                    .setIsPlayable(playable)
                    .setMediaType(browsable
                            ? MediaMetadata.MEDIA_TYPE_FOLDER_MIXED
                            : MediaMetadata.MEDIA_TYPE_MUSIC);

            if (subtitle != null && !subtitle.isEmpty()) {
                md.setSubtitle(subtitle);
            } else if (artist != null && !artist.isEmpty()) {
                md.setSubtitle(artist);
            }
            if (artist != null && !artist.isEmpty()) {
                md.setArtist(artist);
            }
            if (album != null && !album.isEmpty()) {
                md.setAlbumTitle(album);
            }
            if (artUri != null && !artUri.isEmpty()) {
                try {
                    md.setArtworkUri(Uri.parse(artUri));
                } catch (Throwable ignored) {
                }
            }

            Object rawExtras = m.get("extras");
            if (rawExtras instanceof Map) {
                Bundle extrasBundle = new Bundle();
                @SuppressWarnings("unchecked")
                Map<Object, Object> extrasMap = (Map<Object, Object>) rawExtras;
                for (Map.Entry<Object, Object> entry : extrasMap.entrySet()) {
                    if (entry.getKey() == null || entry.getValue() == null) continue;
                    String key = String.valueOf(entry.getKey());
                    Object val = entry.getValue();
                    if (val instanceof Integer) {
                        extrasBundle.putInt(key, (Integer) val);
                    } else if (val instanceof Long) {
                        extrasBundle.putLong(key, (Long) val);
                    } else if (val instanceof Number) {
                        extrasBundle.putInt(key, ((Number) val).intValue());
                    } else if (val instanceof Boolean) {
                        extrasBundle.putBoolean(key, (Boolean) val);
                    } else if (val instanceof String) {
                        extrasBundle.putString(key, (String) val);
                    }
                }
                if (!extrasBundle.isEmpty()) {
                    md.setExtras(extrasBundle);
                }
            }

            builder.add(new MediaItem.Builder()
                    .setMediaId(id)
                    .setMediaMetadata(md.build())
                    .build());
        }
        return builder.build();
    }

    private static ImmutableList<MediaItem> slicePage(
            ImmutableList<MediaItem> items,
            int page,
            int pageSize
    ) {
        if (items.isEmpty() || pageSize <= 0 || pageSize == Integer.MAX_VALUE) {
            return items;
        }
        int start = Math.max(0, page) * pageSize;
        if (start >= items.size()) {
            return ImmutableList.of();
        }
        int end = Math.min(items.size(), start + pageSize);
        return items.subList(start, end);
    }

    private static void dispatchPlayFromMediaId(@NonNull String mediaId) {
        if (mediaId.isEmpty() || "saturn-resume".equals(mediaId)) {
            dispatchControl("play", 0);
            return;
        }
        runWhenBrowseReady(
                () -> {
                    BrowseCallback cb = browseCallback;
                    if (cb != null) {
                        cb.onPlayFromMediaId(mediaId);
                    }
                },
                null
        );
    }

    public static void setAppContext(@Nullable Context ctx) {
        if (ctx != null) {
            appContext = ctx.getApplicationContext();
        }
    }

    /**
     * Called via JNI from `saturn_audio_core` whenever Android's Oboe audio stream
     * opens or closes with an allocated Android audioSessionId.
     * Broadcasts `ACTION_OPEN/CLOSE_AUDIO_EFFECT_CONTROL_SESSION` so external
     * equalizers (Poweramp Equalizer, Wavelet, JamesDSP) attach reliably.
     */
    public static void onAudioSessionChanged(int sessionId, boolean opened) {
        if (sessionId <= 0) return;
        Context ctx = appContext != null ? appContext : instance;
        if (ctx == null) return;
        if (opened) {
            if (activeAudioSessionId > 0 && activeAudioSessionId != sessionId) {
                broadcastAudioEffectSession(ctx, activeAudioSessionId, false);
            }
            activeAudioSessionId = sessionId;
            broadcastAudioEffectSession(ctx, sessionId, true);
        } else {
            if (activeAudioSessionId == sessionId) {
                activeAudioSessionId = 0;
            }
            broadcastAudioEffectSession(ctx, sessionId, false);
        }
    }

    private static void broadcastAudioEffectSession(Context ctx, int sessionId, boolean open) {
        try {
            Intent intent = new Intent(open
                    ? AudioEffect.ACTION_OPEN_AUDIO_EFFECT_CONTROL_SESSION
                    : AudioEffect.ACTION_CLOSE_AUDIO_EFFECT_CONTROL_SESSION);
            intent.putExtra(AudioEffect.EXTRA_AUDIO_SESSION, sessionId);
            intent.putExtra(AudioEffect.EXTRA_PACKAGE_NAME, ctx.getPackageName());
            if (open) {
                intent.putExtra(AudioEffect.EXTRA_CONTENT_TYPE, AudioEffect.CONTENT_TYPE_MUSIC);
            }
            ctx.sendBroadcast(intent);
        } catch (Throwable t) {
            android.util.Log.w("SaturnAudio", "AudioEffect broadcast failed: " + t.getMessage());
        }
    }

    public static boolean isRunning() {
        return instance != null;
    }

    // Pending state cache so metadata/queue/playback sent while the service is
    // still starting (e.g. after a deferred background launch) are applied immediately in onCreate().
    private static volatile String pendingTitle;
    private static volatile String pendingArtist;
    private static volatile String pendingAlbum;
    private static volatile String pendingArtUrl;
    private static volatile long pendingDurationMs = 0;
    private static volatile boolean pendingPlaying = false;
    private static volatile boolean pendingBuffering = false;
    private static volatile boolean pendingRemote = false;
    private static volatile long pendingPositionMs = 0;
    private static volatile List<Map<String, Object>> pendingQueueItems;
    private static volatile int pendingQueueIndex = 0;
    private static volatile int pendingQueueBaseOffset = 0;

    public static void updateMetadata(
            String title,
            String artist,
            String album,
            String artUrl,
            long durationMs
    ) {
        pendingTitle = title;
        pendingArtist = artist;
        pendingAlbum = album;
        pendingArtUrl = artUrl;
        pendingDurationMs = durationMs;

        // Persist last track metadata for Android Media Resumption (cold start)
        Context ctx = appContext != null ? appContext : instance;
        if (ctx != null && title != null && !title.isEmpty()) {
            ctx.getSharedPreferences("saturn_media_resumption", MODE_PRIVATE)
                    .edit()
                    .putString("title", title)
                    .putString("artist", artist != null ? artist : "")
                    .putString("album", album != null ? album : "")
                    .putString("artUrl", artUrl != null ? artUrl : "")
                    .putLong("durationMs", Math.max(0, durationMs))
                    .apply();
        }

        SaturnMediaSessionService svc = instance;
        if (svc == null || svc.proxyPlayer == null) return;
        byte[] cachedArt = (artUrl != null && !artUrl.isEmpty()) ? artCache.get(artUrl) : null;
        svc.proxyPlayer.updateMetadata(title, artist, album, artUrl, cachedArt, durationMs);
        if (svc.mediaSession != null && title != null && !title.isEmpty()) {
            svc.safeUpdateNotification(svc.proxyPlayer.playing || svc.pausedForegroundGraceActive);
        }
        if (artUrl != null && !artUrl.isEmpty() && cachedArt == null) {
            loadArtworkAsync(artUrl);
        }
    }

    public static void updateQueue(
            @Nullable List<Map<String, Object>> items,
            int currentIndex,
            int baseOffset
    ) {
        pendingQueueItems = items;
        pendingQueueIndex = currentIndex;
        pendingQueueBaseOffset = baseOffset;
        SaturnMediaSessionService svc = instance;
        if (svc == null || svc.proxyPlayer == null) return;
        svc.proxyPlayer.updateQueue(items, currentIndex, baseOffset);
    }

    public static void updateQueueIndex(int currentIndex) {
        pendingQueueIndex = currentIndex;
        SaturnMediaSessionService svc = instance;
        if (svc == null || svc.proxyPlayer == null) return;
        svc.proxyPlayer.updateQueueIndex(currentIndex);
    }

    public static void updatePlaybackState(boolean playing, long positionMs) {
        updatePlaybackState(playing, positionMs, false);
    }

    public static void updatePlaybackState(boolean playing, long positionMs, boolean isRemote) {
        updatePlaybackState(playing, positionMs, isRemote, false);
    }

    public static void updatePlaybackState(boolean playing, long positionMs, boolean isRemote, boolean buffering) {
        pendingBuffering = buffering;
        pendingRemote = isRemote;
        pendingPlaying = playing;
        pendingPositionMs = positionMs;
        SaturnMediaSessionService svc = instance;
        if (svc == null) {
            if (!isRemote && (playing || buffering)) {
                Context ctx = appContext;
                if (ctx != null) {
                    try {
                        androidx.core.content.ContextCompat.startForegroundService(
                                ctx,
                                new Intent(ctx, SaturnMediaSessionService.class)
                        );
                    } catch (Throwable t) {
                        android.util.Log.w("SaturnAudio", "startForegroundService failed: " + t.getMessage());
                    }
                }
            }
            return;
        }
        if (svc.proxyPlayer != null) {
            if (isRemote) {
                // Mirroring another Saturn Connect device: do not hijack local
                // Android AudioFocus or hold a local playback WakeLock, so phone
                // notifications/videos never send phantom pauses to the remote PC.
                svc.cancelPauseForegroundGrace();
                svc.resumeOnFocusGain = false;
                svc.awaitingTransientPause = false;
                if (svc.isDucked) {
                    svc.isDucked = false;
                    dispatchControl("unduck", 100);
                }
                svc.abandonAudioFocus();
                svc.updateWakeLock(false);
            } else {
                boolean wasPlaying = svc.proxyPlayer.playing;
                if (!playing && !buffering) {
                    svc.awaitingTransientPause = false;
                    if (wasPlaying) {
                        // Keep the mediaPlayback foreground service alive for a brief
                        // grace window after pausing so Android's Cached App Freezer
                        // doesn't immediately freeze the process and block remote
                        // resume commands from Saturn Connect.
                        svc.pausedForegroundGraceActive = true;
                        mainHandler.removeCallbacks(svc.pauseForegroundDetachRunnable);
                        mainHandler.postDelayed(svc.pauseForegroundDetachRunnable, PAUSE_FOREGROUND_GRACE_MS);
                    }
                } else {
                    svc.cancelPauseForegroundGrace();
                    if (playing) {
                        if (!wasPlaying && !svc.awaitingTransientPause) {
                            // Only clear resumeOnFocusGain and request audio focus on a genuine
                            // paused -> playing transition, never on periodic position ticks (which
                            // could race AUDIOFOCUS_LOSS_TRANSIENT before Dart processes pause).
                            svc.resumeOnFocusGain = false;
                            svc.requestAudioFocus();
                        } else if (!svc.hasAudioFocus && !svc.awaitingTransientPause) {
                            svc.requestAudioFocus();
                        }
                    }
                }
                svc.updateWakeLock(playing || buffering);
            }
            svc.proxyPlayer.updatePlayback(playing, positionMs, buffering);
            svc.safeUpdateNotification(!isRemote && (playing || buffering || svc.pausedForegroundGraceActive));
        }
    }

    private static final String RESUME_ART_FILENAME = "saturn_resume_art.jpg";

    private static void saveResumptionArtToDisk(@Nullable Context ctx, byte[] bytes) {
        if (ctx == null || bytes == null || bytes.length == 0) return;
        try {
            File out = new File(ctx.getCacheDir(), RESUME_ART_FILENAME);
            try (FileOutputStream fos = new FileOutputStream(out)) {
                fos.write(bytes);
            }
        } catch (Throwable ignored) {
        }
    }

    @Nullable
    private static byte[] loadResumptionArtFromDisk(@Nullable Context ctx) {
        if (ctx == null) return null;
        File f = new File(ctx.getCacheDir(), RESUME_ART_FILENAME);
        if (!f.exists() || f.length() <= 0 || f.length() > 256 * 1024) return null;
        try (FileInputStream fis = new FileInputStream(f);
             ByteArrayOutputStream bos = new ByteArrayOutputStream()) {
            byte[] buf = new byte[4096];
            int n;
            while ((n = fis.read(buf)) != -1) {
                bos.write(buf, 0, n);
            }
            return bos.toByteArray();
        } catch (Throwable ignored) {
            return null;
        }
    }

    private static void loadArtworkAsync(final String artUrl) {
        artExecutor.execute(() -> {
            byte[] bytes = fetchArtworkBytes(artUrl);
            if (bytes == null || bytes.length == 0) return;
            artCache.put(artUrl, bytes);
            Context ctx = appContext != null ? appContext : instance;
            if (artUrl.equals(pendingArtUrl)) {
                saveResumptionArtToDisk(ctx, bytes);
            }
            mainHandler.post(() -> {
                SaturnMediaSessionService svc = instance;
                if (svc != null && svc.proxyPlayer != null) {
                    svc.proxyPlayer.applyLoadedArtwork(artUrl, bytes);
                }
            });
        });
    }

    @Nullable
    private static byte[] fetchArtworkBytes(String artUrl) {
        InputStream in = null;
        HttpURLConnection conn = null;
        try {
            if (artUrl.startsWith("file://")) {
                File f = new File(Uri.parse(artUrl).getPath());
                if (!f.exists()) return null;
                in = new FileInputStream(f);
            } else if (artUrl.startsWith("/")) {
                File f = new File(artUrl);
                if (!f.exists()) return null;
                in = new FileInputStream(f);
            } else if (artUrl.startsWith("http://") || artUrl.startsWith("https://")) {
                conn = (HttpURLConnection) new URL(artUrl).openConnection();
                conn.setConnectTimeout(5000);
                conn.setReadTimeout(8000);
                conn.setInstanceFollowRedirects(true);
                if (conn.getResponseCode() != HttpURLConnection.HTTP_OK) return null;
                in = conn.getInputStream();
            } else {
                return null;
            }
            ByteArrayOutputStream out = new ByteArrayOutputStream();
            byte[] buf = new byte[8192];
            int n;
            int total = 0;
            while ((n = in.read(buf)) != -1) {
                total += n;
                // Cap at 2MB to stay well within Binder transaction limits
                if (total > 2 * 1024 * 1024) return null;
                out.write(buf, 0, n);
            }
            byte[] raw = out.toByteArray();
            if (raw.length == 0) return null;
            // Downscale & JPEG-compress to 256x256 (~12-20 KB) so Media3 Binder
            // IPC never hits TransactionTooLargeException when syncing to WearOS.
            Bitmap decoded = BitmapFactory.decodeByteArray(raw, 0, raw.length);
            if (decoded == null) {
                return raw.length <= 64 * 1024 ? raw : null;
            }
            int w = decoded.getWidth();
            int h = decoded.getHeight();
            final int maxDim = 256;
            Bitmap scaled = decoded;
            if (w > maxDim || h > maxDim) {
                float scale = Math.min((float) maxDim / w, (float) maxDim / h);
                int nw = Math.max(1, Math.round(w * scale));
                int nh = Math.max(1, Math.round(h * scale));
                scaled = Bitmap.createScaledBitmap(decoded, nw, nh, true);
                if (scaled != decoded) {
                    decoded.recycle();
                }
            }
            ByteArrayOutputStream jpegOut = new ByteArrayOutputStream();
            scaled.compress(Bitmap.CompressFormat.JPEG, 75, jpegOut);
            scaled.recycle();
            return jpegOut.toByteArray();
        } catch (Throwable ignored) {
            return null;
        } finally {
            try {
                if (in != null) in.close();
            } catch (Throwable ignored) {
            }
            if (conn != null) conn.disconnect();
        }
    }

    private synchronized void updateWakeLock(boolean playing) {
        if (playing) {
            if (wakeLock == null) {
                PowerManager pm = (PowerManager) getSystemService(Context.POWER_SERVICE);
                if (pm != null) {
                    wakeLock = pm.newWakeLock(PowerManager.PARTIAL_WAKE_LOCK, "Saturn:AudioPlayback");
                    wakeLock.setReferenceCounted(false);
                }
            }
            if (wakeLock != null && !wakeLock.isHeld()) {
                wakeLock.acquire(12L * 60L * 60L * 1000L);
            }
        } else {
            if (wakeLock != null && wakeLock.isHeld()) {
                wakeLock.release();
            }
        }
    }

    @Override
    public void onCreate() {
        super.onCreate();
        instance = this;
        appContext = getApplicationContext();
        audioManager = (AudioManager) getSystemService(Context.AUDIO_SERVICE);

        try {
            IntentFilter noisyFilter = new IntentFilter(AudioManager.ACTION_AUDIO_BECOMING_NOISY);
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.TIRAMISU) {
                registerReceiver(becomingNoisyReceiver, noisyFilter, Context.RECEIVER_NOT_EXPORTED);
            } else {
                registerReceiver(becomingNoisyReceiver, noisyFilter);
            }
            noisyReceiverRegistered = true;
        } catch (Throwable t) {
            android.util.Log.w("SaturnAudio", "Failed to register becoming-noisy receiver: " + t.getMessage());
        }

        DefaultMediaNotificationProvider notificationProvider =
                new DefaultMediaNotificationProvider.Builder(this).build();
        notificationProvider.setSmallIcon(R.drawable.ic_logo);
        setMediaNotificationProvider(notificationProvider);

        proxyPlayer = new SaturnProxyPlayer(Looper.getMainLooper());
        Intent launchIntent = new Intent(this, MainActivity.class);
        launchIntent.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent sessionActivity = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );
        mediaSession = new MediaLibrarySession.Builder(
                this,
                proxyPlayer,
                new MediaLibrarySession.Callback() {
                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<MediaItem>> onGetLibraryRoot(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @Nullable LibraryParams params
                    ) {
                        boolean isRecent = params != null && params.isRecent;
                        String rootId = isRecent ? RECENT_ROOT_ID : BROWSE_ROOT_ID;
                        Bundle rootExtras = new Bundle();
                        rootExtras.putBoolean(CONTENT_STYLE_SUPPORTED, true);
                        rootExtras.putInt(CONTENT_STYLE_BROWSABLE_HINT, CONTENT_STYLE_LIST_ITEM_HINT_VALUE);
                        rootExtras.putInt(CONTENT_STYLE_PLAYABLE_HINT, CONTENT_STYLE_LIST_ITEM_HINT_VALUE);
                        LibraryParams rootParams = new LibraryParams.Builder()
                                .setExtras(rootExtras)
                                .setRecent(isRecent)
                                .build();
                        MediaItem root = new MediaItem.Builder()
                                .setMediaId(rootId)
                                .setMediaMetadata(
                                        new MediaMetadata.Builder()
                                                .setTitle("Saturn")
                                                .setIsBrowsable(true)
                                                .setIsPlayable(false)
                                                .setMediaType(MediaMetadata.MEDIA_TYPE_FOLDER_MIXED)
                                                .build()
                                )
                                .build();
                        return Futures.immediateFuture(LibraryResult.ofItem(root, rootParams));
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<Void>> onSubscribe(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String parentId,
                            @Nullable LibraryParams params
                    ) {
                        subscribedParentIds.add(parentId);
                        return Futures.immediateFuture(LibraryResult.ofVoid(params));
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<Void>> onUnsubscribe(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String parentId
                    ) {
                        subscribedParentIds.remove(parentId);
                        return Futures.immediateFuture(LibraryResult.ofVoid());
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> onGetChildren(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String parentId,
                            int page,
                            int pageSize,
                            @Nullable LibraryParams params
                    ) {
                        if (RECENT_ROOT_ID.equals(parentId)) {
                            MediaItem recent = buildRecentResumptionItem();
                            if (recent != null) {
                                return Futures.immediateFuture(
                                        LibraryResult.ofItemList(ImmutableList.of(recent), params)
                                );
                            }
                            return Futures.immediateFuture(
                                    LibraryResult.ofItemList(ImmutableList.of(), params)
                            );
                        }

                        SettableFuture<LibraryResult<ImmutableList<MediaItem>>> future =
                                SettableFuture.create();
                        runWhenBrowseReady(
                                () -> {
                                    BrowseCallback cb = browseCallback;
                                    if (cb == null) {
                                        future.set(LibraryResult.ofItemList(ImmutableList.of(), params));
                                        return;
                                    }
                                    cb.onGetChildren(parentId, rawItems -> {
                                        ImmutableList<MediaItem> converted = convertBrowseItems(rawItems);
                                        future.set(LibraryResult.ofItemList(
                                                slicePage(converted, page, pageSize),
                                                params
                                        ));
                                    });
                                },
                                () -> future.set(LibraryResult.ofItemList(ImmutableList.of(), params))
                        );
                        return future;
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<MediaItem>> onGetItem(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String mediaId
                    ) {
                        MediaItem item = new MediaItem.Builder()
                                .setMediaId(mediaId)
                                .setMediaMetadata(
                                        new MediaMetadata.Builder()
                                                .setTitle(mediaId)
                                                .setIsBrowsable(false)
                                                .setIsPlayable(true)
                                                .build()
                                )
                                .build();
                        return Futures.immediateFuture(LibraryResult.ofItem(item, null));
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<Void>> onSearch(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String query,
                            @Nullable LibraryParams params
                    ) {
                        SettableFuture<LibraryResult<Void>> future = SettableFuture.create();
                        runWhenBrowseReady(
                                () -> {
                                    BrowseCallback cb = browseCallback;
                                    if (cb == null) {
                                        future.set(LibraryResult.ofVoid(params));
                                        return;
                                    }
                                    cb.onSearch(query, rawItems -> {
                                        ImmutableList<MediaItem> items = convertBrowseItems(rawItems);
                                        searchResultsCache.put(query, items);
                                        session.notifySearchResultChanged(
                                                browser,
                                                query,
                                                items.size(),
                                                params
                                        );
                                        future.set(LibraryResult.ofVoid(params));
                                    });
                                },
                                () -> future.set(LibraryResult.ofVoid(params))
                        );
                        return future;
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<LibraryResult<ImmutableList<MediaItem>>> onGetSearchResult(
                            @NonNull MediaLibrarySession session,
                            @NonNull MediaSession.ControllerInfo browser,
                            @NonNull String query,
                            int page,
                            int pageSize,
                            @Nullable LibraryParams params
                    ) {
                        ImmutableList<MediaItem> cached = searchResultsCache.get(query);
                        if (cached != null) {
                            return Futures.immediateFuture(
                                    LibraryResult.ofItemList(slicePage(cached, page, pageSize), params)
                            );
                        }
                        return Futures.immediateFuture(
                                LibraryResult.ofItemList(ImmutableList.of(), params)
                        );
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<List<MediaItem>> onAddMediaItems(
                            @NonNull MediaSession session,
                            @NonNull MediaSession.ControllerInfo controller,
                            @NonNull List<MediaItem> mediaItems
                    ) {
                        return Futures.immediateFuture(mediaItems);
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<MediaSession.MediaItemsWithStartPosition> onSetMediaItems(
                            @NonNull MediaSession session,
                            @NonNull MediaSession.ControllerInfo controller,
                            @NonNull List<MediaItem> mediaItems,
                            int startIndex,
                            long startPositionMs
                    ) {
                        int safeIndex = (startIndex >= 0 && startIndex < mediaItems.size())
                                ? startIndex
                                : 0;
                        return Futures.immediateFuture(
                                new MediaSession.MediaItemsWithStartPosition(
                                        mediaItems,
                                        safeIndex,
                                        startPositionMs
                                )
                        );
                    }

                    @NonNull
                    @Override
                    public ListenableFuture<MediaSession.MediaItemsWithStartPosition> onPlaybackResumption(
                            @NonNull MediaSession session,
                            @NonNull MediaSession.ControllerInfo controller
                    ) {
                        MediaItem item = buildRecentResumptionItem();
                        if (item == null) {
                            item = new MediaItem.Builder()
                                    .setMediaId("saturn-resume")
                                    .setMediaMetadata(
                                            new MediaMetadata.Builder()
                                                    .setTitle("Saturn")
                                                    .setIsBrowsable(false)
                                                    .setIsPlayable(true)
                                                    .build()
                                    )
                                    .build();
                        }
                        if (controlCallback != null) {
                            dispatchControl("play", 0);
                        } else {
                            // Cold start from Android Media Resumption: boot the cached
                            // FlutterEngine headlessly in-process (avoids Android 10+
                            // Background Activity Launch restrictions) and promote to
                            // foreground immediately while Dart restores the queue.
                            if (proxyPlayer != null) {
                                proxyPlayer.updatePlayback(true, pendingPositionMs, true);
                            }
                            requestAudioFocus();
                            safeUpdateNotification(true);
                            try {
                                MainActivity.ensureBackgroundFlutterEngine(
                                        getApplicationContext(),
                                        true
                                );
                            } catch (Throwable err) {
                                android.util.Log.w("SaturnAudio", "Media resumption engine boot failed: " + err.getMessage());
                            }
                        }
                        return Futures.immediateFuture(
                                new MediaSession.MediaItemsWithStartPosition(
                                        Collections.singletonList(item), 0, C.TIME_UNSET
                                )
                        );
                    }
                }
        )
                .setSessionActivity(sessionActivity)
                .build();
        addSession(mediaSession);

        // Apply any pending metadata/queue/playback state queued while starting,
        // or restore persisted metadata so paused / cold-resumption notifications stay populated.
        if (pendingQueueItems != null) {
            proxyPlayer.updateQueue(pendingQueueItems, pendingQueueIndex, pendingQueueBaseOffset);
        }
        if (pendingTitle != null) {
            updateMetadata(pendingTitle, pendingArtist, pendingAlbum, pendingArtUrl, pendingDurationMs);
        } else {
            android.content.SharedPreferences prefs =
                    getSharedPreferences("saturn_media_resumption", MODE_PRIVATE);
            String savedTitle = prefs.getString("title", null);
            if (savedTitle != null && !savedTitle.isEmpty()) {
                updateMetadata(
                        savedTitle,
                        prefs.getString("artist", ""),
                        prefs.getString("album", ""),
                        prefs.getString("artUrl", ""),
                        prefs.getLong("durationMs", 0L)
                );
            }
        }
        if (pendingPlaying || pendingBuffering || pendingPositionMs > 0) {
            updatePlaybackState(pendingPlaying, pendingPositionMs, pendingRemote, pendingBuffering);
        }
    }

    @Nullable
    private MediaItem buildRecentResumptionItem() {
        android.content.SharedPreferences prefs =
                getSharedPreferences("saturn_media_resumption", MODE_PRIVATE);
        String t = prefs.getString("title", null);
        if (t == null || t.isEmpty()) {
            return null;
        }
        String a = prefs.getString("artist", "");
        String al = prefs.getString("album", "");
        String art = prefs.getString("artUrl", "");
        MediaMetadata.Builder mb = new MediaMetadata.Builder()
                .setTitle(t)
                .setArtist(a)
                .setAlbumTitle(al)
                .setIsBrowsable(false)
                .setIsPlayable(true);
        if (art != null && !art.isEmpty()) {
            byte[] cached = artCache.get(art);
            if (cached == null) {
                cached = loadResumptionArtFromDisk(this);
            }
            if (cached != null && cached.length > 0) {
                mb.setArtworkData(cached, MediaMetadata.PICTURE_TYPE_FRONT_COVER);
            } else {
                mb.setArtworkUri(Uri.parse(art));
            }
        }
        return new MediaItem.Builder()
                .setMediaId("saturn-resume")
                .setMediaMetadata(mb.build())
                .build();
    }

    @Nullable
    @Override
    public MediaLibrarySession onGetSession(@NonNull MediaSession.ControllerInfo controllerInfo) {
        return mediaSession;
    }

    @Override
    public void onTaskRemoved(@Nullable Intent rootIntent) {
        boolean shutdownOnTaskRemoved = getSharedPreferences(
                "saturn_playback_behavior", MODE_PRIVATE
        ).getBoolean("pauseOnTaskRemoved", false);
        if (shutdownOnTaskRemoved) {
            // Never pause a remote Saturn Connect host when swiping away a
            // controlling phone — only pause local playback on this device.
            if (!pendingRemote && proxyPlayer != null && proxyPlayer.playing) {
                proxyPlayer.pause();
            }
            cancelPauseForegroundGrace();
            abandonAudioFocus();
            updateWakeLock(false);
            // Detach the foreground notification instead of removing it so
            // Android 11+ SystemUI hands the session off to Media Resumption,
            // then stop the service and exit the process once Dart flushes
            // the saved queue/position to disk.
            try {
                stopForeground(STOP_FOREGROUND_DETACH);
            } catch (Throwable ignored) {
            }
            safeUpdateNotification(false);
            mainHandler.postDelayed(() -> {
                if (!pendingRemote && proxyPlayer != null && proxyPlayer.playing) {
                    return;
                }
                try {
                    stopSelf();
                } catch (Throwable ignored) {
                }
                android.os.Process.killProcess(android.os.Process.myPid());
            }, pendingRemote ? 100 : 400);
            return;
        }
        // Do NOT call super.onTaskRemoved() — MediaSessionService's default
        // implementation calls stopSelf() when paused, which destroys the
        // notification instead of keeping it / handing off to Media Resumption.
        if (proxyPlayer != null && !proxyPlayer.getPlayWhenReady()) {
            cancelPauseForegroundGrace();
            abandonAudioFocus();
            updateWakeLock(false);
            stopForeground(STOP_FOREGROUND_DETACH);
            safeUpdateNotification(false);
        }
    }

    @Override
    public void onDestroy() {
        if (noisyReceiverRegistered) {
            try {
                unregisterReceiver(becomingNoisyReceiver);
            } catch (Throwable ignored) {
            }
            noisyReceiverRegistered = false;
        }
        cancelPauseForegroundGrace();
        abandonAudioFocus();
        updateWakeLock(false);
        if (activeAudioSessionId > 0) {
            broadcastAudioEffectSession(this, activeAudioSessionId, false);
            activeAudioSessionId = 0;
        }
        instance = null;
        if (mediaSession != null) {
            mediaSession.release();
            mediaSession = null;
        }
        super.onDestroy();
    }

    private static void dispatchControl(String action, long value) {
        ControlCallback cb = controlCallback;
        if (cb != null) {
            cb.onControl(action, value);
        } else if ("play".equals(action)) {
            // Process is headless (no Dart callback yet): boot the cached
            // FlutterEngine directly in-process with autoResume so tapping Play
            // on a detached notification works even under Android BAL limits.
            SaturnMediaSessionService svc = instance;
            Context ctx = svc != null ? svc.getApplicationContext() : appContext;
            if (svc != null) {
                svc.requestAudioFocus();
                svc.safeUpdateNotification(true);
            }
            if (ctx != null) {
                try {
                    MainActivity.ensureBackgroundFlutterEngine(ctx, true);
                } catch (Throwable err) {
                    android.util.Log.w("SaturnAudio", "Cold resume engine boot failed: " + err.getMessage());
                }
            }
        }
    }

    private static final class QueueEntry {
        final String id;
        final String title;
        final String artist;
        final String album;
        final String artUrl;
        final long durationMs;

        QueueEntry(String id, String title, String artist, String album, String artUrl, long durationMs) {
            this.id = id;
            this.title = title;
            this.artist = artist;
            this.album = album;
            this.artUrl = artUrl;
            this.durationMs = durationMs;
        }
    }

    /**
     * Media3 SimpleBasePlayer reflecting Saturn's Rust engine state & queue
     * to Android system media controls, WearOS, Bluetooth AVRCP, and Android Auto.
     */
    private static final class SaturnProxyPlayer extends SimpleBasePlayer {
        // Must match AudioPlayerHandler.skipToPrevious() threshold (> 5s seeks to start).
        private static final long SKIP_TO_PREVIOUS_THRESHOLD_MS = 5000L;

        private boolean playing = false;
        private boolean buffering = false;
        private long positionMs = 0;
        private long positionUpdateElapsedMs = SystemClock.elapsedRealtime();
        private long durationMs = 0;
        private String title = "Saturn";
        private String artist = "";
        private String album = "";
        private String artUrl = "";
        @Nullable
        private byte[] artBytes = null;

        private List<QueueEntry> queueEntries = new ArrayList<>();
        private List<MediaItemData> cachedPlaylist = new ArrayList<>();
        private int currentWindowIndex = 0;
        private int queueBaseOffset = 0;

        SaturnProxyPlayer(Looper looper) {
            super(looper);
        }

        private MediaItemData buildItemData(int index, boolean isCurrent) {
            QueueEntry q = queueEntries.get(index);
            String t = isCurrent && !title.isEmpty() ? title : q.title;
            String a = isCurrent && !artist.isEmpty() ? artist : q.artist;
            String al = isCurrent && !album.isEmpty() ? album : q.album;
            String u = isCurrent && !artUrl.isEmpty() ? artUrl : q.artUrl;
            // Only embed artworkData bytes on the active item to keep the
            // Media3 Binder parcel tiny (< 25 KB) for WearOS & system UI.
            byte[] bytes = isCurrent ? artBytes : null;
            long dur = isCurrent && durationMs > 0 ? durationMs : q.durationMs;
            MediaMetadata md = buildMetadata(t, a, al, u, bytes);
            String uid = q.id + "#" + (queueBaseOffset + index);
            return new MediaItemData.Builder(uid)
                    .setMediaItem(new MediaItem.Builder().setMediaId(q.id).setMediaMetadata(md).build())
                    .setDurationUs(dur > 0 ? dur * 1000L : C.TIME_UNSET)
                    .setIsSeekable(dur > 0)
                    .build();
        }

        private void refreshActiveCachedItem() {
            if (!queueEntries.isEmpty() && cachedPlaylist.size() == queueEntries.size()) {
                int activeIdx = Math.max(0, Math.min(currentWindowIndex, queueEntries.size() - 1));
                cachedPlaylist.set(activeIdx, buildItemData(activeIdx, true));
            }
        }

        void updateMetadata(
                String title,
                String artist,
                String album,
                String artUrl,
                @Nullable byte[] cachedArt,
                long durationMs
        ) {
            this.title = title != null ? title : "";
            this.artist = artist != null ? artist : "";
            this.album = album != null ? album : "";
            String nextArt = artUrl != null ? artUrl : "";
            if (!nextArt.equals(this.artUrl)) {
                this.artUrl = nextArt;
                this.artBytes = cachedArt;
            } else if (cachedArt != null && this.artBytes == null) {
                this.artBytes = cachedArt;
            }
            this.durationMs = Math.max(0, durationMs);
            refreshActiveCachedItem();
            invalidateState();
        }

        void applyLoadedArtwork(String loadedUrl, byte[] bytes) {
            if (loadedUrl.equals(this.artUrl)) {
                this.artBytes = bytes;
                refreshActiveCachedItem();
                invalidateState();
            }
        }

        void updateQueue(@Nullable List<Map<String, Object>> items, int currentIndex, int baseOffset) {
            List<QueueEntry> parsed = new ArrayList<>();
            if (items != null) {
                for (int i = 0; i < items.size(); i++) {
                    Map<String, Object> m = items.get(i);
                    String id = m.get("id") != null ? String.valueOf(m.get("id")) : ("q-" + (baseOffset + i));
                    String t = m.get("title") != null ? String.valueOf(m.get("title")) : "";
                    String a = m.get("artist") != null ? String.valueOf(m.get("artist")) : "";
                    String al = m.get("album") != null ? String.valueOf(m.get("album")) : "";
                    String art = m.get("artUrl") != null ? String.valueOf(m.get("artUrl")) : "";
                    long dur = 0;
                    Object dObj = m.get("durationMs");
                    if (dObj instanceof Number) dur = Math.max(0, ((Number) dObj).longValue());
                    parsed.add(new QueueEntry(id, t, a, al, art, dur));
                }
            }
            this.queueEntries = parsed;
            this.queueBaseOffset = Math.max(0, baseOffset);
            if (!parsed.isEmpty()) {
                this.currentWindowIndex = Math.max(0, Math.min(currentIndex, parsed.size() - 1));
            } else {
                this.currentWindowIndex = 0;
            }
            List<MediaItemData> built = new ArrayList<>(parsed.size());
            for (int i = 0; i < parsed.size(); i++) {
                built.add(buildItemData(i, i == this.currentWindowIndex));
            }
            this.cachedPlaylist = built;
            invalidateState();
        }

        void updateQueueIndex(int currentIndex) {
            if (queueEntries.isEmpty() || cachedPlaylist.size() != queueEntries.size()) {
                return;
            }
            int prevIdx = Math.max(0, Math.min(this.currentWindowIndex, queueEntries.size() - 1));
            int nextIdx = Math.max(0, Math.min(currentIndex, queueEntries.size() - 1));
            if (prevIdx == nextIdx) {
                return;
            }
            this.currentWindowIndex = nextIdx;
            cachedPlaylist.set(prevIdx, buildItemData(prevIdx, false));
            cachedPlaylist.set(nextIdx, buildItemData(nextIdx, true));
            invalidateState();
        }

        private long getEstimatedPositionMs() {
            long est = this.positionMs;
            if (this.playing && !this.buffering) {
                est += Math.max(0L, SystemClock.elapsedRealtime() - this.positionUpdateElapsedMs);
            }
            if (this.durationMs > 0 && est > this.durationMs) {
                est = this.durationMs;
            }
            return Math.max(0L, est);
        }

        void updatePlayback(boolean playing, long positionMs, boolean buffering) {
            this.playing = playing;
            this.buffering = buffering;
            this.positionMs = Math.max(0, positionMs);
            this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
            invalidateState();
        }

        private MediaMetadata buildMetadata(
                String t,
                String a,
                String al,
                String url,
                @Nullable byte[] embeddedBytes
        ) {
            MediaMetadata.Builder b = new MediaMetadata.Builder()
                    .setTitle(t)
                    .setArtist(a)
                    .setAlbumTitle(al);
            if (embeddedBytes != null && embeddedBytes.length > 0) {
                b.setArtworkData(embeddedBytes, MediaMetadata.PICTURE_TYPE_FRONT_COVER);
            } else if (url != null && !url.isEmpty()) {
                b.setArtworkUri(Uri.parse(url));
            }
            return b.build();
        }

        @NonNull
        @Override
        protected State getState() {
            List<MediaItemData> playlist;
            int activeIdx = 0;

            if (!cachedPlaylist.isEmpty()) {
                activeIdx = Math.max(0, Math.min(currentWindowIndex, cachedPlaylist.size() - 1));
                playlist = cachedPlaylist;
            } else {
                MediaMetadata md = buildMetadata(title, artist, album, artUrl, artBytes);
                playlist = Collections.singletonList(
                        new MediaItemData.Builder("saturn-current")
                                .setMediaItem(new MediaItem.Builder().setMediaId("saturn-current").setMediaMetadata(md).build())
                                .setDurationUs(durationMs > 0 ? durationMs * 1000L : C.TIME_UNSET)
                                .setIsSeekable(durationMs > 0)
                                .build()
                );
            }

            long estPosMs = getEstimatedPositionMs();

            // Always advertise both COMMAND_SEEK_TO_PREVIOUS and
            // COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM: Media3's DefaultMediaNotificationProvider
            // hardcodes COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM on its previous action, so
            // removing it past 5s caused watch/notification taps to be silently dropped by
            // SimpleBasePlayer.shouldHandleCommand(). handleSeek() checks estPosMs against
            // SKIP_TO_PREVIOUS_THRESHOLD_MS to either seek to 0:00 or skip to previous.
            Player.Commands commands = new Player.Commands.Builder()
                    .add(Player.COMMAND_PREPARE)
                    .add(Player.COMMAND_PLAY_PAUSE)
                    .add(Player.COMMAND_STOP)
                    .add(Player.COMMAND_SET_MEDIA_ITEM)
                    .add(Player.COMMAND_CHANGE_MEDIA_ITEMS)
                    .add(Player.COMMAND_SEEK_TO_NEXT)
                    .add(Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM)
                    .add(Player.COMMAND_SEEK_TO_PREVIOUS)
                    .add(Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM)
                    .add(Player.COMMAND_SEEK_TO_MEDIA_ITEM)
                    .add(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)
                    .add(Player.COMMAND_SEEK_BACK)
                    .add(Player.COMMAND_SEEK_FORWARD)
                    .add(Player.COMMAND_GET_CURRENT_MEDIA_ITEM)
                    .add(Player.COMMAND_GET_TIMELINE)
                    .add(Player.COMMAND_GET_METADATA)
                    .build();

            androidx.media3.common.AudioAttributes media3AudioAttrs =
                    new androidx.media3.common.AudioAttributes.Builder()
                            .setUsage(C.USAGE_MEDIA)
                            .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                            .build();

            PositionSupplier posSupplier = playing && !buffering
                    ? PositionSupplier.getExtrapolating(estPosMs, 1.0f)
                    : PositionSupplier.getConstant(estPosMs);

            return new State.Builder()
                    .setAvailableCommands(commands)
                    .setAudioAttributes(media3AudioAttrs)
                    .setPlayWhenReady(playing, PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
                    .setPlaybackState(buffering ? STATE_BUFFERING : STATE_READY)
                    .setPlaylist(playlist)
                    .setCurrentMediaItemIndex(activeIdx)
                    // Report REPEAT_MODE_ALL on the proxy player so Media3's
                    // SimpleBasePlayer never reports hasPreviousMediaItem() == false
                    // on track 0 (which would drop notification/watch Previous taps
                    // before handleSeek() runs). Dart owns actual repeat behavior.
                    .setRepeatMode(Player.REPEAT_MODE_ALL)
                    .setMaxSeekToPreviousPositionMs(SKIP_TO_PREVIOUS_THRESHOLD_MS)
                    .setContentPositionMs(posSupplier)
                    .build();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleSetMediaItems(
                @NonNull List<MediaItem> mediaItems,
                int startIndex,
                long startPositionMs
        ) {
            if (!mediaItems.isEmpty()) {
                int idx = (startIndex >= 0 && startIndex < mediaItems.size()) ? startIndex : 0;
                MediaItem target = mediaItems.get(idx);
                if (target != null && target.mediaId != null && !target.mediaId.isEmpty()) {
                    dispatchPlayFromMediaId(target.mediaId);
                }
            }
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handlePrepare() {
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleSetPlayWhenReady(boolean playWhenReady) {
            // Optimistic update so watch/lockscreen responds immediately; show
            // buffering if Flutter is still cold-booting so we don't falsely
            // claim steady playback before Dart actually starts the engine.
            this.playing = playWhenReady;
            if (playWhenReady && controlCallback == null) {
                this.buffering = true;
            }
            invalidateState();
            dispatchControl(playWhenReady ? "play" : "pause", 0);
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleStop() {
            this.playing = false;
            invalidateState();
            dispatchControl("stop", 0);
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleSeek(int mediaItemIndex, long positionMs, int seekCommand) {
            if (seekCommand == Player.COMMAND_SEEK_TO_NEXT
                    || seekCommand == Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM) {
                if (!queueEntries.isEmpty() && currentWindowIndex + 1 < queueEntries.size()) {
                    currentWindowIndex++;
                    this.positionMs = 0;
                    this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
                    invalidateState();
                }
                dispatchControl("next", 0);
            } else if (seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS
                    || seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM) {
                long estPos = getEstimatedPositionMs();
                this.positionMs = 0;
                this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
                if (estPos <= SKIP_TO_PREVIOUS_THRESHOLD_MS) {
                    if (!queueEntries.isEmpty() && currentWindowIndex > 0) {
                        currentWindowIndex--;
                    }
                    invalidateState();
                    dispatchControl("previous", 0);
                } else {
                    // Past threshold: seek current track to 0:00 without optimistically
                    // decrementing currentWindowIndex (prevents OEM media notifications
                    // from flashing the previous track and jumping back forward).
                    invalidateState();
                    dispatchControl("seek", 0);
                }
            } else if (seekCommand == Player.COMMAND_SEEK_BACK) {
                long estPos = getEstimatedPositionMs();
                this.positionMs = 0;
                this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
                invalidateState();
                dispatchControl(estPos > SKIP_TO_PREVIOUS_THRESHOLD_MS ? "seek" : "previous", 0);
            } else if (seekCommand == Player.COMMAND_SEEK_TO_MEDIA_ITEM
                    && mediaItemIndex >= 0
                    && mediaItemIndex < queueEntries.size()) {
                currentWindowIndex = mediaItemIndex;
                this.positionMs = 0;
                this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
                invalidateState();
                dispatchControl("skipToQueueItem", queueBaseOffset + mediaItemIndex);
            } else {
                long target = positionMs == C.TIME_UNSET ? 0 : Math.max(0, positionMs);
                this.positionMs = target;
                this.positionUpdateElapsedMs = SystemClock.elapsedRealtime();
                invalidateState();
                dispatchControl("seek", target);
            }
            return Futures.immediateVoidFuture();
        }
    }
}
