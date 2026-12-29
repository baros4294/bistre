package dev.bistre.bistre_app

import android.content.Context
import android.os.Looper
import android.os.MessageQueue
import android.util.Log
import android.view.Choreographer
import io.flutter.plugin.common.MethodChannel
import java.io.File
import java.util.concurrent.atomic.AtomicInteger

/**
 * Coordinates post-first-frame bootstrap prewarm (`onFlutterUiDisplayed`), deferred idle
 * maintenance (`ProfileInstaller` and cache pruning), and coordinated host memory trims.
 */
internal class AndroidStartupCoordinator(
    private val lifecycleCoordinator: AndroidLifecycleCoordinator,
    private val notifyLowMemoryWarning: () -> Unit,
    private val installBaselineProfile: (Context) -> Unit,
    private val loadNativeLibrary: () -> Unit,
) {
    private data class BootstrapBundle(
        val dataDir: String,
        val vaultKey: Result<ByteArray?>,
    )

    private var firstFrameDrawCompleted: Boolean = false
    private var pendingFirstFrameResult: MethodChannel.Result? = null
    private var deferredMaintenanceIdleHandler: MessageQueue.IdleHandler? = null
    private var deferredMaintenanceCompleted: Boolean = false
    private val pendingDeferredMaintenanceResults = mutableListOf<MethodChannel.Result>()

    internal val hostMemoryTrimCountForTest = AtomicInteger(0)
    internal var lowMemoryWarningHookForTest: (() -> Unit)? = null
    internal var postTrimDrainHookForTest: ((Runnable) -> Unit)? = null

    fun onFlutterUiDisplayed(appContext: Context, onFirstFrame: () -> Unit) {
        if (firstFrameDrawCompleted) return
        firstFrameDrawCompleted = true
        deliverPendingFirstFrameResult()
        onFirstFrame()
        dispatchBootstrapReady(appContext)
        scheduleDeferredPostDisplayMaintenance(appContext)
    }

    fun waitForFirstFrameDisplayed(result: MethodChannel.Result) {
        if (firstFrameDrawCompleted) {
            result.success(true)
        } else {
            lifecycleCoordinator.deliverSuccess(pendingFirstFrameResult, true)
            pendingFirstFrameResult = result
        }
    }

    fun waitForDeferredMaintenance(result: MethodChannel.Result) {
        if (deferredMaintenanceCompleted) {
            result.success(true)
        } else {
            pendingDeferredMaintenanceResults.add(result)
        }
    }

    fun performCoordinatedMemoryTrim(result: MethodChannel.Result) {
        hostMemoryTrimCountForTest.incrementAndGet()
        runCatching {
            val hook = lowMemoryWarningHookForTest
            if (hook != null) {
                hook()
            } else {
                notifyLowMemoryWarning()
            }
        }
        val runGcAndReply = Runnable {
            lifecycleCoordinator.executeIo(
                onRejected = { lifecycleCoordinator.deliverSuccess(result, true) },
            ) {
                try {
                    runCatching { Runtime.getRuntime().gc() }
                } finally {
                    lifecycleCoordinator.postSuccess(result, true)
                }
            }
        }
        val drainHook = postTrimDrainHookForTest
        if (drainHook != null) {
            drainHook(runGcAndReply)
            return
        }
        val scheduledFrame = runCatching {
            Choreographer.getInstance().postFrameCallback { runGcAndReply.run() }
            true
        }.getOrDefault(false)
        if (!scheduledFrame) {
            lifecycleCoordinator.postMain { runGcAndReply.run() }
        }
    }

    fun deliverVaultKeyResult(result: MethodChannel.Result, key: Result<ByteArray>) {
        key.fold(
            onSuccess = { bytes ->
                try {
                    lifecycleCoordinator.deliverSuccess(result, bytes)
                } finally {
                    bytes.fill(0)
                }
            },
            onFailure = { err ->
                when (err) {
                    is TlsVerifierInitException -> lifecycleCoordinator.deliverError(
                        result,
                        "tls_verifier_init_failed",
                        err.message,
                        null,
                    )
                    is VaultKeyException -> lifecycleCoordinator.deliverError(
                        result,
                        err.code,
                        err.message,
                        mapOf("permanent" to err.permanent),
                    )
                    else -> lifecycleCoordinator.deliverError(
                        result,
                        "vault_key",
                        err.javaClass.simpleName,
                        null,
                    )
                }
            },
        )
    }

    fun destroy() {
        deliverPendingFirstFrameResult()
        val pending = ArrayList(pendingDeferredMaintenanceResults)
        pendingDeferredMaintenanceResults.clear()
        for (cb in pending) {
            lifecycleCoordinator.deliverSuccess(cb, false)
        }
        deferredMaintenanceIdleHandler?.let {
            runCatching { Looper.getMainLooper().queue.removeIdleHandler(it) }
        }
        deferredMaintenanceIdleHandler = null
    }

    private fun dispatchBootstrapReady(appContext: Context) {
        lifecycleCoordinator.executeIo {
            val dataDir = File(appContext.filesDir, "bistre_data").apply { mkdirs() }.absolutePath
            val vaultKeyFuture = if (VaultKeyStore.hasVaultMaterialOnDisk(appContext)) {
                lifecycleCoordinator.supplyIoAsync {
                    val res = runCatching { VaultKeyStore.obtainExistingDataKey(appContext) }
                    if (lifecycleCoordinator.isDestroyed) {
                        res.getOrNull()?.fill(0)
                    }
                    res
                }
            } else {
                null
            }
            runCatching { loadNativeLibrary() }.onFailure { err ->
                Log.w("Bistre", "native library post-display load skipped: ${err.javaClass.simpleName}")
            }
            val vaultKey = if (vaultKeyFuture != null) {
                runCatching { vaultKeyFuture.get() }.getOrElse { Result.failure(it) }
            } else {
                Result.success(null)
            }
            val bundle = BootstrapBundle(dataDir = dataDir, vaultKey = vaultKey)
            if (lifecycleCoordinator.isDestroyed) {
                bundle.vaultKey.getOrNull()?.fill(0)
                return@executeIo
            }
            lifecycleCoordinator.postMain {
                deliverBootstrapReadyOnMain(bundle)
            }
        }
    }

    private fun deliverBootstrapReadyOnMain(bundle: BootstrapBundle?) {
        if (lifecycleCoordinator.isDestroyed) {
            bundle?.vaultKey?.getOrNull()?.fill(0)
            return
        }
        val ch = lifecycleCoordinator.channel(AndroidHostContract.DESKTOP_HOST_CHANNEL) ?: run {
            bundle?.vaultKey?.getOrNull()?.fill(0)
            return
        }
        val payload = LinkedHashMap<String, Any?>()
        var keyBytesToWipe: ByteArray? = null
        if (bundle != null) {
            payload[AndroidHostContract.BOOTSTRAP_KEY_DATA_DIR] = bundle.dataDir
            bundle.vaultKey.fold(
                onSuccess = { bytes ->
                    if (bytes != null) {
                        keyBytesToWipe = bytes
                        payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_KEY] = bytes
                    }
                },
                onFailure = { err ->
                    when (err) {
                        is VaultKeyException -> {
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_CODE] = err.code
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT] = err.permanent
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE] = err.message
                        }
                        else -> {
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_CODE] = "vault_key"
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_PERMANENT] = false
                            payload[AndroidHostContract.BOOTSTRAP_KEY_VAULT_ERROR_MESSAGE] = err.javaClass.simpleName
                        }
                    }
                },
            )
        }
        try {
            runCatching {
                ch.invokeMethod(AndroidHostContract.CALLBACK_FLUTTER_UI_DISPLAYED, payload)
            }
        } finally {
            keyBytesToWipe?.fill(0)
        }
    }

    private fun scheduleDeferredPostDisplayMaintenance(appContext: Context) {
        lifecycleCoordinator.postMain {
            val idleHandler = MessageQueue.IdleHandler {
                deferredMaintenanceIdleHandler = null
                if (!lifecycleCoordinator.isDestroyed) {
                    lifecycleCoordinator.executeIo {
                        try {
                            runCatching { installBaselineProfile(appContext) }
                            runCatching {
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_PICKED_DIR))
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SAF_EXPORTS_DIR))
                                SharedFiles.pruneStaleCacheDir(File(appContext.cacheDir, SharedFiles.SHARED_PASTE_DIR))
                                pruneStaleAudioTempFiles(appContext.cacheDir)
                                SafWorkspaceMirror.pruneStaleTermuxStaging(appContext)
                            }
                        } finally {
                            lifecycleCoordinator.postMain { markDeferredMaintenanceCompleted() }
                        }
                    }
                }
                false
            }
            deferredMaintenanceIdleHandler = idleHandler
            Looper.myQueue().addIdleHandler(idleHandler)
        }
    }

    private fun markDeferredMaintenanceCompleted() {
        deferredMaintenanceCompleted = true
        if (pendingDeferredMaintenanceResults.isEmpty()) return
        val pending = ArrayList(pendingDeferredMaintenanceResults)
        pendingDeferredMaintenanceResults.clear()
        for (cb in pending) {
            lifecycleCoordinator.deliverSuccess(cb, true)
        }
    }

    private fun deliverPendingFirstFrameResult() {
        val pending = pendingFirstFrameResult ?: return
        pendingFirstFrameResult = null
        lifecycleCoordinator.deliverSuccess(pending, true)
    }

    private fun pruneStaleAudioTempFiles(cacheDir: File) {
        val cutoff = System.currentTimeMillis() - 60L * 60L * 1000L
        cacheDir.listFiles()?.forEach { f ->
            if (f.isFile && f.name.startsWith("bistre_audio_") && f.name.endsWith(".wav") &&
                f.lastModified() < cutoff
            ) {
                runCatching { f.delete() }
            }
        }
    }
}
