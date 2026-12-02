package com.bitchat.android.gateway

import android.os.Build
import com.bitchat.android.protocol.HealthReportPayload
import com.bitchat.android.protocol.HealthStatus
import com.bitchat.android.protocol.ReportLocation
import com.google.android.gms.tasks.TaskCompletionSource
import com.google.firebase.Timestamp
import com.google.firebase.firestore.Blob
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestoreException
import com.google.firebase.firestore.FirebaseFirestoreException.Code
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNull
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.IOException

/**
 * The thin Firestore adapter of the Gateway (#111, #165): the `mesh_reports` and
 * `mesh_report_receipts` documents match what `firestore.rules` accepts, both go out in one batch,
 * and Firestore's errors are sorted into success, PERMISSION_DENIED and transient. The real
 * Firestore write itself is left to the device acceptance tests.
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.P], manifest = Config.NONE)
class FirestoreMeshReportUploaderTest {

    private val raw = byteArrayOf(0x01, 0x30, 0x07)
    private val announce = byteArrayOf(0x01, 0x01, 0x07)
    private val envelope = ByteArray(HealthReportPayload.ADMIN_ENVELOPE_BYTES) { ((it * 7) and 0xFF).toByte() }
        .also { it[0] = 0x01 }

    @Test
    fun `the document carries exactly the 13 fields the rules accept`() {
        val document = meshReportDocument(report(), "uid-gateway")

        assertEquals(
            setOf(
                "schemaVersion", "reporterHandle", "status", "sos", "lat", "lng", "reportTime",
                "uploadedAt", "gatewayUid", "senderPeerId", "rawPacket", "announcement",
                "adminEnvelope"
            ),
            document.keys
        )
        assertEquals(3, document["schemaVersion"])
        assertEquals("abcdef012345", document["reporterHandle"])
        assertEquals("重傷", document["status"])
        assertEquals(true, document["sos"])
        assertEquals(25.0330, document["lat"])
        assertEquals(121.5654, document["lng"])
        assertEquals(Timestamp(1_700_000_000L, 0), document["reportTime"])
        assertEquals(FieldValue.serverTimestamp(), document["uploadedAt"])
        assertEquals("uid-gateway", document["gatewayUid"])
        assertEquals("0102030405060708", document["senderPeerId"])
        assertArrayEquals(raw, (document["rawPacket"] as Blob).toBytes())
        assertArrayEquals(announce, (document["announcement"] as Blob).toBytes())
        assertArrayEquals(envelope, (document["adminEnvelope"] as Blob).toBytes())
    }

    @Test
    fun `the receipt carries exactly reporterHandle and reportTime, with no gatewayUid`() {
        val report = report()
        val reportDoc = meshReportDocument(report, "uid-gateway")
        val receipt = meshReportReceiptDocument(report)

        assertEquals(setOf("reporterHandle", "reportTime"), receipt.keys)
        assertFalse(receipt.containsKey("gatewayUid"))
        assertEquals("abcdef012345", receipt["reporterHandle"])
        assertEquals(Timestamp(1_700_000_000L, 0), receipt["reportTime"])
        assertEquals(reportDoc["reportTime"], receipt["reportTime"])
    }

    @Test
    fun `no location and no announcement are written as null`() {
        val document = meshReportDocument(
            report(status = HealthStatus.UNDECLARED, location = null, announcement = null),
            "uid-gateway"
        )

        assertEquals("未宣告", document["status"])
        assertNull(document["lat"])
        assertNull(document["lng"])
        assertNull(document["announcement"])
        assertEquals(true, document.keys.containsAll(listOf("lat", "lng", "announcement")))
    }

    @Test
    fun `every Status is written with the label health_reports uses`() {
        val labels = HealthStatus.values().map { status ->
            meshReportDocument(report(status = status, sos = status != HealthStatus.SAFE), "u")["status"]
        }

        assertEquals(listOf("安全", "輕傷", "重傷", "未宣告"), labels)
    }

    @Test
    fun `upload writes mesh_reports and mesh_report_receipts together in one batch`() = runTest {
        val batches = mutableListOf<List<Pair<String, Map<String, Any?>>>>()
        val uploader = FirestoreMeshReportUploader(
            commitBatch = { writes ->
                batches += writes
                TaskCompletionSource<Unit>().apply { setResult(Unit) }.task
            }
        )

        val result = uploader.upload(report(), "uid-gateway")

        assertEquals(UploadResult.UPLOADED, result)
        val writes = batches.single()
        assertEquals(
            listOf("mesh_reports/abcdef012345", "mesh_report_receipts/abcdef012345"),
            writes.map { it.first }
        )
        val reportDoc = writes[0].second
        val receiptDoc = writes[1].second
        assertEquals(13, reportDoc.size)
        assertEquals(3, reportDoc["schemaVersion"])
        assertArrayEquals(envelope, (reportDoc["adminEnvelope"] as Blob).toBytes())
        assertEquals(setOf("reporterHandle", "reportTime"), receiptDoc.keys)
        assertEquals(reportDoc["reportTime"], receiptDoc["reportTime"])
    }

    @Test
    fun `batch PERMISSION_DENIED and transient errors are classified`() = runTest {
        val denied = FirestoreMeshReportUploader(
            commitBatch = {
                TaskCompletionSource<Unit>().apply { setException(firestoreError(Code.PERMISSION_DENIED)) }.task
            }
        )
        assertEquals(UploadResult.PERMISSION_DENIED, denied.upload(report(), "uid-gateway"))

        for (code in listOf(Code.UNAVAILABLE, Code.DEADLINE_EXCEEDED, Code.UNAUTHENTICATED, Code.INTERNAL, Code.ABORTED)) {
            val failed = FirestoreMeshReportUploader(
                commitBatch = {
                    TaskCompletionSource<Unit>().apply { setException(firestoreError(code)) }.task
                }
            )
            assertEquals(code.name, UploadResult.TRANSIENT_FAILURE, failed.upload(report(), "uid-gateway"))
        }

        val ioFailed = FirestoreMeshReportUploader(
            commitBatch = {
                TaskCompletionSource<Unit>().apply { setException(IOException("offline")) }.task
            }
        )
        assertEquals(UploadResult.TRANSIENT_FAILURE, ioFailed.upload(report(), "uid-gateway"))
    }

    @Test
    fun `a batch that never completes times out as a transient failure`() = runTest {
        val pending = TaskCompletionSource<Unit>()
        val uploader = FirestoreMeshReportUploader(
            commitBatch = { pending.task },
            timeoutMs = 1_000L
        )

        assertEquals(UploadResult.TRANSIENT_FAILURE, uploader.upload(report(), "uid-gateway"))
    }

    @Test
    fun `PERMISSION_DENIED is told apart from transient errors`() {
        assertEquals(UploadResult.PERMISSION_DENIED, classifyUploadFailure(firestoreError(Code.PERMISSION_DENIED)))

        for (code in listOf(Code.UNAVAILABLE, Code.DEADLINE_EXCEEDED, Code.UNAUTHENTICATED, Code.INTERNAL, Code.ABORTED)) {
            assertEquals(code.name, UploadResult.TRANSIENT_FAILURE, classifyUploadFailure(firestoreError(code)))
        }
        assertEquals(UploadResult.TRANSIENT_FAILURE, classifyUploadFailure(IOException("offline")))
    }

    private fun firestoreError(code: Code) = FirebaseFirestoreException(code.name, code)

    private fun report(
        status: HealthStatus = HealthStatus.SEVERE,
        sos: Boolean = true,
        location: ReportLocation? = ReportLocation(250_330_000, 1_215_654_000),
        announcement: ByteArray? = announce,
        adminEnvelope: ByteArray = envelope
    ) = GatewayReport(
        payload = HealthReportPayload("abcdef012345", status, location, 1_700_000_000_000L, sos, adminEnvelope),
        senderPeerID = "0102030405060708",
        rawPacket = raw,
        announcement = announcement
    )
}
