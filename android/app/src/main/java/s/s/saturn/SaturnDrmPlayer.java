package s.s.saturn;

import android.content.Context;
import android.net.Uri;
import android.os.Handler;
import android.os.Looper;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.media3.common.AudioAttributes;
import androidx.media3.common.C;
import androidx.media3.common.MediaItem;
import androidx.media3.common.PlaybackException;
import androidx.media3.common.PlaybackParameters;
import androidx.media3.common.Player;
import androidx.media3.datasource.DefaultHttpDataSource;
import androidx.media3.exoplayer.ExoPlayer;
import androidx.media3.exoplayer.dash.DashMediaSource;
import androidx.media3.exoplayer.drm.DefaultDrmSessionManager;
import androidx.media3.exoplayer.drm.FrameworkMediaDrm;
import androidx.media3.exoplayer.drm.HttpMediaDrmCallback;
import androidx.media3.exoplayer.hls.HlsMediaSource;
import androidx.media3.exoplayer.source.MediaSource;

import java.util.HashMap;
import java.util.Map;

/**
 * Minimal AndroidX Media3 ExoPlayer fallback strictly for Widevine DRM-protected
 * SoundCloud tracks on Android. All non-DRM tracks play through Rust `saturn_audio_core`.
 */
public class SaturnDrmPlayer {
    public interface Listener {
        void onState(int processingState, boolean playing, long positionMs, long bufferedMs, long durationMs, float speed, float volume);
        void onCompleted();
        void onError(String message);
    }

    private final Context context;
    private final Listener listener;
    private final Handler mainHandler = new Handler(Looper.getMainLooper());
    private static final long POSITION_UPDATE_INTERVAL_MS = 100;
    private final Runnable positionUpdateRunnable = new Runnable() {
        @Override
        public void run() {
            ExoPlayer p = player;
            if (p == null || !p.isPlaying()) return;
            emitState();
            mainHandler.postDelayed(this, POSITION_UPDATE_INTERVAL_MS);
        }
    };
    @Nullable
    private ExoPlayer player;

    public SaturnDrmPlayer(@NonNull Context context, @NonNull Listener listener) {
        this.context = context.getApplicationContext();
        this.listener = listener;
    }

    private ExoPlayer ensurePlayer() {
        if (player != null) return player;
        AudioAttributes attrs = new AudioAttributes.Builder()
                .setUsage(C.USAGE_MEDIA)
                .setContentType(C.AUDIO_CONTENT_TYPE_MUSIC)
                .build();
        player = new ExoPlayer.Builder(context)
                // SaturnMediaSessionService owns Android audio focus for both
                // the Rust and DRM engines. A second ExoPlayer focus request
                // competes with that session and can immediately pause DRM.
                .setAudioAttributes(attrs, false)
                .setHandleAudioBecomingNoisy(true)
                .build();
        player.addListener(new Player.Listener() {
            @Override
            public void onPlaybackStateChanged(int playbackState) {
                emitState();
                if (playbackState == Player.STATE_ENDED) {
                    listener.onCompleted();
                }
            }

            @Override
            public void onIsPlayingChanged(boolean isPlaying) {
                emitState();
                mainHandler.removeCallbacks(positionUpdateRunnable);
                if (isPlaying) {
                    mainHandler.postDelayed(
                            positionUpdateRunnable,
                            POSITION_UPDATE_INTERVAL_MS
                    );
                }
            }

            @Override
            public void onPositionDiscontinuity(
                    @NonNull Player.PositionInfo oldPosition,
                    @NonNull Player.PositionInfo newPosition,
                    int reason
            ) {
                emitState();
            }

            @Override
            public void onPlaybackParametersChanged(
                    @NonNull PlaybackParameters playbackParameters
            ) {
                emitState();
            }

            @Override
            public void onVolumeChanged(float volume) {
                emitState();
            }

            @Override
            public void onPlayerError(@NonNull PlaybackException error) {
                listener.onError(error.getMessage() != null ? error.getMessage() : "Widevine DRM playback error");
            }
        });
        return player;
    }

    public void load(
            String uri,
            String format,
            Map<String, String> headers,
            String licenseUrl,
            Map<String, String> licenseHeaders,
            long initialPositionMs,
            boolean autoPlay
    ) {
        mainHandler.post(() -> {
            ExoPlayer p = ensurePlayer();
            DefaultHttpDataSource.Factory httpFactory = new DefaultHttpDataSource.Factory()
                    .setAllowCrossProtocolRedirects(true);
            if (headers != null && !headers.isEmpty()) {
                httpFactory.setDefaultRequestProperties(new HashMap<>(headers));
            }

            MediaItem mediaItem = MediaItem.fromUri(Uri.parse(uri));
            DefaultDrmSessionManager drmManager = null;
            if (licenseUrl != null && !licenseUrl.isEmpty()) {
                HttpMediaDrmCallback drmCallback = new HttpMediaDrmCallback(licenseUrl, httpFactory);
                if (licenseHeaders != null) {
                    for (Map.Entry<String, String> entry : licenseHeaders.entrySet()) {
                        drmCallback.setKeyRequestProperty(entry.getKey(), entry.getValue());
                    }
                }
                drmManager = new DefaultDrmSessionManager.Builder()
                        .setUuidAndExoMediaDrmProvider(C.WIDEVINE_UUID, FrameworkMediaDrm.DEFAULT_PROVIDER)
                        .build(drmCallback);
            }

            MediaSource source;
            if ("DASH".equalsIgnoreCase(format)) {
                DashMediaSource.Factory factory = new DashMediaSource.Factory(httpFactory);
                if (drmManager != null) {
                    final DefaultDrmSessionManager dm = drmManager;
                    factory.setDrmSessionManagerProvider(item -> dm);
                }
                source = factory.createMediaSource(mediaItem);
            } else {
                HlsMediaSource.Factory factory = new HlsMediaSource.Factory(httpFactory);
                if (drmManager != null) {
                    final DefaultDrmSessionManager dm = drmManager;
                    factory.setDrmSessionManagerProvider(item -> dm);
                }
                source = factory.createMediaSource(mediaItem);
            }

            p.setMediaSource(source, Math.max(0, initialPositionMs));
            p.setPlayWhenReady(autoPlay);
            p.prepare();
            emitState();
        });
    }

    public void play() {
        mainHandler.post(() -> {
            if (player != null) {
                player.play();
                emitState();
            }
        });
    }

    public void pause() {
        mainHandler.post(() -> {
            if (player != null) {
                player.pause();
                emitState();
            }
        });
    }

    public void stop() {
        mainHandler.post(() -> {
            if (player != null) {
                player.stop();
                player.clearMediaItems();
                emitState();
            }
        });
    }

    public void seek(long positionMs) {
        mainHandler.post(() -> {
            if (player != null) {
                player.seekTo(Math.max(0, positionMs));
                emitState();
            }
        });
    }

    public void setVolume(float volume) {
        mainHandler.post(() -> {
            if (player != null) {
                player.setVolume(Math.max(0f, Math.min(1f, volume)));
            }
        });
    }

    public void setSpeed(float speed) {
        mainHandler.post(() -> {
            if (player != null) {
                player.setPlaybackParameters(new PlaybackParameters(Math.max(0.25f, Math.min(4f, speed))));
            }
        });
    }

    public void release() {
        mainHandler.post(() -> {
            mainHandler.removeCallbacks(positionUpdateRunnable);
            if (player != null) {
                player.release();
                player = null;
            }
        });
    }

    private void emitState() {
        if (player == null) return;
        int stateCode;
        switch (player.getPlaybackState()) {
            case Player.STATE_BUFFERING:
                stateCode = 2;
                break;
            case Player.STATE_READY:
                stateCode = 3;
                break;
            case Player.STATE_ENDED:
                stateCode = 4;
                break;
            default:
                stateCode = 0;
                break;
        }
        long dur = player.getDuration();
        listener.onState(
                stateCode,
                player.isPlaying(),
                Math.max(0, player.getCurrentPosition()),
                Math.max(0, player.getBufferedPosition()),
                dur == C.TIME_UNSET ? 0 : Math.max(0, dur),
                player.getPlaybackParameters().speed,
                player.getVolume()
        );
    }
}
