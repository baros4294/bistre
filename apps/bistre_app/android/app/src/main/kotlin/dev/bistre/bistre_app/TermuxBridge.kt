package dev.bistre.bistre_app

import android.app.Activity
import android.app.PendingIntent
import android.content.Context
import android.content.Intent
import android.content.pm.PackageManager
import android.os.Build
import android.os.Handler
import android.os.Looper
import androidx.core.content.ContextCompat
import java.io.File
import java.security.MessageDigest
import java.security.SecureRandom
import java.util.concurrent.ConcurrentHashMap
import java.util.concurrent.ExecutorService
import java.util.concurrent.Executors
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Optional Android Termux (`com.termux.RUN_COMMAND`) shell bridge (`3C-P0-2`, `A-016`).
 *
 * - Delivers results through a statically declared explicit [TermuxResultReceiver] (`exported="false"`)
 *   with `PendingIntent.FLAG_MUTABLE` (Android 14–16 / `targetSdk = 36` compliant).
 * - Never passes private `/data/user/0/...` `filesDir` paths as `RUN_COMMAND_WORKDIR` (`A-016`):
 *   private mirrors are staged into a Termux-accessible external directory with secret-path
 *   exclusion, symlink rejection, and conflict-checked SHA-256 sync-back after command completion.
 */
object TermuxBridge {
    private const val TERMUX_PKG = "com.termux"
    private const val TERMUX_SERVICE = "com.termux.app.RunCommandService"
    internal const val TERMUX_BASH = "/data/data/com.termux/files/usr/bin/bash"
    const val PERMISSION = "com.termux.permission.RUN_COMMAND"
    private const val ACTION_RUN_COMMAND = "com.termux.RUN_COMMAND"
    private const val EXTRA_PENDING_INTENT = "com.termux.RUN_COMMAND_PENDING_INTENT"
    internal const val EXTRA_REQUEST_ID = "dev.bistre.bistre_app.EXTRA_TERMUX_REQUEST_ID"
    internal const val EXTRA_NONCE = "dev.bistre.bistre_app.EXTRA_TERMUX_NONCE"
    private const val MAX_OUTPUT_CHARS = 256 * 1024

    private val nextRequestId = AtomicInteger(1)
    private val secureRandom = SecureRandom()
    private val mainHandler = Handler(Looper.getMainLooper())
    private val stagingExecutor: ExecutorService = Executors.newSingleThreadExecutor { r ->
        Thread(r, "bistre-termux-staging").apply { isDaemon = true }
    }

    internal data class PendingShellRequest(
        val reqId: Int,
        val nonce: String,
        val finished: AtomicBoolean,
        val timeoutRunnable: Runnable,
        val stageSession: SafWorkspaceMirror.TermuxStageSession?,
        val callback: (Map<String, Any?>) -> Unit,
    )

    private val pendingRequests = ConcurrentHashMap<Int, PendingShellRequest>()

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

    /** Builds the explicit [Intent] targeting [TermuxResultReceiver] for Android 14–16 `FLAG_MUTABLE`. */
    internal fun buildResultIntent(appCtx: Context, reqId: Int, nonce: String): Intent =
        Intent(appCtx, TermuxResultReceiver::class.java).apply {
            putExtra(EXTRA_REQUEST_ID, reqId)
            putExtra(EXTRA_NONCE, nonce)
        }

    /** Returns the `PendingIntent` flags (`FLAG_ONE_SHOT | FLAG_MUTABLE` on API 31+). */
    internal fun resultPendingIntentFlags(): Int =
        PendingIntent.FLAG_ONE_SHOT or
            if (Build.VERSION.SDK_INT >= Build.VERSION_CODES.S) PendingIntent.FLAG_MUTABLE else 0

    internal fun buildResultPendingIntent(appCtx: Context, reqId: Int, nonce: String): PendingIntent =
        PendingIntent.getBroadcast(
            appCtx,
            reqId,
            buildResultIntent(appCtx, reqId, nonce),
            resultPendingIntentFlags(),
        )

    /**
     * Resolves a Termux-accessible working directory (`A-016`):
     * - Returns `(effectiveWorkDir, stageSession, errorMessage)`.
     * - Private app storage (`filesDir` / `/data/user/0/...`) is NEVER returned to Termux;
     *   it is staged into external storage with secret-path exclusion and symlink rejection.
     */
    internal fun prepareWorkDirForTermux(
        context: Context,
        rawWorkDir: String?,
        stagingBaseOverride: File? = null,
    ): Triple<String?, SafWorkspaceMirror.TermuxStageSession?, String?> {
        val trimmed = rawWorkDir?.trim().orEmpty()
        if (trimmed.isEmpty()) return Triple(null, null, null)

        val resolvedPath = if (trimmed.startsWith("content://")) {
            SafWorkspaceMirror.findMirrorForTreeUri(context, trimmed)
                ?: return Triple(
                    null,
                    null,
                    "Workspace SAF URI has no local mirror; re-select the folder first.",
                )
        } else {
            trimmed
        }

        if (SafWorkspaceMirror.isPrivateAppPath(context, resolvedPath)) {
            val sourceDir = File(resolvedPath)
            val session = SafWorkspaceMirror.stageForTermux(context, sourceDir, stagingBaseOverride)
                ?: return Triple(
                    null,
                    null,
                    "Workspace is in private app storage and external Termux staging is unavailable.",
                )
            return Triple(session.stagedDir.absolutePath, session, null)
        }

        val dir = File(resolvedPath)
        if (SafWorkspaceMirror.isSymlink(dir)) {
            return Triple(null, null, "Workspace path cannot be a symbolic link.")
        }
        return Triple(resolvedPath, null, null)
    }

    /**
     * Starts Termux `RunCommandService` reliably even when Termux is closed.
     * On Android 8+ (API 26+), `startService` throws `IllegalStateException` if Termux is in
     * the background; `context.startForegroundService` lets Termux promote its service.
     */
    private fun startTermuxService(context: Context, intent: Intent): Pair<Boolean, String?> {
        return try {
            context.startForegroundService(intent)
            true to null
        } catch (e: IllegalStateException) {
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
        val appCtx = context.applicationContext
        val (effectiveDir, stageSession, err) = prepareWorkDirForTermux(appCtx, workDir)
        if (err != null) return false
        val intent = Intent().apply {
            setClassName(TERMUX_PKG, TERMUX_SERVICE)
            action = ACTION_RUN_COMMAND
            putExtra("com.termux.RUN_COMMAND_PATH", executablePath)
            putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arguments.toTypedArray())
            if (!effectiveDir.isNullOrBlank()) {
                putExtra("com.termux.RUN_COMMAND_WORKDIR", effectiveDir)
            }
            putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
            putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
        }
        var reqId: Int? = null
        var timeoutRunnable: Runnable? = null
        if (stageSession != null) {
            val id = nextRequestId.getAndIncrement()
            val nonceBytes = ByteArray(16).also { secureRandom.nextBytes(it) }
            val nonce = nonceBytes.joinToString("") { "%02x".format(it) }
            val finished = AtomicBoolean(false)
            lateinit var cleanupTask: Runnable
            cleanupTask = Runnable {
                val entry = pendingRequests.remove(id) ?: return@Runnable
                if (!entry.finished.compareAndSet(false, true)) return@Runnable
                finishWithStageSync(appCtx, entry.stageSession, ok = true, outputText = "", callback = {})
            }
            pendingRequests[id] = PendingShellRequest(
                reqId = id,
                nonce = nonce,
                finished = finished,
                timeoutRunnable = cleanupTask,
                stageSession = stageSession,
                callback = {},
            )
            intent.putExtra(EXTRA_PENDING_INTENT, buildResultPendingIntent(appCtx, id, nonce))
            mainHandler.postDelayed(cleanupTask, 120_000L)
            reqId = id
            timeoutRunnable = cleanupTask
        }
        val started = startTermuxService(appCtx, intent).first
        if (!started && stageSession != null) {
            if (reqId != null) pendingRequests.remove(reqId)
            if (timeoutRunnable != null) mainHandler.removeCallbacks(timeoutRunnable)
            runCatching { stageSession.stagedDir.deleteRecursively() }
        }
        return started
    }

    /**
     * Executes an explicitly approved shell command via Termux and captures bounded stdout/stderr
     * and exit status via the static explicit [TermuxResultReceiver]. Fails closed when Termux is
     * missing, lacks permission, refuses external apps, cannot stage a private workdir, or exceeds
     * `timeoutMs`.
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
        stagingExecutor.execute {
            val (effectiveWorkDir, stageSession, stageErr) = prepareWorkDirForTermux(appCtx, workDir)
            if (stageErr != null) {
                mainHandler.post { callback(mapOf("ok" to false, "outputText" to stageErr)) }
                return@execute
            }
            val reqId = nextRequestId.getAndIncrement()
            val nonceBytes = ByteArray(16).also { secureRandom.nextBytes(it) }
            val nonce = nonceBytes.joinToString("") { "%02x".format(it) }
            val finished = AtomicBoolean(false)
            lateinit var timeoutRunnable: Runnable
            timeoutRunnable = Runnable {
                val entry = pendingRequests.remove(reqId) ?: return@Runnable
                if (!entry.finished.compareAndSet(false, true)) return@Runnable
                finishWithStageSync(
                    appCtx,
                    entry.stageSession,
                    ok = false,
                    outputText = "Termux command timed out (verify allow-external-apps = true in ~/.termux/termux.properties).",
                    callback = entry.callback,
                )
            }
            val pendingEntry = PendingShellRequest(
                reqId = reqId,
                nonce = nonce,
                finished = finished,
                timeoutRunnable = timeoutRunnable,
                stageSession = stageSession,
                callback = callback,
            )
            pendingRequests[reqId] = pendingEntry

            val pending = buildResultPendingIntent(appCtx, reqId, nonce)
            val cmdIntent = Intent().apply {
                setClassName(TERMUX_PKG, TERMUX_SERVICE)
                action = ACTION_RUN_COMMAND
                putExtra("com.termux.RUN_COMMAND_PATH", TERMUX_BASH)
                putExtra("com.termux.RUN_COMMAND_ARGUMENTS", arrayOf("-c", command))
                if (!effectiveWorkDir.isNullOrBlank()) {
                    putExtra("com.termux.RUN_COMMAND_WORKDIR", effectiveWorkDir)
                }
                putExtra("com.termux.RUN_COMMAND_BACKGROUND", true)
                putExtra("com.termux.RUN_COMMAND_SESSION_ACTION", "0")
                putExtra(EXTRA_PENDING_INTENT, pending)
            }
            val boundedTimeout = timeoutMs.coerceIn(1_000L, 120_000L)
            mainHandler.postDelayed(timeoutRunnable, boundedTimeout)
            val (started, startErr) = startTermuxService(appCtx, cmdIntent)
            if (!started) {
                val removed = pendingRequests.remove(reqId)
                if (removed != null && removed.finished.compareAndSet(false, true)) {
                    mainHandler.removeCallbacks(timeoutRunnable)
                    finishWithStageSync(
                        appCtx,
                        removed.stageSession,
                        ok = false,
                        outputText = startErr
                            ?: "Could not start Termux RunCommandService (check allow-external-apps = true).",
                        callback = removed.callback,
                    )
                }
            }
        }
    }

    internal fun registerPendingForTest(
        reqId: Int,
        nonce: String,
        stageSession: SafWorkspaceMirror.TermuxStageSession? = null,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        pendingRequests[reqId] = PendingShellRequest(
            reqId = reqId,
            nonce = nonce,
            finished = AtomicBoolean(false),
            timeoutRunnable = Runnable {},
            stageSession = stageSession,
            callback = callback,
        )
    }

    internal fun clearPendingForTest() {
        pendingRequests.clear()
    }

    internal fun handleResultBroadcast(appCtx: Context, intent: Intent) {
        val reqId = intent.getIntExtra(EXTRA_REQUEST_ID, -1)
        val receivedNonce = intent.getStringExtra(EXTRA_NONCE) ?: return
        if (reqId <= 0) return
        val existing = pendingRequests[reqId] ?: return
        val expectedBytes = existing.nonce.toByteArray(Charsets.UTF_8)
        val actualBytes = receivedNonce.toByteArray(Charsets.UTF_8)
        if (!MessageDigest.isEqual(expectedBytes, actualBytes)) return
        val entry = pendingRequests.remove(reqId) ?: return
        if (!entry.finished.compareAndSet(false, true)) return
        mainHandler.removeCallbacks(entry.timeoutRunnable)

        val bundle = intent.getBundleExtra("result")
        if (bundle == null) {
            finishWithStageSync(
                appCtx,
                entry.stageSession,
                ok = false,
                outputText = "Termux returned no command result.",
                callback = entry.callback,
            )
            return
        }
        // Termux's EXTRA_PLUGIN_RESULT_BUNDLE uses Activity.RESULT_OK (-1) to indicate no error.
        val err = bundle.getInt("err", Activity.RESULT_OK)
        val errmsg = bundle.getString("errmsg").orEmpty()
        if (err != Activity.RESULT_OK) {
            finishWithStageSync(
                appCtx,
                entry.stageSession,
                ok = false,
                outputText = errmsg.ifBlank { "Termux error code $err." },
                callback = entry.callback,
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
        finishWithStageSync(
            appCtx,
            entry.stageSession,
            ok = (exitCode == 0),
            outputText = text,
            callback = entry.callback,
        )
    }

    private fun finishWithStageSync(
        appCtx: Context,
        stageSession: SafWorkspaceMirror.TermuxStageSession?,
        ok: Boolean,
        outputText: String,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        if (stageSession == null) {
            callback(mapOf("ok" to ok, "outputText" to outputText))
            return
        }
        stagingExecutor.execute {
            val report = SafWorkspaceMirror.syncBackFromTermux(appCtx, stageSession)
            val finalOutput = if (report.conflicts.isEmpty()) {
                outputText
            } else {
                val paths = report.conflicts.joinToString(", ") { "${it.relPath} (${it.reason})" }
                val suffix = "[workspace sync conflict: $paths]"
                if (outputText.isEmpty()) suffix else "$outputText\n$suffix"
            }
            mainHandler.post {
                callback(
                    mapOf(
                        "ok" to (ok && report.conflicts.isEmpty()),
                        "outputText" to finalOutput,
                        "syncConflicts" to report.conflicts.map { it.toMap() },
                    ),
                )
            }
        }
    }
}
