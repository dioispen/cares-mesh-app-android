package com.bitchat.android.protocol

import com.bitchat.android.util.dataFromHexString

/**
 * App 內建的 Administrator X25519 公鑰對照表（docs/ADMIN_ENVELOPE_V1.md 第 4 節）。
 *
 * 與 Admin Notice 的 Ed25519 簽章公鑰表（`AdminKeyTable`）分開：這裡存放的是加密 Admin Envelope
 * 用的 X25519 公鑰。加密時一律使用表上最大的 keyId；表是空的時，[AdminEnvelope.seal] 改輸出
 * keyId 0x00 的隨機填充（369 bytes）。
 */
class AdminEnvelopeKeyTable(keys: Map<Int, ByteArray>) {

    private val keys: Map<Int, ByteArray> = keys.mapValues { (keyId, publicKey) ->
        require(keyId in 0x01..0xFF) { "keyId 0x%02x 無效：0x00 保留給無金鑰／實驗填充".format(keyId) }
        require(publicKey.size == PUBLIC_KEY_SIZE) { "keyId 0x%02x：X25519 公鑰必須是 32 bytes".format(keyId) }
        publicKey.copyOf()
    }

    val keyIds: Set<Int> get() = keys.keys

    val isEmpty: Boolean get() = keys.isEmpty()

    /** 取得 [keyId] 對應的公鑰複本，不存在時回傳 null。 */
    fun publicKey(keyId: Int): ByteArray? = keys[keyId]?.copyOf()

    /** 表上最大的 keyId 與對應公鑰複本；表是空的時回傳 null。 */
    fun latest(): Pair<Int, ByteArray>? {
        val maxId = keys.keys.maxOrNull() ?: return null
        return maxId to keys.getValue(maxId).copyOf()
    }

    companion object {
        const val PUBLIC_KEY_SIZE = 32

        /** 空的公鑰表：加密時輸出 keyId 0x00 的 369 bytes 填充。 */
        val EMPTY = AdminEnvelopeKeyTable(emptyMap())

        /**
         * App 內建的對照表，與 `tools/admin-envelope/admin_envelope_public_keys.json` 保持完全一致
         * （由 `AdminEnvelopeKeyTableTest` 鎖住）。
         *
         * 目前先放開發用測試公鑰；正式金鑰由 Administrator 以 `keygen` 產生後替換，比照 Admin Notice
         * 換 0x01 公鑰的做法。測試向量的私鑰是公開的，絕不能放進這張表。
         */
        val PRODUCTION = AdminEnvelopeKeyTable(
            mapOf(
                0x01 to "f37e75dd1431637bfcc629ecd0b03162cc543c0b502b62d7f101baf0f1cdd510".dataFromHexString()!!
            )
        )
    }
}
