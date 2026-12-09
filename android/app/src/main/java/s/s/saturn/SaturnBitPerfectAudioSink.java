package s.s.saturn;

import android.content.Context;
import android.media.AudioAttributes;
import android.media.AudioDeviceInfo;
import android.media.AudioFormat;
import android.media.AudioManager;
import android.media.AudioMixerAttributes;
import android.os.Build;

import androidx.annotation.NonNull;

import java.util.List;

/**
 * Android 14+ (API 34+) native bit-perfect USB DAC helper using
 * {@link AudioMixerAttributes#MIXER_BEHAVIOR_BIT_PERFECT}.
 *
 * Gracefully no-ops on Android < 14 (no custom user-space USB drivers).
 */
public final class SaturnBitPerfectAudioSink {
    private SaturnBitPerfectAudioSink() {}

    public static boolean configureUsbDacBitPerfect(@NonNull Context context, boolean enabled) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.UPSIDE_DOWN_CAKE) {
            return false;
        }
        AudioManager am = (AudioManager) context.getSystemService(Context.AUDIO_SERVICE);
        if (am == null) return false;

        AudioAttributes attrs = new AudioAttributes.Builder()
                .setUsage(AudioAttributes.USAGE_MEDIA)
                .setContentType(AudioAttributes.CONTENT_TYPE_MUSIC)
                .build();

        AudioDeviceInfo[] devices = am.getDevices(AudioManager.GET_DEVICES_OUTPUTS);
        for (AudioDeviceInfo device : devices) {
            if (device.getType() != AudioDeviceInfo.TYPE_USB_DEVICE
                    && device.getType() != AudioDeviceInfo.TYPE_USB_HEADSET) {
                continue;
            }
            if (!enabled) {
                am.clearPreferredMixerAttributes(attrs, device);
                return true;
            }
            List<AudioMixerAttributes> supported = am.getSupportedMixerAttributes(device);
            for (AudioMixerAttributes mixerAttr : supported) {
                if (mixerAttr.getMixerBehavior() == AudioMixerAttributes.MIXER_BEHAVIOR_BIT_PERFECT) {
                    AudioFormat fmt = mixerAttr.getFormat();
                    if (fmt.getChannelCount() >= 2) {
                        return am.setPreferredMixerAttributes(attrs, device, mixerAttr);
                    }
                }
            }
        }
        return false;
    }
}
