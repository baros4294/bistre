# Bistre Android R8 / ProGuard keep rules.
# Preserve targeted JNI and reflective entrypoints only (no blanket Flutter wildcards).
-keep class dev.bistre.bistre_app.AndroidHttpBridge { *; }
-keep class dev.bistre.bistre_app.AndroidHttpCall { *; }
-keep class dev.bistre.bistre_app.AndroidHttpResponseHandle { *; }
-keep class dev.bistre.bistre_app.AndroidTlsSocketHandle { *; }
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

-dontwarn io.flutter.embedding.**
