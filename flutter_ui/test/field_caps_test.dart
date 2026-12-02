import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/models/field_caps.dart';
import 'package:flutter_ui/widgets/utf8_byte_input.dart';

/// 確認字串是合法的 UTF-16（沒有落單的 surrogate）且可無損編解碼成 UTF-8。
void expectValidUnicode(String s) {
  for (var i = 0; i < s.length; i++) {
    final unit = s.codeUnitAt(i);
    if (unit >= 0xD800 && unit <= 0xDBFF) {
      expect(i + 1, lessThan(s.length), reason: '結尾出現落單的 high surrogate');
      final next = s.codeUnitAt(i + 1);
      expect(next, inInclusiveRange(0xDC00, 0xDFFF), reason: 'high surrogate 後面接的不是 low surrogate');
      i++;
    } else {
      expect(unit < 0xDC00 || unit > 0xDFFF, isTrue, reason: '出現落單的 low surrogate');
    }
  }
  expect(utf8.decode(utf8.encode(s)), s);
}

void main() {
  group('FieldCaps', () {
    test('各欄位上限符合 ADR-0015 / ADMIN_ENVELOPE_V1 第 6 節', () {
      expect(FieldCaps.name, 18);
      expect(FieldCaps.area, 30);
      expect(FieldCaps.phone, 16);
      expect(FieldCaps.medicalInfo, 60);
      expect(FieldCaps.emergencyContactName, 18);
      expect(FieldCaps.emergencyContactPhone, 16);
      expect(FieldCaps.emergencyContactRelation, 12);
      expect(FieldCaps.notes, 75);
    });
  });

  group('utf8ByteLength', () {
    test('與 dart:convert 的 utf8.encode 長度一致（ASCII、2/3/4-byte、混合）', () {
      for (final sample in ['', 'abc', 'café', '王小明', '王小明abc', '😀', 'a😀中é']) {
        expect(utf8ByteLength(sample), utf8.encode(sample).length, reason: sample);
      }
    });
  });

  group('truncateUtf8', () {
    test('未超長時原樣回傳', () {
      expect(truncateUtf8('王小明王大明', 18), '王小明王大明');
      expect(truncateUtf8('a' * 18, 18), 'a' * 18);
      expect(truncateUtf8('', 18), '');
    });

    test('在 UTF-8 字元邊界截斷，不產生半個中文字或殘缺 code point', () {
      // 7 個中文字 = 21 bytes，上限 18 → 留 6 字
      expect(truncateUtf8('一二三四五六七', 18), '一二三四五六');
      // 混合：'ab' (2B) + '中' (3B) = 5B；上限 4 → 只留 'ab' (2B)
      expect(truncateUtf8('ab中', 4), 'ab');
      // 2-byte 字元：'a' (1B) + 'é' (2B) = 3B；上限 2 → 只留 'a'
      expect(truncateUtf8('aé', 2), 'a');
    });

    test('不切斷 4-byte 字元（emoji / surrogate pair）', () {
      // 'a' (1B) + '😀' (4B) + 'b' (1B) = 6B
      for (var cap = 0; cap <= 7; cap++) {
        final out = truncateUtf8('a😀b', cap);
        expectValidUnicode(out);
        expect(utf8.encode(out).length, lessThanOrEqualTo(cap));
      }
      expect(truncateUtf8('a😀b', 4), 'a');
      expect(truncateUtf8('a😀b', 5), 'a😀');
      expect(truncateUtf8('a😀b', 6), 'a😀b');
      // 擴展區罕見中文字（U+20000，4 bytes，surrogate pair）
      const extB = '𠀀𠀁𠀂';
      expect(truncateUtf8(extB, 7), '𠀀');
      expect(truncateUtf8(extB, 8), '𠀀𠀁');
      expectValidUnicode(truncateUtf8(extB, 7));
    });

    test('truncateUtf8OrNull 保留 null', () {
      expect(truncateUtf8OrNull(null, 18), isNull);
      expect(truncateUtf8OrNull('一二三四五六七', 18), '一二三四五六');
    });
  });

  group('utf8RemainingText', () {
    test('文字欄位依剩餘 UTF-8 bytes 換算中字與英數', () {
      expect(utf8RemainingText('', 18), '剩餘 6 中字／18 英數');
      expect(utf8RemainingText('王小明', 18), '剩餘 3 中字／9 英數');
      expect(utf8RemainingText('Alice', 18), '剩餘 4 中字／13 英數');
      expect(utf8RemainingText('王小明ab', 18), '剩餘 2 中字／7 英數');
      expect(utf8RemainingText('王小明王大明', 18), '剩餘 0 中字／0 英數');
      expect(utf8RemainingText('王小明王大明王', 18), '超出 1 中字／3 英數');
      expect(utf8RemainingText('王小明王大明a', 18), '超出 1 中字／1 英數');
    });

    test('電話欄位以碼計', () {
      expect(utf8RemainingText('', 16, asciiOnly: true), '剩餘 16 碼');
      expect(utf8RemainingText('0912-345-678', 16, asciiOnly: true), '剩餘 4 碼');
      expect(utf8RemainingText('0912345678901234', 16, asciiOnly: true), '剩餘 0 碼');
      expect(utf8RemainingText('09123456789012345', 16, asciiOnly: true), '超出 1 碼');
    });
  });

  group('Utf8ByteLengthLimitingFormatter', () {
    const formatter = Utf8ByteLengthLimitingFormatter(12);

    TextEditingValue edit(
      String oldText,
      String newText, {
      TextRange oldComposing = TextRange.empty,
      TextRange newComposing = TextRange.empty,
    }) =>
        formatter.formatEditUpdate(
          TextEditingValue(
            text: oldText,
            selection: TextSelection.collapsed(offset: oldText.length),
            composing: oldComposing,
          ),
          TextEditingValue(
            text: newText,
            selection: TextSelection.collapsed(offset: newText.length),
            composing: newComposing,
          ),
        );

    test('未超長時照常輸入', () {
      expect(edit('王小明', '王小明王').text, '王小明王');
      expect(edit('', 'a' * 12).text, 'a' * 12);
    });

    test('貼上或輸入超過上限時，在 UTF-8 字元邊界截斷', () {
      expect(edit('', '一二三四五').text, '一二三四');
      expect(edit('ab', 'ab一二三四').text, 'ab一二三');
      final emojiPaste = edit('', 'a😀😀😀');
      expect(emojiPaste.text, 'a😀😀');
      expectValidUnicode(emojiPaste.text);
    });

    test('在已滿字串中間插入不會切掉尾端既有的字', () {
      final result = edit('一二三四', '一a二三四');
      expect(result.text, '一二三四');
    });

    test('在中間插入部分塞得下的文字時，只截斷新增的部分', () {
      // 原本 '一二' (6B)，在中間插入 '三四五' (9B) → 預算 6B，只留 '三四'
      final result = edit('一二', '一三四五二');
      expect(result.text, '一三四二');
      expect(result.selection.baseOffset, 3);
    });

    test('輸入法組字中先放行，組字結束後若超長再截斷', () {
      // 原本 9 bytes，打注音組字（暫時 18 bytes）先放行
      final composing = edit(
        '一二三',
        '一二三ㄙˋㄨˇ',
        newComposing: const TextRange(start: 3, end: 7),
      );
      expect(composing.text, '一二三ㄙˋㄨˇ');

      // 選字確認成 '四五'（共 15 bytes > 12）→ 截斷成 12 bytes
      final committed = edit(
        '一二三ㄙˋㄨˇ',
        '一二三四五',
        oldComposing: const TextRange(start: 3, end: 7),
      );
      expect(committed.text, '一二三四');
    });

    test('既有超長資料允許刪減縮短，只擋住繼續變長', () {
      // 既有 18 bytes（超過上限 12）
      expect(edit('一二三四五六', '一二三四五').text, '一二三四五');
      expect(edit('一二三四五六', '一二三四五六七').text, '一二三四五六');
    });

    test('兩個共高 surrogate 的 emoji 插入時不會切斷 surrogate pair', () {
      final result = edit('😀a', '😀😁😀😁a');
      expectValidUnicode(result.text);
      expect(utf8ByteLength(result.text), lessThanOrEqualTo(12));
    });
  });
}
