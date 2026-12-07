package com.bitchat.android.experiment

import android.os.Build
import com.bitchat.android.mesh.FragmentManager
import com.bitchat.android.protocol.BinaryProtocol
import com.bitchat.android.protocol.HealthReportPayload
import com.bitchat.android.protocol.HealthStatus
import com.bitchat.android.service.HealthReportBroadcast
import com.bitchat.android.testsupport.RecordingResult
import io.flutter.plugin.common.MethodCall
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.RuntimeEnvironment
import org.robolectric.annotation.Config

/** Debug builds install the CSV recorder and the field screen's bridge methods (#70). */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.P], manifest = Config.NONE)
class ExperimentToolsDebugTest {

    @Test
    fun `install puts the event recorder behind the insertion points and registers the bridge`() {
        ExperimentTools.install(RuntimeEnvironment.getApplication())

        assertTrue(ExperimentTools.recorder is ExperimentEventRecorder)
        val handler = ExperimentTools.bridgeHandlers().single()
        assertTrue(handler is ExperimentBridge)

        val result = RecordingResult()
        handler.handle(MethodCall(ExperimentBridge.METHOD_START_SENDER, mapOf(
            "device" to 1, "count" to 1, "intervalMs" to 0, "ttl" to 3, "startAt" to null, "status" to "安全"
        )), result)
        assertEquals("without the mesh service there is no sender", listOf("error:SERVICE_NOT_READY"), result.calls)
    }

    @Test
    fun `experiment sender emits version 4 with keyId 0 and the same 512-byte BLE size as a real report`() {
        val plan = ExperimentPlan(
            handle = ExperimentHandles.forDevice(3),
            status = HealthStatus.SEVERE,
            count = 1,
            intervalMs = 0L,
            ttl = 3,
            startAt = null
        )
        val pts = 1_700_000_000_000L

        val first = experimentHealthReportPayload(plan, pts)
        val second = experimentHealthReportPayload(plan, pts)

        assertEquals(HealthReportPayload.VERSION.toByte(), first[0])
        assertEquals(HealthReportPayload.MIN_ENCODED_SIZE, first.size)
        val decoded = HealthReportPayload.decode(first)!!
        assertEquals("ee0000000003", decoded.reporterHandle)
        assertEquals(HealthStatus.SEVERE, decoded.status)
        assertNull(decoded.location)
        assertEquals(false, decoded.sos)
        assertEquals(pts, decoded.reportTimeMillis)
        assertEquals(HealthReportPayload.ADMIN_ENVELOPE_BYTES, decoded.adminEnvelope.size)
        assertEquals(HealthReportPayload.ADMIN_ENVELOPE_NO_KEY_ID, decoded.adminEnvelope[0])
        assertFalse("每次產生的 keyId 0 Admin Envelope 應為亂數", first.contentEquals(second))

        // 加上簽章並補齊後與真實 Health Report 同樣是單一 512-byte 封包、不切段（ADR-0015）
        val packet = HealthReportBroadcast.packet("0102030405060708", first, plan.ttl.toUByte(), pts)
            .copy(signature = ByteArray(64) { 7 })
        val unpadded = BinaryProtocol.encode(packet, padding = false)!!
        val padded = BinaryProtocol.encode(packet, padding = true)!!
        assertTrue("未補齊前應 <= 496 bytes，實際 ${unpadded.size}", unpadded.size <= 496)
        assertEquals(512, padded.size)

        val fragmentManager = FragmentManager()
        try {
            assertEquals(1, fragmentManager.createFragments(packet).size)
        } finally {
            fragmentManager.shutdown()
        }
    }
}
