package dev.bistre.bistre_app

import android.os.Handler
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodChannel
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.lang.reflect.Proxy
import java.nio.ByteBuffer
import java.util.concurrent.Callable
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
import java.util.concurrent.atomic.AtomicBoolean
import java.util.concurrent.atomic.AtomicInteger

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class LifecycleCoordinatorTest {
    private class TrackingMessenger {
        val handlers = LinkedHashMap<String, BinaryMessenger.BinaryMessageHandler?>()
        val sentChannels = mutableListOf<String>()

        val proxy: BinaryMessenger = Proxy.newProxyInstance(
            BinaryMessenger::class.java.classLoader,
            arrayOf(BinaryMessenger::class.java),
        ) { _, method, args ->
            when (method.name) {
                "setMessageHandler" -> {
                    val channel = args[0] as String
                    val handler = args[1] as? BinaryMessenger.BinaryMessageHandler
                    handlers[channel] = handler
                    null
                }
                "send" -> {
                    sentChannels.add(args[0] as String)
                    null
                }
                else -> null
            }
        } as BinaryMessenger
    }

    private class RecordingMethodResult : MethodChannel.Result {
        val successes = mutableListOf<Any?>()
        val errors = mutableListOf<Triple<String, String?, Any?>>()
        var notImplementedCount = 0

        override fun success(result: Any?) {
            successes.add(result)
        }

        override fun error(errorCode: String, errorMessage: String?, errorDetails: Any?) {
            errors.add(Triple(errorCode, errorMessage, errorDetails))
        }

        override fun notImplemented() {
            notImplementedCount++
        }
    }

    @Test
    fun destroyAtomicallyDetachesAllFivePlatformChannelsAndRejectsLateRegistrations() {
        val messenger = TrackingMessenger()
        val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
        val channelNames = listOf(
            "dev.bistre.app/power_guard",
            "dev.bistre.app/vault_key",
            "dev.bistre.app/termux",
            "bistre/desktop_host",
            "bistre/phone_use",
        )

        for (name in channelNames) {
            coordinator.registerChannel(name, MethodChannel(messenger.proxy, name)) { _, res ->
                res.notImplemented()
            }
        }
        assertEquals(channelNames.toSet(), coordinator.registeredChannelNames())
        for (name in channelNames) {
            assertTrue("Expected handler attached for $name", messenger.handlers[name] != null)
        }

        coordinator.destroy()
        assertTrue(coordinator.isDestroyed)
        assertTrue(coordinator.registeredChannelNames().isEmpty())
        for (name in channelNames) {
            assertNull("Expected channel $name cleared from coordinator", coordinator.channel(name))
            assertNull("Expected handler detached for $name", messenger.handlers[name])
        }

        // Registering a channel after destroy must detach it immediately.
        coordinator.registerChannel(
            "bistre/late_channel",
            MethodChannel(messenger.proxy, "bistre/late_channel"),
        ) { _, res -> res.notImplemented() }
        assertNull(messenger.handlers["bistre/late_channel"])
        assertNull(coordinator.channel("bistre/late_channel"))
    }

    @Test
    fun lateExecutorSubmissionsAfterDestroyNeverThrowRejectedExecutionException() {
        val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
        val ranBeforeDestroy = CountDownLatch(1)
        assertTrue(coordinator.executeIo { ranBeforeDestroy.countDown() })
        assertTrue(ranBeforeDestroy.await(3, TimeUnit.SECONDS))

        coordinator.destroy()

        val rejectedCount = AtomicInteger(0)
        val ranAfterDestroy = AtomicBoolean(false)
        assertFalse(
            coordinator.executeIo(onRejected = { rejectedCount.incrementAndGet() }) {
                ranAfterDestroy.set(true)
            },
        )
        assertEquals(1, rejectedCount.get())
        assertFalse(ranAfterDestroy.get())

        val lateFuture = coordinator.submitIo(Callable { "never" })
        assertNull(lateFuture)

        val guardedExecutor = coordinator.asGuardedExecutor()
        guardedExecutor.execute { ranAfterDestroy.set(true) }
        assertFalse(ranAfterDestroy.get())
    }

    @Test
    fun asyncResultHelpersNeverInvokeSuccessOrErrorAfterDestroy() {
        val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
        val aliveResult = RecordingMethodResult()
        coordinator.postSuccess(aliveResult, "ok-while-alive")
        Shadows.shadowOf(Looper.getMainLooper()).idle()
        assertEquals(listOf<Any?>("ok-while-alive"), aliveResult.successes)

        val queuedBeforeDestroy = RecordingMethodResult()
        coordinator.postSuccess(queuedBeforeDestroy, "queued-before-destroy")
        coordinator.postError(queuedBeforeDestroy, "err", "msg")

        coordinator.destroy()
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertTrue(queuedBeforeDestroy.successes.isEmpty())
        assertTrue(queuedBeforeDestroy.errors.isEmpty())

        val afterDestroyResult = RecordingMethodResult()
        coordinator.deliverSuccess(afterDestroyResult, "late-success")
        coordinator.deliverError(afterDestroyResult, "late_err", "late")
        coordinator.postSuccess(afterDestroyResult, "late-posted-success")
        coordinator.postError(afterDestroyResult, "late_posted_err", "late")
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertTrue(afterDestroyResult.successes.isEmpty())
        assertTrue(afterDestroyResult.errors.isEmpty())
    }

    @Test
    fun repeatedActivityRecreationCyclesDetachCleanlyWithoutExceptions() {
        val messenger = TrackingMessenger()
        val channelNames = listOf(
            "dev.bistre.app/power_guard",
            "dev.bistre.app/vault_key",
            "dev.bistre.app/termux",
            "bistre/desktop_host",
            "bistre/phone_use",
        )
        repeat(10) { cycle ->
            val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
            for (name in channelNames) {
                coordinator.registerChannel(name, MethodChannel(messenger.proxy, name)) { _, res ->
                    res.success(cycle)
                }
            }
            val pendingResult = RecordingMethodResult()
            coordinator.executeIo {
                coordinator.postSuccess(pendingResult, "cycle-$cycle")
            }
            coordinator.destroy()
            coordinator.executeIo {
                coordinator.postSuccess(pendingResult, "late-$cycle")
            }
            Shadows.shadowOf(Looper.getMainLooper()).idle()
            for (name in channelNames) {
                assertNull(messenger.handlers[name])
            }
        }
    }

    @Test
    fun defaultIoPoolAllowsCoreThreadTimeoutWithinIdleWindow() {
        val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
        try {
            val pool = coordinator.defaultIoPoolForTest
            assertTrue("Idle bistre-android-io threads must time out to save PSS", pool.allowsCoreThreadTimeOut())
            assertEquals(AndroidLifecycleCoordinator.STARTUP_POOL_SIZE, pool.corePoolSize)
            assertEquals(AndroidLifecycleCoordinator.STARTUP_POOL_SIZE, pool.maximumPoolSize)
            assertTrue(
                "Keep-alive must be <= 3s so idle threads exit before 10s PSS capture",
                pool.getKeepAliveTime(TimeUnit.SECONDS) <= 3L,
            )
            val priority = coordinator.submitIo(Callable { Thread.currentThread().priority })?.get(3, TimeUnit.SECONDS)
            assertEquals(
                "bistre-android-io must run at foreground startup priority instead of Thread.MIN_PRIORITY",
                AndroidLifecycleCoordinator.STARTUP_THREAD_PRIORITY,
                priority,
            )
            assertTrue(
                "Startup pool priority must be at least Thread.NORM_PRIORITY",
                (priority ?: 0) >= Thread.NORM_PRIORITY,
            )
        } finally {
            coordinator.destroy()
        }
    }

    @Test
    fun startupPoolRunsTwoTasksInParallelAndSupplyIoAsyncReturnsNullAfterDestroy() {
        val coordinator = AndroidLifecycleCoordinator(Handler(Looper.getMainLooper()))
        try {
            val bothEntered = CountDownLatch(2)
            val first = coordinator.supplyIoAsync {
                bothEntered.countDown()
                assertTrue("First task must overlap with second task", bothEntered.await(3, TimeUnit.SECONDS))
                "native_lib"
            }
            val second = coordinator.supplyIoAsync {
                bothEntered.countDown()
                assertTrue("Second task must overlap with first task", bothEntered.await(3, TimeUnit.SECONDS))
                "vault_key"
            }
            val combined = first!!.thenCombine(second!!) { a, b -> "$a+$b" }
            assertEquals("native_lib+vault_key", combined.get(3, TimeUnit.SECONDS))
        } finally {
            coordinator.destroy()
        }
        assertNull(coordinator.supplyIoAsync { "after_destroy" })
    }
}
