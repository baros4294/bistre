package dev.bistre.bistre_app

import android.app.Application
import android.app.Service
import androidx.test.core.app.ApplicationProvider
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Before
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.Robolectric
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

@RunWith(RobolectricTestRunner::class)
@Config(sdk = [35])
class AgentServiceTest {
    private lateinit var app: Application

    @Before
    fun setUp() {
        app = ApplicationProvider.getApplicationContext()
    }

    @Test
    fun nullIntentStopsWithoutLeaks() {
        val controller = Robolectric.buildService(BistreAgentService::class.java).create()
        val service = controller.get()
        val mode = service.onStartCommand(null, 0, 7)
        assertEquals(Service.START_NOT_STICKY, mode)
        assertFalse(BistreAgentService.isRunning)
        controller.destroy()
        assertFalse(BistreAgentService.isRunning)
    }

    @Test
    fun serviceLocksIdempotentRelease() {
        val resources = AgentServiceResources(
            context = app,
            mainHandler = android.os.Handler(android.os.Looper.getMainLooper()),
            isServiceRunning = { true },
        )
        resources.acquireLocks()
        assertTrue(resources.hasWakeLockForTest)
        assertTrue(resources.hasWifiLockForTest)
        resources.releaseLocks()
        assertFalse(resources.hasWakeLockForTest)
        assertFalse(resources.hasWifiLockForTest)
        resources.releaseLocks()
    }
}
