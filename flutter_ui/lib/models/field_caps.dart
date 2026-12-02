/// Detail Tier 與 Sensitive Tier 文字欄位的 UTF-8 位元組上限（ADR-0015、docs/ADMIN_ENVELOPE_V1.md 第 6 節）。
///
/// 上限同時套用在 App 的輸入與 `firestore.rules`，讓 mesh 的 Admin Envelope 與後端文件的內容一致。
abstract final class FieldCaps {
  /// 姓名（約 6 個中文字）。
  static const int name = 18;

  /// 居住區域（約 10 個中文字）。
  static const int area = 30;

  /// 電話（ASCII，16 碼）。
  static const int phone = 16;

  /// 病史（約 20 個中文字）。
  static const int medicalInfo = 60;

  /// 緊急聯絡人姓名（約 6 個中文字）。
  static const int emergencyContactName = 18;

  /// 緊急聯絡人電話（ASCII，16 碼）。
  static const int emergencyContactPhone = 16;

  /// 與緊急聯絡人的關係（約 4 個中文字）。
  static const int emergencyContactRelation = 12;

  /// 狀況調查的補充說明（約 25 個中文字）。
  static const int notes = 75;
}

int _runeUtf8Bytes(int rune) {
  if (rune <= 0x7F) return 1;
  if (rune <= 0x7FF) return 2;
  if (rune <= 0xFFFF) return 3;
  return 4;
}

/// 計算 [text] 以 UTF-8 編碼後的位元組數。
int utf8ByteLength(String text) {
  var bytes = 0;
  for (final rune in text.runes) {
    bytes += _runeUtf8Bytes(rune);
  }
  return bytes;
}

/// 將 [text] 截斷至不超過 [maxBytes] UTF-8 bytes，切點一律落在 Unicode code point 邊界，
/// 不會切斷多 byte 字元或 UTF-16 surrogate pair。
String truncateUtf8(String text, int maxBytes) {
  if (maxBytes <= 0 || text.isEmpty) return '';
  var bytes = 0;
  var codeUnits = 0;
  for (final rune in text.runes) {
    final runeBytes = _runeUtf8Bytes(rune);
    if (bytes + runeBytes > maxBytes) break;
    bytes += runeBytes;
    codeUnits += rune > 0xFFFF ? 2 : 1;
  }
  return codeUnits == text.length ? text : text.substring(0, codeUnits);
}

/// 同 [truncateUtf8]，[text] 為 null 時回傳 null。
String? truncateUtf8OrNull(String? text, int maxBytes) =>
    text == null ? null : truncateUtf8(text, maxBytes);

/// 檢查 [value] 去掉前後空白後的 UTF-8 位元組數是否超過 [maxBytes]。
/// 通過（含 null 或空白）回傳 null，否則回傳錯誤訊息。
String? validateUtf8MaxBytes(String? value, int maxBytes, {bool asciiOnly = false}) {
  if (value == null) return null;
  final trimmed = value.trim();
  if (trimmed.isEmpty) return null;
  if (utf8ByteLength(trimmed) <= maxBytes) return null;
  if (asciiOnly) return '字數超過上限（最多 $maxBytes 碼）';
  return '字數超過上限（最多 ${maxBytes ~/ 3} 個中文字或 $maxBytes 個英數）';
}

/// 依 UTF-8 位元組換算剩餘可輸入字數的提示文字。
String utf8RemainingText(String text, int maxBytes, {bool asciiOnly = false}) {
  final remaining = maxBytes - utf8ByteLength(text);
  if (asciiOnly) {
    return remaining >= 0 ? '剩餘 $remaining 碼' : '超出 ${-remaining} 碼';
  }
  if (remaining >= 0) {
    return '剩餘 ${remaining ~/ 3} 中字／$remaining 英數';
  }
  final over = -remaining;
  return '超出 ${(over + 2) ~/ 3} 中字／$over 英數';
}
