package dev.bistre.bistre_app

import android.accessibilityservice.AccessibilityService
import android.accessibilityservice.GestureDescription
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.res.Configuration
import android.graphics.Bitmap
import android.graphics.Path
import android.os.Build
import android.os.Bundle
import android.provider.Settings
import android.util.Base64
import android.view.Display
import android.view.accessibility.AccessibilityEvent
import android.view.accessibility.AccessibilityNodeInfo
import java.io.ByteArrayOutputStream
import java.util.concurrent.LinkedBlockingQueue
import java.util.concurrent.ThreadPoolExecutor
import java.util.concurrent.TimeUnit

/**
 * Opt-in Android AccessibilityService powering Bistre Phone use.
 * Every action is explicitly approved in Rust before this bridge is called, and screenshots
 * are downscaled to <= 1280 px on the long edge and returned transiently (never saved to disk).
 */
class BistrePhoneUseService : AccessibilityService() {
    private data class ScaleInfo(
        val physW: Int,
        val physH: Int,
        val scaledW: Int,
        val scaledH: Int,
    )

    private val executorLazy = lazy(LazyThreadSafetyMode.SYNCHRONIZED) {
        ThreadPoolExecutor(
            1,
            1,
            IDLE_EXECUTOR_KEEP_ALIVE_SECONDS,
            TimeUnit.SECONDS,
            LinkedBlockingQueue(),
        ) { r ->
            Thread(r, "bistre-phone-use").apply { isDaemon = true }
        }.apply {
            allowCoreThreadTimeOut(true)
        }
    }
    private val executor: ThreadPoolExecutor
        get() = executorLazy.value
    @Volatile
    private var lastScale: ScaleInfo? = null

    private fun computeScaleFromDisplayMetrics(): ScaleInfo {
        val dm = resources.displayMetrics
        val pw = dm.widthPixels.coerceAtLeast(1)
        val ph = dm.heightPixels.coerceAtLeast(1)
        val longEdge = maxOf(pw, ph)
        return if (longEdge > MAX_SCREENSHOT_EDGE) {
            val ratio = MAX_SCREENSHOT_EDGE.toFloat() / longEdge.toFloat()
            ScaleInfo(
                physW = pw,
                physH = ph,
                scaledW = (pw * ratio).toInt().coerceAtLeast(1),
                scaledH = (ph * ratio).toInt().coerceAtLeast(1),
            )
        } else {
            ScaleInfo(pw, ph, pw, ph)
        }
    }

    private fun currentScale(): ScaleInfo {
        lastScale?.let { return it }
        return computeScaleFromDisplayMetrics()
    }

    override fun onConfigurationChanged(newConfig: Configuration) {
        super.onConfigurationChanged(newConfig)
        // Recompute coordinate scaling immediately on rotation or split-screen resize.
        lastScale = computeScaleFromDisplayMetrics()
    }

    private fun rescalePoint(x: Float, y: Float): Pair<Float, Float> {
        val s = currentScale()
        val px = (x * s.physW.toFloat() / s.scaledW.toFloat()).coerceIn(0f, (s.physW - 1).toFloat())
        val py = (y * s.physH.toFloat() / s.scaledH.toFloat()).coerceIn(0f, (s.physH - 1).toFloat())
        return Pair(px, py)
    }

    private fun rescaleDelta(dx: Float, dy: Float): Pair<Float, Float> {
        val s = currentScale()
        return Pair(
            dx * s.physW.toFloat() / s.scaledW.toFloat(),
            dy * s.physH.toFloat() / s.scaledH.toFloat(),
        )
    }

    override fun onServiceConnected() {
        super.onServiceConnected()
        instance = this
    }

    override fun onAccessibilityEvent(event: AccessibilityEvent?) {
        // Passive: actions are driven strictly on explicit user-approved requests.
    }

    override fun onInterrupt() {}

    override fun onDestroy() {
        if (instance === this) {
            instance = null
        }
        if (executorLazy.isInitialized()) {
            executorLazy.value.shutdownNow()
        }
        super.onDestroy()
    }

    fun executeAction(
        args: Map<String, Any?>,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        val action = (args["action"] as? String)?.trim().orEmpty()
        when (action) {
            "screenshot" -> captureScreenshot(callback)
            "click" -> dispatchTap(
                (args["x"] as? Number)?.toFloat() ?: 0f,
                (args["y"] as? Number)?.toFloat() ?: 0f,
                doubleTap = false,
                callback = callback,
            )
            "double_click" -> dispatchTap(
                (args["x"] as? Number)?.toFloat() ?: 0f,
                (args["y"] as? Number)?.toFloat() ?: 0f,
                doubleTap = true,
                callback = callback,
            )
            "scroll" -> {
                val rawX = (args["x"] as? Number)?.toFloat() ?: 0f
                val rawY = (args["y"] as? Number)?.toFloat() ?: 0f
                val rawDx = (args["delta_x"] as? Number)?.toFloat() ?: 0f
                val rawDy = (args["delta_y"] as? Number)?.toFloat() ?: 0f
                val (px, py) = rescalePoint(rawX, rawY)
                val (pdx, pdy) = rescaleDelta(rawDx, rawDy)
                val s = currentScale()
                val endX = (px - pdx).coerceIn(0f, (s.physW - 1).toFloat())
                val endY = (py - pdy).coerceIn(0f, (s.physH - 1).toFloat())
                val path = Path().apply {
                    moveTo(px, py)
                    lineTo(endX, endY)
                }
                val gesture = GestureDescription.Builder()
                    .addStroke(GestureDescription.StrokeDescription(path, 0L, 220L))
                    .build()
                val dispatched = dispatchGesture(gesture, object : GestureResultCallback() {
                    override fun onCompleted(gestureDescription: GestureDescription?) {
                        callback(mapOf("ok" to true, "outputText" to "Scrolled at ($rawX, $rawY)."))
                    }
                    override fun onCancelled(gestureDescription: GestureDescription?) {
                        callback(mapOf("ok" to false, "outputText" to "Scroll gesture cancelled."))
                    }
                }, null)
                if (!dispatched) {
                    callback(mapOf("ok" to false, "outputText" to "Scroll gesture dispatch refused."))
                }
            }
            "type" -> {
                val text = (args["text"] as? String)?.take(4000).orEmpty()
                val focused = findFocus(AccessibilityNodeInfo.FOCUS_INPUT)
                if (focused == null) {
                    callback(mapOf("ok" to false, "outputText" to "No focused text field."))
                    return
                }
                val b = Bundle().apply {
                    putCharSequence(AccessibilityNodeInfo.ACTION_ARGUMENT_SET_TEXT_CHARSEQUENCE, text)
                }
                val ok = focused.performAction(AccessibilityNodeInfo.ACTION_SET_TEXT, b)
                callback(mapOf("ok" to ok, "outputText" to if (ok) "Typed text." else "Set text failed."))
            }
            "key" -> {
                val key = (args["key"] as? String)?.trim()?.lowercase().orEmpty()
                val global = when (key) {
                    "back" -> GLOBAL_ACTION_BACK
                    "home" -> GLOBAL_ACTION_HOME
                    "recents" -> GLOBAL_ACTION_RECENTS
                    "notifications" -> GLOBAL_ACTION_NOTIFICATIONS
                    else -> null
                }
                if (global == null) {
                    callback(mapOf("ok" to false, "outputText" to "Unsupported Android key: $key"))
                    return
                }
                val ok = performGlobalAction(global)
                callback(mapOf("ok" to ok, "outputText" to if (ok) "Performed $key." else "Key action failed."))
            }
            else -> callback(mapOf("ok" to false, "outputText" to "Unsupported Phone use action: $action"))
        }
    }

    private fun dispatchTap(
        x: Float,
        y: Float,
        doubleTap: Boolean,
        callback: (Map<String, Any?>) -> Unit,
    ) {
        val (px, py) = rescalePoint(x, y)
        val builder = GestureDescription.Builder()
        val p1 = Path().apply { moveTo(px, py) }
        builder.addStroke(GestureDescription.StrokeDescription(p1, 0L, 60L))
        if (doubleTap) {
            val p2 = Path().apply { moveTo(px, py) }
            builder.addStroke(GestureDescription.StrokeDescription(p2, 120L, 60L))
        }
        val dispatched = dispatchGesture(builder.build(), object : GestureResultCallback() {
            override fun onCompleted(gestureDescription: GestureDescription?) {
                callback(mapOf("ok" to true, "outputText" to "Tapped ($x, $y)."))
            }
            override fun onCancelled(gestureDescription: GestureDescription?) {
                callback(mapOf("ok" to false, "outputText" to "Tap gesture cancelled."))
            }
        }, null)
        if (!dispatched) {
            callback(mapOf("ok" to false, "outputText" to "Tap gesture dispatch refused."))
        }
    }

    private fun captureScreenshot(callback: (Map<String, Any?>) -> Unit) {
        if (Build.VERSION.SDK_INT < Build.VERSION_CODES.R) {
            callback(mapOf("ok" to false, "outputText" to "Screenshots require Android 11 or newer."))
            return
        }
        takeScreenshot(Display.DEFAULT_DISPLAY, executor, object : TakeScreenshotCallback {
            override fun onSuccess(screenshot: ScreenshotResult) {
                val hw = Bitmap.wrapHardwareBuffer(screenshot.hardwareBuffer, screenshot.colorSpace)
                screenshot.hardwareBuffer.close()
                if (hw == null) {
                    callback(mapOf("ok" to false, "outputText" to "Screenshot buffer empty."))
                    return
                }
                val soft = hw.copy(Bitmap.Config.ARGB_8888, false)
                hw.recycle()
                if (soft == null) {
                    callback(mapOf("ok" to false, "outputText" to "Screenshot bitmap copy failed."))
                    return
                }
                val longEdge = maxOf(soft.width, soft.height)
                val scaled = if (longEdge > MAX_SCREENSHOT_EDGE) {
                    val ratio = MAX_SCREENSHOT_EDGE.toFloat() / longEdge.toFloat()
                    Bitmap.createScaledBitmap(
                        soft,
                        (soft.width * ratio).toInt().coerceAtLeast(1),
                        (soft.height * ratio).toInt().coerceAtLeast(1),
                        true,
                    )
                } else {
                    soft
                }
                val w = scaled.width
                val h = scaled.height
                lastScale = ScaleInfo(soft.width, soft.height, w, h)
                val baos = ByteArrayOutputStream()
                scaled.compress(Bitmap.CompressFormat.PNG, 100, baos)
                if (scaled !== soft) scaled.recycle()
                soft.recycle()
                val b64 = Base64.encodeToString(baos.toByteArray(), Base64.NO_WRAP)
                callback(
                    mapOf(
                        "ok" to true,
                        "outputText" to "Captured ${w}x${h} phone screenshot.",
                        "imageBase64" to b64,
                    ),
                )
            }

            override fun onFailure(errorCode: Int) {
                callback(mapOf("ok" to false, "outputText" to "Screenshot failed (code $errorCode)."))
            }
        })
    }

    companion object {
        private const val IDLE_EXECUTOR_KEEP_ALIVE_SECONDS = 5L
        private const val MAX_SCREENSHOT_EDGE = 1280
        private const val EXTRA_FRAGMENT_ARG_KEY = ":settings:fragment_args_key"
        private const val EXTRA_SHOW_FRAGMENT_ARGS = ":settings:show_fragment_args"

        @Volatile
        var instance: BistrePhoneUseService? = null

        fun isEnabledInSettings(context: Context): Boolean {
            if (instance != null) return true
            val enabled = runCatching {
                Settings.Secure.getString(
                    context.contentResolver,
                    Settings.Secure.ENABLED_ACCESSIBILITY_SERVICES,
                )
            }.getOrNull().orEmpty()
            if (enabled.isEmpty()) return false
            val component = ComponentName(context, BistrePhoneUseService::class.java)
            val full = component.flattenToString()
            val short = component.flattenToShortString()
            return enabled.split(':').any { it.equals(full, ignoreCase = true) || it.equals(short, ignoreCase = true) }
        }

        /**
         * Opens Android Accessibility Settings with standard AOSP highlight extras pointing
         * directly at Bistre's service, falling back to the top-level Accessibility screen.
         */
        fun openAccessibilitySettings(context: Context): Boolean {
            val component = ComponentName(context, BistrePhoneUseService::class.java).flattenToString()
            val args = Bundle().apply {
                putString(EXTRA_FRAGMENT_ARG_KEY, component)
            }
            val targeted = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
                putExtra(EXTRA_FRAGMENT_ARG_KEY, component)
                putExtra(EXTRA_SHOW_FRAGMENT_ARGS, args)
            }
            if (runCatching { context.startActivity(targeted); true }.getOrDefault(false)) {
                return true
            }
            val fallback = Intent(Settings.ACTION_ACCESSIBILITY_SETTINGS).apply {
                addFlags(Intent.FLAG_ACTIVITY_NEW_TASK)
            }
            return runCatching { context.startActivity(fallback); true }.getOrDefault(false)
        }
    }
}
