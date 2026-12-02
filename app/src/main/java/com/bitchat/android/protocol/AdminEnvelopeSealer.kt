package com.bitchat.android.protocol

/**
 * 記住上一份 Admin Envelope，只在明文、keyId 或 Reporter Handle 改變時才重新加密
 * （docs/ADMIN_ENVELOPE_V1.md 第 4 節）。
 *
 * 執行緒安全，只保存在記憶體裡，不寫入磁碟，也不依賴 Firebase。
 * 公鑰表為空（keyId 0x00）時同樣沿用同一份填充，讓內容未變時連續送出的位元組完全一致。
 */
class AdminEnvelopeSealer(
    private val keyTable: () -> AdminEnvelopeKeyTable = { AdminEnvelopeKeyTable.PRODUCTION },
    private val sealFn: (plaintext: ByteArray, reporterHandle: ByteArray, keyTable: AdminEnvelopeKeyTable) -> ByteArray =
        { plaintext, handle, table -> AdminEnvelope.seal(plaintext, handle, table) }
) {
    private class Cached(
        val plaintext: ByteArray,
        val keyId: Int,
        val reporterHandle: ByteArray,
        val envelope: ByteArray
    )

    private val lock = Any()
    private var last: Cached? = null

    /** 將 [fields] 編成 320 bytes 明文後加密，內容未變時沿用上一份 369 bytes 密文。 */
    fun seal(fields: AdminEnvelopeFields, reporterHandle: ByteArray): ByteArray =
        seal(AdminEnvelope.encodePlaintext(fields), reporterHandle)

    /** 將 320 bytes [plaintext] 加密，只在明文、keyId 或 [reporterHandle] 改變時重新加密。 */
    fun seal(plaintext: ByteArray, reporterHandle: ByteArray): ByteArray {
        require(plaintext.size == AdminEnvelope.PLAINTEXT_SIZE) {
            "明文必須是 ${AdminEnvelope.PLAINTEXT_SIZE} bytes，收到 ${plaintext.size} bytes"
        }
        require(reporterHandle.size == AdminEnvelope.HANDLE_BYTES) {
            "reporterHandle 必須是 ${AdminEnvelope.HANDLE_BYTES} bytes，收到 ${reporterHandle.size} bytes"
        }

        val table = keyTable()
        val keyId = table.latest()?.first ?: AdminEnvelope.KEY_ID_NONE

        synchronized(lock) {
            val cached = last
            if (cached != null &&
                cached.keyId == keyId &&
                cached.reporterHandle.contentEquals(reporterHandle) &&
                cached.plaintext.contentEquals(plaintext)
            ) {
                return cached.envelope.copyOf()
            }
            val envelope = sealFn(plaintext, reporterHandle, table)
            require(envelope.size == AdminEnvelope.ENVELOPE_SIZE) {
                "Admin Envelope 必須是 ${AdminEnvelope.ENVELOPE_SIZE} bytes，收到 ${envelope.size} bytes"
            }
            last = Cached(
                plaintext = plaintext.copyOf(),
                keyId = keyId,
                reporterHandle = reporterHandle.copyOf(),
                envelope = envelope.copyOf()
            )
            return envelope.copyOf()
        }
    }

    /** 清除記憶體裡的快取。 */
    fun clear() {
        synchronized(lock) { last = null }
    }
}
