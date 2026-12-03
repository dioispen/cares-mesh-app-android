package com.bitchat.android.gateway

import android.util.Log
import com.bitchat.android.protocol.SupplyExchangeAction
import com.google.android.gms.tasks.Task
import com.google.firebase.Timestamp
import com.google.firebase.firestore.Blob
import com.google.firebase.firestore.FieldValue
import com.google.firebase.firestore.FirebaseFirestore
import com.google.firebase.firestore.FirebaseFirestoreException
import kotlinx.coroutines.CancellationException
import kotlinx.coroutines.suspendCancellableCoroutine
import kotlinx.coroutines.withTimeoutOrNull
import kotlin.coroutines.resume
import kotlin.coroutines.resumeWithException

/**
 * [MeshSupplyUploader] backed by Firestore。一筆封包分兩步寫，都不先讀：
 *
 * 1. `set` 到 `mesh_supply_packets/{packetId}`（給管理後台）。規則只允許 create，同一個 Packet ID
 *    已被別的 Gateway 寫過時得到 PERMISSION_DENIED，視同已上傳。
 * 2. 一個 batch：建立 `supply_counted/{exchangeId}`，並把 `supply_items/{itemId}` 對應的總量加上
 *    數量，物資頁的「已申請／已承諾／仍缺」才會算到只經 mesh 送出的申請。標記只能建立一次，
 *    申請者本人或別的 Gateway 先計過時得到 PERMISSION_DENIED；物資不在型錄上時得到 NOT_FOUND。
 *    兩者都視同完成，總量不會重複加。
 *
 * 任一步遇到暫時性錯誤就回 TRANSIENT_FAILURE，[MeshSupplyGateway] 會整筆重試：第 1 步這時已經寫過，
 * 會得到 PERMISSION_DENIED 並直接進第 2 步。
 */
class FirestoreMeshSupplyUploader(
    private val firestore: FirebaseFirestore = FirebaseFirestore.getInstance(),
    private val timeoutMs: Long = UPLOAD_TIMEOUT_MS
) : MeshSupplyUploader {

    override suspend fun upload(packet: GatewaySupplyPacket, gatewayUid: String): UploadResult {
        val packetResult = writePacket(packet, gatewayUid)
        if (packetResult == UploadResult.TRANSIENT_FAILURE) return packetResult
        return if (writeCount(packet, gatewayUid) == UploadResult.TRANSIENT_FAILURE) {
            UploadResult.TRANSIENT_FAILURE
        } else {
            packetResult
        }
    }

    private suspend fun writePacket(packet: GatewaySupplyPacket, gatewayUid: String): UploadResult = try {
        val write = firestore.collection(MESH_SUPPLY_PACKETS)
            .document(packet.packetId)
            .set(meshSupplyDocument(packet, gatewayUid))
        if (withTimeoutOrNull(timeoutMs) { write.awaitCompletion() } != null) {
            UploadResult.UPLOADED
        } else {
            UploadResult.TRANSIENT_FAILURE
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        classifyUploadFailure(e).also { Log.w(TAG, "mesh_supply_packets write failed (${errorCode(e)}): $it") }
    }

    private suspend fun writeCount(packet: GatewaySupplyPacket, gatewayUid: String): UploadResult = try {
        val supply = packet.supply
        val batch = firestore.batch()
        batch.set(
            firestore.collection(SUPPLY_COUNTED).document(supply.exchangeId),
            supplyCountedDocument(packet, gatewayUid)
        )
        batch.update(
            firestore.collection(SUPPLY_ITEMS).document(supply.itemId),
            supplyItemCountUpdate(packet)
        )
        val write = batch.commit()
        if (withTimeoutOrNull(timeoutMs) { write.awaitCompletion() } != null) {
            UploadResult.UPLOADED
        } else {
            UploadResult.TRANSIENT_FAILURE
        }
    } catch (e: CancellationException) {
        throw e
    } catch (e: Exception) {
        classifyCountFailure(e).also {
            if (it == UploadResult.TRANSIENT_FAILURE) {
                Log.w(TAG, "supply_counted write failed (${errorCode(e)}); will retry")
            } else {
                Log.i(TAG, "supply ${packet.supply.exchangeId.take(8)} already counted or not in the catalog (${errorCode(e)})")
            }
        }
    }

    private companion object {
        const val TAG = "FirestoreMeshSupplyUploader"
        const val UPLOAD_TIMEOUT_MS = 30_000L

        fun errorCode(e: Exception): String = (e as? FirebaseFirestoreException)?.code?.name ?: e.javaClass.simpleName
    }
}

internal const val MESH_SUPPLY_PACKETS = "mesh_supply_packets"
internal const val SUPPLY_COUNTED = "supply_counted"
internal const val SUPPLY_ITEMS = "supply_items"
internal const val MESH_SUPPLY_SCHEMA_VERSION = 1

/**
 * `mesh_supply_packets/{packetId}` 文件（docs/MESH_SUPPLY_PACKETS.md）。`firestore.rules` 只接受
 * 這些鍵。`exchangeId` 與發送者本人寫進 `supply_requests`／`supply_pledges` 的文件 ID 相同，
 * 後台靠它去重。
 */
internal fun meshSupplyDocument(packet: GatewaySupplyPacket, gatewayUid: String): Map<String, Any?> = mapOf(
    "schemaVersion" to MESH_SUPPLY_SCHEMA_VERSION,
    "packetId" to packet.packetId,
    "exchangeId" to packet.supply.exchangeId,
    "action" to packet.supply.action.value,
    "originPeerId" to packet.senderPeerID,
    "itemId" to packet.supply.itemId,
    "itemName" to packet.supply.itemName,
    "quantity" to packet.supply.quantity,
    "unit" to packet.supply.unit,
    "createdAt" to Timestamp(packet.createdAtMs / 1000, ((packet.createdAtMs % 1000) * 1_000_000).toInt()),
    "uploadedAt" to FieldValue.serverTimestamp(),
    "gatewayUid" to gatewayUid,
    "rawPacket" to Blob.fromBytes(packet.rawPacket)
)

/**
 * `supply_counted/{exchangeId}`：這筆申請／捐贈已計入總量的標記。`firestore.rules` 只接受這些鍵，
 * 且 `countedBy` 必須是寫入者、`countedAt` 必須是伺服器時間。
 */
internal fun supplyCountedDocument(packet: GatewaySupplyPacket, countedBy: String): Map<String, Any?> = mapOf(
    "exchangeId" to packet.supply.exchangeId,
    "action" to packet.supply.action.value,
    "itemId" to packet.supply.itemId,
    "quantity" to packet.supply.quantity,
    "countedBy" to countedBy,
    "countedAt" to FieldValue.serverTimestamp()
)

/** 與標記同一個 batch 寫進 `supply_items/{itemId}` 的更新：申請加需求量、捐贈加承諾量。 */
internal fun supplyItemCountUpdate(packet: GatewaySupplyPacket): Map<String, Any> {
    val totalField = when (packet.supply.action) {
        SupplyExchangeAction.REQUEST -> "totalRequestedQty"
        SupplyExchangeAction.OFFER -> "totalPledgedQty"
    }
    return mapOf(
        totalField to FieldValue.increment(packet.supply.quantity),
        "lastExchangeId" to packet.supply.exchangeId
    )
}

/**
 * 計數那一步的錯誤：PERMISSION_DENIED（已經有人計過）與 NOT_FOUND（物資不在型錄上）重試也不會
 * 成功，視同完成；其餘可能之後會成功。
 */
internal fun classifyCountFailure(e: Exception): UploadResult =
    when ((e as? FirebaseFirestoreException)?.code) {
        FirebaseFirestoreException.Code.PERMISSION_DENIED,
        FirebaseFirestoreException.Code.NOT_FOUND -> UploadResult.PERMISSION_DENIED
        else -> UploadResult.TRANSIENT_FAILURE
    }

private suspend fun Task<*>.awaitCompletion(): Unit = suspendCancellableCoroutine { continuation ->
    addOnCompleteListener { task ->
        val error = task.exception
        when {
            error != null -> continuation.resumeWithException(error)
            task.isCanceled -> continuation.resumeWithException(IllegalStateException("Firestore write was cancelled"))
            else -> continuation.resume(Unit)
        }
    }
}
