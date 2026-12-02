package com.bitchat.android.protocol

import org.bouncycastle.crypto.agreement.X25519Agreement
import org.bouncycastle.crypto.digests.SHA256Digest
import org.bouncycastle.crypto.generators.HKDFBytesGenerator
import org.bouncycastle.crypto.params.HKDFParameters
import org.bouncycastle.crypto.params.X25519PrivateKeyParameters
import org.bouncycastle.crypto.params.X25519PublicKeyParameters
import java.nio.ByteBuffer
import java.nio.ByteOrder
import java.security.SecureRandom
import javax.crypto.Cipher
import javax.crypto.spec.GCMParameterSpec
import javax.crypto.spec.SecretKeySpec

/**
 * 狀況調查欄位（docs/ADMIN_ENVELOPE_V1.md 第 5 節）。
 *
 * 選項以字串傳入，由 [AdminEnvelope.encodePlaintext] 依線路順序轉成代碼與位元圖。
 */
data class AdminEnvelopeSurvey(
    val injuries: List<String> = emptyList(),
    val mobility: String? = null,
    val location: String? = null,
    val companions: Int = 0,
    val housing: String? = null,
    val needs: List<String> = emptyList(),
    val vulnerable: List<String> = emptyList(),
    val selfVulnerable: List<String> = emptyList(),
    val notes: String = ""
)

/**
 * 寫進 Admin Envelope 320 bytes 明文的欄位（docs/ADMIN_ENVELOPE_V1.md 第 5 節）。
 *
 * [survey] 為 null 時表示這份回報未附帶狀況調查（`presence` bit1 為 0，調查相關欄位編為 0／空字串）。
 */
data class AdminEnvelopeFields(
    val uid: String? = null,
    val name: String = "",
    val area: String = "",
    val phone: String = "",
    val bloodType: String? = null,
    val medicalInfo: String = "",
    val emergencyContactName: String = "",
    val emergencyContactPhone: String = "",
    val emergencyContactRelation: String = "",
    val survey: AdminEnvelopeSurvey? = null
)

/**
 * Admin Envelope 的明文編碼（第 5 節）與加密（第 4 節），屬 mesh 協定層，不依賴 Firebase。
 *
 * 線路格式（固定 [ENVELOPE_SIZE] = 369 bytes）：
 * ```
 *   [0]        keyId               1 byte   0x00 表示無金鑰（後接 368 bytes 亂數）
 *   [1..32]    ephemeralPublicKey  32 bytes（X25519）
 *   [33..352]  ciphertext          320 bytes（明文固定 320 bytes）
 *   [353..368] GCM tag             16 bytes
 * ```
 *
 * 明文內所有多位元組整數欄位（`injuries`、`needs`）採 big-endian，與跨語言測試向量
 * `tools/admin-envelope/test_vectors.json` 一致。
 */
object AdminEnvelope {
    const val FORMAT_VERSION = 1
    const val ENVELOPE_SIZE = 369
    const val PLAINTEXT_SIZE = 320
    const val HANDLE_BYTES = 6
    const val PUBLIC_KEY_SIZE = 32
    const val PRIVATE_KEY_SIZE = 32
    const val GCM_TAG_SIZE = 16
    const val KEY_ID_NONE = 0x00

    const val PRESENCE_HAS_ACCOUNT = 0x01
    const val PRESENCE_HAS_SURVEY = 0x02
    const val PRESENCE_TRUNCATED = 0x04

    // 文字欄位 UTF-8 位元組上限（docs/ADMIN_ENVELOPE_V1.md 第 5、6 節）
    const val MAX_UID_BYTES = 36
    const val MAX_NAME_BYTES = 18
    const val MAX_AREA_BYTES = 30
    const val MAX_PHONE_BYTES = 16
    const val MAX_MEDICAL_INFO_BYTES = 60
    const val MAX_EMERGENCY_CONTACT_NAME_BYTES = 18
    const val MAX_EMERGENCY_CONTACT_PHONE_BYTES = 16
    const val MAX_EMERGENCY_CONTACT_RELATION_BYTES = 12
    const val MAX_NOTES_BYTES = 75

    private val CONTEXT = "CARES-ADMIN-ENVELOPE-v1".toByteArray(Charsets.US_ASCII)
    private const val OKM_SIZE = 44
    private const val AES_KEY_SIZE = 32
    private const val GCM_TAG_BITS = GCM_TAG_SIZE * 8

    /**
     * 選項代碼表：順序是線路格式的一部分（對應 `flutter_ui/lib/models/health_survey.dart` 與
     * `profile_validation.dart`），新選項只能加在尾端，不得刪除或調換順序。
     */
    val MINOR_INJURY_OPTIONS: List<String> = listOf(
        "擦傷",
        "割傷",
        "瘀傷 / 撞傷",
        "扭傷",
        "燙傷（輕度）",
        "頭暈 / 頭痛",
        "手指或腳趾骨折",
        "輕度呼吸不適"
    )

    val SEVERE_INJURY_OPTIONS: List<String> = listOf(
        "四肢骨折",
        "大量出血",
        "嚴重燙傷",
        "頭部外傷",
        "胸腹部外傷",
        "脊椎傷害",
        "曾短暫失去意識"
    )

    val MOBILITY_OPTIONS: List<String> = listOf(
        "可自行行動",
        "需要協助才能移動",
        "無法移動"
    )

    val LOCATION_OPTIONS: List<String> = listOf(
        "家中",
        "避難所 / 收容處",
        "親友住處",
        "戶外或車上",
        "其他"
    )

    val HOUSING_OPTIONS: List<String> = listOf(
        "沒有損壞",
        "輕微損壞，仍可居住",
        "嚴重損壞，暫時無法居住",
        "不清楚"
    )

    val NEED_OPTIONS: List<String> = listOf(
        "飲用水",
        "食物",
        "藥品",
        "醫療協助",
        "電力 / 充電",
        "保暖衣物",
        "臨時住所",
        "交通接送",
        "心理支持"
    )

    val VULNERABLE_OPTIONS: List<String> = listOf(
        "長者",
        "幼童",
        "孕婦",
        "身心障礙者",
        "慢性病患",
        "寵物"
    )

    val SELF_VULNERABLE_OPTIONS: List<String> = listOf(
        "長者",
        "孕婦",
        "身心障礙者",
        "慢性病患"
    )

    val BLOOD_TYPES: List<String> = listOf(
        "A 型",
        "B 型",
        "O 型",
        "AB 型",
        "不清楚"
    )

    /**
     * 將 [fields] 編成固定 [PLAINTEXT_SIZE]（320）bytes 明文。
     *
     * - `uid` 為空或超過 36 UTF-8 bytes 時留空，且 `presence` bit0 為 0（不設截斷旗標 bit2）。
     * - 其餘文字欄位超過上限時在 UTF-8 字元邊界截斷，並將 `presence` bit2 設為 1。
     * - 尾端未使用空間補 0 至 320 bytes。
     */
    fun encodePlaintext(fields: AdminEnvelopeFields): ByteArray {
        val uidRaw = (fields.uid ?: "").toByteArray(Charsets.UTF_8)
        val hasAccount = uidRaw.isNotEmpty() && uidRaw.size <= MAX_UID_BYTES
        val uidBytes = if (hasAccount) uidRaw else ByteArray(0)

        val survey = fields.survey
        val hasSurvey = survey != null

        var truncated = false
        fun fit(text: String, maxBytes: Int): ByteArray {
            val (bytes, cut) = truncateUtf8(text, maxBytes)
            if (cut) truncated = true
            return bytes
        }

        val nameBytes = fit(fields.name, MAX_NAME_BYTES)
        val areaBytes = fit(fields.area, MAX_AREA_BYTES)
        val phoneBytes = fit(fields.phone, MAX_PHONE_BYTES)
        val medicalBytes = fit(fields.medicalInfo, MAX_MEDICAL_INFO_BYTES)
        val ecNameBytes = fit(fields.emergencyContactName, MAX_EMERGENCY_CONTACT_NAME_BYTES)
        val ecPhoneBytes = fit(fields.emergencyContactPhone, MAX_EMERGENCY_CONTACT_PHONE_BYTES)
        val ecRelBytes = fit(fields.emergencyContactRelation, MAX_EMERGENCY_CONTACT_RELATION_BYTES)
        val notesBytes = if (survey != null) fit(survey.notes, MAX_NOTES_BYTES) else ByteArray(0)

        var presence = 0
        if (hasAccount) presence = presence or PRESENCE_HAS_ACCOUNT
        if (hasSurvey) presence = presence or PRESENCE_HAS_SURVEY
        if (truncated) presence = presence or PRESENCE_TRUNCATED

        val injuriesMask = if (survey != null) {
            encodeBitmap(survey.injuries, MINOR_INJURY_OPTIONS, bitOffset = 0) or
                encodeBitmap(survey.injuries, SEVERE_INJURY_OPTIONS, bitOffset = 8)
        } else 0
        val mobilityCode = if (survey != null) encodeOptionCode(survey.mobility, MOBILITY_OPTIONS) else 0
        val locationCode = if (survey != null) encodeOptionCode(survey.location, LOCATION_OPTIONS) else 0
        val companions = if (survey != null) survey.companions.coerceIn(0, 255) else 0
        val housingCode = if (survey != null) encodeOptionCode(survey.housing, HOUSING_OPTIONS) else 0
        val needsMask = if (survey != null) encodeBitmap(survey.needs, NEED_OPTIONS) else 0
        val vulnerableMask = if (survey != null) encodeBitmap(survey.vulnerable, VULNERABLE_OPTIONS) else 0
        val selfVulnerableMask = if (survey != null) encodeBitmap(survey.selfVulnerable, SELF_VULNERABLE_OPTIONS) else 0

        val bloodTypeCode = encodeOptionCode(fields.bloodType, BLOOD_TYPES)

        // ByteBuffer.allocate 預填為 0，寫完最後一個欄位後剩餘空間自然補 0 到 320 bytes。
        val buffer = ByteBuffer.allocate(PLAINTEXT_SIZE).order(ByteOrder.BIG_ENDIAN)
        buffer.put(FORMAT_VERSION.toByte())
        buffer.put(presence.toByte())
        buffer.putLengthPrefixed(uidBytes)
        buffer.putLengthPrefixed(nameBytes)
        buffer.putLengthPrefixed(areaBytes)
        buffer.putShort(injuriesMask.toShort())
        buffer.put(mobilityCode.toByte())
        buffer.put(locationCode.toByte())
        buffer.put(companions.toByte())
        buffer.put(housingCode.toByte())
        buffer.putShort(needsMask.toShort())
        buffer.put(vulnerableMask.toByte())
        buffer.put(selfVulnerableMask.toByte())
        buffer.putLengthPrefixed(phoneBytes)
        buffer.put(bloodTypeCode.toByte())
        buffer.putLengthPrefixed(medicalBytes)
        buffer.putLengthPrefixed(ecNameBytes)
        buffer.putLengthPrefixed(ecPhoneBytes)
        buffer.putLengthPrefixed(ecRelBytes)
        buffer.putLengthPrefixed(notesBytes)
        return buffer.array()
    }

    /**
     * 無金鑰（開發版空表）或實驗發送器使用的 Admin Envelope：0x00 後接 368 bytes 亂數，共 369 bytes。
     */
    fun filler(randomBytes: (Int) -> ByteArray = ::secureRandomBytes): ByteArray {
        val body = randomBytes(ENVELOPE_SIZE - 1)
        require(body.size == ENVELOPE_SIZE - 1) {
            "亂數長度必須是 ${ENVELOPE_SIZE - 1} bytes，收到 ${body.size} bytes"
        }
        return ByteArray(ENVELOPE_SIZE).also { out ->
            out[0] = KEY_ID_NONE.toByte()
            body.copyInto(out, destinationOffset = 1)
        }
    }

    /**
     * 將 320 bytes [plaintext] 以 [keyTable] 上最大的 keyId 加密成 369 bytes 的 Admin Envelope。
     *
     * [keyTable] 為空時回傳 keyId 0x00 的 369 bytes 亂數填充（[filler]）。
     * [randomBytes] 用於產生一次性 X25519 私鑰（32 bytes）或空表時的填充亂數（368 bytes），方便測試注入固定值。
     */
    fun seal(
        plaintext: ByteArray,
        reporterHandle: ByteArray,
        keyTable: AdminEnvelopeKeyTable = AdminEnvelopeKeyTable.PRODUCTION,
        randomBytes: (Int) -> ByteArray = ::secureRandomBytes
    ): ByteArray {
        require(plaintext.size == PLAINTEXT_SIZE) {
            "明文必須是 $PLAINTEXT_SIZE bytes，收到 ${plaintext.size} bytes"
        }
        require(reporterHandle.size == HANDLE_BYTES) {
            "reporterHandle 必須是 $HANDLE_BYTES bytes，收到 ${reporterHandle.size} bytes"
        }

        val (keyId, adminPublicKey) = keyTable.latest() ?: return filler(randomBytes)

        val ephemeralPrivateBytes = randomBytes(PRIVATE_KEY_SIZE)
        require(ephemeralPrivateBytes.size == PRIVATE_KEY_SIZE) {
            "一次性 X25519 私鑰必須是 $PRIVATE_KEY_SIZE bytes，收到 ${ephemeralPrivateBytes.size} bytes"
        }

        val ephemeralPrivate = X25519PrivateKeyParameters(ephemeralPrivateBytes, 0)
        val ephemeralPublicKey = ephemeralPrivate.generatePublicKey().encoded

        val agreement = X25519Agreement().apply { init(ephemeralPrivate) }
        val shared = ByteArray(agreement.agreementSize)
        agreement.calculateAgreement(X25519PublicKeyParameters(adminPublicKey, 0), shared, 0)
        check(!shared.all { it == 0.toByte() }) { "X25519 共享金鑰全為 0，中止加密" }

        val keyIdByte = byteArrayOf(keyId.toByte())
        val info = CONTEXT + keyIdByte + ephemeralPublicKey + adminPublicKey
        val okm = hkdfSha256(ikm = shared, salt = reporterHandle, info = info)
        val key = okm.copyOfRange(0, AES_KEY_SIZE)
        val nonce = okm.copyOfRange(AES_KEY_SIZE, OKM_SIZE)
        val aad = CONTEXT + keyIdByte + reporterHandle

        val ciphertextAndTag = Cipher.getInstance("AES/GCM/NoPadding").run {
            init(Cipher.ENCRYPT_MODE, SecretKeySpec(key, "AES"), GCMParameterSpec(GCM_TAG_BITS, nonce))
            updateAAD(aad)
            doFinal(plaintext)
        }

        return ByteArray(ENVELOPE_SIZE).also { out ->
            out[0] = keyId.toByte()
            ephemeralPublicKey.copyInto(out, destinationOffset = 1)
            ciphertextAndTag.copyInto(out, destinationOffset = 1 + PUBLIC_KEY_SIZE)
        }
    }

    /** 編碼 [fields] 並直接加密成 369 bytes Admin Envelope。 */
    fun seal(
        fields: AdminEnvelopeFields,
        reporterHandle: ByteArray,
        keyTable: AdminEnvelopeKeyTable = AdminEnvelopeKeyTable.PRODUCTION,
        randomBytes: (Int) -> ByteArray = ::secureRandomBytes
    ): ByteArray = seal(encodePlaintext(fields), reporterHandle, keyTable, randomBytes)

    /** 在 UTF-8 字元邊界截斷 [text]，使其不超過 [maxBytes]。 */
    internal fun truncateUtf8(text: String, maxBytes: Int): Pair<ByteArray, Boolean> {
        val bytes = text.toByteArray(Charsets.UTF_8)
        if (bytes.size <= maxBytes) return bytes to false
        var end = maxBytes
        // UTF-8 續接位元組皆為 10xxxxxx (0x80..0xBF)；往前退到非續接位元組即落在完整字元邊界。
        while (end > 0 && (bytes[end].toInt() and 0xC0) == 0x80) {
            end--
        }
        return bytes.copyOf(end) to true
    }

    private fun ByteBuffer.putLengthPrefixed(bytes: ByteArray) {
        put(bytes.size.toByte())
        put(bytes)
    }

    private fun encodeOptionCode(value: String?, options: List<String>): Int {
        if (value.isNullOrEmpty()) return 0
        val idx = options.indexOf(value)
        return if (idx >= 0) idx + 1 else 0
    }

    private fun encodeBitmap(values: List<String>, options: List<String>, bitOffset: Int = 0): Int {
        var mask = 0
        for (item in values) {
            val idx = options.indexOf(item)
            if (idx >= 0) {
                mask = mask or (1 shl (bitOffset + idx))
            }
        }
        return mask
    }

    private fun hkdfSha256(ikm: ByteArray, salt: ByteArray, info: ByteArray): ByteArray {
        val okm = ByteArray(OKM_SIZE)
        HKDFBytesGenerator(SHA256Digest())
            .apply { init(HKDFParameters(ikm, salt, info)) }
            .generateBytes(okm, 0, OKM_SIZE)
        return okm
    }

    private fun secureRandomBytes(size: Int): ByteArray = ByteArray(size).also { SecureRandom().nextBytes(it) }
}
