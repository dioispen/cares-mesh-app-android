import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../models/field_caps.dart';

/// 以 UTF-8 位元組數限制輸入長度的 [TextInputFormatter]（ADR-0015）。
///
/// - 組字中（例如注音尚未選字）先放行，避免在上限附近無法打入最後一個中文字；組字結束後再截斷。
/// - 若欄位原本已有超過上限的舊資料，允許使用者刪減縮短，只擋住繼續變長。
/// - 在中間插入超過上限時只截斷新增的部分，不切掉尾端既有的文字；切點一律不切斷 code point 與 surrogate pair。
class Utf8ByteLengthLimitingFormatter extends TextInputFormatter {
  const Utf8ByteLengthLimitingFormatter(this.maxBytes);

  final int maxBytes;

  @override
  TextEditingValue formatEditUpdate(TextEditingValue oldValue, TextEditingValue newValue) {
    final newComposing = newValue.composing.isValid && !newValue.composing.isCollapsed;
    if (newComposing) return newValue;

    final newBytes = utf8ByteLength(newValue.text);
    if (newBytes <= maxBytes) return newValue;

    final oldComposing = oldValue.composing.isValid && !oldValue.composing.isCollapsed;
    final oldBytes = utf8ByteLength(oldValue.text);
    if (!oldComposing && oldBytes > maxBytes) {
      return newBytes <= oldBytes ? newValue : oldValue;
    }

    if (oldComposing) {
      return _truncateEnd(newValue);
    }

    return _truncateInserted(oldValue.text, newValue);
  }

  TextEditingValue _truncateEnd(TextEditingValue value) {
    final truncated = truncateUtf8(value.text, maxBytes);
    final offset = value.selection.baseOffset.clamp(0, truncated.length);
    return TextEditingValue(
      text: truncated,
      selection: TextSelection.collapsed(offset: offset),
    );
  }

  TextEditingValue _truncateInserted(String oldText, TextEditingValue newValue) {
    final newText = newValue.text;
    final minLen = oldText.length < newText.length ? oldText.length : newText.length;

    var prefix = 0;
    while (prefix < minLen && oldText.codeUnitAt(prefix) == newText.codeUnitAt(prefix)) {
      prefix++;
    }
    if (prefix > 0 && _isHighSurrogate(newText.codeUnitAt(prefix - 1))) {
      prefix--;
    }

    var suffix = 0;
    final maxSuffix = minLen - prefix;
    while (suffix < maxSuffix &&
        oldText.codeUnitAt(oldText.length - 1 - suffix) ==
            newText.codeUnitAt(newText.length - 1 - suffix)) {
      suffix++;
    }
    if (suffix > 0 && _isLowSurrogate(newText.codeUnitAt(newText.length - suffix))) {
      suffix--;
    }

    final prefixText = newText.substring(0, prefix);
    final suffixText = newText.substring(newText.length - suffix);
    final inserted = newText.substring(prefix, newText.length - suffix);
    final budget = maxBytes - utf8ByteLength(prefixText) - utf8ByteLength(suffixText);
    final keptInserted = truncateUtf8(inserted, budget);
    final result = '$prefixText$keptInserted$suffixText';
    final cursor = prefix + keptInserted.length;

    return TextEditingValue(
      text: result,
      selection: TextSelection.collapsed(offset: cursor),
    );
  }

  static bool _isHighSurrogate(int unit) => unit >= 0xD800 && unit <= 0xDBFF;
  static bool _isLowSurrogate(int unit) => unit >= 0xDC00 && unit <= 0xDFFF;
}

/// 顯示 UTF-8 剩餘字數的計數器，直接放在 `InputDecoration.counter`，只隨輸入內容局部重建。
class Utf8ByteCounter extends StatelessWidget {
  const Utf8ByteCounter({
    super.key,
    required this.controller,
    required this.maxBytes,
    this.asciiOnly = false,
  });

  final TextEditingController controller;
  final int maxBytes;
  final bool asciiOnly;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final normalColor = theme.textTheme.bodySmall?.color ?? const Color(0xFF8C7B6E);
    final errorColor = theme.colorScheme.error;

    return ValueListenableBuilder<TextEditingValue>(
      valueListenable: controller,
      builder: (context, value, _) {
        final over = utf8ByteLength(value.text) > maxBytes;
        return Text(
          utf8RemainingText(value.text, maxBytes, asciiOnly: asciiOnly),
          style: TextStyle(
            fontSize: 11,
            color: over ? errorColor : normalColor,
            fontWeight: over ? FontWeight.w600 : FontWeight.normal,
          ),
        );
      },
    );
  }
}
