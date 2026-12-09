package s.s.saturn;

import android.app.PendingIntent;
import android.content.Context;
import android.content.Intent;
import android.net.Uri;
import android.os.Bundle;
import android.os.Looper;
import android.os.PowerManager;

import androidx.annotation.NonNull;
import androidx.annotation.Nullable;
import androidx.media3.common.MediaItem;
import androidx.media3.common.MediaMetadata;
import androidx.media3.common.Player;
import androidx.media3.common.SimpleBasePlayer;
import androidx.media3.session.MediaSession;
import androidx.media3.session.MediaSessionService;

import com.google.common.util.concurrent.Futures;
import com.google.common.util.concurrent.ListenableFuture;

/**
 * Thin AndroidX Media3 MediaSessionService for Saturn.
 *
 * Owns the foreground playback notification, lockscreen controls, Bluetooth /
 * headset media buttons, and Android Auto session, forwarding all transport
 * commands directly to Saturn's Dart/Rust playback controller.
 */
public class SaturnMediaSessionService extends MediaSessionService {
    private static volatile SaturnMediaSessionService instance;
    private MediaSession mediaSession;
    private SaturnProxyPlayer proxyPlayer;
    private PowerManager.WakeLock wakeLock;

    public interface ControlCallback {
        void onControl(String action, long seekMs);
    }

    private static volatile ControlCallback controlCallback;

    public static void setControlCallback(@Nullable ControlCallback cb) {
        controlCallback = cb;
    }

    public static void updateMetadata(
            String title,
            String artist,
            String album,
            String artUrl,
            long durationMs
    ) {
        SaturnMediaSessionService svc = instance;
        if (svc != null && svc.proxyPlayer != null) {
            svc.proxyPlayer.updateMetadata(title, artist, album, artUrl, durationMs);
        }
    }

    public static void updatePlaybackState(boolean playing, long positionMs) {
        SaturnMediaSessionService svc = instance;
        if (svc != null && svc.proxyPlayer != null) {
            svc.updateWakeLock(playing);
            svc.proxyPlayer.updatePlayback(playing, positionMs);
            if (svc.mediaSession != null) {
                svc.onUpdateNotification(svc.mediaSession, playing);
            }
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
                // Safety cap (12h) so a crash can never hold a permanent wakelock.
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
        proxyPlayer = new SaturnProxyPlayer(Looper.getMainLooper());
        Intent launchIntent = new Intent(this, MainActivity.class);
        launchIntent.setFlags(Intent.FLAG_ACTIVITY_SINGLE_TOP | Intent.FLAG_ACTIVITY_CLEAR_TOP);
        PendingIntent sessionActivity = PendingIntent.getActivity(
                this,
                0,
                launchIntent,
                PendingIntent.FLAG_UPDATE_CURRENT | PendingIntent.FLAG_IMMUTABLE
        );
        mediaSession = new MediaSession.Builder(this, proxyPlayer)
                .setSessionActivity(sessionActivity)
                .build();
        // Register the session with MediaSessionService so Media3's
        // MediaNotificationManager posts and updates the foreground media notification.
        addSession(mediaSession);
    }

    @Nullable
    @Override
    public MediaSession onGetSession(@NonNull MediaSession.ControllerInfo controllerInfo) {
        return mediaSession;
    }

    @Override
    public void onTaskRemoved(@Nullable Intent rootIntent) {
        if (proxyPlayer == null || !proxyPlayer.getPlayWhenReady()) {
            stopSelf();
        }
        super.onTaskRemoved(rootIntent);
    }

    @Override
    public void onDestroy() {
        updateWakeLock(false);
        instance = null;
        if (mediaSession != null) {
            mediaSession.release();
            mediaSession = null;
        }
        super.onDestroy();
    }

    private static void dispatchControl(String action, long seekMs) {
        ControlCallback cb = controlCallback;
        if (cb != null) {
            cb.onControl(action, seekMs);
        }
    }

    /**
     * Lightweight Media3 SimpleBasePlayer reflecting Saturn's Rust engine state
     * to Android's system media controls and forwarding user actions back to Dart.
     */
    private static final class SaturnProxyPlayer extends SimpleBasePlayer {
        private boolean playing = false;
        private long positionMs = 0;
        private long durationMs = 0;
        private String title = "Saturn";
        private String artist = "";
        private String album = "";
        private String artUrl = "";

        SaturnProxyPlayer(Looper looper) {
            super(looper);
        }

        void updateMetadata(String title, String artist, String album, String artUrl, long durationMs) {
            this.title = title != null ? title : "";
            this.artist = artist != null ? artist : "";
            this.album = album != null ? album : "";
            this.artUrl = artUrl != null ? artUrl : "";
            this.durationMs = Math.max(0, durationMs);
            invalidateState();
        }

        void updatePlayback(boolean playing, long positionMs) {
            this.playing = playing;
            this.positionMs = Math.max(0, positionMs);
            invalidateState();
        }

        @NonNull
        @Override
        protected State getState() {
            MediaMetadata.Builder metadataBuilder = new MediaMetadata.Builder()
                    .setTitle(title)
                    .setArtist(artist)
                    .setAlbumTitle(album);
            if (!artUrl.isEmpty()) {
                metadataBuilder.setArtworkUri(Uri.parse(artUrl));
            }
            MediaMetadata metadata = metadataBuilder.build();
            MediaItemData item = new MediaItemData.Builder("saturn-current")
                    .setMediaItem(new MediaItem.Builder().setMediaId("saturn-current").setMediaMetadata(metadata).build())
                    .setMediaMetadata(metadata)
                    .setDurationUs(durationMs > 0 ? durationMs * 1000L : androidx.media3.common.C.TIME_UNSET)
                    .build();

            return new State.Builder()
                    .setAvailableCommands(new Player.Commands.Builder()
                            .add(Player.COMMAND_PLAY_PAUSE)
                            .add(Player.COMMAND_STOP)
                            .add(Player.COMMAND_SEEK_TO_NEXT)
                            .add(Player.COMMAND_SEEK_TO_PREVIOUS)
                            .add(Player.COMMAND_SEEK_IN_CURRENT_MEDIA_ITEM)
                            .add(Player.COMMAND_GET_CURRENT_MEDIA_ITEM)
                            .add(Player.COMMAND_GET_MEDIA_ITEMS_METADATA)
                            .build())
                    .setPlayWhenReady(playing, PLAY_WHEN_READY_CHANGE_REASON_USER_REQUEST)
                    .setPlaybackState(playing ? STATE_READY : STATE_READY)
                    .setPlaylist(java.util.Collections.singletonList(item))
                    .setCurrentMediaItemIndex(0)
                    .setContentPositionMs(positionMs)
                    .build();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleSetPlayWhenReady(boolean playWhenReady) {
            dispatchControl(playWhenReady ? "play" : "pause", 0);
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleStop() {
            dispatchControl("stop", 0);
            return Futures.immediateVoidFuture();
        }

        @NonNull
        @Override
        protected ListenableFuture<?> handleSeek(int mediaItemIndex, long positionMs, int seekCommand) {
            if (seekCommand == Player.COMMAND_SEEK_TO_NEXT || seekCommand == Player.COMMAND_SEEK_TO_NEXT_MEDIA_ITEM) {
                dispatchControl("next", 0);
            } else if (seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS || seekCommand == Player.COMMAND_SEEK_TO_PREVIOUS_MEDIA_ITEM) {
                dispatchControl("previous", 0);
            } else {
                dispatchControl("seek", Math.max(0, positionMs));
            }
            return Futures.immediateVoidFuture();
        }
    }
}
