package com.bitchat.android.flutter

import android.Manifest
import android.app.NotificationManager
import android.os.Build
import com.bitchat.android.protocol.AdminEnvelopeSealer
import com.bitchat.android.protocol.HealthReportPayload
import com.bitchat.android.service.MeshServicePreferences
import com.bitchat.android.testsupport.FakeAndroidKeyStore
import com.bitchat.android.testsupport.RecordingResult
import com.bitchat.android.testsupport.TestAdminEnvelopeOpener
import com.bitchat.android.testsupport.hex
import io.flutter.plugin.common.BinaryMessenger
import io.flutter.plugin.common.MethodCall
import kotlinx.coroutines.CoroutineDispatcher
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.Job
import kotlinx.coroutines.Runnable
import kotlinx.coroutines.test.StandardTestDispatcher
import org.junit.After
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertSame
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.mockito.kotlin.mock
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.Shadows.shadowOf
import org.robolectric.annotation.Config
import kotlin.coroutines.CoroutineContext

/**
 * The system half of the bridge keeps the encrypted identity store (keystore and disk) off the
 * main thread: it is not opened while the engine is set up, and `isRegistered` reads it on the I/O
 * dispatcher before answering.
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.P], manifest = Config.NONE)
class BitchatFlutterChannelsTest {

    private val main = StandardTestDispatcher()
    private val io = CountingDispatcher(StandardTestDispatcher(main.scheduler))
    private var channels: BitchatFlutterChannels? = null

    @After
    fun tearDown() {
        channels?.destroy()
        FakeAndroidKeyStore.uninstall()
    }

    @Test
    fun `setting up the channels opens no identity store`() {
        // Robolectric has no AndroidKeyStore: opening the encrypted identity store here would throw.
        channels = newChannels()
    }

    @Test
    fun `isRegistered is answered once the identity store was read on the I-O dispatcher`() {
        FakeAndroidKeyStore.install()
        val channels = newChannels().also { channels = it }
        val result = RecordingResult()

        val claimed = channels.handle(MethodCall("isRegistered", null), result)

        assertTrue(claimed)
        assertEquals("not answered from the main thread's call", emptyList<String>(), result.calls)
        main.scheduler.advanceUntilIdle()
        assertTrue("read on the I/O dispatcher", io.dispatches > 0)
        // A fresh store holds no identity yet.
        assertEquals(listOf("success:false"), result.calls)
    }

    @Test
    fun `getSigningPublicKey answers the signing key the mesh service announces`() {
        val key = ByteArray(32) { it.toByte() }
        val channels = newChannels(signingPublicKey = { key }).also { channels = it }
        val result = RecordingResult()

        assertTrue(channels.handle(MethodCall("getSigningPublicKey", null), result))

        assertSame(key, result.values.single())
    }

    @Test
    fun `getSigningPublicKey without a mesh service is SERVICE_NOT_READY`() {
        val channels = newChannels(signingPublicKey = { null }).also { channels = it }
        val result = RecordingResult()

        assertTrue(channels.handle(MethodCall("getSigningPublicKey", null), result))

        assertEquals(listOf("error:SERVICE_NOT_READY"), result.calls)
    }

    /**
     * `notificationGranted` decides whether the home screen shows the Admin Notice card in place of
     * notifications (#142), so it must say whether a notification can be posted at all: on this
     * Android version there is no POST_NOTIFICATIONS, but the App's notifications can be off.
     */
    @Test
    fun `notificationGranted is false while the App's notifications are switched off`() {
        val notifications = shadowOf(RuntimeEnvironment.getApplication().getSystemService(NotificationManager::class.java))
        val channels = newChannels().also { channels = it }
        fun notificationGranted(): Any? {
            val result = RecordingResult()
            channels.handle(MethodCall("getSystemStatus", null), result)
            return (result.values.single() as Map<*, *>)["notificationGranted"]
        }

        notifications.setNotificationsEnabled(false)
        assertEquals(false, notificationGranted())
        notifications.setNotificationsEnabled(true)
        assertEquals(true, notificationGranted())
    }

    @Test
    fun `system status says why the mesh would not keep running in the background`() {
        val app = RuntimeEnvironment.getApplication()
        MeshServicePreferences.init(app)
        val channels = newChannels().also { channels = it }

        // Robolectric grants no permissions; before Android 12 the service needs location.
        MeshServicePreferences.setBackgroundEnabled(true)
        val missing = systemStatus(channels)
        assertEquals("permissionsMissing", missing["backgroundOperation"])
        assertEquals("location", missing["backgroundPermission"])

        MeshServicePreferences.setBackgroundEnabled(false)
        val disabled = systemStatus(channels)
        assertEquals("backgroundDisabled", disabled["backgroundOperation"])
        assertNull(disabled["backgroundPermission"])

        shadowOf(app).grantPermissions(Manifest.permission.ACCESS_FINE_LOCATION)
        MeshServicePreferences.setBackgroundEnabled(true)
        assertEquals("notRunning", systemStatus(channels)["backgroundOperation"])
    }

    @Test
    fun `sendHealthReport seals Admin Envelope and reuses it across identical calls`() {
        val sentPayloads = mutableListOf<ByteArray>()
        val channels = newChannels(
            adminEnvelopeSealer = AdminEnvelopeSealer(keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 }),
            broadcastHealthReport = { payload ->
                sentPayloads += payload
                true
            }
        ).also { channels = it }

        val envelopeMap = mapOf<String, Any?>(
            "uid" to "uid-alice",
            "name" to "陳小明",
            "area" to "台北市大安區",
            "phone" to "0912345678",
            "bloodType" to "A 型",
            "medicalInfo" to "",
            "emergencyContactName" to "陳大明",
            "emergencyContactPhone" to "0987654321",
            "emergencyContactRelation" to "父親",
            "survey" to null
        )
        val args = mapOf<String, Any?>(
            "reporterHandle" to "abcdef012345",
            "status" to "未宣告",
            "lat" to 25.033,
            "lng" to 121.5654,
            "sos" to true,
            "reportTimeMs" to 1_700_000_000_000L,
            "adminEnvelope" to envelopeMap
        )

        val firstResult = RecordingResult()
        assertTrue(channels.handle(MethodCall("sendHealthReport", args), firstResult))
        assertEquals(listOf("success:true"), firstResult.calls)

        val secondResult = RecordingResult()
        assertTrue(channels.handle(MethodCall("sendHealthReport", args + ("reportTimeMs" to 1_700_000_060_000L)), secondResult))
        assertEquals(listOf("success:true"), secondResult.calls)

        val thirdResult = RecordingResult()
        assertTrue(
            channels.handle(
                MethodCall("sendHealthReport", args + ("adminEnvelope" to (envelopeMap + ("name" to "陳小華")))),
                thirdResult
            )
        )
        assertEquals(listOf("success:true"), thirdResult.calls)

        assertEquals(3, sentPayloads.size)
        val firstDecoded = HealthReportPayload.decode(sentPayloads[0])!!
        val secondDecoded = HealthReportPayload.decode(sentPayloads[1])!!
        val thirdDecoded = HealthReportPayload.decode(sentPayloads[2])!!

        assertArrayEquals(firstDecoded.adminEnvelope, secondDecoded.adminEnvelope)
        assertFalse(firstDecoded.adminEnvelope.contentEquals(thirdDecoded.adminEnvelope))

        val openedFirst = TestAdminEnvelopeOpener.open(firstDecoded.adminEnvelope, hex("abcdef012345"))
        assertEquals("uid-alice", openedFirst.uid)
        assertEquals("陳小明", openedFirst.name)
        val openedThird = TestAdminEnvelopeOpener.open(thirdDecoded.adminEnvelope, hex("abcdef012345"))
        assertEquals("陳小華", openedThird.name)
    }

    @Test
    fun `sendHealthReport without adminEnvelope returns INVALID_FORMAT`() {
        val channels = newChannels(broadcastHealthReport = { true }).also { channels = it }
        val result = RecordingResult()
        val args = mapOf<String, Any?>(
            "reporterHandle" to "abcdef012345",
            "status" to "安全",
            "sos" to false,
            "reportTimeMs" to 1_700_000_000_000L
        )

        assertTrue(channels.handle(MethodCall("sendHealthReport", args), result))
        assertEquals(listOf("error:INVALID_FORMAT"), result.calls)
    }

    private fun systemStatus(channels: BitchatFlutterChannels): Map<*, *> {
        val result = RecordingResult()
        assertTrue(channels.handle(MethodCall("getSystemStatus", null), result))
        return result.values.single() as Map<*, *>
    }

    private fun newChannels(
        signingPublicKey: () -> ByteArray? = { null },
        adminEnvelopeSealer: AdminEnvelopeSealer = AdminEnvelopeSealer(),
        broadcastHealthReport: (ByteArray) -> Boolean = { false }
    ) = BitchatFlutterChannels(
        context = RuntimeEnvironment.getApplication(),
        messenger = mock<BinaryMessenger>(),
        scope = CoroutineScope(main + Job()),
        ioDispatcher = io,
        signingPublicKey = signingPublicKey,
        adminEnvelopeSealer = adminEnvelopeSealer,
        broadcastHealthReport = broadcastHealthReport
    )

    /** [delegate], counting the work dispatched to it. */
    private class CountingDispatcher(private val delegate: CoroutineDispatcher) : CoroutineDispatcher() {
        var dispatches = 0
            private set

        override fun dispatch(context: CoroutineContext, block: Runnable) {
            dispatches++
            delegate.dispatch(context, block)
        }
    }
}
