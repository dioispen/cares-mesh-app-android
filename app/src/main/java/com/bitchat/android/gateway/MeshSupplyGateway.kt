package com.bitchat.android.gateway

import android.util.Log
import com.bitchat.android.util.AppConstants
import kotlinx.coroutines.CoroutineScope
import kotlinx.coroutines.channels.Channel
import kotlinx.coroutines.launch

/**
 * 物資封包的 Gateway：已登入、有網路的手機，把經 mesh 收到、驗證通過的別人的物資需求／捐贈
 * 寫進 Firestore 的 `mesh_supply_packets/{packetId}`，給管理後台調度物資用。
 *
 * 結構與 [MeshGateway] 相同：輸入只有 [onPacket]、[onNetworkChanged]、[onSignedIn]、
 * [onEnabledChanged]，依到達順序在單一 coroutine 處理；輸出只有注入的 [uploader]。跟著同一個
 * 「代傳附近的求救與回報」開關（#113）。
 *
 * 與 Health Report 不同的是去重的鍵：物資封包是事件、不是狀態，同一個人可以送很多筆，所以以
 * Packet ID 為單位，每筆只傳一次；規則不允許 update，別的 Gateway 先寫到就得到 PERMISSION_DENIED，
 * 視同已上傳。
 *
 * 上傳條件：開關開啟、已登入、封包年齡不超過 [retentionMs] 且標頭時間不比現在晚 10 分鐘以上、
 * 這個 Packet ID 還沒傳過。沒網路或暫時性錯誤時暫存在記憶體（不寫磁碟），網路恢復、登入或下一筆
 * 即時上傳成功時補傳。
 *
 * 計數限流：mesh 封包不需要帳號就能廣播，為了防止單一發送者隨手灌大物資型錄總量，每個
 * `senderPeerID` 在滑動的 [countWindowMs]（預設 60 分鐘）內最多計 [maxCountsPerSender]（預設 10）
 * 筆；超過額度的封包照樣上傳 `mesh_supply_packets`，只是 `count = false` 不計入型錄總量。
 * 限制：mesh 身分可以自行重產生，換一個 `senderPeerID` 就能繞過，這層只擋隨手的灌量。
 */
class MeshSupplyGateway(
    private val uploader: MeshSupplyUploader,
    private val nowMs: () -> Long,
    scope: CoroutineScope,
    private val retentionMs: Long = AppConstants.Sync.HEALTH_REPORT_RETENTION_MS,
    private val maxHeldPackets: Int = MAX_HELD_PACKETS,
    private val countWindowMs: Long = COUNT_WINDOW_MS,
    private val maxCountsPerSender: Int = MAX_COUNTS_PER_SENDER,
    private val maxTrackedSenders: Int = MAX_TRACKED_SENDERS
) {
    private sealed interface Input {
        class Packet(val packet: GatewaySupplyPacket) : Input
        class Network(val available: Boolean) : Input
        class Account(val uid: String?) : Input
        class Enabled(val enabled: Boolean) : Input
    }

    /** 封包與第一次考慮時做好的計數決定；暫存重試時沿用，不再重算也不多扣額度。 */
    private class PendingPacket(
        val packet: GatewaySupplyPacket,
        val count: Boolean
    )

    private val inputs = Channel<Input>(Channel.UNLIMITED)

    private var enabled = true
    private var online = false
    private var gatewayUid: String? = null
    private var lastSignedInUid: String? = null

    /** Packet ID → 上傳（或確認已在 Firestore 上）時的 createdAt，過期後忘掉。 */
    private val uploaded = HashMap<String, Long>()

    /** 等著上傳的封包：Packet ID → 封包與計數決定，依收到順序。 */
    private val held = LinkedHashMap<String, PendingPacket>()

    /**
     * 每個發送者在滑動視窗內已計入總量的時間戳（毫秒），依最近活動順序；最多追蹤
     * [maxTrackedSenders] 個發送者，超過就丟最舊的，避免被大量假身分撐爆記憶體。
     */
    private val countedAtBySender = LinkedHashMap<String, ArrayDeque<Long>>()

    init {
        scope.launch {
            for (input in inputs) handle(input)
        }
    }

    fun onPacket(packet: GatewaySupplyPacket) {
        inputs.trySend(Input.Packet(packet))
    }

    fun onNetworkChanged(available: Boolean) {
        inputs.trySend(Input.Network(available))
    }

    fun onSignedIn(uid: String?) {
        inputs.trySend(Input.Account(uid))
    }

    fun onEnabledChanged(enabled: Boolean) {
        inputs.trySend(Input.Enabled(enabled))
    }

    fun stop() {
        inputs.close()
    }

    private suspend fun handle(input: Input) {
        when (input) {
            is Input.Packet -> consider(input.packet)
            is Input.Network -> {
                val reconnected = input.available && !online
                online = input.available
                if (reconnected) catchUp()
            }
            is Input.Account -> {
                gatewayUid = input.uid
                if (input.uid != null) {
                    if (lastSignedInUid != null && input.uid != lastSignedInUid) held.clear()
                    lastSignedInUid = input.uid
                    catchUp()
                }
            }
            is Input.Enabled -> {
                enabled = input.enabled
                if (enabled) catchUp() else held.clear()
            }
        }
    }

    private suspend fun consider(packet: GatewaySupplyPacket) {
        if (!enabled) return
        val uid = gatewayUid ?: return
        forgetExpired()
        if (!isFresh(packet) || uploaded.containsKey(packet.packetId)) return
        // 已暫存的封包沿用第一次的計數決定，避免重複收到時多扣額度。
        val existing = held[packet.packetId]
        if (existing != null) {
            if (online && upload(existing, uid)) catchUp()
            return
        }
        val pending = PendingPacket(packet, allowCount(packet))
        if (!online) {
            hold(pending)
        } else if (upload(pending, uid)) {
            catchUp()
        }
    }

    private suspend fun catchUp() {
        val uid = gatewayUid ?: return
        if (!enabled || !online) return
        forgetExpired()
        for (pending in held.values.toList()) {
            if (!upload(pending, uid)) break
        }
    }

    /** 回傳是否該繼續上傳下一筆。 */
    private suspend fun upload(pending: PendingPacket, uid: String): Boolean {
        val packet = pending.packet
        when (uploader.upload(packet, uid, pending.count)) {
            UploadResult.UPLOADED -> markUploaded(packet)
            UploadResult.PERMISSION_DENIED -> {
                Log.i(TAG, "Firestore refused supply packet ${packet.packetId.take(8)}; counting it as already uploaded")
                markUploaded(packet)
            }
            UploadResult.TRANSIENT_FAILURE -> {
                Log.w(TAG, "Supply packet ${packet.packetId.take(8)} not uploaded; held for the next network event")
                hold(pending)
                return false
            }
        }
        return true
    }

    private fun hold(pending: PendingPacket) {
        val packetId = pending.packet.packetId
        if (held.containsKey(packetId)) return
        held[packetId] = pending
        if (held.size > maxHeldPackets) {
            held.remove(held.keys.first())
        }
    }

    private fun allowCount(packet: GatewaySupplyPacket): Boolean {
        val now = nowMs()
        pruneCountHistory(now)
        val sender = packet.senderPeerID
        val times = countedAtBySender.remove(sender) ?: ArrayDeque()
        if (times.size >= maxCountsPerSender) {
            if (times.isNotEmpty()) countedAtBySender[sender] = times
            Log.i(
                TAG,
                "Sender ${sender.take(8)} reached $maxCountsPerSender counted supplies in ${countWindowMs}ms; " +
                    "uploading ${packet.packetId.take(8)} without counting"
            )
            return false
        }
        times.addLast(now)
        countedAtBySender[sender] = times
        while (countedAtBySender.size > maxTrackedSenders && countedAtBySender.isNotEmpty()) {
            countedAtBySender.remove(countedAtBySender.keys.first())
        }
        return true
    }

    private fun pruneCountHistory(now: Long) {
        val cutoff = now - countWindowMs
        val iterator = countedAtBySender.entries.iterator()
        while (iterator.hasNext()) {
            val times = iterator.next().value
            times.removeAll { it <= cutoff }
            if (times.isEmpty()) iterator.remove()
        }
    }

    /**
     * 標頭時間是發送者的時鐘。比現在晚超過 [MAX_FUTURE_SKEW_MS] 的封包 firestore.rules 也不收，
     * 遠在未來的連 Firestore Timestamp 都建不出來；若暫存起來，[forgetExpired] 永遠清不掉它，
     * 每次 [catchUp] 都會卡在它前面。
     */
    private fun isFresh(packet: GatewaySupplyPacket): Boolean {
        val ageMs = nowMs() - packet.createdAtMs
        return ageMs >= -MAX_FUTURE_SKEW_MS && ageMs <= retentionMs
    }

    private fun markUploaded(packet: GatewaySupplyPacket) {
        uploaded[packet.packetId] = packet.createdAtMs
        held.remove(packet.packetId)
    }

    private fun forgetExpired() {
        val now = nowMs()
        val oldestFresh = now - retentionMs
        held.values.removeAll { it.packet.createdAtMs < oldestFresh }
        uploaded.values.removeAll { it < oldestFresh }
        pruneCountHistory(now)
    }

    private companion object {
        const val TAG = "MeshSupplyGateway"
        const val MAX_HELD_PACKETS = 1_000
        const val COUNT_WINDOW_MS = 60 * 60 * 1000L
        const val MAX_COUNTS_PER_SENDER = 10
        const val MAX_TRACKED_SENDERS = 1_000

        /** 與 firestore.rules 的 `createdAt <= request.time + 10m` 相同。 */
        const val MAX_FUTURE_SKEW_MS = 10 * 60 * 1000L
    }
}
