package com.bitchat.android.protocol

/**
 * Status —— Reporter 自我宣告的身體狀況。
 *
 * 這個 enum 是 Status ↔ 線路位元組對應的**單一真相來源**（見 ADR-0002、ADR-0003）。
 * 中文字串（安全／輕傷／重傷）只存在於 UI 與 Firestore 查詢鍵，永遠不上 BLE 線路；
 * 線路上一律是 [wire] 這個單一位元組，不受在地化字串影響。
 *
 * [UNDECLARED]（未宣告）只會和 SOS 一起出現：Reporter 舉起 SOS 時沒有說明自己的狀況
 * （ADR-0004）。它不是身體狀況的一種，單獨出現的「未宣告」一律不合法。
 */
enum class HealthStatus(val wire: Byte, val label: String) {
    SAFE(0, "安全"),
    MINOR(1, "輕傷"),
    SEVERE(2, "重傷"),
    UNDECLARED(3, "未宣告");

    /**
     * 畫面上的說法。[label] 是 Firestore 的值與查詢鍵，不能改；但「未宣告」直接顯示，使用者會
     * 以為回報沒送出去，所以改說「傷勢不明」。與 Flutter 的 `statusDisplayLabel` 一致。
     */
    val displayLabel: String
        get() = if (this == UNDECLARED) "傷勢不明" else label

    companion object {
        fun fromWire(b: Byte): HealthStatus? = values().find { it.wire == b }
        fun fromLabel(label: String): HealthStatus? = values().find { it.label == label }
    }
}
