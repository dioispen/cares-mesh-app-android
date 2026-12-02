import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OfflineShelterService', () {
    test('decodes the bundled Taiwan shelter data', () async {
      final json = await rootBundle.loadString(OfflineShelterService.assetPath);
      final shelters = decodeSheltersJson(json);

      expect(shelters.length, greaterThan(70000));
      expect(
        shelters.any(
          (shelter) =>
              shelter.name.contains('臨沂街75巷6號') &&
              shelter.latitude == 25.034645 &&
              shelter.longitude == 121.528668,
        ),
        isTrue,
      );
    });

    test('rejects malformed shelter records', () {
      expect(
        () => decodeSheltersJson('[["bad",121,"避難所"]]'),
        throwsFormatException,
      );
    });
  });
}
