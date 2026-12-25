package s.s.saturn;

import android.content.Context;
import android.content.pm.PackageManager;

import androidx.annotation.NonNull;

import java.util.Map;

/**
 * Android Discord Social SDK presence bridge (zero-OAuth local Discord app presence).
 *
 * Uses reflection so Saturn compiles cleanly without requiring proprietary Discord
 * Social SDK binaries in git, and activates automatically when `discord_partner_sdk.aar`
 * is placed in `android/app/libs/`.
 */
public class SaturnDiscordSocialBridge {
    private final Context context;
    private Object clientInstance;
    private boolean initialized = false;

    public SaturnDiscordSocialBridge(@NonNull Context context) {
        this.context = context.getApplicationContext();
    }

    public boolean isDiscordInstalled() {
        PackageManager pm = context.getPackageManager();
        for (String pkg : new String[]{"com.discord", "com.discord.beta", "com.discord.alpha"}) {
            try {
                pm.getPackageInfo(pkg, 0);
                return true;
            } catch (PackageManager.NameNotFoundException ignored) {
            }
        }
        return false;
    }

    private boolean hasSdkContext() {
        try {
            Class<?> initCls = Class.forName("com.discord.socialsdk.DiscordSocialSdkInit");
            Object appCtx = initCls.getMethod("getApplicationContext").invoke(null);
            return appCtx != null;
        } catch (Throwable ignored) {
            return false;
        }
    }

    public boolean initialize(String applicationId) {
        if (!isDiscordInstalled() || !hasSdkContext()) {
            // During headless background boots (e.g. Android Media Resumption or
            // Android Auto without MainActivity), DiscordSocialSdkInit has no
            // engine Activity/Context yet and calling Client/connect crashes
            // DiscordRpcClient.resolveServiceIntent() with a fatal NPE on main.
            initialized = false;
            clientInstance = null;
            return false;
        }
        try {
            Class<?> clientClass = Class.forName("com.discord.socialsdk.Client");
            clientInstance = clientClass.getDeclaredConstructor().newInstance();
            long appId = Long.parseLong(applicationId);
            clientClass.getMethod("setApplicationId", long.class).invoke(clientInstance, appId);
            initialized = true;
            return true;
        } catch (Throwable ignored) {
            // Proprietary Discord Social SDK .aar not bundled yet; fail gracefully.
            initialized = false;
            clientInstance = null;
            return false;
        }
    }

    public boolean setActivity(Map<String, Object> activityMap) {
        if (!initialized || clientInstance == null) {
            return false;
        }
        try {
            Class<?> activityClass = Class.forName("com.discord.socialsdk.Activity");
            Object activity = activityClass.getDeclaredConstructor().newInstance();
            Object details = activityMap.get("details");
            Object state = activityMap.get("state");
            if (details instanceof String) {
                activityClass.getMethod("setDetails", String.class).invoke(activity, details);
            }
            if (state instanceof String) {
                activityClass.getMethod("setState", String.class).invoke(activity, state);
            }
            clientInstance.getClass()
                    .getMethod("updateRichPresence", activityClass)
                    .invoke(clientInstance, activity);
            return true;
        } catch (Throwable ignored) {
            return false;
        }
    }

    public void clearActivity() {
        if (!initialized || clientInstance == null) return;
        try {
            clientInstance.getClass().getMethod("clearRichPresence").invoke(clientInstance);
        } catch (Throwable ignored) {
        }
    }

    public void disconnect() {
        clearActivity();
        clientInstance = null;
        initialized = false;
    }
}
