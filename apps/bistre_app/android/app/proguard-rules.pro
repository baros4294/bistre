# Bistre Android R8 / ProGuard keep rules.
# Preserve targeted JNI and reflective entrypoints only (no blanket Flutter wildcards).
-keepclassmembers class dev.bistre.bistre_app.MainActivity {
    private static native boolean nativeInitTlsVerifier(android.content.Context);
}
-keepclassmembers class dev.bistre.bistre_app.BistreAgentService {
    private static native boolean nativeFlushWalCheckpoint(long);
    private static native int nativeCancelActiveRuns(long);
}
-keep class dev.bistre.bistre_app.SafWorkspaceMirror {
    private static native boolean nativeIsForbiddenSecretPath(java.lang.String);
}

# Flutter v2 embedding JNI and reflective plugin registration entrypoints.
-keep @androidx.annotation.Keep class * { *; }
-keepclassmembers class * {
    @androidx.annotation.Keep *;
}
-keep class io.flutter.embedding.engine.FlutterJNI { *; }
-keep class io.flutter.embedding.engine.FlutterOverlaySurface { *; }
-keep class io.flutter.embedding.engine.mutatorsstack.FlutterMutatorsStack { *; }
-keep class io.flutter.embedding.engine.renderer.SurfaceTextureWrapper { *; }
-keep class io.flutter.view.FlutterCallbackInformation { *; }
-keep class io.flutter.view.TextureRegistry$ImageConsumer { *; }
-keep class io.flutter.plugins.GeneratedPluginRegistrant {
    public static void registerWith(io.flutter.embedding.engine.FlutterEngine);
}

# rustls-platform-verifier JNI-invoked certificate verification classes (including Kotlin companions/enums).
-keep class org.rustls.platformverifier.** { *; }

-dontwarn io.flutter.embedding.**
