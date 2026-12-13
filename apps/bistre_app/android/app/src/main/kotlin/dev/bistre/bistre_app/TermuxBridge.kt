package dev.bistre.bistre_app

import android.app.Activity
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
import java.security.SecureRandom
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
    internal const val TERMUX_BASH = "/data/data/com.termux/files/usr/bin/bash"
    const val PERMISSION = "com.termux.permission.RUN_COMMAND"
    private const val ACTION_RUN_COMMAND = "com.termux.RUN_COMMAND"
    private const val EXTRA_PENDING_INTENT = "com.termux.RUN_COMMAND_PENDING_INTENT"
    internal const val EXTRA_NONCE = "dev.bistre.bistre_app.EXTRA_TERMUX_NONCE"
    private const val MAX_OUTPUT_CHARS = 256 * 1024
    private val nextRequestId = AtomicInteger(1)
    private val secureRandom = SecureRandom()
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

    /**
     * Starts Termux `RunCommandService` reliably even when Termux is closed.
     * On Android 8+ (API 26+), `startService` throws `IllegalStateException` if Termux is in
     * the background; `ContextCompat.startForegroundService` lets Termux promote its service.
     */
    private fun startTermuxService(context: Context, intent: Intent): Pair<Boolean, String?> {
        return try {
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.O) {
                ContextCompat.startForegroundService(context, intent)
                true to null
            } else {
                val started = context.startService(intent) != null
                started to if (started) null else "Termux RunCommandService could not be resolved."
            }
        } catch (e: IllegalStateException) {
            // Fallback for OEM background-service policies that prefer startService or deny FGS.
            try {
                val started = context.startService(intent) != null
                started to if (started) null else "Termux RunCommandService did not start (${e.message})."
            } catch (fallbackErr: Exception) {
                false to "Could not start Termux in background (${fallbackErr.message ?: e.message})."
            }
        } catch (e: SecurityException) {
            false to "Termux permission denied (${e.message ?: "grant RUN_COMMAND and allow-external-apps = true"})."
        } catch (e: Exception) {
            false to "Could not start Termux RunCommandService (${e.message ?: "unknown error"})."
        }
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
            putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
        }
        return startTermuxService(context.applicationContext, intent).first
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
        val nonceBytes = ByteArray(16).also { secureRandom.nextBytes(it) }
        val nonce = nonceBytes.joinToString("") { "%02x".format(it) }
        val resultAction = "${appCtx.packageName}.TERMUX_SHELL_RESULT.$nonce"
        val finished = AtomicBoolean(false)
        lateinit var timeoutRunnable: Runnable
        val receiver = object : BroadcastReceiver() {
            override fun onReceive(ctx: Context?, intent: Intent?) {
                if (intent?.getStringExtra(EXTRA_NONCE) != nonce) return
                if (!finished.compareAndSet(false, true)) return
                mainHandler.removeCallbacks(timeoutRunnable)
                runCatching { appCtx.unregisterReceiver(this) }
                val bundle = intent?.getBundleExtra("result")
                if (bundle == null) {
                    callback(mapOf("ok" to false, "outputText" to "Termux returned no command result."))
                    return
                }
                // Termux's EXTRA_PLUGIN_RESULT_BUNDLE uses Activity.RESULT_OK (-1) to indicate no error.
                val err = bundle.getInt("err", Activity.RESULT_OK)
                val errmsg = bundle.getString("errmsg").orEmpty()
                if (err != Activity.RESULT_OK) {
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
        ContextCompat.registerReceiver(appCtx, receiver, filter, ContextCompat.RECEIVER_NOT_EXPORTED)
        val piFlags = PendingIntent.FLAG_ONE_SHOT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0
        val resultIntent = Intent(resultAction)
            .setPackage(appCtx.packageName)
            .putExtra(EXTRA_NONCE, nonce)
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
            putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
            putExtra(EXTRA_PENDING_INTENT, pending)
        }
        val boundedTimeout = timeoutMs.coerceIn(1_000L, 120_000L)
        mainHandler.postDelayed(timeoutRunnable, boundedTimeout)
        val (started, startErr) = startTermuxService(appCtx, cmdIntent)
        if (!started && finished.compareAndSet(false, true)) {
            mainHandler.removeCallbacks(timeoutRunnable)
            runCatching { appCtx.unregisterReceiver(receiver) }
            callback(
                mapOf(
                    "ok" to false,
                    "outputText" to (startErr ?: "Could not start Termux RunCommandService (check allow-external-apps = true)."),
                ),
            )
        }
    }
}
