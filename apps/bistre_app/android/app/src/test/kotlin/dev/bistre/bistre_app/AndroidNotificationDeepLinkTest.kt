package dev.bistre.bistre_app

import android.Manifest
import android.app.Application
import android.app.NotificationManager
import android.content.Context
import android.content.Intent
import android.os.Looper
import androidx.core.app.NotificationCompat
import androidx.test.core.app.ApplicationProvider
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotEquals
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.lang.reflect.Proxy
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AndroidNotificationDeepLinkTest {
    private data class RecordedCall(val channel: String, val call: MethodCall)

    private fun recordingChannel(
        channelName: String,
        recorded: MutableList<RecordedCall>,
        replySuccess: Boolean = true,
    ): MethodChannel {
        val messenger = Proxy.newProxyInstance(
            BinaryMessenger::class.java.classLoader,
            arrayOf(BinaryMessenger::class.java),
        ) { _, method, args ->
            if (method.name == "send" && args != null && args.size >= 2) {
                val ch = args[0] as String
                val buf = args[1] as? ByteBuffer
                if (buf != null) {
                    buf.rewind()
                    recorded.add(RecordedCall(ch, StandardMethodCodec.INSTANCE.decodeMethodCall(buf)))
                }
                if (args.size >= 3 && args[2] is BinaryMessenger.BinaryReply) {
                    val reply = args[2] as BinaryMessenger.BinaryReply
                    if (replySuccess) {
                        val env = StandardMethodCodec.INSTANCE.encodeSuccessEnvelope(null)
                        env.rewind()
                        reply.reply(env)
                    } else {
                        reply.reply(null)
                    }
                }
            }
            null
        } as BinaryMessenger
        return MethodChannel(messenger, channelName)
    }

    private fun grantNotifications() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        Shadows.shadowOf(app).grantPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val nm = app.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        Shadows.shadowOf(nm).setNotificationsEnabled(true)
    }

    @Test
    fun showNotificationRouterForwardsUrgencyAndThreadId() {
        grantNotifications()
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        val handlers = mutableMapOf<String, BinaryMessenger.BinaryMessageHandler>()
        val messenger = Proxy.newProxyInstance(
            BinaryMessenger::class.java.classLoader,
            arrayOf(BinaryMessenger::class.java),
        ) { _, method, args ->
            if (method.name == "setMessageHandler" && args != null && args.size >= 2) {
                val ch = args[0] as String
                val handler = args[1] as? BinaryMessenger.BinaryMessageHandler
                if (handler == null) handlers.remove(ch) else handlers[ch] = handler
            }
            null
        } as BinaryMessenger

        activity.registerMethodChannels(messenger)
        val handler = handlers[AndroidHostContract.DESKTOP_HOST_CHANNEL]
        assertNotNull(handler)

        val encoded = StandardMethodCodec.INSTANCE.encodeMethodCall(
            MethodCall(
                "showNotification",
                mapOf(
                    "title" to "Bistre",
                    "body" to "Spec: Approve tool",
                    "playSound" to true,
                    "urgency" to "critical",
                    "threadId" to "thread-42",
                ),
            ),
        )
        encoded.rewind()
        var replyValue: Any? = null
        handler!!.onMessage(encoded) { replyBuf ->
            if (replyBuf != null) {
                replyBuf.rewind()
                replyValue = StandardMethodCodec.INSTANCE.decodeEnvelope(replyBuf)
            }
        }
        assertEquals(true, replyValue)

        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val posted = Shadows.shadowOf(nm).allNotifications
        assertEquals(1, posted.size)
        val notif = posted[0]
        @Suppress("DEPRECATION")
        assertEquals(NotificationCompat.PRIORITY_HIGH, notif.priority)
        val savedIntent = Shadows.shadowOf(notif.contentIntent).savedIntent
        assertEquals(
            "thread-42",
            savedIntent.getStringExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID),
        )
    }

    @Test
    fun urgencyPriorityAndThreadScopedPendingIntentsAreDistinct() {
        grantNotifications()
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()

        assertTrue(
            activity.showCompletionNotification(
                title = "Bistre",
                body = "Thread A: Reply ready",
                playSound = false,
                urgency = "normal",
                threadId = "thread-a",
            ),
        )
        assertTrue(
            activity.showCompletionNotification(
                title = "Bistre",
                body = "Thread B: Action needed",
                playSound = true,
                urgency = "critical",
                threadId = "thread-b",
            ),
        )

        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        val posted = Shadows.shadowOf(nm).allNotifications
        assertEquals(2, posted.size)

        val byThread = posted.associateBy {
            Shadows.shadowOf(it.contentIntent).savedIntent
                .getStringExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID)
        }
        val notifA = byThread["thread-a"]
        val notifB = byThread["thread-b"]
        assertNotNull(notifA)
        assertNotNull(notifB)

        @Suppress("DEPRECATION")
        assertEquals(NotificationCompat.PRIORITY_DEFAULT, notifA!!.priority)
        @Suppress("DEPRECATION")
        assertEquals(NotificationCompat.PRIORITY_HIGH, notifB!!.priority)
        assertNotEquals(
            Shadows.shadowOf(notifA.contentIntent).requestCode,
            Shadows.shadowOf(notifB.contentIntent).requestCode,
        )
    }

    @Test
    fun showCompletionNotificationFailsClosedWithoutPostNotificationsPermission() {
        val app = ApplicationProvider.getApplicationContext<Application>()
        Shadows.shadowOf(app).denyPermissions(Manifest.permission.POST_NOTIFICATIONS)
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()

        val shown = activity.showCompletionNotification(
            title = "Bistre",
            body = "Spec: Reply ready",
            playSound = true,
            urgency = "critical",
            threadId = "thread-denied",
        )

        assertFalse(shown)
        val nm = activity.getSystemService(Context.NOTIFICATION_SERVICE) as NotificationManager
        assertTrue(Shadows.shadowOf(nm).allNotifications.isEmpty())
    }

    @Test
    fun coldStartOpenThreadIntentBuffersHandoffUntilConsumed() {
        val launchIntent = Intent().putExtra(
            AndroidHostContract.EXTRA_OPEN_THREAD_ID,
            "thread-cold-1",
        )
        val activity = Robolectric.buildActivity(MainActivity::class.java, launchIntent).get()
        activity.setHostChannelForTest(null)

        assertTrue(activity.handleIncomingOpenThreadIntent(launchIntent))
        assertFalse(launchIntent.hasExtra(AndroidHostContract.EXTRA_OPEN_THREAD_ID))

        val handoffs = activity.consumePendingHandoffs()
        assertEquals(1, handoffs.size)
        val handoff = handoffs[0]
        assertEquals(AndroidHostContract.HANDOFF_KIND_OPEN_THREAD, handoff[AndroidHostContract.HANDOFF_KEY_KIND])
        @Suppress("UNCHECKED_CAST")
        val payload = handoff[AndroidHostContract.HANDOFF_KEY_PAYLOAD] as? Map<String, String>
        assertNotNull(payload)
        assertEquals("thread-cold-1", payload!![AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID])
        assertTrue(activity.consumePendingHandoffs().isEmpty())
    }

    @Test
    fun warmStartNewIntentEmitsOnOpenThreadAndClearsPendingOnAck() {
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        val recorded = mutableListOf<RecordedCall>()
        activity.setHostChannelForTest(
            recordingChannel(AndroidHostContract.DESKTOP_HOST_CHANNEL, recorded, replySuccess = true),
        )
        val tapIntent = Intent().putExtra(
            AndroidHostContract.EXTRA_OPEN_THREAD_ID,
            "thread-warm-9",
        )

        activity.handleIncomingOpenThreadIntent(tapIntent)
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, recorded.size)
        assertEquals(AndroidHostContract.DESKTOP_HOST_CHANNEL, recorded[0].channel)
        assertEquals(AndroidHostContract.CALLBACK_OPEN_THREAD, recorded[0].call.method)
        @Suppress("UNCHECKED_CAST")
        val payload = recorded[0].call.arguments as? Map<String, Any?>
        assertNotNull(payload)
        assertTrue(payload!!.containsKey(AndroidHostContract.HANDOFF_KEY_ID))
        assertEquals(
            "thread-warm-9",
            payload[AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID],
        )
        assertTrue(activity.consumePendingHandoffs().isEmpty())
    }
}
