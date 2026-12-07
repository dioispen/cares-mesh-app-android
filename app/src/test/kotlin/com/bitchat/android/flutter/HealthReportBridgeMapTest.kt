package com.bitchat.android.flutter

import com.bitchat.android.protocol.AdminEnvelope
import com.bitchat.android.protocol.AdminEnvelopeSealer
import com.bitchat.android.protocol.AdminEnvelopeSurvey
import com.bitchat.android.protocol.HealthReportPayload
import com.bitchat.android.protocol.HealthStatus
import com.bitchat.android.protocol.ReportLocation
import com.bitchat.android.testsupport.TestAdminEnvelopeOpener
import com.bitchat.android.testsupport.hex
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import javax.crypto.AEADBadTagException

/**
 * Flutter `BitchatBridge.sendHealthReport` 傳來的 map → Health Report v4 payload
 * （Broadcast Tier ＋ 加密給 Administrator 的 Admin Envelope，ADR-0015）。
 */
class HealthReportBridgeMapTest {

    private val handleHex = "abcdef012345"
    private val handleBytes = hex(handleHex)

    private fun testSealer() = AdminEnvelopeSealer(
        keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 }
    )

    private val fullSurveyMap = mapOf<String, Any?>(
        "injuries" to listOf("擦傷", "大量出血"),
        "mobility" to "需要協助才能移動",
        "location" to "家中",
        "companions" to 2,
        "housing" to "輕微損壞，仍可居住",
        "needs" to listOf("飲用水", "醫療協助"),
        "vulnerable" to listOf("長者", "寵物"),
        "selfVulnerable" to listOf("慢性病患"),
        "notes" to "家中長者需要降血壓藥"
    )

    private val fullEnvelopeMap = mapOf<String, Any?>(
        "uid" to "uid-alice-1234",
        "name" to "陳小明",
        "area" to "台北市大安區",
        "phone" to "0912-345-678",
        "bloodType" to "O 型",
        "medicalInfo" to "對盤尼西林過敏",
        "emergencyContactName" to "陳大明",
        "emergencyContactPhone" to "0987-654-321",
        "emergencyContactRelation" to "父親",
        "survey" to fullSurveyMap
    )

    private val base = mapOf<String, Any?>(
        "reporterHandle" to handleHex,
        "status" to "重傷",
        "lat" to 25.0330,
        "lng" to 121.5654,
        "reportTimeMs" to 1_700_000_000_123L,
        "adminEnvelope" to fullEnvelopeMap
    )

    @Test
    fun `form submission seals full Detail Tier and Sensitive Tier readable only by Administrator`() {
        val payload = HealthReportBridgeMap.toPayload(base + ("sos" to true), testSealer())!!

        assertEquals(true, payload.sos)
        assertEquals(HealthStatus.SEVERE, payload.status)
        assertEquals(ReportLocation(250_330_000, 1_215_654_000), payload.location)
        assertEquals(1_700_000_000_123L, payload.reportTimeMillis)

        val encoded = payload.encode()
        assertEquals(HealthReportPayload.VERSION.toByte(), encoded[0])
        assertEquals(HealthReportPayload.MAX_ENCODED_SIZE, encoded.size)
        assertEquals(HealthReportPayload.ADMIN_ENVELOPE_BYTES, payload.adminEnvelope.size)
        assertEquals(0x01, payload.adminEnvelope[0].toInt() and 0xFF)

        val decoded = HealthReportPayload.decode(encoded)!!
        val opened = TestAdminEnvelopeOpener.open(decoded.adminEnvelope, handleBytes)
        assertEquals(AdminEnvelope.FORMAT_VERSION, opened.formatVersion)
        assertTrue(opened.hasAccount)
        assertTrue(opened.hasSurvey)
        assertFalse(opened.truncated)
        assertTrue(opened.trailingAllZero)
        assertEquals("uid-alice-1234", opened.uid)
        assertEquals("陳小明", opened.name)
        assertEquals("台北市大安區", opened.area)
        assertEquals("0912-345-678", opened.phone)
        assertEquals("O 型", opened.bloodType)
        assertEquals("對盤尼西林過敏", opened.medicalInfo)
        assertEquals("陳大明", opened.emergencyContactName)
        assertEquals("0987-654-321", opened.emergencyContactPhone)
        assertEquals("父親", opened.emergencyContactRelation)
        assertEquals(
            AdminEnvelopeSurvey(
                injuries = listOf("擦傷", "大量出血"),
                mobility = "需要協助才能移動",
                location = "家中",
                companions = 2,
                housing = "輕微損壞，仍可居住",
                needs = listOf("飲用水", "醫療協助"),
                vulnerable = listOf("長者", "寵物"),
                selfVulnerable = listOf("慢性病患"),
                notes = "家中長者需要降血壓藥"
            ),
            opened.survey
        )

        // 轉送的手機持有無關私鑰，解不開這份 Admin Envelope
        try {
            TestAdminEnvelopeOpener.open(
                decoded.adminEnvelope,
                handleBytes,
                mapOf(0x01 to hex(TestAdminEnvelopeOpener.RELAY_PRIVATE_HEX))
            )
            fail("轉送手機不應解得開 Admin Envelope")
        } catch (_: AEADBadTagException) {
            // expected
        }
    }

    @Test
    fun `SOS raise without previous survey seals profile and sets hasSurvey to false`() {
        val sosMap = mapOf<String, Any?>(
            "reporterHandle" to handleHex,
            "status" to "未宣告",
            "sos" to true,
            "reportTimeMs" to 1_700_000_000_000L,
            "adminEnvelope" to (fullEnvelopeMap + ("survey" to null))
        )

        val payload = HealthReportBridgeMap.toPayload(sosMap, testSealer())!!
        assertEquals(HealthStatus.UNDECLARED, payload.status)
        assertTrue(payload.sos)
        assertNull(payload.location)

        val opened = TestAdminEnvelopeOpener.open(payload.adminEnvelope, handleBytes)
        assertTrue(opened.hasAccount)
        assertFalse(opened.hasSurvey)
        assertNull(opened.survey)
        assertEquals("uid-alice-1234", opened.uid)
        assertEquals("陳小明", opened.name)
        assertEquals("0912-345-678", opened.phone)
    }

    @Test
    fun `SOS raise and withdraw carrying reused survey open to expected fields`() {
        val sealer = testSealer()
        val raised = HealthReportBridgeMap.toPayload(
            base + ("status" to "重傷") + ("sos" to true),
            sealer
        )!!
        val raisedOpened = TestAdminEnvelopeOpener.open(raised.adminEnvelope, handleBytes)
        assertEquals(listOf("擦傷", "大量出血"), raisedOpened.survey?.injuries)
        assertEquals("家中長者需要降血壓藥", raisedOpened.survey?.notes)

        val withdrawnSurvey = fullSurveyMap + ("injuries" to emptyList<String>())
        val withdrawn = HealthReportBridgeMap.toPayload(
            base + ("status" to "安全") + ("sos" to false) + ("adminEnvelope" to (fullEnvelopeMap + ("survey" to withdrawnSurvey))),
            sealer
        )!!
        val withdrawnOpened = TestAdminEnvelopeOpener.open(withdrawn.adminEnvelope, handleBytes)
        assertEquals(HealthStatus.SAFE, withdrawn.status)
        assertFalse(withdrawn.sos)
        assertTrue(withdrawnOpened.hasSurvey)
        assertEquals(emptyList<String>(), withdrawnOpened.survey?.injuries)
        assertEquals("家中長者需要降血壓藥", withdrawnOpened.survey?.notes)
        assertEquals("需要協助才能移動", withdrawnOpened.survey?.mobility)
        assertFalse(raised.adminEnvelope.contentEquals(withdrawn.adminEnvelope))
    }

    @Test
    fun `reuses the exact same Admin Envelope bytes when content is unchanged and re-encrypts on change`() {
        val sealer = testSealer()

        val first = HealthReportBridgeMap.toPayload(
            base + ("status" to "重傷") + ("sos" to false) + ("reportTimeMs" to 1_700_000_000_000L),
            sealer
        )!!
        // 舉起 SOS 或補上新位置時，明文欄位、keyId、Handle 都沒變 → Admin Envelope 位元組必須完全相同
        val second = HealthReportBridgeMap.toPayload(
            base + ("status" to "重傷") + ("sos" to true) + ("lat" to 25.04) + ("reportTimeMs" to 1_700_000_060_000L),
            sealer
        )!!
        assertArrayEquals(first.adminEnvelope, second.adminEnvelope)

        // 任一欄位改變就重新加密
        val third = HealthReportBridgeMap.toPayload(
            base + ("adminEnvelope" to (fullEnvelopeMap + ("phone" to "0900-000-000"))),
            sealer
        )!!
        assertFalse(first.adminEnvelope.contentEquals(third.adminEnvelope))
        assertEquals("0900-000-000", TestAdminEnvelopeOpener.open(third.adminEnvelope, handleBytes).phone)
    }

    @Test
    fun `signed-out reporter leaves uid empty with hasAccount false and still seals local fields`() {
        for (uidValue in listOf(null, "")) {
            val map = base + ("adminEnvelope" to (fullEnvelopeMap + ("uid" to uidValue)))
            val payload = HealthReportBridgeMap.toPayload(map, testSealer())
            assertNotNull("uid=$uidValue 仍應正常產生 payload", payload)

            val opened = TestAdminEnvelopeOpener.open(payload!!.adminEnvelope, handleBytes)
            assertFalse(opened.hasAccount)
            assertEquals("", opened.uid)
            assertEquals("陳小明", opened.name)
            assertEquals("0912-345-678", opened.phone)
            assertTrue(opened.hasSurvey)
        }
    }

    @Test
    fun `overlong profile and notes are truncated at UTF-8 character boundaries and set truncated flag`() {
        val overlongEnvelope = mapOf<String, Any?>(
            "uid" to "uid-alice-1234",
            "name" to "a王小明王大明王", // 22B → 16B ('a王小明王大')
            "area" to "😀" + "南".repeat(10), // 34B → 28B ('😀' + 8 個「南」)
            "phone" to "0912-345-678-901234", // 19B → 16B
            "bloodType" to "O 型",
            "medicalInfo" to "a" + "病".repeat(25), // 76B → 58B ('a' + 19 個「病」)
            "emergencyContactName" to "一二三四五六七", // 21B → 18B
            "emergencyContactPhone" to "0987-654-321-012345", // 19B → 16B
            "emergencyContactRelation" to "表哥的鄰居", // 15B → 12B
            "survey" to (fullSurveyMap + ("notes" to ("a" + "說".repeat(25)))) // 76B → 73B ('a' + 24 個「說」)
        )

        val payload = HealthReportBridgeMap.toPayload(base + ("adminEnvelope" to overlongEnvelope), testSealer())!!
        val opened = TestAdminEnvelopeOpener.open(payload.adminEnvelope, handleBytes)

        assertTrue(opened.truncated)
        assertEquals("a王小明王大", opened.name)
        assertEquals("😀" + "南".repeat(8), opened.area)
        assertEquals("0912-345-678-901", opened.phone)
        assertEquals("a" + "病".repeat(19), opened.medicalInfo)
        assertEquals("一二三四五六", opened.emergencyContactName)
        assertEquals("0987-654-321-012", opened.emergencyContactPhone)
        assertEquals("表哥的鄰", opened.emergencyContactRelation)
        assertEquals("a" + "說".repeat(24), opened.survey?.notes)
    }

    @Test
    fun `a reportTime small enough to arrive as an Int is read too`() {
        assertEquals(
            1_000L,
            HealthReportBridgeMap.toPayload(base + ("reportTimeMs" to 1_000), testSealer())?.reportTimeMillis
        )
    }

    @Test
    fun `a missing sos field means no SOS`() {
        assertEquals(false, HealthReportBridgeMap.toPayload(base, testSealer())?.sos)
        assertEquals(false, HealthReportBridgeMap.toPayload(base + ("sos" to false), testSealer())?.sos)
    }

    @Test
    fun `companions arriving as Long is accepted too`() {
        val map = base + ("adminEnvelope" to (fullEnvelopeMap + ("survey" to (fullSurveyMap + ("companions" to 4L)))))
        val payload = HealthReportBridgeMap.toPayload(map, testSealer())!!
        assertEquals(4, TestAdminEnvelopeOpener.open(payload.adminEnvelope, handleBytes).survey?.companions)
    }

    @Test
    fun `an illegal Status and SOS combination is refused`() {
        assertNull(HealthReportBridgeMap.toPayload(base + ("status" to "未宣告"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("status" to "安全") + ("sos" to true), testSealer()))
    }

    @Test
    fun `a coordinate outside the globe is refused, not dropped`() {
        assertNull(HealthReportBridgeMap.toPayload(base + ("lat" to 91.0), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("lng" to Double.NaN), testSealer()))
    }

    @Test
    fun `a malformed map or malformed adminEnvelope is refused`() {
        assertNull(HealthReportBridgeMap.toPayload(base + ("reporterHandle" to "nope"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("status" to "unknown"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base - "status", testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("sos" to "yes"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base - "reportTimeMs", testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("reportTimeMs" to "1700000000000"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("reportTimeMs" to -1L), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base - "adminEnvelope", testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("adminEnvelope" to "not-a-map"), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("adminEnvelope" to (fullEnvelopeMap + ("uid" to 123))), testSealer()))
        assertNull(HealthReportBridgeMap.toPayload(base + ("adminEnvelope" to (fullEnvelopeMap + ("survey" to "bad"))), testSealer()))
        assertNull(
            HealthReportBridgeMap.toPayload(
                base + ("adminEnvelope" to (fullEnvelopeMap + ("survey" to (fullSurveyMap + ("injuries" to listOf(1)))))),
                testSealer()
            )
        )
        assertNull(
            HealthReportBridgeMap.toPayload(
                base + ("adminEnvelope" to (fullEnvelopeMap + ("survey" to (fullSurveyMap + ("companions" to "2"))))),
                testSealer()
            )
        )
    }
}
