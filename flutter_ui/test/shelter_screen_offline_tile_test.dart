import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/screens/offline_tile_preview_screen.dart';
import 'package:flutter_ui/screens/shelter_screen.dart';
import 'package:flutter_ui/services/mascot_service.dart';
import 'package:flutter_ui/services/offline_public_facility_service.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';
import 'package:flutter_ui/widgets/mascot_assistant.dart';
import 'package:geolocator/geolocator.dart';

Position _testPosition(double latitude, double longitude) => Position(
  longitude: longitude,
  latitude: latitude,
  timestamp: DateTime(2026, 11, 30),
  accuracy: 5,
  altitude: 0,
  altitudeAccuracy: 0,
  heading: 0,
  headingAccuracy: 0,
  speed: 0,
  speedAccuracy: 0,
);

class _CountingShelterList extends ListBase<ShelterLocation> {
  _CountingShelterList(this._inner);

  final List<ShelterLocation> _inner;
  int iteratorCalls = 0;

  @override
  int get length => _inner.length;

  @override
  set length(int newLength) => _inner.length = newLength;

  @override
  ShelterLocation operator [](int index) => _inner[index];

  @override
  void operator []=(int index, ShelterLocation value) => _inner[index] = value;

  @override
  Iterator<ShelterLocation> get iterator {
    iteratorCalls++;
    return _inner.iterator;
  }
}

void main() {
  testWidgets('shelter map supports dragging and opens its helper', (
    tester,
  ) async {
    final tileFinder = find.byWidgetPredicate((widget) {
      final key = widget.key;
      return widget is Positioned &&
          key is ValueKey<String> &&
          key.value.startsWith('tile-') &&
          !key.value.startsWith('tile-future-');
    });

    Map<Key, double> tileLefts() => {
      for (final tile in tester.widgetList<Positioned>(tileFinder))
        if (tile.key != null && tile.left != null) tile.key!: tile.left!,
    };

    await tester.pumpWidget(
      MaterialApp(
        navigatorObservers: [mascotRouteObserver],
        home: ShelterScreen(
          loadShelters: () async => const [],
          loadFacilities: () async => const [],
        ),
        builder: (context, child) => Stack(
          children: [
            child!,
            const Positioned.fill(child: MascotAssistant()),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));

    expect(find.text('防災避難所・離線地圖'), findsOneWidget);
    expect(find.text('開始導航'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, '醫院'), findsNothing);
    expect(find.widgetWithText(ChoiceChip, '消防局'), findsOneWidget);
    expect(mascotOptionsNotifier.value, shelterOptions);

    final searchField = find.byKey(const ValueKey('public-facility-search'));
    expect(searchField, findsOneWidget);
    expect(
      tester.getSize(find.byKey(const ValueKey('offline-map-viewport'))).height,
      greaterThan(0),
    );

    final tileLeftsBeforeDrag = tileLefts();
    final mapRect = tester.getRect(
      find.byKey(const ValueKey('offline-map-viewport')),
    );
    final dragStart = Offset(
      mapRect.center.dx,
      mapRect.top + mapRect.height * 0.75,
    );
    final drag = await tester.startGesture(dragStart);
    await drag.moveBy(const Offset(40, 18));
    await tester.pump();
    final dragLayer = find.descendant(
      of: find.byKey(const ValueKey('offline-map-drag-layer')),
      matching: find.byType(Transform),
    );
    final dragTransform = tester.widget<Transform>(dragLayer);
    expect(dragTransform.transform.getTranslation().x, closeTo(40, 0.1));
    expect(dragTransform.transform.getTranslation().y, closeTo(18, 0.1));
    expect(tileLefts(), tileLeftsBeforeDrag);

    await drag.up();
    await tester.pump();
    final tileLeftsAfterDrag = tileLefts();
    expect(
      tileLeftsAfterDrag.entries.any(
        (entry) =>
            tileLeftsBeforeDrag.containsKey(entry.key) &&
            (tileLeftsBeforeDrag[entry.key]! - entry.value).abs() > 0.1,
      ),
      isTrue,
    );

    await tester.tap(searchField);
    await tester.pump();
    final editableText = tester.widget<EditableText>(
      find.descendant(of: searchField, matching: find.byType(EditableText)),
    );
    expect(editableText.focusNode.hasFocus, isTrue);

    tester.testTextInput.hide();
    await tester.pump();
    final mascot = find.byKey(const ValueKey('mascot_character'));
    expect(mascot, findsOneWidget);
    await tester.tap(mascot);
    await tester.pump();
    expect(find.text('地圖怎麼使用？'), findsOneWidget);
    expect(mascot, findsOneWidget);

    expect(tester.takeException(), isNull);
  });

  group('OfflineTilePreviewScreen.filterFacilities', () {
    const sampleFacilities = [
      NearbyPublicFacility(
        location: PublicFacilityLocation(
          id: 'fire-1',
          type: PublicFacilityType.fireStation,
          name: '中正分隊',
          latitude: 25.033,
          longitude: 121.5654,
          address: '臺北市中正區忠孝東路一段',
        ),
        distanceMeters: 100,
      ),
      NearbyPublicFacility(
        location: PublicFacilityLocation(
          id: 'police-1',
          type: PublicFacilityType.policeStation,
          name: '仁愛派出所',
          latitude: 25.033,
          longitude: 121.5654,
          address: '臺北市大安區仁愛路',
        ),
        distanceMeters: 200,
      ),
      NearbyPublicFacility(
        location: PublicFacilityLocation(
          id: 'station-1',
          type: PublicFacilityType.station,
          name: '臺北',
          latitude: 25.033,
          longitude: 121.5654,
          address: '臺北市中正區北平西路3號',
        ),
        distanceMeters: 300,
      ),
      NearbyPublicFacility(
        location: PublicFacilityLocation(
          id: 'bus-1',
          type: PublicFacilityType.busStop,
          name: '捷運市政府站',
          latitude: 25.033,
          longitude: 121.5654,
          address: '忠孝東路五段',
        ),
        distanceMeters: 400,
      ),
    ];

    test('returns empty list when query matches no facility or alias', () {
      expect(
        OfflineTilePreviewScreen.filterFacilities(
          sampleFacilities,
          query: '查無此地點',
        ),
        isEmpty,
      );
    });

    test('matches name, address, and category aliases without cross-leak', () {
      expect(
        OfflineTilePreviewScreen.filterFacilities(
          sampleFacilities,
          query: '忠孝東路',
        ).map((f) => f.location.id),
        ['fire-1', 'bus-1'],
      );
      expect(
        OfflineTilePreviewScreen.filterFacilities(
          sampleFacilities,
          query: '消防局',
        ).map((f) => f.location.id),
        ['fire-1'],
      );
      expect(
        OfflineTilePreviewScreen.filterFacilities(
          sampleFacilities,
          query: '公車站',
        ).map((f) => f.location.id),
        ['bus-1'],
      );
      expect(
        OfflineTilePreviewScreen.filterFacilities(
          sampleFacilities,
          typeFilter: PublicFacilityType.policeStation,
          query: '消防局',
        ),
        isEmpty,
      );
    });
  });

  testWidgets('unmatched search hides facility markers on the map', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => const [
            ShelterLocation(
              name: '信義避難所',
              latitude: 25.033,
              longitude: 121.5654,
            ),
          ],
          loadFacilities: () async => const [
            PublicFacilityLocation(
              id: 'fire-1',
              type: PublicFacilityType.fireStation,
              name: '信義分隊',
              latitude: 25.033,
              longitude: 121.5654,
              address: '臺北市信義區松仁路',
            ),
          ],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.local_fire_department_rounded),
      ),
      findsOneWidget,
    );

    await tester.enterText(
      find.byKey(const ValueKey('public-facility-search')),
      '完全不存在的關鍵字',
    );
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.local_fire_department_rounded),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('position stream error surfaces message without crashing', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => const [],
          loadFacilities: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();
    await tester.pump();
    expect(streamController.hasListener, isTrue);

    streamController.addError(const LocationServiceDisabledException());
    await tester.pump();
    await tester.pump();

    expect(find.text('定位服務已關閉，請重新開啟定位後重試。'), findsOneWidget);
    expect(streamController.hasListener, isFalse);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'concurrent location refreshes ignore stale results and avoid subscription leaks',
    (tester) async {
      final firstLocation = Completer<Position>();
      final secondLocation = Completer<Position>();
      final thirdLocation = Completer<Position>();
      final firstStream = StreamController<Position>.broadcast();
      final secondStream = StreamController<Position>.broadcast();
      addTearDown(firstStream.close);
      addTearDown(secondStream.close);

      var getCalls = 0;
      var streamCalls = 0;

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () {
              getCalls++;
              if (getCalls == 1) return firstLocation.future;
              if (getCalls == 2) return secondLocation.future;
              return thirdLocation.future;
            },
            positionStream: () {
              streamCalls++;
              return streamCalls == 1
                  ? firstStream.stream
                  : secondStream.stream;
            },
            loadShelters: () async => const [],
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();

      // Trigger a second refresh before the first completes.
      await tester.tap(find.byTooltip('重新定位'));
      await tester.pump();
      expect(getCalls, 2);

      // The first (stale) request resolves first and must be ignored.
      firstLocation.complete(_testPosition(24.0, 120.0));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(streamCalls, 0);

      // The second (latest) request resolves and subscribes once.
      secondLocation.complete(_testPosition(25.033, 121.5654));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(streamCalls, 1);
      expect(firstStream.hasListener, isTrue);

      // Another refresh cancels the active subscription immediately.
      await tester.tap(find.byTooltip('重新定位'));
      await tester.pump();
      expect(getCalls, 3);
      expect(firstStream.hasListener, isFalse);
      expect(secondStream.hasListener, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('dragging map updates visible shelters after drag ends', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    // At zoom 15 on an 800x600 viewport, longitude span is ~0.034 deg (~3.5 km).
    // Place one shelter at center and another ~0.025 deg west (outside initially).
    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => const [
            ShelterLocation(
              name: '中心避難所',
              latitude: 25.033,
              longitude: 121.5654,
            ),
            ShelterLocation(
              name: '西側避難所',
              latitude: 25.033,
              longitude: 121.5354,
            ),
          ],
          loadFacilities: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('畫面內避難所 1 處'), findsOneWidget);

    final mapRect = tester.getRect(
      find.byKey(const ValueKey('offline-map-viewport')),
    );
    final dragStart = Offset(
      mapRect.center.dx,
      mapRect.top + mapRect.height * 0.75,
    );
    // Drag right (+700px) to pan west by ~0.03 deg so the west shelter enters view.
    final drag = await tester.startGesture(dragStart);
    await drag.moveBy(const Offset(700, 0));
    await tester.pump();
    // Before pointer up, visible markers are not recomputed during drag move.
    expect(find.text('畫面內避難所 1 處'), findsOneWidget);

    await drag.up();
    await tester.pump();
    expect(find.text('畫面內避難所 1 處'), findsOneWidget);

    // Tap the visible shelter marker and verify it is the west shelter.
    await tester.tap(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.location_on_rounded),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('西側避難所'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('caps visible shelters at 150 and shows zoom-in hint', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    final shelters = [
      for (var i = 0; i < 165; i++)
        ShelterLocation(
          name: '避難所-$i',
          latitude: 25.033 + ((i % 15) - 7) * 0.0002,
          longitude: 121.5654 + ((i ~/ 15) - 5) * 0.0002,
        ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => shelters,
          loadFacilities: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('畫面內避難所 165 處'), findsOneWidget);
    expect(
      find.text(
        '僅顯示最近的 ${OfflineTilePreviewScreen.maxVisibleShelters} 處，放大地圖以顯示更多避難所',
      ),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.location_on_rounded),
      ),
      findsNWidgets(OfflineTilePreviewScreen.maxVisibleShelters),
    );

    // Zoom in so fewer than 150 shelters remain in view; hint disappears.
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
    }
    expect(
      find.text(
        '僅顯示最近的 ${OfflineTilePreviewScreen.maxVisibleShelters} 處，放大地圖以顯示更多避難所',
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets('caps public facilities and keeps type chips working', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    final facilities = [
      for (var i = 0; i < 160; i++)
        PublicFacilityLocation(
          id: 'bus-$i',
          type: PublicFacilityType.busStop,
          name: '公車站-$i',
          latitude: 25.033 + (i % 10) * 0.00005,
          longitude: 121.5654 + (i ~/ 10) * 0.00005,
        ),
      const PublicFacilityLocation(
        id: 'fire-1',
        type: PublicFacilityType.fireStation,
        name: '信義分隊',
        latitude: 25.034,
        longitude: 121.566,
      ),
      const PublicFacilityLocation(
        id: 'fire-2',
        type: PublicFacilityType.fireStation,
        name: '大安分隊',
        latitude: 25.032,
        longitude: 121.564,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => const [],
          loadFacilities: () async => facilities,
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.directions_bus_rounded),
      ),
      findsNWidgets(OfflineTilePreviewScreen.maxVisibleFacilities),
    );

    await tester.tap(find.widgetWithText(ChoiceChip, '消防局'));
    await tester.pump();

    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.local_fire_department_rounded),
      ),
      findsNWidgets(2),
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.directions_bus_rounded),
      ),
      findsNothing,
    );
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'falls back to nearest 3 shelters and shows distance hint when none within 10 km',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      // User at (22.0, 120.5); nearest 3 shelters are ~15-18 km north.
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(22.0, 120.5),
            positionStream: () => streamController.stream,
            loadShelters: () async => const [
              ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
              ShelterLocation(name: '遠方2', latitude: 22.17, longitude: 120.52),
              ShelterLocation(name: '遠方3', latitude: 22.14, longitude: 120.48),
              ShelterLocation(name: '更遠', latitude: 24.5, longitude: 121.5),
            ],
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('畫面內避難所 3 處'), findsOneWidget);
      expect(
        find.byKey(const ValueKey('shelter-fallback-distance-hint')),
        findsOneWidget,
      );
      expect(find.textContaining('最近的避難所在 '), findsOneWidget);
      expect(find.textContaining(' 公里外'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsNWidgets(3),
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'fallback centers on nearest shelter at zoom 10 when 3 shelters cannot fit',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      // Nearest shelter is ~16.7 km away; 2nd & 3rd are hundreds of km away.
      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(22.0, 120.5),
            positionStream: () => streamController.stream,
            loadShelters: () async => const [
              ShelterLocation(name: '最近避難所', latitude: 22.15, longitude: 120.5),
              ShelterLocation(name: '極遠北', latitude: 25.2, longitude: 121.6),
              ShelterLocation(name: '極遠東北', latitude: 24.8, longitude: 121.8),
            ],
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('L10 /'), findsOneWidget);
      expect(find.text('畫面內避難所 1 處'), findsOneWidget);
      expect(find.text('最近的避難所在 16.7 公里外'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('surfaces shelter and facility asset load errors in the panel', (
    tester,
  ) async {
    final streamController = StreamController<Position>();
    addTearDown(streamController.close);

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelters: () async => throw const FormatException('避難所格式錯誤'),
          loadFacilities: () async => throw const FormatException('設施格式錯誤'),
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.byKey(const ValueKey('shelter-load-error')), findsOneWidget);
    expect(find.textContaining('避難所資料載入失敗：'), findsOneWidget);
    expect(find.textContaining('避難所格式錯誤'), findsOneWidget);
    expect(find.byKey(const ValueKey('facility-load-error')), findsOneWidget);
    expect(find.textContaining('公共設施資料載入失敗：'), findsOneWidget);
    expect(find.textContaining('設施格式錯誤'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'caches fallback shelter scans across search, chip, and zoom until reference changes',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      final shelters = _CountingShelterList(const [
        ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
        ShelterLocation(name: '遠方2', latitude: 22.17, longitude: 120.52),
        ShelterLocation(name: '遠方3', latitude: 22.16, longitude: 120.48),
      ]);

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(22.0, 120.5),
            positionStream: () => streamController.stream,
            loadShelters: () async => shelters,
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('畫面內避難所 3 處'), findsOneWidget);
      expect(find.text('最近的避難所在 16.7 公里外'), findsOneWidget);

      // With fallback cached, a chip tap, search input, and zoom each only
      // iterate the shelter list once (for viewport selection), not 3 times.
      final callsBeforeChip = shelters.iteratorCalls;
      await tester.tap(find.widgetWithText(ChoiceChip, '消防局'));
      await tester.pump();
      expect(shelters.iteratorCalls - callsBeforeChip, 1);

      final callsBeforeSearch = shelters.iteratorCalls;
      await tester.enterText(
        find.byKey(const ValueKey('public-facility-search')),
        '遠方1',
      );
      await tester.pump();
      expect(shelters.iteratorCalls - callsBeforeSearch, 1);

      final callsBeforeZoom = shelters.iteratorCalls;
      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
      expect(shelters.iteratorCalls - callsBeforeZoom, 1);

      // Moving GPS to a new reference point invalidates the fallback cache
      // (runs hasShelterWithinRadius + selectNearestShelters + viewport scan = 3).
      final callsBeforeMove = shelters.iteratorCalls;
      streamController.add(_testPosition(22.01, 120.5));
      await tester.pump();
      expect(shelters.iteratorCalls - callsBeforeMove, 3);
      expect(find.text('最近的避難所在 15.6 公里外'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );
}
