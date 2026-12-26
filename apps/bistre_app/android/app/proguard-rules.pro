# Bistre Android R8 / ProGuard keep rules.
# Preserve targeted JNI and reflective entrypoints only (no blanket package wildcards).
-keepclassmembers class dev.bistre.bistre_app.MainActivity {
    private static native boolean nativeInitTlsVerifier(android.content.Context);
    public static boolean emitPowerEvent(java.lang.String);
}
-keepclassmembers class dev.bistre.bistre_app.BistreAgentService {
    private static native boolean nativeFlushWalCheckpoint(long);
    private static native int nativeCancelActiveRuns(long);
}
-keepclassmembers class dev.bistre.bistre_app.SafWorkspaceMirror {
    private native boolean nativeIsForbiddenSecretPath(java.lang.String);
}

# Flutter v2 embedding JNI and reflective plugin registration entrypoints.
-keep @androidx.annotation.Keep class * { *; }
-keepclassmembers class * {
    @androidx.annotation.Keep *;
}
-keep class io.flutter.embedding.engine.FlutterJNI {
    public *;
    native <methods>;
}
-keep class io.flutter.plugins.GeneratedPluginRegistrant {
    public static void registerWith(io.flutter.embedding.engine.FlutterEngine);
}

# rustls-platform-verifier JNI-invoked certificate verification classes.
-keep class org.rustls.platformverifier.CertificateVerifier { *; }
-keep class org.rustls.platformverifier.VerificationResult { *; }
-keep class org.rustls.platformverifier.StatusCode { *; }

-dontwarn io.flutter.embedding.**
