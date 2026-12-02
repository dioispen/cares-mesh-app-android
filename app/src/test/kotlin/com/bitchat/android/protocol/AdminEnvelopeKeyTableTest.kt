package com.bitchat.android.protocol

import com.bitchat.android.testsupport.hex
import com.google.gson.JsonParser
import org.junit.Assert.assertArrayEquals
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertNotNull
import org.junit.Assert.assertNull
import org.junit.Assert.assertTrue
import org.junit.Test
import java.io.File

/**
 * 驗證 [AdminEnvelopeKeyTable] 與 `tools/admin-envelope/admin_envelope_public_keys.json` 完全一致，
 * 且絕不內建測試向量裡的公鑰（測試向量的私鑰是公開的）。
 */
class AdminEnvelopeKeyTableTest {

    @Test
    fun `production table matches admin_envelope_public_keys json exactly`() {
        val registered = JsonParser.parseString(repoFile("tools/admin-envelope/admin_envelope_public_keys.json").readText())
            .asJsonObject
        val expected = registered.entrySet().associate { (name, value) ->
            Integer.decode(name) to hex(value.asString)
        }

        assertEquals(expected.keys, AdminEnvelopeKeyTable.PRODUCTION.keyIds)
        expected.forEach { (keyId, publicKey) ->
            assertArrayEquals("keyId $keyId", publicKey, AdminEnvelopeKeyTable.PRODUCTION.publicKey(keyId))
        }
    }

    @Test
    fun `production table never contains any test vector public key`() {
        val vectors = JsonParser.parseString(repoFile("tools/admin-envelope/test_vectors.json").readText())
            .asJsonObject
        val vectorKeys = vectors.getAsJsonObject("keys").entrySet().map { (_, entry) ->
            hex(entry.asJsonObject.get("publicHex").asString)
        }
        assertTrue(vectorKeys.isNotEmpty())

        for (vectorKey in vectorKeys) {
            assertFalse(
                AdminEnvelopeKeyTable.PRODUCTION.keyIds.any {
                    AdminEnvelopeKeyTable.PRODUCTION.publicKey(it)!!.contentEquals(vectorKey)
                }
            )
        }
    }

    @Test
    fun `latest returns the largest keyId and null when empty`() {
        assertNull(AdminEnvelopeKeyTable.EMPTY.latest())
        assertTrue(AdminEnvelopeKeyTable.EMPTY.isEmpty)

        val key1 = ByteArray(32) { 0x11 }
        val key3 = ByteArray(32) { 0x33 }
        val key2 = ByteArray(32) { 0x22 }
        val table = AdminEnvelopeKeyTable(mapOf(0x01 to key1, 0x03 to key3, 0x02 to key2))

        val latest = table.latest()
        assertNotNull(latest)
        assertEquals(0x03, latest!!.first)
        assertArrayEquals(key3, latest.second)
    }

    @Test
    fun `unknown keyId returns null and returned arrays are defensive copies`() {
        assertNull(AdminEnvelopeKeyTable.PRODUCTION.publicKey(0x00))
        assertNull(AdminEnvelopeKeyTable.PRODUCTION.publicKey(0x02))

        val original = AdminEnvelopeKeyTable.PRODUCTION.publicKey(0x01)!!
        val mutated = AdminEnvelopeKeyTable.PRODUCTION.publicKey(0x01)!!
        mutated[0] = (mutated[0].toInt() xor 0xFF).toByte()
        assertArrayEquals(original, AdminEnvelopeKeyTable.PRODUCTION.publicKey(0x01))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `keyId 0x00 is reserved`() {
        AdminEnvelopeKeyTable(mapOf(0x00 to ByteArray(32)))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `keyId above 0xFF is rejected`() {
        AdminEnvelopeKeyTable(mapOf(0x100 to ByteArray(32)))
    }

    @Test(expected = IllegalArgumentException::class)
    fun `public key must be 32 bytes`() {
        AdminEnvelopeKeyTable(mapOf(0x01 to ByteArray(31)))
    }

    private fun repoFile(relativePath: String): File =
        listOf(File("../$relativePath"), File(relativePath)).first { it.isFile }
}
