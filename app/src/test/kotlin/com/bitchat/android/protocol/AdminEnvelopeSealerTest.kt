package com.bitchat.android.protocol

import com.bitchat.android.testsupport.TestAdminEnvelopeOpener
import com.bitchat.android.testsupport.hex
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Test
import java.util.concurrent.atomic.AtomicInteger

/**
 * [AdminEnvelopeSealer] 只在明文、keyId 或 Reporter Handle 改變時重新加密（docs/ADMIN_ENVELOPE_V1.md 第 4 節）。
 */
class AdminEnvelopeSealerTest {

    private val handleA = hex("a1b2c3d4e5f6")
    private val handleB = hex("001122334455")

    private val baseFields = AdminEnvelopeFields(
        uid = "uid-alice-001",
        name = "陳小明",
        area = "台北市大安區",
        phone = "0912-345-678",
        bloodType = "O 型",
        medicalInfo = "高血壓",
        emergencyContactName = "陳大明",
        emergencyContactPhone = "0987-654-321",
        emergencyContactRelation = "父親",
        survey = AdminEnvelopeSurvey(
            injuries = listOf("擦傷", "四肢骨折"),
            mobility = "需要協助才能移動",
            location = "家中",
            companions = 2,
            housing = "輕微損壞，仍可居住",
            needs = listOf("飲用水", "醫療協助"),
            vulnerable = listOf("長者"),
            selfVulnerable = listOf("慢性病患"),
            notes = "需要每日服用的藥"
        )
    )

    @Test
    fun `reuses the exact same 369 envelope bytes when plaintext, keyId and handle are unchanged`() {
        val sealCalls = AtomicInteger(0)
        val sealer = AdminEnvelopeSealer(
            keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 },
            sealFn = { pt, h, table ->
                sealCalls.incrementAndGet()
                AdminEnvelope.seal(pt, h, table)
            }
        )

        val first = sealer.seal(baseFields, handleA)
        val second = sealer.seal(baseFields.copy(), handleA.copyOf())

        assertEquals(1, sealCalls.get())
        assertArrayEquals(first, second)

        val opened = TestAdminEnvelopeOpener.open(first, handleA)
        assertEquals("uid-alice-001", opened.uid)
        assertEquals("陳小明", opened.name)
        assertEquals(baseFields.survey, opened.survey)
    }

    @Test
    fun `re-encrypts whenever any single field changes`() {
        val variants = listOf(
            baseFields.copy(uid = "uid-bob-002"),
            baseFields.copy(uid = null),
            baseFields.copy(name = "林小華"),
            baseFields.copy(area = "新北市板橋區"),
            baseFields.copy(phone = "0911-000-111"),
            baseFields.copy(bloodType = "A 型"),
            baseFields.copy(medicalInfo = "糖尿病"),
            baseFields.copy(emergencyContactName = "陳小美"),
            baseFields.copy(emergencyContactPhone = "0900-111-222"),
            baseFields.copy(emergencyContactRelation = "母親"),
            baseFields.copy(survey = null),
            baseFields.copy(survey = baseFields.survey!!.copy(injuries = listOf("擦傷"))),
            baseFields.copy(survey = baseFields.survey!!.copy(mobility = "無法移動")),
            baseFields.copy(survey = baseFields.survey!!.copy(location = "戶外或車上")),
            baseFields.copy(survey = baseFields.survey!!.copy(companions = 3)),
            baseFields.copy(survey = baseFields.survey!!.copy(housing = "嚴重損壞，暫時無法居住")),
            baseFields.copy(survey = baseFields.survey!!.copy(needs = listOf("飲用水"))),
            baseFields.copy(survey = baseFields.survey!!.copy(vulnerable = listOf("寵物"))),
            baseFields.copy(survey = baseFields.survey!!.copy(selfVulnerable = emptyList())),
            baseFields.copy(survey = baseFields.survey!!.copy(notes = "已撤離到收容處"))
        )

        variants.forEachIndexed { idx, changed ->
            val sealCalls = AtomicInteger(0)
            val sealer = AdminEnvelopeSealer(
                keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 },
                sealFn = { pt, h, table ->
                    sealCalls.incrementAndGet()
                    AdminEnvelope.seal(pt, h, table)
                }
            )
            val first = sealer.seal(baseFields, handleA)
            val second = sealer.seal(changed, handleA)

            assertEquals("variant $idx 應重新加密", 2, sealCalls.get())
            assertFalse("variant $idx 密文位元組必須改變", first.contentEquals(second))
        }
    }

    @Test
    fun `re-encrypts when reporterHandle changes`() {
        val sealCalls = AtomicInteger(0)
        val sealer = AdminEnvelopeSealer(
            keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 },
            sealFn = { pt, h, table ->
                sealCalls.incrementAndGet()
                AdminEnvelope.seal(pt, h, table)
            }
        )

        val envA = sealer.seal(baseFields, handleA)
        val envB = sealer.seal(baseFields, handleB)

        assertEquals(2, sealCalls.get())
        assertFalse(envA.contentEquals(envB))
        assertEquals("陳小明", TestAdminEnvelopeOpener.open(envB, handleB).name)
    }

    @Test
    fun `re-encrypts when keyTable rotates to a newer keyId`() {
        var currentTable = TestAdminEnvelopeOpener.TEST_KEY_TABLE_1
        val sealCalls = AtomicInteger(0)
        val sealer = AdminEnvelopeSealer(
            keyTable = { currentTable },
            sealFn = { pt, h, table ->
                sealCalls.incrementAndGet()
                AdminEnvelope.seal(pt, h, table)
            }
        )

        val envKey1 = sealer.seal(baseFields, handleA)
        assertEquals(0x01, envKey1[0].toInt() and 0xFF)

        currentTable = TestAdminEnvelopeOpener.TEST_KEY_TABLE_1_AND_2
        val envKey2 = sealer.seal(baseFields, handleA)
        assertEquals(0x02, envKey2[0].toInt() and 0xFF)
        assertEquals(2, sealCalls.get())
        assertFalse(envKey1.contentEquals(envKey2))
        assertEquals("陳小明", TestAdminEnvelopeOpener.open(envKey2, handleA).name)
    }

    @Test
    fun `mutating caller byte arrays does not corrupt cached envelope`() {
        val sealer = AdminEnvelopeSealer(keyTable = { TestAdminEnvelopeOpener.TEST_KEY_TABLE_1 })
        val handle = handleA.copyOf()

        val first = sealer.seal(baseFields, handle)
        val snapshot = first.copyOf()
        first.fill(0)
        handle.fill(0)

        val second = sealer.seal(baseFields, handleA)
        assertArrayEquals(snapshot, second)
    }

    @Test
    fun `empty keyTable caches keyId-0 filler until content changes`() {
        val sealCalls = AtomicInteger(0)
        val sealer = AdminEnvelopeSealer(
            keyTable = { AdminEnvelopeKeyTable.EMPTY },
            sealFn = { pt, h, table ->
                sealCalls.incrementAndGet()
                AdminEnvelope.seal(pt, h, table)
            }
        )

        val first = sealer.seal(baseFields, handleA)
        val second = sealer.seal(baseFields, handleA)
        assertEquals(0x00, first[0].toInt() and 0xFF)
        assertEquals(1, sealCalls.get())
        assertArrayEquals(first, second)

        val third = sealer.seal(baseFields.copy(name = "換人"), handleA)
        assertEquals(2, sealCalls.get())
        assertFalse(first.contentEquals(third))
    }
}
