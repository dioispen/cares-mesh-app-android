package com.bitchat.android.testsupport

import com.bitchat.android.protocol.AdminEnvelope
import com.bitchat.android.protocol.AdminEnvelopeKeyTable
import com.bitchat.android.protocol.AdminEnvelopeSurvey
import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.nio.ByteBuffer
import java.nio.ByteOrder
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * 解開 Admin Envelope 後還原出的明文內容（僅測試用）。
 */
internal data class DecodedAdminEnvelope(
    val keyId: Int,
    val formatVersion: Int,
    val presence: Int,
    val uid: String,
    val name: String,
    val area: String,
    val phone: String,
    val bloodType: String?,
    val medicalInfo: String,
    val emergencyContactName: String,
    val emergencyContactPhone: String,
    val emergencyContactRelation: String,
    val survey: AdminEnvelopeSurvey?,
    val trailingAllZero: Boolean
) {
    val hasAccount: Boolean get() = (presence and AdminEnvelope.PRESENCE_HAS_ACCOUNT) != 0
    val hasSurvey: Boolean get() = (presence and AdminEnvelope.PRESENCE_HAS_SURVEY) != 0
    val truncated: Boolean get() = (presence and AdminEnvelope.PRESENCE_TRUNCATED) != 0
}

/**
 * 測試專用 Admin Envelope 解密與明文解碼工具（對應 `docs/ADMIN_ENVELOPE_V1.md` 第 4、5 節）。
 *
 * 內建 `tools/admin-envelope/test_vectors.json` 的測試金鑰對（0x01、0x02）；這些私鑰公開在測試向量中，
 * 只供單元測試驗證封包可由管理端私鑰解開，絕不進入正式程式碼。
 */
internal object TestAdminEnvelopeOpener {

    const val TEST_KEY_1_PRIVATE_HEX = "b7b16f7b4cd63dde21cf24c2d1d2e1767cb6960496298bbb15a0b4964992182c"
    const val TEST_KEY_1_PUBLIC_HEX = "0d90896a29bf7ef8b1c5814459dc3dd9473a531e0d1127a849722d3abea7ec3d"

    const val TEST_KEY_2_PRIVATE_HEX = "5f78d8842db445af691ef44d94c17f13f1f8c9303443a1411c0aaa0d3a71cfb4"
    const val TEST_KEY_2_PUBLIC_HEX = "e1948be980b9a6574dd196c3a0cdaffddff61e96b6ba8886b95f59f47316f924"

    /** 模擬轉送手機或無關第三方的 X25519 私鑰（不屬於 Administrator）。 */
    const val RELAY_PRIVATE_HEX = "11223344556677889900aabbccddeeff00112233445566778899aabbccddeeff"

    val TEST_KEY_TABLE_1 = AdminEnvelopeKeyTable(mapOf(0x01 to hex(TEST_KEY_1_PUBLIC_HEX)))
    val TEST_KEY_TABLE_1_AND_2 = AdminEnvelopeKeyTable(
        mapOf(
            0x01 to hex(TEST_KEY_1_PUBLIC_HEX),
            0x02 to hex(TEST_KEY_2_PUBLIC_HEX)
        )
    )
    val TEST_PRIVATE_KEYS: Map<Int, ByteArray> = mapOf(
        0x01 to hex(TEST_KEY_1_PRIVATE_HEX),
        0x02 to hex(TEST_KEY_2_PRIVATE_HEX)
    )

    private val CONTEXT = "CARES-ADMIN-ENVELOPE-v1".toByteArray(Charsets.US_ASCII)
    private const val OKM_SIZE = 44
    private const val AES_KEY_SIZE = 32
    private const val GCM_TAG_BITS = AdminEnvelope.GCM_TAG_SIZE * 8

    /** 解密 369 bytes Admin Envelope 並回傳原始 320 bytes 明文。 */
    fun decryptPlaintext(
        envelope: ByteArray,
        reporterHandle: ByteArray,
        privateKeyById: Map<Int, ByteArray> = TEST_PRIVATE_KEYS
    ): ByteArray {
        require(envelope.size == AdminEnvelope.ENVELOPE_SIZE) {
            "envelope 必須是 ${AdminEnvelope.ENVELOPE_SIZE} bytes，收到 ${envelope.size} bytes"
        }
        require(reporterHandle.size == AdminEnvelope.HANDLE_BYTES) {
            "reporterHandle 必須是 ${AdminEnvelope.HANDLE_BYTES} bytes，收到 ${reporterHandle.size} bytes"
        }

        val keyId = envelope[0].toInt() and 0xFF
        require(keyId != AdminEnvelope.KEY_ID_NONE) { "keyId 0x00 是無金鑰填充，無法解密" }
        val adminPrivateBytes = privateKeyById[keyId]
            ?: throw IllegalArgumentException("找不到 keyId 0x%02x 對應的私鑰".format(keyId))

        val adminPrivate = X25519PrivateKeyParameters(adminPrivateBytes, 0)
        val adminPublicKey = adminPrivate.generatePublicKey().encoded
        val ephemeralPublicKey = envelope.copyOfRange(1, 1 + AdminEnvelope.PUBLIC_KEY_SIZE)
        val ciphertextAndTag = envelope.copyOfRange(1 + AdminEnvelope.PUBLIC_KEY_SIZE, AdminEnvelope.ENVELOPE_SIZE)

        val agreement = X25519Agreement().apply { init(adminPrivate) }
        val shared = ByteArray(agreement.agreementSize)
        agreement.calculateAgreement(X25519PublicKeyParameters(ephemeralPublicKey, 0), shared, 0)
        check(!shared.all { it == 0.toByte() }) { "X25519 共享金鑰全為 0" }

        val keyIdByte = byteArrayOf(keyId.toByte())
        val info = CONTEXT + keyIdByte + ephemeralPublicKey + adminPublicKey
        val okm = ByteArray(OKM_SIZE)
        HKDFBytesGenerator(SHA256Digest())
            .apply { init(HKDFParameters(shared, reporterHandle, info)) }
            .generateBytes(okm, 0, OKM_SIZE)

        val key = okm.copyOfRange(0, AES_KEY_SIZE)
        val nonce = okm.copyOfRange(AES_KEY_SIZE, OKM_SIZE)
        val aad = CONTEXT + keyIdByte + reporterHandle

        return Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.DECRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, nonce))
            updateAAD(aad)
            doFinal(ciphertextAndTag)
        }
    }

    /** 解密並解析 369 bytes Admin Envelope。 */
    fun open(
        envelope: ByteArray,
        reporterHandle: ByteArray,
        privateKeyById: Map<Int, ByteArray> = TEST_PRIVATE_KEYS
    ): DecodedAdminEnvelope {
        val keyId = envelope[0].toInt() and 0xFF
        val plaintext = decryptPlaintext(envelope, reporterHandle, privateKeyById)
        return decodePlaintext(keyId, plaintext)
    }

    /** 解析 320 bytes 明文。 */
    fun decodePlaintext(keyId: Int, plaintext: ByteArray): DecodedAdminEnvelope {
        require(plaintext.size == AdminEnvelope.PLAINTEXT_SIZE) {
            "明文必須是 ${AdminEnvelope.PLAINTEXT_SIZE} bytes，收到 ${plaintext.size} bytes"
        }
        val buffer = ByteBuffer.wrap(plaintext).order(ByteOrder.BIG_ENDIAN)
        val formatVersion = buffer.get().toInt() and 0xFF
        val presence = buffer.get().toInt() and 0xFF
        val uid = buffer.getLengthPrefixedString()
        val name = buffer.getLengthPrefixedString()
        val area = buffer.getLengthPrefixedString()
        val injuriesMask = buffer.short.toInt() and 0xFFFF
        val mobilityCode = buffer.get().toInt() and 0xFF
        val locationCode = buffer.get().toInt() and 0xFF
        val companions = buffer.get().toInt() and 0xFF
        val housingCode = buffer.get().toInt() and 0xFF
        val needsMask = buffer.short.toInt() and 0xFFFF
        val vulnerableMask = buffer.get().toInt() and 0xFF
        val selfVulnerableMask = buffer.get().toInt() and 0xFF
        val phone = buffer.getLengthPrefixedString()
        val bloodTypeCode = buffer.get().toInt() and 0xFF
        val medicalInfo = buffer.getLengthPrefixedString()
        val emergencyContactName = buffer.getLengthPrefixedString()
        val emergencyContactPhone = buffer.getLengthPrefixedString()
        val emergencyContactRelation = buffer.getLengthPrefixedString()
        val notes = buffer.getLengthPrefixedString()
        val trailing = ByteArray(buffer.remaining()).also { buffer.get(it) }

        val hasSurvey = (presence and AdminEnvelope.PRESENCE_HAS_SURVEY) != 0
        val survey = if (hasSurvey) {
            AdminEnvelopeSurvey(
                injuries = decodeBitmap(injuriesMask, AdminEnvelope.MINOR_INJURY_OPTIONS, bitOffset = 0) +
                    decodeBitmap(injuriesMask, AdminEnvelope.SEVERE_INJURY_OPTIONS, bitOffset = 8),
                mobility = decodeOptionCode(mobilityCode, AdminEnvelope.MOBILITY_OPTIONS),
                location = decodeOptionCode(locationCode, AdminEnvelope.LOCATION_OPTIONS),
                companions = companions,
                housing = decodeOptionCode(housingCode, AdminEnvelope.HOUSING_OPTIONS),
                needs = decodeBitmap(needsMask, AdminEnvelope.NEED_OPTIONS),
                vulnerable = decodeBitmap(vulnerableMask, AdminEnvelope.VULNERABLE_OPTIONS),
                selfVulnerable = decodeBitmap(selfVulnerableMask, AdminEnvelope.SELF_VULNERABLE_OPTIONS),
                notes = notes
            )
        } else {
            null
        }

        return DecodedAdminEnvelope(
            keyId = keyId,
            formatVersion = formatVersion,
            presence = presence,
            uid = uid,
            name = name,
            area = area,
            phone = phone,
            bloodType = decodeOptionCode(bloodTypeCode, AdminEnvelope.BLOOD_TYPES),
            medicalInfo = medicalInfo,
            emergencyContactName = emergencyContactName,
            emergencyContactPhone = emergencyContactPhone,
            emergencyContactRelation = emergencyContactRelation,
            survey = survey,
            trailingAllZero = trailing.all { it == 0.toByte() }
        )
    }

    private fun ByteBuffer.getLengthPrefixedString(): String {
        val len = get().toInt() and 0xFF
        val bytes = ByteArray(len)
        get(bytes)
        return String(bytes, Charsets.UTF_8)
    }

    private fun decodeOptionCode(code: Int, options: List<String>): String? =
        if (code == 0) null else options[code - 1]

    private fun decodeBitmap(mask: Int, options: List<String>, bitOffset: Int = 0): List<String> =
        options.filterIndexed { idx, _ -> (mask and (1 shl (bitOffset + idx))) != 0 }
}
