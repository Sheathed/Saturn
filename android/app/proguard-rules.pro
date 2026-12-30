# Saturn Android R8 / ProGuard keep rules

# Keep Saturn's own Java classes & JNI entrypoints (e.g. nativeInitAndroidContext)
-keep class s.s.saturn.** { *; }

# Keep all native JNI methods across app and plugins
-keepclasseswithmembernames,includedescriptorclasses class * {
    native <methods>;
}

# Flutter wrapper & plugin registrant
-keep class io.flutter.app.** { *; }
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.plugins.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.** { *; }
-keep class io.flutter.embedding.** { *; }

# Discord Social SDK (loaded via reflection & JNI from libdiscord_partner_sdk.so)
-keep class com.discord.socialsdk.** { *; }
-dontwarn com.discord.socialsdk.**

# AndroidX Media3 (ExoPlayer, HLS, DASH, MediaSession)
-keep class androidx.media3.** { *; }
-dontwarn androidx.media3.**

# NanoHTTPD local stream/web server
-keep class fi.iki.elonen.** { *; }

# Flutter Local Notifications & Background Service (reflection/GSON serialization)
-keep class com.dexterous.flutterlocalnotifications.** { *; }
-keep class id.flutter.flutter_background_service.** { *; }

# Suppress harmless missing optional annotation / Play Core deferred-component warnings
-dontwarn com.google.android.play.core.**
-dontwarn com.google.android.gms.tasks.**
-dontwarn javax.annotation.**
-dontwarn org.slf4j.**
-dontwarn com.google.errorprone.annotations.**
