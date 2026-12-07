package dev.bistre.bistre_app

import android.app.PendingIntent
import android.content.BroadcastReceiver
import android.content.Context
import android.content.Intent
import android.content.IntentFilter
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Optional Android Termux (`com.termux.RUN_COMMAND`) shell bridge.
 *
 * Requires:
 * 1. Termux installed (`com.termux`).
 * 2. User grants `com.termux.permission.RUN_COMMAND` in Android App Permissions.
 * 3. User sets `allow-external-apps = true` in `~/.termux/termux.properties`.
 */
object TermuxBridge {
    private const val TERMUX_PKG = "com.termux"
    private const val TERMUX_SERVICE = "com.termux.app.RunCommandService"
    private const val TERMUX_BASH = "/data/data/com.termux/files/usr/bin/bash"
    const val PERMISSION = "com.termux.permission.RUN_COMMAND"
    private const val ACTION_RUN_COMMAND = "com.termux.RUN_COMMAND"
    private const val EXTRA_PENDING_INTENT = "com.termux.RUN_COMMAND_PENDING_INTENT"
    private const val MAX_OUTPUT_CHARS = 256 * 1024
    private val nextRequestId = AtomicInteger(1)
    private val mainHandler = Handler(Looper.getMainLooper())

    fun statusMap(context: Context): Map<String, Any> {
        val installed = runCatching {
            context.packageManager.getPackageInfo(TERMUX_PKG, 0)
            true
        }.getOrDefault(false)
        // Verifies Termux is an F-Droid / GitHub build that actually declares RUN_COMMAND.
        val permissionDeclared = installed && runCatching {
            context.packageManager.getPermissionInfo(PERMISSION, 0)
            true
        }.getOrDefault(false)
        val granted = ContextCompat.checkSelfPermission(
            context,
            PERMISSION,
        ) == PackageManager.PERMISSION_GRANTED
        return mapOf(
            "installed" to installed,
            "permissionDeclared" to permissionDeclared,
            "permissionGranted" to granted,
            "setupCommand" to "mkdir -p ~/.termux && echo \"allow-external-apps = true\" >> ~/.termux/termux.properties && termux-reload-settings",
        )
    }

    fun openTermuxApp(context: Context): Boolean {
        val launch = context.packageManager.getLaunchIntentForPackage(TERMUX_PKG) ?: return false
        launch.addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
        return runCatching {
            context.startActivity(launch)
            true
        }.getOrDefault(false)
    }

    fun runBackgroundCommand(
        context: Context,
        executablePath: String,
        arguments: List<String>,
        workDir: String?,
    ): Boolean {
        val status = statusMap(context)
        if (status["installed"] != true || status["permissionGranted"] != true) {
            return false
        }
        val intent = Intent().apply {
            setClassName(TERMUX_PKG, TERMUX_SERVICE)
            action = ACTION_RUN_COMMAND
            putExtra("com.termux.RUN_COMMAND_PATH", executablePath)
            putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arguments.toTypedArray())
            if (!workDir.isNullOrBlank()) {
                putExtra("com.termux.RUN_COMMAND_WORKDIR", workDir)
            }
            putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
        }
        return runCatching {
            context.startService(intent) != null
        }.getOrDefault(false)
    }

    /**
     * Executes an explicitly approved shell command via Termux and captures bounded stdout/stderr
     * and exit status via a one-shot PendingIntent result receiver. Fails closed when Termux is
     * missing, lacks permission, refuses external apps, or exceeds `timeoutMs`.
     */
    fun runShellCommand(
        context: Context,
        command: String,
        workDir: String?,
        timeoutMs: Long,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        val status = statusMap(context)
        if (status["installed"] != true) {
            callback(mapOf("ok" to false, "outputText" to "Termux is not installed on this device."))
            return
        }
        if (status["permissionGranted"] != true) {
            callback(
                mapOf(
                    "ok" to false,
                    "outputText" to "Termux RUN_COMMAND permission is not granted in Android Settings.",
                ),
            )
            return
        }
        val appCtx = context.applicationContext
        val reqId = nextRequestId.getAndIncrement()
        val resultAction = "${appCtx.packageName}.TERMUX_SHELL_RESULT_$reqId"
        val finished = AtomicBoolean(false)
        lateinit var timeoutRunnable: Runnable
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                if (!finished.compareAndSet(false, true)) return
                mainHandler.removeCallbacks(timeoutRunnable)
                runCatching { appCtx.unregisterReceiver(this) }
                val bundle = intent?.getBundleExtra("result")
                if (bundle == null) {
                    callback(mapOf("ok" to false, "outputText" to "Termux returned no command result."))
                    return
                }
                val err = bundle.getInt("err", 0)
                val errmsg = bundle.getString("errmsg").orEmpty()
                if (err != 0) {
                    callback(
                        mapOf(
                            "ok" to false,
                            "outputText" to (errmsg.ifBlank { "Termux error code $err." }),
                        ),
                    )
                    return
                }
                val exitCode = bundle.getInt("exitCode", -1)
                val stdout = bundle.getString("stdout").orEmpty()
                val stderr = bundle.getString("stderr").orEmpty()
                val sb = StringBuilder()
                if (stdout.isNotEmpty()) sb.append(stdout)
                if (stderr.isNotEmpty()) {
                    if (sb.isNotEmpty()) sb.append("\n[stderr]\n")
                    sb.append(stderr)
                }
                var text = sb.toString()
                if (text.length > MAX_OUTPUT_CHARS) {
                    text = text.substring(0, MAX_OUTPUT_CHARS) + "\n[output truncated]"
                }
                if (exitCode != 0) {
                    text = if (text.isEmpty()) "exit code $exitCode" else "$text\n[exit code $exitCode]"
                }
                callback(mapOf("ok" to (exitCode == 0), "outputText" to text))
            }
        }
        timeoutRunnable = Runnable {
            if (!finished.compareAndSet(false, true)) return@Runnable
            runCatching { appCtx.unregisterReceiver(receiver) }
            callback(
                mapOf(
                    "ok" to false,
                    "outputText" to "Termux command timed out (verify allow-external-apps = true in ~/.termux/termux.properties).",
                ),
            )
        }
        val filter = IntentFilter(resultAction)
        ContextCompat.registerReceiver(appCtx, receiver, filter, ContextCompat.RECEIVER_EXPORTED)
        val piFlags = PendingIntent.FLAG_ONE_SHOT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        val resultIntent = Intent(resultAction).setPackage(appCtx.packageName)
        val pending = PendingIntent.getBroadcast(appCtx, reqId, resultIntent, piFlags)
        val cmdIntent = Intent().apply {
            setClassName(TERMUX_PKG, TERMUX_SERVICE)
            action = ACTION_RUN_COMMAND
            putExtra("com.termux.RUN_COMMAND_PATH", TERMUX_BASH)
            putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arrayOf("-c", command))
            if (!workDir.isNullOrBlank()) {
                putExtra("com.termux.RUN_COMMAND_WORKDIR", workDir)
            }
            putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
            putExtra(EXTRA_PENDING_INTENT, pending)
        }
        val boundedTimeout = timeoutMs.coerceIn(1_000L, 120_000L)
        mainHandler.postDelayed(timeoutRunnable, boundedTimeout)
        val started = runCatching { appCtx.startService(cmdIntent) != null }.getOrDefault(false)
        if (!started && finished.compareAndSet(false, true)) {
            mainHandler.removeCallbacks(timeoutRunnable)
            runCatching { appCtx.unregisterReceiver(receiver) }
            callback(
                mapOf(
                    "ok" to false,
                    "outputText" to "Could not start Termux RunCommandService (check allow-external-apps = true).",
                ),
            )
        }
    }
}
