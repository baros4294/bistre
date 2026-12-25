# Bistre Android R8 / ProGuard keep rules.
# Preserve Flutter v2 embedding, WorkManager workers, JNI entrypoints, and rustls verifier.
-keep class dev.bistre.bistre_app.AgentRecoveryWorker { *; }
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
-keep class io.flutter.plugin.** { *; }
-keep class io.flutter.util.** { *; }
-keep class io.flutter.view.** { *; }
-keep class io.flutter.embedding.** { *; }
-keep class org.rustls.platformverifier.** { *; }
-dontwarn io.flutter.embedding.**
