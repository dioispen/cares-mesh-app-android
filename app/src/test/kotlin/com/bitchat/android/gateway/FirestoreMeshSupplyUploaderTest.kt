package com.bitchat.android.gateway

import android.os.Build
import com.bitchat.android.protocol.SupplyExchangeAction
import com.bitchat.android.protocol.SupplyExchangePacket
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestoreException
import com.google.firebase.firestore.FirebaseFirestoreException.Code
import org.junit.Assert.assertEquals
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config
import java.io.IOException

/**
 * 物資 Gateway 的 Firestore adapter：計數那一步寫的標記與 supply_items 更新，要和 `firestore.rules`
 * 的 supply_counted／supply_items 規則對得上；錯誤分類決定要不要重試。實際寫入留給實機驗收。
 */
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.P], manifest = Config.NONE)
class FirestoreMeshSupplyUploaderTest {

    @Test
    fun `the counted marker carries exactly the fields the rules accept`() {
        val marker = supplyCountedDocument(packet(), "uid-gateway")

        assertEquals(setOf("exchangeId", "action", "itemId", "quantity", "countedBy", "countedAt"), marker.keys)
        assertEquals(EXCHANGE_ID, marker["exchangeId"])
        assertEquals("request", marker["action"])
        assertEquals("water", marker["itemId"])
        assertEquals(12L, marker["quantity"])
        assertEquals("uid-gateway", marker["countedBy"])
        assertEquals(FieldValue.serverTimestamp(), marker["countedAt"])
    }

    @Test
    fun `a request adds to totalRequestedQty and an offer to totalPledgedQty, naming the marker`() {
        val request = supplyItemCountUpdate(packet(SupplyExchangeAction.REQUEST))
        assertEquals(setOf("totalRequestedQty", "lastExchangeId"), request.keys)
        assertIncrement(request["totalRequestedQty"])
        assertEquals(EXCHANGE_ID, request["lastExchangeId"])

        val offer = supplyItemCountUpdate(packet(SupplyExchangeAction.OFFER))
        assertEquals(setOf("totalPledgedQty", "lastExchangeId"), offer.keys)
        assertIncrement(offer["totalPledgedQty"])
    }

    @Test
    fun `already counted and not in the catalog are final, the rest is retried`() {
        assertEquals(UploadResult.PERMISSION_DENIED, classifyCountFailure(firestoreError(Code.PERMISSION_DENIED)))
        assertEquals(UploadResult.PERMISSION_DENIED, classifyCountFailure(firestoreError(Code.NOT_FOUND)))

        for (code in listOf(Code.UNAVAILABLE, Code.DEADLINE_EXCEEDED, Code.UNAUTHENTICATED, Code.ABORTED)) {
            assertEquals(code.name, UploadResult.TRANSIENT_FAILURE, classifyCountFailure(firestoreError(code)))
        }
        assertEquals(UploadResult.TRANSIENT_FAILURE, classifyCountFailure(IOException("offline")))
    }

    /** FieldValue.increment 沒有實作 equals，只能確認它是 increment 而不是直接寫入一個數字。 */
    private fun assertIncrement(value: Any?) {
        assertTrue("expected FieldValue.increment, got $value", value is FieldValue && value.javaClass.name.contains("Increment"))
    }

    private fun firestoreError(code: Code) = FirebaseFirestoreException(code.name, code)

    private fun packet(action: SupplyExchangeAction = SupplyExchangeAction.REQUEST) = GatewaySupplyPacket(
        supply = SupplyExchangePacket(
            action = action,
            exchangeId = EXCHANGE_ID,
            itemId = "water",
            itemName = "礦泉水",
            quantity = 12,
            unit = "瓶"
        ),
        senderPeerID = "0102030405060708",
        packetId = "0123456789abcdef0123456789abcdef",
        rawPacket = byteArrayOf(0x01, 0x32),
        createdAtMs = 1_800_000_000_000L
    )

    private companion object {
        const val EXCHANGE_ID = "fedcba9876543210fedcba9876543210"
    }
}
