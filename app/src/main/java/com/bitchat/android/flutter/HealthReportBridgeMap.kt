package com.bitchat.android.flutter

import com.bitchat.android.protocol.AdminEnvelope
import com.bitchat.android.protocol.AdminEnvelopeFields
import com.bitchat.android.protocol.AdminEnvelopeSealer
import com.bitchat.android.protocol.AdminEnvelopeSurvey
import com.bitchat.android.protocol.HealthReportPayload
import com.bitchat.android.protocol.HealthStatus
import com.bitchat.android.protocol.ReportLocation
import com.bitchat.android.util.dataFromHexString

/**
 * Flutter `BitchatBridge.sendHealthReport` 傳來的 map → Health Report v4 payload（Broadcast Tier
 * 加上加密給 Administrator 的 Admin Envelope，見 ADR-0015、docs/ADMIN_ENVELOPE_V1.md 第 5、7.1 節）。
 *
 * - Broadcast Tier 欄位：`reporterHandle`、`status`（中文 label）、`lat`/`lng`（精確座標，與 Detail Tier
 *   是同一份，ADR-0008）、`reportTimeMs` 與 `sos`（缺少時視為沒有 SOS）。
 * - `adminEnvelope` 子 map：uid、Detail Tier 與 Sensitive Tier 的明文欄位（選項以字串傳遞），由
 *   [AdminEnvelopeSealer] 編成 320 bytes 明文並加密成 369 bytes Admin Envelope 接在 Broadcast Tier
 *   尾端；明文、keyId 與 Reporter Handle 都沒變時沿用上一份密文。
 *
 * `reportTimeMs` 是 Flutter 寫進後端的同一個回報時間，不是原生端送出的時間：互助任務以座標與
 * `reportTime` 比對後端與 mesh 上的同一份 Health Report（ADR-0010），兩邊差一秒就對不上。
 */
object HealthReportBridgeMap {

    /**
     * 欄位缺少、型別不對、座標不合法，或 Status 與 SOS 的組合不合法（ADR-0004）時回傳 null。
     */
    fun toPayload(
        map: Map<*, *>,
        sealer: AdminEnvelopeSealer = AdminEnvelopeSealer()
    ): HealthReportPayload? {
        val handle = map["reporterHandle"] as? String ?: return null
        if (!HealthReportPayload.HANDLE_REGEX.matches(handle)) return null
        val normalizedHandle = handle.lowercase()
        val handleBytes = normalizedHandle.dataFromHexString() ?: return null
        if (handleBytes.size != AdminEnvelope.HANDLE_BYTES) return null

        val status = HealthStatus.fromLabel(map["status"] as? String ?: return null) ?: return null
        val sos = when (val raw = map["sos"]) {
            null -> false
            is Boolean -> raw
            else -> return null
        }
        if (!HealthReportPayload.isLegal(status, sos)) return null
        val reportTimeMillis = (map["reportTimeMs"] as? Number)?.toLong() ?: return null
        if (reportTimeMillis < 0) return null
        val lat = (map["lat"] as? Number)?.toDouble()
        val lng = (map["lng"] as? Number)?.toDouble()
        if (lat != null && lng != null && ReportLocation.of(lat, lng) == null) return null

        val envelopeRaw = map["adminEnvelope"] as? Map<*, *> ?: return null
        val fields = parseEnvelopeFields(envelopeRaw) ?: return null
        val sealedEnvelope = sealer.seal(fields, handleBytes)

        return HealthReportPayload.fromLocation(
            reporterHandle = normalizedHandle,
            status = status,
            lat = lat,
            lng = lng,
            reportTimeMillis = reportTimeMillis,
            sos = sos,
            adminEnvelope = sealedEnvelope
        )
    }

    private fun parseEnvelopeFields(envelope: Map<*, *>): AdminEnvelopeFields? {
        val uid = optionalString(envelope["uid"]) { return null }
        val name = optionalString(envelope["name"]) { return null } ?: ""
        val area = optionalString(envelope["area"]) { return null } ?: ""
        val phone = optionalString(envelope["phone"]) { return null } ?: ""
        val bloodType = optionalString(envelope["bloodType"]) { return null }
        val medicalInfo = optionalString(envelope["medicalInfo"]) { return null } ?: ""
        val emergencyContactName = optionalString(envelope["emergencyContactName"]) { return null } ?: ""
        val emergencyContactPhone = optionalString(envelope["emergencyContactPhone"]) { return null } ?: ""
        val emergencyContactRelation = optionalString(envelope["emergencyContactRelation"]) { return null } ?: ""
        val survey = when (val raw = envelope["survey"]) {
            null -> null
            is Map<*, *> -> parseSurvey(raw) ?: return null
            else -> return null
        }
        return AdminEnvelopeFields(
            uid = uid,
            name = name,
            area = area,
            phone = phone,
            bloodType = bloodType,
            medicalInfo = medicalInfo,
            emergencyContactName = emergencyContactName,
            emergencyContactPhone = emergencyContactPhone,
            emergencyContactRelation = emergencyContactRelation,
            survey = survey
        )
    }

    private fun parseSurvey(survey: Map<*, *>): AdminEnvelopeSurvey? {
        val injuries = optionalStringList(survey["injuries"]) { return null }
        val mobility = optionalString(survey["mobility"]) { return null }
        val location = optionalString(survey["location"]) { return null }
        val companions = when (val raw = survey["companions"]) {
            null -> 0
            is Int -> raw
            is Long -> raw.toInt()
            else -> return null
        }
        val housing = optionalString(survey["housing"]) { return null }
        val needs = optionalStringList(survey["needs"]) { return null }
        val vulnerable = optionalStringList(survey["vulnerable"]) { return null }
        val selfVulnerable = optionalStringList(survey["selfVulnerable"]) { return null }
        val notes = optionalString(survey["notes"]) { return null } ?: ""
        return AdminEnvelopeSurvey(
            injuries = injuries,
            mobility = mobility,
            location = location,
            companions = companions,
            housing = housing,
            needs = needs,
            vulnerable = vulnerable,
            selfVulnerable = selfVulnerable,
            notes = notes
        )
    }

    private inline fun optionalString(raw: Any?, onInvalid: () -> Nothing): String? =
        when (raw) {
            null -> null
            is String -> raw
            else -> onInvalid()
        }

    private inline fun optionalStringList(raw: Any?, onInvalid: () -> Nothing): List<String> =
        when (raw) {
            null -> emptyList()
            is List<*> -> {
                val out = ArrayList<String>(raw.size)
                for (item in raw) {
                    out.add(item as? String ?: onInvalid())
                }
                out
            }
            else -> onInvalid()
        }
}
