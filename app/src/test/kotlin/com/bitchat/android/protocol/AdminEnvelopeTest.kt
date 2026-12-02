package com.bitchat.android.protocol

import com.bitchat.android.testsupport.TestAdminEnvelopeOpener
import com.bitchat.android.testsupport.hex
import com.google.gson.JsonElement
import com.google.gson.JsonObject
import com.google.gson.JsonParser
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Assert.fail
import org.junit.Test
import java.io.File
import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.crypto.AEADBadTagException

/**
 * [AdminEnvelope] 明文編碼、選項代碼順序與 X25519 + HKDF-SHA256 + AES-256-GCM 加密測試。
 *
 * 跨語言測試向量讀自 `tools/admin-envelope/test_vectors.json`，確認 Kotlin 與 Python 工具產生的
 * 320 bytes 明文與 369 bytes Admin Envelope 逐位元組一致。
 */
class AdminEnvelopeTest {

    private val vectorsRoot: JsonObject by lazy {
        JsonParser.parseString(repoFile("tools/admin-envelope/test_vectors.json").readText()).asJsonObject
    }

    // ---- 選項清單順序鎖定（docs/ADMIN_ENVELOPE_V1.md 第 5 節）----

    @Test
    fun `option lists match the locked wire order`() {
        assertEquals(
            listOf("擦傷", "割傷", "瘀傷 / 撞傷", "扭傷", "燙傷（輕度）", "頭暈 / 頭痛", "手指或腳趾骨折", "輕度呼吸不適"),
            AdminEnvelope.MINOR_INJURY_OPTIONS
        )
        assertEquals(
            listOf("四肢骨折", "大量出血", "嚴重燙傷", "頭部外傷", "胸腹部外傷", "脊椎傷害", "曾短暫失去意識"),
            AdminEnvelope.SEVERE_INJURY_OPTIONS
        )
        assertEquals(
            listOf("可自行行動", "需要協助才能移動", "無法移動"),
            AdminEnvelope.MOBILITY_OPTIONS
        )
        assertEquals(
            listOf("家中", "避難所 / 收容處", "親友住處", "戶外或車上", "其他"),
            AdminEnvelope.LOCATION_OPTIONS
        )
        assertEquals(
            listOf("沒有損壞", "輕微損壞，仍可居住", "嚴重損壞，暫時無法居住", "不清楚"),
            AdminEnvelope.HOUSING_OPTIONS
        )
        assertEquals(
            listOf("飲用水", "食物", "藥品", "醫療協助", "電力 / 充電", "保暖衣物", "臨時住所", "交通接送", "心理支持"),
            AdminEnvelope.NEED_OPTIONS
        )
        assertEquals(
            listOf("長者", "幼童", "孕婦", "身心障礙者", "慢性病患", "寵物"),
            AdminEnvelope.VULNERABLE_OPTIONS
        )
        assertEquals(
            listOf("長者", "孕婦", "身心障礙者", "慢性病患"),
            AdminEnvelope.SELF_VULNERABLE_OPTIONS
        )
        assertEquals(
            listOf("A 型", "B 型", "O 型", "AB 型", "不清楚"),
            AdminEnvelope.BLOOD_TYPES
        )
    }

    @Test
    fun `option lists match test_vectors json`() {
        val options = vectorsRoot.getAsJsonObject("options")
        assertEquals(options.stringList("minorInjuryOptions"), AdminEnvelope.MINOR_INJURY_OPTIONS)
        assertEquals(options.stringList("severeInjuryOptions"), AdminEnvelope.SEVERE_INJURY_OPTIONS)
        assertEquals(options.stringList("mobilityOptions"), AdminEnvelope.MOBILITY_OPTIONS)
        assertEquals(options.stringList("locationOptions"), AdminEnvelope.LOCATION_OPTIONS)
        assertEquals(options.stringList("housingOptions"), AdminEnvelope.HOUSING_OPTIONS)
        assertEquals(options.stringList("needOptions"), AdminEnvelope.NEED_OPTIONS)
        assertEquals(options.stringList("vulnerableOptions"), AdminEnvelope.VULNERABLE_OPTIONS)
        assertEquals(options.stringList("selfVulnerableOptions"), AdminEnvelope.SELF_VULNERABLE_OPTIONS)
        assertEquals(options.stringList("bloodTypes"), AdminEnvelope.BLOOD_TYPES)
    }

    // ---- 跨語言測試向量：明文與密文逐位元組一致 ----

    @Test
    fun `plaintext encoding and sealing match every Python test vector byte for byte`() {
        val keysObj = vectorsRoot.getAsJsonObject("keys")
        val publicKeyById = keysObj.entrySet().associate { (_, entry) ->
            val obj = entry.asJsonObject
            obj.get("keyId").asInt to hex(obj.get("publicHex").asString)
        }

        val vectors = vectorsRoot.getAsJsonArray("vectors")
        assertTrue("至少應有 8 組正例向量", vectors.size() >= 8)

        for (elem in vectors) {
            val vec = elem.asJsonObject
            val id = vec.get("id").asString
            val keyId = vec.get("keyId").asInt
            val handle = hex(vec.get("reporterHandleHex").asString)
            val ephPrivate = hex(vec.get("ephemeralPrivateHex").asString)
            val expectedPlaintext = hex(vec.get("plaintextHex").asString)
            val expectedEnvelope = hex(vec.get("envelopeHex").asString)
            val fields = parseFields(vec.getAsJsonObject("input"))

            val actualPlaintext = AdminEnvelope.encodePlaintext(fields)
            assertEquals("$id: 明文長度必須是 320 bytes", AdminEnvelope.PLAINTEXT_SIZE, actualPlaintext.size)
            assertArrayEquals("$id: 明文必須與 Python 向量逐位元組一致", expectedPlaintext, actualPlaintext)

            // 放進所有 <= keyId 的公鑰，同時驗證「使用表上最大 keyId」的規則（例如 V8 用 0x02）。
            val table = AdminEnvelopeKeyTable(publicKeyById.filterKeys { it <= keyId })
            val actualEnvelope = AdminEnvelope.seal(
                plaintext = actualPlaintext,
                reporterHandle = handle,
                keyTable = table,
                randomBytes = { size ->
                    assertEquals(AdminEnvelope.PRIVATE_KEY_SIZE, size)
                    ephPrivate.copyOf()
                }
            )
            assertEquals("$id: 密文長度必須是 369 bytes", AdminEnvelope.ENVELOPE_SIZE, actualEnvelope.size)
            assertArrayEquals("$id: 369 bytes 密文必須與 Python 向量逐位元組一致", expectedEnvelope, actualEnvelope)

            val openedPlaintext = TestAdminEnvelopeOpener.decryptPlaintext(actualEnvelope, handle)
            assertArrayEquals("$id: 測試私鑰解開的明文必須與向量一致", expectedPlaintext, openedPlaintext)
            val decoded = TestAdminEnvelopeOpener.open(actualEnvelope, handle)
            assertEquals("$id: formatVersion", AdminEnvelope.FORMAT_VERSION, decoded.formatVersion)
            assertTrue("$id: 尾端保留位元組必須全為 0", decoded.trailingAllZero)
        }
    }

    @Test
    fun `test decrypt helper keys match test_vectors json and relay key cannot open sealed envelope`() {
        val keysObj = vectorsRoot.getAsJsonObject("keys")
        assertEquals(
            keysObj.getAsJsonObject("0x01").get("privateHex").asString,
            TestAdminEnvelopeOpener.TEST_KEY_1_PRIVATE_HEX
        )
        assertEquals(
            keysObj.getAsJsonObject("0x01").get("publicHex").asString,
            TestAdminEnvelopeOpener.TEST_KEY_1_PUBLIC_HEX
        )
        assertEquals(
            keysObj.getAsJsonObject("0x02").get("privateHex").asString,
            TestAdminEnvelopeOpener.TEST_KEY_2_PRIVATE_HEX
        )
        assertEquals(
            keysObj.getAsJsonObject("0x02").get("publicHex").asString,
            TestAdminEnvelopeOpener.TEST_KEY_2_PUBLIC_HEX
        )

        val handle = hex("a1b2c3d4e5f6")
        val envelope = AdminEnvelope.seal(
            fields = AdminEnvelopeFields(uid = "uid-1", name = "王小明", phone = "0912345678"),
            reporterHandle = handle,
            keyTable = TestAdminEnvelopeOpener.TEST_KEY_TABLE_1
        )
        val relayKeys = mapOf(0x01 to hex(TestAdminEnvelopeOpener.RELAY_PRIVATE_HEX))
        try {
            TestAdminEnvelopeOpener.open(envelope, handle, relayKeys)
            fail("轉送手機不該解得開 Admin Envelope")
        } catch (_: AEADBadTagException) {
            // expected
        }
        try {
            TestAdminEnvelopeOpener.open(envelope, hex("001122334455"))
            fail("換成別的 Reporter Handle 不該解得開同一份 Admin Envelope")
        } catch (_: AEADBadTagException) {
            // expected
        }
    }

    // ---- 明文編碼細節與邊界條件 ----

    @Test
    fun `presence flags cover account survey and truncation combinations`() {
        val empty = AdminEnvelope.encodePlaintext(AdminEnvelopeFields())
        assertEquals(0x00, empty[1].toInt() and 0xFF)

        val accountOnly = AdminEnvelope.encodePlaintext(AdminEnvelopeFields(uid = "u1"))
        assertEquals(AdminEnvelope.PRESENCE_HAS_ACCOUNT, accountOnly[1].toInt() and 0xFF)

        val surveyOnly = AdminEnvelope.encodePlaintext(AdminEnvelopeFields(survey = AdminEnvelopeSurvey()))
        assertEquals(AdminEnvelope.PRESENCE_HAS_SURVEY, surveyOnly[1].toInt() and 0xFF)

        val accountAndSurvey = AdminEnvelope.encodePlaintext(
            AdminEnvelopeFields(uid = "u1", survey = AdminEnvelopeSurvey())
        )
        assertEquals(
            AdminEnvelope.PRESENCE_HAS_ACCOUNT or AdminEnvelope.PRESENCE_HAS_SURVEY,
            accountAndSurvey[1].toInt() and 0xFF
        )

        val truncatedOnly = AdminEnvelope.encodePlaintext(AdminEnvelopeFields(name = "名".repeat(7)))
        assertEquals(AdminEnvelope.PRESENCE_TRUNCATED, truncatedOnly[1].toInt() and 0xFF)
    }

    @Test
    fun `uid of 36 bytes is kept while uid over 36 bytes is cleared without truncation flag`() {
        val uid36 = "a".repeat(36)
        val pt36 = AdminEnvelope.encodePlaintext(AdminEnvelopeFields(uid = uid36))
        assertEquals(AdminEnvelope.PRESENCE_HAS_ACCOUNT, pt36[1].toInt() and 0xFF)
        assertEquals(36, pt36[2].toInt() and 0xFF)
        assertEquals(uid36, String(pt36.copyOfRange(3, 39), Charsets.UTF_8))

        val pt37 = AdminEnvelope.encodePlaintext(AdminEnvelopeFields(uid = "a".repeat(37)))
        assertEquals(0x00, pt37[1].toInt() and 0xFF)
        assertEquals(0, pt37[2].toInt() and 0xFF)
    }

    @Test
    fun `utf8 truncation respects multibyte CJK and surrogate pair boundaries`() {
        // 2-byte: "aé" = 3 bytes, limit 2 → "a"
        val (two, cutTwo) = AdminEnvelope.truncateUtf8("aé", 2)
        assertTrue(cutTwo)
        assertEquals("a", String(two, Charsets.UTF_8))

        // 3-byte CJK: 1 ASCII + 6 CJK = 19 bytes, limit 18 → 1 ASCII + 5 CJK = 16 bytes
        val (three, cutThree) = AdminEnvelope.truncateUtf8("A一二三四五六", 18)
        assertTrue(cutThree)
        assertEquals(16, three.size)
        assertEquals("A一二三四五", String(three, Charsets.UTF_8))

        // 4-byte emoji (UTF-16 surrogate pair): 72 ASCII + 🚑 (4 bytes) = 76 bytes, limit 75 → 72 ASCII
        val emoji = "\uD83D\uDE91"
        val (four, cutFour) = AdminEnvelope.truncateUtf8("x".repeat(72) + emoji, 75)
        assertTrue(cutFour)
        assertEquals(72, four.size)
        assertEquals("x".repeat(72), String(four, Charsets.UTF_8))

        // 剛好落在上限時不截斷
        val (exact, cutExact) = AdminEnvelope.truncateUtf8("x".repeat(71) + emoji, 75)
        assertFalse(cutExact)
        assertEquals(75, exact.size)
        assertEquals("x".repeat(71) + emoji, String(exact, Charsets.UTF_8))
    }

    @Test
    fun `every text field honors its exact byte cap without truncating and truncates at cap plus one`() {
        val atExactCaps = AdminEnvelopeFields(
            uid = "u".repeat(AdminEnvelope.MAX_UID_BYTES),
            name = "n".repeat(AdminEnvelope.MAX_NAME_BYTES),
            area = "a".repeat(AdminEnvelope.MAX_AREA_BYTES),
            phone = "1".repeat(AdminEnvelope.MAX_PHONE_BYTES),
            bloodType = AdminEnvelope.BLOOD_TYPES.first(),
            medicalInfo = "m".repeat(AdminEnvelope.MAX_MEDICAL_INFO_BYTES),
            emergencyContactName = "e".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_NAME_BYTES),
            emergencyContactPhone = "2".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_PHONE_BYTES),
            emergencyContactRelation = "r".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_RELATION_BYTES),
            survey = AdminEnvelopeSurvey(notes = "z".repeat(AdminEnvelope.MAX_NOTES_BYTES))
        )
        val exactPt = AdminEnvelope.encodePlaintext(atExactCaps)
        assertEquals(AdminEnvelope.PRESENCE_HAS_ACCOUNT or AdminEnvelope.PRESENCE_HAS_SURVEY, exactPt[1].toInt() and 0xFF)
        // 最大合計 303 bytes，尾端 17 bytes 補 0
        assertEquals('z'.code.toByte(), exactPt[302])
        assertArrayEquals(ByteArray(17), exactPt.copyOfRange(303, 320))

        // 每個可截斷欄位超出 1 byte 都要觸發 bit2
        val overCases = listOf(
            atExactCaps.copy(name = "n".repeat(AdminEnvelope.MAX_NAME_BYTES + 1)),
            atExactCaps.copy(area = "a".repeat(AdminEnvelope.MAX_AREA_BYTES + 1)),
            atExactCaps.copy(phone = "1".repeat(AdminEnvelope.MAX_PHONE_BYTES + 1)),
            atExactCaps.copy(medicalInfo = "m".repeat(AdminEnvelope.MAX_MEDICAL_INFO_BYTES + 1)),
            atExactCaps.copy(emergencyContactName = "e".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_NAME_BYTES + 1)),
            atExactCaps.copy(emergencyContactPhone = "2".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_PHONE_BYTES + 1)),
            atExactCaps.copy(emergencyContactRelation = "r".repeat(AdminEnvelope.MAX_EMERGENCY_CONTACT_RELATION_BYTES + 1)),
            atExactCaps.copy(survey = AdminEnvelopeSurvey(notes = "z".repeat(AdminEnvelope.MAX_NOTES_BYTES + 1)))
        )
        overCases.forEachIndexed { idx, fields ->
            val pt = AdminEnvelope.encodePlaintext(fields)
            assertTrue("case $idx 應設截斷旗標 bit2", (pt[1].toInt() and AdminEnvelope.PRESENCE_TRUNCATED) != 0)
        }
    }

    @Test
    fun `bitmaps and single-select codes encode expected wire values and ignore unknown strings`() {
        val pt = AdminEnvelope.encodePlaintext(
            AdminEnvelopeFields(
                bloodType = "AB 型", // code 4
                survey = AdminEnvelopeSurvey(
                    // 輕傷 bit0 ("擦傷") + 重傷 bit8 ("四肢骨折") + 重傷 bit14 ("曾短暫失去意識") = 0x4101
                    injuries = listOf("曾短暫失去意識", "不存在的傷勢", "擦傷", "四肢骨折"),
                    mobility = "需要協助才能移動", // code 2
                    location = "戶外或車上", // code 4
                    companions = 300, // clamp to 255
                    housing = "沒有損壞", // code 1
                    // bit0 ("飲用水") + bit8 ("心理支持") = 0x0101
                    needs = listOf("心理支持", "飲用水", "未知需求"),
                    // bit1 ("幼童") + bit5 ("寵物") = 0x22
                    vulnerable = listOf("寵物", "幼童"),
                    // bit0 ("長者") + bit3 ("慢性病患") = 0x09
                    selfVulnerable = listOf("慢性病患", "長者")
                )
            )
        )
        // version(1) + presence(1) + uid(1) + name(1) + area(1) = offset 5
        val buf = ByteBuffer.wrap(pt).order(ByteOrder.BIG_ENDIAN)
        assertEquals(0x4101, buf.getShort(5).toInt() and 0xFFFF)
        assertEquals(2, pt[7].toInt() and 0xFF) // mobility
        assertEquals(4, pt[8].toInt() and 0xFF) // location
        assertEquals(255, pt[9].toInt() and 0xFF) // companions clamped
        assertEquals(1, pt[10].toInt() and 0xFF) // housing
        assertEquals(0x0101, buf.getShort(11).toInt() and 0xFFFF) // needs
        assertEquals(0x22, pt[13].toInt() and 0xFF) // vulnerable
        assertEquals(0x09, pt[14].toInt() and 0xFF) // selfVulnerable
        assertEquals(0, pt[15].toInt() and 0xFF) // phone len = 0
        assertEquals(4, pt[16].toInt() and 0xFF) // bloodType = AB 型
    }

    // ---- 空金鑰表、filler 與參數防護 ----

    @Test
    fun `empty key table produces keyId 0 and 369 bytes with injected randomness`() {
        val fillPattern = ByteArray(AdminEnvelope.ENVELOPE_SIZE - 1) { (it and 0xFF).toByte() }
        val handle = hex("a1b2c3d4e5f6")

        val envelope = AdminEnvelope.seal(
            fields = AdminEnvelopeFields(uid = "u1", name = "測試"),
            reporterHandle = handle,
            keyTable = AdminEnvelopeKeyTable.EMPTY,
            randomBytes = { size ->
                assertEquals(AdminEnvelope.ENVELOPE_SIZE - 1, size)
                fillPattern.copyOf()
            }
        )

        assertEquals(AdminEnvelope.ENVELOPE_SIZE, envelope.size)
        assertEquals(0x00, envelope[0].toInt() and 0xFF)
        assertArrayEquals(fillPattern, envelope.copyOfRange(1, AdminEnvelope.ENVELOPE_SIZE))
    }

    @Test
    fun `filler outputs keyId 0 and 368 random bytes`() {
        val envelope = AdminEnvelope.filler()
        assertEquals(AdminEnvelope.ENVELOPE_SIZE, envelope.size)
        assertEquals(0x00, envelope[0].toInt() and 0xFF)
    }

    @Test(expected = IllegalArgumentException::class)
    fun `seal rejects wrong reporterHandle size`() {
        AdminEnvelope.seal(
            plaintext = ByteArray(AdminEnvelope.PLAINTEXT_SIZE),
            reporterHandle = ByteArray(5),
            keyTable = AdminEnvelopeKeyTable.PRODUCTION
        )
    }

    @Test(expected = IllegalArgumentException::class)
    fun `seal rejects wrong plaintext size`() {
        AdminEnvelope.seal(
            plaintext = ByteArray(319),
            reporterHandle = ByteArray(AdminEnvelope.HANDLE_BYTES),
            keyTable = AdminEnvelopeKeyTable.PRODUCTION
        )
    }

    @Test(expected = IllegalStateException::class)
    fun `seal aborts on small-order all-zero X25519 public key`() {
        val badTable = AdminEnvelopeKeyTable(mapOf(0x01 to ByteArray(32)))
        AdminEnvelope.seal(
            plaintext = AdminEnvelope.encodePlaintext(AdminEnvelopeFields()),
            reporterHandle = hex("a1b2c3d4e5f6"),
            keyTable = badTable
        )
    }

    // ---- JSON 輔助 ----

    private fun parseFields(obj: JsonObject): AdminEnvelopeFields {
        val surveyElem = obj.get("survey")
        val survey = if (surveyElem == null || surveyElem.isJsonNull) null else {
            val s = surveyElem.asJsonObject
            AdminEnvelopeSurvey(
                injuries = s.stringList("injuries"),
                mobility = s.nullableString("mobility"),
                location = s.nullableString("location"),
                companions = s.get("companions").asInt,
                housing = s.nullableString("housing"),
                needs = s.stringList("needs"),
                vulnerable = s.stringList("vulnerable"),
                selfVulnerable = s.stringList("selfVulnerable"),
                notes = s.get("notes").asString
            )
        }
        return AdminEnvelopeFields(
            uid = obj.nullableString("uid"),
            name = obj.get("name").asString,
            area = obj.get("area").asString,
            phone = obj.get("phone").asString,
            bloodType = obj.nullableString("bloodType"),
            medicalInfo = obj.get("medicalInfo").asString,
            emergencyContactName = obj.get("emergencyContactName").asString,
            emergencyContactPhone = obj.get("emergencyContactPhone").asString,
            emergencyContactRelation = obj.get("emergencyContactRelation").asString,
            survey = survey
        )
    }

    private fun JsonObject.nullableString(key: String): String? {
        val elem: JsonElement? = get(key)
        return if (elem == null || elem.isJsonNull) null else elem.asString
    }

    private fun JsonObject.stringList(key: String): List<String> =
        getAsJsonArray(key).map { it.asString }

    private fun repoFile(relativePath: String): File =
        listOf(File("../$relativePath"), File(relativePath)).first { it.isFile }
}
