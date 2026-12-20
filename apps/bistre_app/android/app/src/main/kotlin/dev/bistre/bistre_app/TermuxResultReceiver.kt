package dev.bistre.bistre_app

import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent

/**
 * Statically declared non-exported receiver (`android:exported="false"`) for Android 14–16
 * Termux `RUN_COMMAND` PendingIntent callbacks (`3C-P0-2`).
 *
 * Because this receiver is targeted by an explicit `Intent(context, TermuxResultReceiver::class.java)`,
 * `PendingIntent.FLAG_MUTABLE` is permitted on `targetSdk = 36` so Termux can attach the
 * `"result"` Bundle (`stdout`, `stderr`, `exitCode`, `err`, `errmsg`).
 */
class TermuxResultReceiver : BroadcastReceiver() {
    override fun onReceive(context: Context, intent: Intent?) {
        if (intent == null) return
        TermuxBridge.handleResultBroadcast(context.applicationContext, intent)
    }
}
