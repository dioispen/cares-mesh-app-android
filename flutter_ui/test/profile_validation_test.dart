import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/models/field_caps.dart';
import 'package:flutter_ui/models/profile_validation.dart';

void main() {
  group('required text fields', () {
    final fields = {
      '姓名': ProfileValidation.name,
      '居住區域': ProfileValidation.area,
      '聯絡人姓名': ProfileValidation.emergencyContactName,
      '與你的關係': ProfileValidation.emergencyContactRelation,
    };

    for (final MapEntry(key: label, value: validate) in fields.entries) {
      test('$label refuses empty or blank text and accepts anything else', () {
        expect(validate(null), isNotNull);
        expect(validate(''), isNotNull);
        expect(validate('   '), isNotNull);
        expect(validate('王小明'), isNull);
      });
    }

    test('say which field is missing, as registration does', () {
      expect(ProfileValidation.name(''), '請輸入姓名');
      expect(ProfileValidation.area(''), '請輸入居住區域');
      expect(ProfileValidation.emergencyContactName(''), '請輸入聯絡人姓名');
      expect(ProfileValidation.emergencyContactRelation(''), '請輸入與你的關係');
    });
  });

  group('phone numbers', () {
    test('are required', () {
      expect(ProfileValidation.phone(''), '請輸入手機號碼');
      expect(ProfileValidation.emergencyContactPhone(' '), '請輸入聯絡人電話');
    });

    test('need at least nine digits, dashes not counted', () {
      expect(ProfileValidation.phone('0912-345-6'), '手機號碼格式不正確');
      expect(ProfileValidation.phone('0912-345-678'), isNull);
      expect(ProfileValidation.emergencyContactPhone('04-1234-56'), '電話號碼格式不正確');
      expect(ProfileValidation.emergencyContactPhone('049-1234567'), isNull);
    });

    test('take digits and dashes only', () {
      expect(ProfileValidation.phoneCharacters.hasMatch('5'), isTrue);
      expect(ProfileValidation.phoneCharacters.hasMatch('-'), isTrue);
      expect(ProfileValidation.phoneCharacters.hasMatch('+'), isFalse);
      expect(ProfileValidation.phoneCharacters.hasMatch('a'), isFalse);
    });
  });

  test('blood types are the ones registration offers', () {
    expect(ProfileValidation.bloodTypes, ['A 型', 'B 型', 'O 型', 'AB 型', '不清楚']);
  });

  group('UTF-8 位元組長度上限（ADR-0015）', () {
    final textFields = <String, ({String? Function(String?) validate, int cap})>{
      '姓名': (validate: ProfileValidation.name, cap: FieldCaps.name),
      '居住區域': (validate: ProfileValidation.area, cap: FieldCaps.area),
      '病史': (validate: ProfileValidation.medicalInfo, cap: FieldCaps.medicalInfo),
      '聯絡人姓名': (validate: ProfileValidation.emergencyContactName, cap: FieldCaps.emergencyContactName),
      '與你的關係': (validate: ProfileValidation.emergencyContactRelation, cap: FieldCaps.emergencyContactRelation),
    };

    for (final MapEntry(key: label, value: (:validate, :cap)) in textFields.entries) {
      test('$label：中文、英文與混合輸入剛好在 $cap bytes 通過，多 1 byte 被擋', () {
        final cjkAtCap = '中' * (cap ~/ 3);
        final asciiAtCap = 'a' * cap;
        final mixedAtCap = '${'中' * ((cap ~/ 3) - 1)}abc'; // 剛好 cap bytes

        expect(validate(cjkAtCap), isNull);
        expect(validate(asciiAtCap), isNull);
        expect(validate(mixedAtCap), isNull);

        expect(validate('${cjkAtCap}a'), isNotNull);
        expect(validate('${asciiAtCap}a'), isNotNull);
        expect(validate('${mixedAtCap}a'), isNotNull);
        expect(validate('$cjkAtCap中'), isNotNull);
      });
    }

    test('電話與緊急聯絡人電話剛好 16 bytes 通過，17 bytes 被擋', () {
      for (final validate in [ProfileValidation.phone, ProfileValidation.emergencyContactPhone]) {
        expect(validate('0912-345-678-901'), isNull); // 16 bytes
        expect(validate('0912345678901234'), isNull); // 16 bytes
        expect(validate('0912-345-678-9012'), isNotNull); // 17 bytes
        expect(validate('09123456789012345'), isNotNull); // 17 bytes
      }
    });

    test('病史為選填，null 與空白都通過', () {
      expect(ProfileValidation.medicalInfo(null), isNull);
      expect(ProfileValidation.medicalInfo(''), isNull);
      expect(ProfileValidation.medicalInfo('   '), isNull);
    });
  });
}
