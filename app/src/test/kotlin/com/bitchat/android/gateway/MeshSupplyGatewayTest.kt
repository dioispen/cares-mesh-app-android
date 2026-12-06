package com.bitchat.android.gateway

import android.os.Build
import com.bitchat.android.protocol.SupplyExchangeAction
import com.bitchat.android.protocol.SupplyExchangePacket
import kotlinx.coroutines.ExperimentalCoroutinesApi
import kotlinx.coroutines.test.TestScope
import kotlinx.coroutines.test.runCurrent
import kotlinx.coroutines.test.runTest
import org.junit.Assert.assertEquals
import org.junit.Assert.assertFalse
import org.junit.Assert.assertTrue
import org.junit.Test
import org.junit.runner.RunWith
import org.robolectric.RobolectricTestRunner
import org.robolectric.annotation.Config

/**
 * 物資 Gateway：只看對外行為——給定收到的封包、網路與登入狀態、時間流逝，觀察對上傳 port 的呼叫。
 */
@OptIn(ExperimentalCoroutinesApi::class)
@RunWith(RobolectricTestRunner::class)
@Config(sdk = [Build.VERSION_CODES.P], manifest = Config.NONE)
class MeshSupplyGatewayTest {

    private var now = 1_800_000_000_000L
    private val uploader = FakeUploader()

    @Test
    fun `a fresh packet is uploaded at once while signed in and online`() = runTest {
        val gateway = gateway()
        val packet = heard()

        gateway.onPacket(packet)
        runCurrent()

        assertEquals(listOf(packet to GATEWAY_UID), uploader.uploads)
    }

    @Test
    fun `nothing is uploaded while signed out or switched off`() = runTest {
        val signedOut = gateway(uid = null)
        signedOut.onPacket(heard())
        runCurrent()
        assertTrue(uploader.uploads.isEmpty())

        val off = gateway()
        off.onEnabledChanged(false)
        off.onPacket(heard())
        runCurrent()
        assertTrue(uploader.uploads.isEmpty())
    }

    @Test
    fun `the same packet id is uploaded only once`() = runTest {
        val gateway = gateway()

        gateway.onPacket(heard())
        gateway.onPacket(heard())
        runCurrent()

        assertEquals(1, uploader.uploads.size)
    }

    @Test
    fun `a refused write counts as already uploaded`() = runTest {
        val gateway = gateway()
        uploader.results += UploadResult.PERMISSION_DENIED

        gateway.onPacket(heard())
        gateway.onPacket(heard())
        runCurrent()

        assertEquals(1, uploader.uploads.size)
    }

    @Test
    fun `packets heard offline are uploaded when the network comes back`() = runTest {
        val gateway = gateway(online = false)
        val a = heard(packetId = "a".repeat(32))
        val b = heard(packetId = "b".repeat(32))

        gateway.onPacket(a)
        gateway.onPacket(b)
        runCurrent()
        assertTrue(uploader.uploads.isEmpty())

        gateway.onNetworkChanged(true)
        runCurrent()

        assertEquals(listOf(a to GATEWAY_UID, b to GATEWAY_UID), uploader.uploads)
    }

    @Test
    fun `a transient failure keeps the packet for the next network event`() = runTest {
        val gateway = gateway()
        uploader.results += UploadResult.TRANSIENT_FAILURE
        val packet = heard()

        gateway.onPacket(packet)
        runCurrent()
        assertEquals(1, uploader.uploads.size)

        gateway.onNetworkChanged(false)
        gateway.onNetworkChanged(true)
        runCurrent()

        assertEquals(listOf(packet to GATEWAY_UID, packet to GATEWAY_UID), uploader.uploads)
    }

    @Test
    fun `packets older than the retention are dropped`() = runTest {
        val gateway = gateway()

        gateway.onPacket(heard(createdAtMs = now - TWO_HOURS_MS - 1))
        runCurrent()

        assertTrue(uploader.uploads.isEmpty())
    }

    @Test
    fun `packets dated past the clock-skew tolerance are dropped and never block held packets`() = runTest {
        // 標頭時間是發送者的時鐘；遠在未來的（例如超過西元 9999 年）連 Firestore Timestamp 都建不出來。
        val gateway = gateway(online = false)
        val future = heard(packetId = "f".repeat(32), createdAtMs = now + TEN_MINUTES_MS + 1)
        val fresh = heard(packetId = "a".repeat(32))

        gateway.onPacket(future)
        gateway.onPacket(fresh)
        runCurrent()
        gateway.onNetworkChanged(true)
        runCurrent()

        assertEquals(listOf(fresh to GATEWAY_UID), uploader.uploads)
    }

    @Test
    fun `packets within the clock-skew tolerance are uploaded`() = runTest {
        val gateway = gateway()
        val packet = heard(createdAtMs = now + TEN_MINUTES_MS)

        gateway.onPacket(packet)
        runCurrent()

        assertEquals(listOf(packet to GATEWAY_UID), uploader.uploads)
    }

    @Test
    fun `held packets are not charged to another account`() = runTest {
        val gateway = gateway(online = false)
        gateway.onPacket(heard())
        runCurrent()

        gateway.onSignedIn(null)
        gateway.onSignedIn("uid-someone-else")
        gateway.onNetworkChanged(true)
        runCurrent()

        assertTrue(uploader.uploads.isEmpty())
    }

    @Test
    fun `a sender counts at most 10 packets in 60 minutes, the 11th uploads without counting`() = runTest {
        val gateway = gateway()

        for (i in 1..11) {
            gateway.onPacket(heard(packetId = packetId(i)))
        }
        runCurrent()

        assertEquals(11, uploader.calls.size)
        assertEquals(List(10) { true } + false, uploader.calls.map { it.count })

        // 還沒滿 60 分鐘，第 12 筆仍不計入總量。
        now += ONE_HOUR_MS - 1
        gateway.onPacket(heard(packetId = packetId(12)))
        runCurrent()

        assertFalse(uploader.calls.last().count)
    }

    @Test
    fun `counting quota recovers after the sliding window passes`() = runTest {
        val gateway = gateway()

        gateway.onPacket(heard(packetId = packetId(1)))
        runCurrent()

        // 第 2..10 筆在 30 分鐘後送出，第 11 筆超過上限。
        now += 30 * 60 * 1000L
        for (i in 2..11) {
            gateway.onPacket(heard(packetId = packetId(i)))
        }
        runCurrent()
        assertEquals(List(10) { true } + false, uploader.calls.map { it.count })

        // 再過 30 分鐘：第 1 筆掉出 60 分鐘視窗，釋出 1 個額度，但第 2..10 筆仍在視窗內。
        now += 30 * 60 * 1000L
        gateway.onPacket(heard(packetId = packetId(12)))
        gateway.onPacket(heard(packetId = packetId(13)))
        runCurrent()

        assertTrue(uploader.calls[11].count)
        assertFalse(uploader.calls[12].count)
    }

    @Test
    fun `different senders have independent counting quotas`() = runTest {
        val gateway = gateway()

        for (i in 1..11) {
            gateway.onPacket(heard(packetId = packetId(i), senderPeerID = SENDER_A))
        }
        gateway.onPacket(heard(packetId = packetId(12), senderPeerID = SENDER_B))
        runCurrent()

        assertFalse(uploader.calls[10].count)
        assertTrue(uploader.calls[11].count)
    }

    @Test
    fun `offline held packets keep their initial count decision on catch-up without consuming quota again`() = runTest {
        val gateway = gateway(online = false)

        // 離線收到 11 筆，途中第 1 筆重複送到一次（不應多扣額度）。
        gateway.onPacket(heard(packetId = packetId(1)))
        gateway.onPacket(heard(packetId = packetId(1)))
        for (i in 2..11) {
            gateway.onPacket(heard(packetId = packetId(i)))
        }
        runCurrent()
        assertTrue(uploader.calls.isEmpty())

        // 過了 60 分鐘計數視窗（但仍在 2 小時保留期內）才恢復連線：沿用第一次的決定。
        now += ONE_HOUR_MS + 1_000L
        gateway.onNetworkChanged(true)
        runCurrent()

        assertEquals(List(10) { true } + false, uploader.calls.map { it.count })

        // catchUp 沒有在恢復連線時重新扣額度，且原本的 10 筆已掉出視窗，所以新來的 10 筆都能計。
        for (i in 12..22) {
            gateway.onPacket(heard(packetId = packetId(i)))
        }
        runCurrent()

        assertEquals(List(10) { true } + false, uploader.calls.drop(11).map { it.count })
    }

    @Test
    fun `transient failure retries keep their initial count decision without consuming quota again`() = runTest {
        val gateway = gateway()
        uploader.results += UploadResult.TRANSIENT_FAILURE

        gateway.onPacket(heard(packetId = packetId(1)))
        runCurrent()
        assertEquals(listOf(true), uploader.calls.map { it.count })

        gateway.onNetworkChanged(false)
        gateway.onNetworkChanged(true)
        runCurrent()
        assertEquals(listOf(true, true), uploader.calls.map { it.count })

        // 重試沒有多扣額度，所以同一發送者還能再計 9 筆，第 11 筆不同封包才被限流。
        for (i in 2..11) {
            gateway.onPacket(heard(packetId = packetId(i)))
        }
        runCurrent()

        assertEquals(List(9) { true } + false, uploader.calls.drop(2).map { it.count })
    }

    @Test
    fun `tracked sender history drops the oldest sender when the cap is exceeded`() = runTest {
        val gateway = gateway(maxTrackedSenders = 2)

        for (i in 1..10) {
            gateway.onPacket(heard(packetId = packetId(i), senderPeerID = SENDER_A))
        }
        gateway.onPacket(heard(packetId = packetId(11), senderPeerID = SENDER_B))
        gateway.onPacket(heard(packetId = packetId(12), senderPeerID = SENDER_C))
        // SENDER_A 是最舊的，已被淘汰；新封包重新計數。
        gateway.onPacket(heard(packetId = packetId(13), senderPeerID = SENDER_A))
        runCurrent()

        assertTrue(uploader.calls.last().count)
    }

    private fun TestScope.gateway(
        uid: String? = GATEWAY_UID,
        online: Boolean = true,
        maxTrackedSenders: Int = 1_000
    ): MeshSupplyGateway =
        MeshSupplyGateway(
            uploader,
            nowMs = { now },
            scope = backgroundScope,
            maxTrackedSenders = maxTrackedSenders
        ).also {
            it.onSignedIn(uid)
            it.onNetworkChanged(online)
            runCurrent()
        }

    private fun heard(
        packetId: String = "0123456789abcdef0123456789abcdef",
        createdAtMs: Long = now - 60_000,
        senderPeerID: String = SENDER_A
    ) = GatewaySupplyPacket(
        supply = SupplyExchangePacket(
            action = SupplyExchangeAction.REQUEST,
            exchangeId = "fedcba9876543210fedcba9876543210",
            itemId = "water",
            itemName = "礦泉水",
            quantity = 12,
            unit = "瓶"
        ),
        senderPeerID = senderPeerID,
        packetId = packetId,
        rawPacket = byteArrayOf(0x01, 0x32),
        createdAtMs = createdAtMs
    )

    private fun packetId(index: Int): String = "%032x".format(index)

    private data class RecordedUpload(
        val packet: GatewaySupplyPacket,
        val gatewayUid: String,
        val count: Boolean
    )

    private class FakeUploader : MeshSupplyUploader {
        val calls = mutableListOf<RecordedUpload>()
        val uploads: List<Pair<GatewaySupplyPacket, String>>
            get() = calls.map { it.packet to it.gatewayUid }
        val results = ArrayDeque<UploadResult>()

        override suspend fun upload(
            packet: GatewaySupplyPacket,
            gatewayUid: String,
            count: Boolean
        ): UploadResult {
            calls += RecordedUpload(packet, gatewayUid, count)
            return results.removeFirstOrNull() ?: UploadResult.UPLOADED
        }
    }

    private companion object {
        const val GATEWAY_UID = "uid-gateway"
        const val SENDER_A = "0102030405060708"
        const val SENDER_B = "1112131415161718"
        const val SENDER_C = "2122232425262728"
        const val ONE_HOUR_MS = 60 * 60 * 1000L
        const val TWO_HOURS_MS = 2 * 60 * 60 * 1000L
        const val TEN_MINUTES_MS = 10 * 60 * 1000L
    }
}
