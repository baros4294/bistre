package dev.bistre.bistre_app

import android.content.Intent
import android.os.Looper
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import io.flutter.plugin.common.MethodChannel
import io.flutter.plugin.common.StandardMethodCodec
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.Shadows
import org.robolectric.annotation.Config
import java.io.File
import java.lang.reflect.Proxy
import java.nio.ByteBuffer

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AndroidHostContractTest {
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

    @Test
    fun coldStartShareIntentIsBufferedUntilDartConsumesIt() {
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        activity.setHostChannelForTest(null)
        val shareIntent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, "Cold-start shared snippet")
        }

        activity.handleIncomingShareIntent(shareIntent)

        assertEquals("Cold-start shared snippet", activity.consumePendingSharedText())
        assertNull(activity.consumePendingSharedText())
    }

    @Test
    fun warmStartShareIntentInvokesOnSharedTextAndClearsPendingOnSuccess() {
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        val recorded = mutableListOf<RecordedCall>()
        activity.setHostChannelForTest(
            recordingChannel(AndroidHostContract.DESKTOP_HOST_CHANNEL, recorded, replySuccess = true),
        )
        val shareIntent = Intent(Intent.ACTION_SEND).apply {
            type = "text/plain"
            putExtra(Intent.EXTRA_TEXT, "Warm-start shared snippet")
        }

        activity.handleIncomingShareIntent(shareIntent)
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, recorded.size)
        assertEquals(AndroidHostContract.DESKTOP_HOST_CHANNEL, recorded[0].channel)
        assertEquals(AndroidHostContract.CALLBACK_SHARED_TEXT, recorded[0].call.method)
        assertEquals("Warm-start shared snippet", recorded[0].call.arguments)
        assertNull("Pending shared text must clear after Dart acknowledges", activity.consumePendingSharedText())
    }

    @Test
    fun deliverPickerResultFallsBackToOnPendingPickerResultWithContractKeys() {
        val activity = Robolectric.buildActivity(MainActivity::class.java).get()
        val recorded = mutableListOf<RecordedCall>()
        activity.setHostChannelForTest(
            recordingChannel(AndroidHostContract.DESKTOP_HOST_CHANNEL, recorded),
        )

        activity.deliverPickerResult(null, AndroidHostContract.PICKER_KIND_FILE, "/data/user/0/note.md")
        Shadows.shadowOf(Looper.getMainLooper()).idle()

        assertEquals(1, recorded.size)
        assertEquals(AndroidHostContract.CALLBACK_PENDING_PICKER_RESULT, recorded[0].call.method)
        @Suppress("UNCHECKED_CAST")
        val payload = recorded[0].call.arguments as? Map<String, Any?>
        assertNotNull(payload)
        assertTrue(payload!!.keys.containsAll(AndroidHostContract.PENDING_PICKER_KEYS))
        assertTrue(payload.containsKey(AndroidHostContract.HANDOFF_KEY_ID))
        assertEquals(AndroidHostContract.PICKER_KIND_FILE, payload[AndroidHostContract.PICKER_KEY_KIND])
        assertEquals("/data/user/0/note.md", payload[AndroidHostContract.PICKER_KEY_PATH])
        assertTrue("Pending picker handoff must clear after Dart acknowledges", activity.consumePendingHandoffs().isEmpty())
    }

    @Test
    fun workspaceSyncReportMapKeysMatchContract() {
        val report = SafWorkspaceMirror.SyncReport(
            mirrorPath = "/tmp/mirror",
            createdCount = 1,
            updatedCount = 2,
            deletedCount = 0,
            skippedCount = 1,
            conflicts = listOf(SafWorkspaceMirror.SyncConflict("notes.md", "remote_modified")),
            error = null,
        )
        val map = report.toMap()
        assertEquals(AndroidHostContract.WORKSPACE_SYNC_REPORT_KEYS, map.keys)
        @Suppress("UNCHECKED_CAST")
        val conflicts = map[AndroidHostContract.SYNC_KEY_CONFLICTS] as List<Map<String, Any>>
        assertEquals(1, conflicts.size)
        assertEquals(
            setOf(AndroidHostContract.SYNC_CONFLICT_KEY_PATH, AndroidHostContract.SYNC_CONFLICT_KEY_REASON),
            conflicts[0].keys,
        )
    }

    @Test
    fun contractConstantsMatchDartAndroidHostContract() {
        val candidates = listOf(
            File("../lib/platform/android_host_contract.dart"),
            File("apps/bistre_app/lib/platform/android_host_contract.dart"),
            File("../../lib/platform/android_host_contract.dart"),
        )
        val dartFile = candidates.firstOrNull { it.exists() }
        assertNotNull("Could not locate android_host_contract.dart from ${File(".").absolutePath}", dartFile)
        val dartSrc = dartFile!!.readText()

        val requiredLiterals = buildList {
            add(AndroidHostContract.DESKTOP_HOST_CHANNEL)
            add(AndroidHostContract.POWER_GUARD_CHANNEL)
            add(AndroidHostContract.METHOD_CONSUME_PENDING_SHARED_TEXT)
            add(AndroidHostContract.METHOD_CONSUME_PENDING_HANDOFFS)
            add(AndroidHostContract.METHOD_WAIT_FOR_FIRST_FRAME_DISPLAYED)
            add(AndroidHostContract.METHOD_PLAY_NOTIFICATION_SOUND)
            add(AndroidHostContract.ARG_NOTIFICATION_SOUND_BYTES)
            add(AndroidHostContract.ARG_RESPECT_SYSTEM_QUIET)
            addAll(AndroidHostContract.BOOTSTRAP_PAYLOAD_KEYS)
            add(AndroidHostContract.METHOD_START_AGENT_SERVICE)
            add(AndroidHostContract.CALLBACK_POWER_EVENT)
            addAll(AndroidHostContract.DESKTOP_HOST_CALLBACKS)
            addAll(AndroidHostContract.HANDOFF_KEYS)
            addAll(AndroidHostContract.HANDOFF_KINDS)
            add(AndroidHostContract.HANDOFF_PAYLOAD_KEY_TEXT)
            add(AndroidHostContract.HANDOFF_PAYLOAD_KEY_THREAD_ID)
            addAll(AndroidHostContract.PENDING_PICKER_KEYS)
            addAll(AndroidHostContract.WORKSPACE_SYNC_REPORT_KEYS)
            add(AndroidHostContract.SYNC_CONFLICT_KEY_PATH)
            add(AndroidHostContract.SYNC_CONFLICT_KEY_REASON)
            addAll(AndroidHostContract.START_AGENT_SERVICE_ARGS)
        }
        for (literal in requiredLiterals) {
            assertTrue("Missing contract literal '$literal' in Dart contract", dartSrc.contains("'$literal'"))
        }
        assertFalse(
            "AndroidHostContract.DESKTOP_HOST_CALLBACKS must include onSharedText, onWorkspaceSyncResult, onPendingPickerResult",
            (setOf("onSharedText", "onWorkspaceSyncResult", "onPendingPickerResult") - AndroidHostContract.DESKTOP_HOST_CALLBACKS).isNotEmpty(),
        )
    }
}
