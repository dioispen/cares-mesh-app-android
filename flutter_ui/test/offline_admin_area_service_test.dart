import 'dart:convert';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/map_viewport_selector.dart';
import 'package:flutter_ui/services/offline_admin_area_service.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('OfflineAdminAreaService', () {
    test('decodes the bundled Taiwan admin area data with all 22 counties', () async {
      final json = await rootBundle.loadString(
        OfflineAdminAreaService.assetPath,
      );
      final areas = decodeAdminAreasJson(json);
      final catalog = AdminAreaCatalog.fromAreas(areas);

      expect(catalog.counties, hasLength(22));
      expect(areas.where((a) => !a.isVillage), hasLength(368));
      expect(areas.where((a) => a.isVillage), hasLength(7781));
      expect(areas, hasLength(8149));

      expect(catalog.counties, containsAll(['臺北市', '金門縣', '連江縣', '屏東縣']));

      final daan = catalog.findArea('臺北市', '大安區');
      expect(daan, isNotNull);
      expect(daan!.displayLabel, '臺北市 大安區');
      expect(daan.specificName, '大安區');
      expect(daan.bounds.contains(daan.latitude, daan.longitude), isTrue);

      final jinan = catalog.findArea('臺北市', '大安區', '錦安里');
      expect(jinan, isNotNull);
      expect(jinan!.displayLabel, '臺北市 大安區 錦安里');
      expect(jinan.specificName, '錦安里');

      final majia = catalog.findArea('屏東縣', '瑪家鄉');
      final sanhe = catalog.findArea('屏東縣', '瑪家鄉', '三和村');
      expect(majia, isNotNull);
      expect(sanhe, isNotNull);
      // Majia town bounds include the merged Sanhe exclave.
      expect(majia!.bounds.contains(sanhe!.latitude, sanhe.longitude), isTrue);
    });

    test('preserves source order and supports cascading lookups', () {
      final encoded = jsonEncode([
        ['臺北市', '大安區', null, 25.0268, 121.5390, 25.0078, 121.5217, 25.0455, 121.5660],
        ['臺北市', '大安區', '錦安里', 25.0282, 121.5283, 25.0264, 121.5259, 25.0302, 121.5306],
        ['臺北市', '大安區', '龍安里', 25.0250, 121.5340, 25.0220, 121.5310, 25.0280, 121.5370],
        ['臺北市', '信義區', null, 25.0306, 121.5720, 25.0120, 121.5530, 25.0500, 121.5920],
        ['高雄市', '苓雅區', null, 22.6260, 120.3120, 22.6100, 120.2950, 22.6400, 120.3350],
      ]);

      final catalog = AdminAreaCatalog.fromAreas(decodeAdminAreasJson(encoded));

      expect(catalog.counties, ['臺北市', '高雄市']);
      expect(catalog.townsOf('臺北市').map((a) => a.town), ['大安區', '信義區']);
      expect(catalog.townsOf('高雄市').map((a) => a.town), ['苓雅區']);
      expect(catalog.townsOf('不存在縣'), isEmpty);

      expect(
        catalog.villagesOf('臺北市', '大安區').map((a) => a.village),
        ['錦安里', '龍安里'],
      );
      expect(catalog.villagesOf('臺北市', '信義區'), isEmpty);
      expect(catalog.findArea('臺北市', '大安區', '不存在里'), isNull);

      final daan = catalog.findArea('臺北市', '大安區')!;
      expect(
        daan.bounds,
        const GeoBounds(
          south: 25.0078,
          north: 25.0455,
          west: 121.5217,
          east: 121.5660,
        ),
      );
    });

    test('rejects malformed rows, invalid coordinates, duplicates, and orphan villages', () {
      expect(() => decodeAdminAreasJson('{}'), throwsFormatException);
      expect(() => decodeAdminAreasJson('[["臺北市","大安區"]]'), throwsFormatException);
      expect(
        () => decodeAdminAreasJson('[["","大安區",null,25,121,25,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","",null,25,121,25,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","大安區","  ",25,121,25,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","大安區",null,"bad",121,25,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","大安區",null,95,121,25,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","大安區",null,25,121,25.2,121,25.1,121.1]]'),
        throwsFormatException,
      );
      expect(
        () => decodeAdminAreasJson('[["臺北市","大安區",null,25,121,25,121.2,25.1,121.1]]'),
        throwsFormatException,
      );

      final dupAreas = decodeAdminAreasJson(
        jsonEncode([
          ['臺北市', '大安區', null, 25.02, 121.53, 25.01, 121.52, 25.04, 121.56],
          ['臺北市', '大安區', null, 25.02, 121.53, 25.01, 121.52, 25.04, 121.56],
        ]),
      );
      expect(() => AdminAreaCatalog.fromAreas(dupAreas), throwsFormatException);

      final orphanVillage = decodeAdminAreasJson(
        jsonEncode([
          ['臺北市', '大安區', '錦安里', 25.028, 121.528, 25.026, 121.525, 25.030, 121.531],
        ]),
      );
      expect(
        () => AdminAreaCatalog.fromAreas(orphanVillage),
        throwsFormatException,
      );
    });
  });
}
