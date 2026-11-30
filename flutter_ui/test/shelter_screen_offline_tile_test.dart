import 'dart:async';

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
        home: const ShelterScreen(),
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
          findNearbyShelters: (_, _) async => const [
            NearbyShelter(
              location: ShelterLocation(
                name: '信義避難所',
                latitude: 25.033,
                longitude: 121.5654,
              ),
              distanceMeters: 50,
            ),
          ],
          findNearbyFacilities: (_, _) async => const [
            NearbyPublicFacility(
              location: PublicFacilityLocation(
                id: 'fire-1',
                type: PublicFacilityType.fireStation,
                name: '信義分隊',
                latitude: 25.033,
                longitude: 121.5654,
                address: '臺北市信義區松仁路',
              ),
              distanceMeters: 80,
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
          findNearbyShelters: (_, _) async => const [],
          findNearbyFacilities: (_, _) async => const [],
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
            findNearbyShelters: (_, _) async => const [],
            findNearbyFacilities: (_, _) async => const [],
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
}
