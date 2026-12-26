package dev.bistre.bistre_app

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.MethodChannel
import java.util.concurrent.Callable
import java.util.concurrent.CompletableFuture
import java.util.concurrent.Executor
import java.util.concurrent.ExecutorService
import java.util.concurrent.Future
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.RejectedExecutionException
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

/**
 * Activity-scoped lifecycle coordinator owning platform [MethodChannel] registration/teardown,
 * bounded background I/O submission, and destroyed-safe [MethodChannel.Result] delivery.
 */
internal class AndroidLifecycleCoordinator(
    private val mainHandler: Handler = Handler(Looper.getMainLooper()),
    private val injectedExecutor: ExecutorService? = null,
) {
    private val threadCounter = AtomicInteger(0)
    private val lazyExecutor = lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        ThreadPoolExecutor(
            STARTUP_POOL_SIZE,
            STARTUP_POOL_SIZE,
            IDLE_IO_THREAD_KEEP_ALIVE_SECONDS,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(),
        ) { r ->
            Thread(r, "bistre-android-io-${threadCounter.incrementAndGet()}").apply {
                isDaemon = true
                priority = STARTUP_THREAD_PRIORITY
            }
        }.apply {
            allowCoreThreadTimeOut(true)
        }
    }
    internal val defaultIoPoolForTest: ThreadPoolExecutor
        get() = lazyExecutor.value
    private val ioExecutor: ExecutorService
        get() = injectedExecutor ?: lazyExecutor.value
    private val destroyed = AtomicBoolean(false)
    private val channelLock = Any()
    private val registeredChannels = LinkedHashMap<String, MethodChannel>()

    val isDestroyed: Boolean
        get() = destroyed.get()

    val handler: Handler
        get() = mainHandler

    /**
     * Registers [channel] under [name] and attaches [handler]. If the activity is already
     * destroyed, detaches [channel] immediately instead of retaining it.
     */
    fun registerChannel(
        name: String,
        channel: MethodChannel,
        handler: MethodChannel.MethodCallHandler,
    ): MethodChannel {
        synchronized(channelLock) {
            if (destroyed.get()) {
                runCatching { channel.setMethodCallHandler(null) }
                return channel
            }
            registeredChannels.remove(name)?.let { previous ->
                runCatching { previous.setMethodCallHandler(null) }
            }
            registeredChannels[name] = channel
            channel.setMethodCallHandler(handler)
            return channel
        }
    }

    /** Returns the currently registered channel for [name], or `null` if detached/destroyed. */
    fun channel(name: String): MethodChannel? = synchronized(channelLock) {
        if (destroyed.get()) null else registeredChannels[name]
    }

    /** Detaches and removes any registered channel under [name]. */
    fun unregisterChannel(name: String) {
        val removed = synchronized(channelLock) { registeredChannels.remove(name) }
        removed?.let { runCatching { it.setMethodCallHandler(null) } }
    }

    /** Returns a snapshot of currently registered channel names (for diagnostics and tests). */
    fun registeredChannelNames(): Set<String> = synchronized(channelLock) {
        registeredChannels.keys.toSet()
    }

    /**
     * Submits [task] to the coordinator's I/O executor if the activity is still alive and the
     * executor is open. Never throws [RejectedExecutionException].
     */
    fun executeIo(
        onRejected: (() -> Unit)? = null,
        task: () -> Unit,
    ): Boolean {
        if (destroyed.get() || ioExecutor.isShutdown || ioExecutor.isTerminated) {
            onRejected?.invoke()
            return false
        }
        return try {
            ioExecutor.execute {
                if (!destroyed.get()) {
                    task()
                }
            }
            true
        } catch (_: RejectedExecutionException) {
            onRejected?.invoke()
            false
        }
    }

    /**
     * Submits a [Callable] to the coordinator's I/O executor if alive, returning `null` instead
     * of throwing [RejectedExecutionException] after teardown.
     */
    fun <T> submitIo(task: Callable<T>): Future<T>? {
        if (destroyed.get() || ioExecutor.isShutdown || ioExecutor.isTerminated) {
            return null
        }
        return try {
            ioExecutor.submit(task)
        } catch (_: RejectedExecutionException) {
            null
        }
    }

    /**
     * Submits [supplier] to the coordinator's executor and completes a [CompletableFuture]
     * without blocking a caller thread, returning `null` if already destroyed or shut down.
     */
    fun <T> supplyIoAsync(supplier: () -> T): CompletableFuture<T>? {
        if (destroyed.get() || ioExecutor.isShutdown || ioExecutor.isTerminated) {
            return null
        }
        val future = CompletableFuture<T>()
        return try {
            ioExecutor.execute {
                if (destroyed.get()) {
                    future.cancel(false)
                    return@execute
                }
                try {
                    future.complete(supplier())
                } catch (t: Throwable) {
                    future.completeExceptionally(t)
                }
            }
            future
        } catch (_: RejectedExecutionException) {
            future.cancel(false)
            null
        }
    }

    /** Returns a lifecycle-guarded [Executor] view backed by [executeIo]. */
    fun asGuardedExecutor(): Executor = Executor { command ->
        executeIo { command.run() }
    }

    /** Posts [block] to the Android main thread and skips execution if destroyed before dispatch. */
    fun postMain(block: () -> Unit) {
        if (destroyed.get()) return
        mainHandler.post {
            if (!destroyed.get()) {
                block()
            }
        }
    }

    /** Invokes [method] on registered channel [channelName] on the main thread if still alive. */
    fun invokeChannelMethod(channelName: String, method: String, arguments: Any? = null) {
        if (destroyed.get()) return
        mainHandler.post {
            if (!destroyed.get()) {
                channel(channelName)?.let { ch ->
                    runCatching { ch.invokeMethod(method, arguments) }
                }
            }
        }
    }

    /** Delivers a [MethodChannel.Result.success] reply on the caller thread only if still alive. */
    fun deliverSuccess(result: MethodChannel.Result?, value: Any?) {
        if (result == null || destroyed.get()) return
        runCatching { result.success(value) }
    }

    /** Delivers a [MethodChannel.Result.error] reply on the caller thread only if still alive. */
    fun deliverError(
        result: MethodChannel.Result?,
        errorCode: String,
        errorMessage: String?,
        errorDetails: Any? = null,
    ) {
        if (result == null || destroyed.get()) return
        runCatching { result.error(errorCode, errorMessage, errorDetails) }
    }

    /** Posts a [MethodChannel.Result.success] reply on the main thread only if still alive. */
    fun postSuccess(result: MethodChannel.Result?, value: Any?) {
        if (result == null || destroyed.get()) return
        postMain { deliverSuccess(result, value) }
    }

    /** Posts a [MethodChannel.Result.error] reply on the main thread only if still alive. */
    fun postError(
        result: MethodChannel.Result?,
        errorCode: String,
        errorMessage: String?,
        errorDetails: Any? = null,
    ) {
        if (result == null || destroyed.get()) return
        postMain { deliverError(result, errorCode, errorMessage, errorDetails) }
    }

    /**
     * Atomically marks the coordinator destroyed, detaches all registered platform channels,
     * and shuts down the I/O executor. Idempotent.
     */
    fun destroy() {
        val channelsToDetach: List<MethodChannel>
        synchronized(channelLock) {
            if (!destroyed.compareAndSet(false, true)) return
            channelsToDetach = registeredChannels.values.toList()
            registeredChannels.clear()
        }
        for (channel in channelsToDetach) {
            runCatching { channel.setMethodCallHandler(null) }
        }
        if (injectedExecutor != null) {
            injectedExecutor.shutdownNow()
        } else if (lazyExecutor.isInitialized()) {
            lazyExecutor.value.shutdownNow()
        }
    }

    companion object {
        internal const val STARTUP_POOL_SIZE = 2
        internal const val STARTUP_THREAD_PRIORITY = Thread.NORM_PRIORITY + 1
        internal const val IDLE_IO_THREAD_KEEP_ALIVE_SECONDS = 3L
    }
}
