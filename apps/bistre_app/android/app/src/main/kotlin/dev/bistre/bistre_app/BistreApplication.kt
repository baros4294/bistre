package dev.bistre.bistre_app

import android.app.Application
import android.util.Log
import io.flutter.FlutterInjector

/**
 * Custom [Application] that starts [io.flutter.embedding.engine.loader.FlutterLoader]
 * initialization in [onCreate] so `libflutter.so` loading and asset extraction overlap
 * on a background thread with Activity and Window creation instead of blocking
 * [MainActivity.onCreate].
 */
class BistreApplication : Application() {
    override fun onCreate() {
        Log.i("BistrePerf", "[BISTRE_PERF] phase=process_start epoch_ms=${System.currentTimeMillis()}")
        super.onCreate()
        FlutterInjector.instance().flutterLoader().startInitialization(this)
    }
}
