import 'dart:async';
import 'dart:collection';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/screens/offline_tile_preview_screen.dart';
import 'package:flutter_ui/screens/shelter_screen.dart';
import 'package:flutter_ui/services/location_service.dart';
import 'package:flutter_ui/services/map_viewport_selector.dart';
import 'package:flutter_ui/services/mascot_service.dart';
import 'package:flutter_ui/services/offline_admin_area_service.dart';
import 'package:flutter_ui/services/offline_public_facility_service.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';
import 'package:flutter_ui/services/shelter_map_layers.dart';
import 'package:flutter_ui/services/shelter_query_center.dart';
import 'package:flutter_ui/widgets/mascot_assistant.dart';
import 'package:geolocator/geolocator.dart';

AdminAreaCatalog _fakeAdminAreas() => AdminAreaCatalog.fromAreas(const [
  AdminArea(
    county: '臺北市',
    town: '大安區',
    latitude: 25.02676,
    longitude: 121.53895,
    bounds: GeoBounds(
      south: 25.00776,
      north: 25.04546,
      west: 121.52169,
      east: 121.56595,
    ),
  ),
  AdminArea(
    county: '臺北市',
    town: '大安區',
    village: '錦安里',
    latitude: 25.02818,
    longitude: 121.52834,
    bounds: GeoBounds(
      south: 25.02639,
      north: 25.03018,
      west: 121.52589,
      east: 121.53063,
    ),
  ),
  AdminArea(
    county: '臺北市',
    town: '大安區',
    village: '龍安里',
    latitude: 25.0245,
    longitude: 121.5345,
    bounds: GeoBounds(
      south: 25.022,
      north: 25.027,
      west: 121.531,
      east: 121.538,
    ),
  ),
  AdminArea(
    county: '臺北市',
    town: '信義區',
    latitude: 25.0306,
    longitude: 121.572,
    bounds: GeoBounds(
      south: 25.012,
      north: 25.05,
      west: 121.553,
      east: 121.592,
    ),
  ),
  AdminArea(
    county: '高雄市',
    town: '苓雅區',
    latitude: 22.626,
    longitude: 120.312,
    bounds: GeoBounds(
      south: 22.61,
      north: 22.64,
      west: 120.295,
      east: 120.335,
    ),
  ),
  AdminArea(
    county: '高雄市',
    town: '苓雅區',
    village: '苓洲里',
    latitude: 22.618,
    longitude: 120.299,
    bounds: GeoBounds(
      south: 22.615,
      north: 22.621,
      west: 120.296,
      east: 120.303,
    ),
  ),
  AdminArea(
    county: '屏東縣',
    town: '牡丹鄉',
    latitude: 22.14,
    longitude: 120.78,
    bounds: GeoBounds(
      south: 22.11,
      north: 22.17,
      west: 120.74,
      east: 120.82,
    ),
  ),
]);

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

List<ShelterSite> _sites(List<ShelterLocation> shelters) =>
    groupSheltersIntoSites(shelters);

class _CountingShelterSiteList extends ListBase<ShelterSite> {
  _CountingShelterSiteList(this._inner);

  final List<ShelterSite> _inner;
  int iteratorCalls = 0;

  @override
  int get length => _inner.length;

  @override
  set length(int newLength) => _inner.length = newLength;

  @override
  ShelterSite operator [](int index) => _inner[index];

  @override
  void operator []=(int index, ShelterSite value) => _inner[index] = value;

  @override
  Iterator<ShelterSite> get iterator {
    iteratorCalls++;
    return _inner.iterator;
  }
}

void main() {
  setUp(() {
    resetShelterQueryCenter();
    resetShelterMapLayers();
  });
  tearDown(() {
    resetShelterQueryCenter();
    resetShelterMapLayers();
  });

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
          loadShelterSites: () async => const [],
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
    expect(find.widgetWithText(FilterChip, '全部'), findsNothing);
    expect(find.widgetWithText(FilterChip, '醫院'), findsNothing);
    expect(find.widgetWithText(FilterChip, '避難所'), findsOneWidget);
    expect(find.widgetWithText(FilterChip, '消防局'), findsOneWidget);
    expect(mascotOptionsNotifier.value, shelterOptions);

    // Search box and AppBar 「重新定位」 action are gone.
    expect(find.byKey(const ValueKey('public-facility-search')), findsNothing);
    expect(
      find.descendant(
        of: find.byType(AppBar),
        matching: find.byTooltip('重新定位'),
      ),
      findsNothing,
    );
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

    final mascot = find.byKey(const ValueKey('mascot_character'));
    expect(mascot, findsOneWidget);
    await tester.tap(mascot);
    await tester.pump();
    expect(find.text('地圖怎麼使用？'), findsOneWidget);
    expect(mascot, findsOneWidget);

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
          loadShelterSites: () async => const [],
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

    expect(find.text('⚠ 無法取得定位'), findsOneWidget);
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
            loadShelterSites: () async => const [],
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();

      // Before first fix: initial overlay is visible and FAB triggers refresh.
      expect(find.text('正在取得定位…'), findsOneWidget);

      // Trigger a second refresh via the FAB before the first completes.
      await tester.tap(find.byKey(const ValueKey('map-location-fab')));
      await tester.pump();
      expect(getCalls, 2);

      // The first (stale) request resolves first and must be ignored.
      firstLocation.complete(_testPosition(24.0, 120.0));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(streamCalls, 0);

      // The second (latest) request resolves, hides overlay, and subscribes once.
      secondLocation.complete(_testPosition(25.033, 121.5654));
      await tester.pump();
      await tester.pump();
      await tester.pump();
      expect(streamCalls, 1);
      expect(firstStream.hasListener, isTrue);
      expect(find.text('正在取得定位…'), findsNothing);

      // Stream error surfaces warning; tapping retry cancels & starts 3rd request.
      firstStream.addError(const LocationServiceDisabledException());
      await tester.pump();
      expect(firstStream.hasListener, isFalse);

      await tester.tap(find.byKey(const ValueKey('location-error-retry')));
      await tester.pump();
      expect(getCalls, 3);
      expect(secondStream.hasListener, isFalse);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'dragging, pinch zoom, zoom buttons, and recenter FAB do not recompute markers',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      // Both shelters are within 10 km of GPS (25.033, 121.5654); west shelter
      // (~3 km west) starts off-screen at zoom 15 and enters view when panned.
      final shelters = _CountingShelterSiteList(
        _sites(const [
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
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => shelters,
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('目前位置 10 公里內避難所 2 處'), findsOneWidget);
      final scansAfterInit = shelters.iteratorCalls;

      final mapRect = tester.getRect(
        find.byKey(const ValueKey('offline-map-viewport')),
      );
      final dragStart = Offset(
        mapRect.center.dx,
        mapRect.top + mapRect.height * 0.75,
      );
      // Drag right (+700px) to pan west so the west shelter enters view.
      final drag = await tester.startGesture(dragStart);
      await drag.moveBy(const Offset(700, 0));
      await tester.pump();
      await drag.up();
      await tester.pump();

      expect(shelters.iteratorCalls, scansAfterInit);
      expect(find.text('目前位置 10 公里內避難所 2 處'), findsOneWidget);

      // Pinch zoom does not recompute markers.
      final p1 = await tester.startGesture(dragStart);
      final p2 = await tester.startGesture(dragStart + const Offset(80, 0));
      await p2.moveBy(const Offset(40, 0));
      await tester.pump();
      await p2.up();
      await p1.up();
      await tester.pump();
      expect(shelters.iteratorCalls, scansAfterInit);

      // +/- zoom buttons do not recompute markers.
      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
      await tester.tap(find.byTooltip('縮小'));
      await tester.pump();
      expect(shelters.iteratorCalls, scansAfterInit);

      // Tap the visible west shelter marker (tapping marker also does not recompute).
      await tester.tap(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
      );
      await tester.pumpAndSettle();
      expect(shelters.iteratorCalls, scansAfterInit);
      expect(find.text('西側避難所'), findsOneWidget);
      Navigator.of(tester.element(find.text('西側避難所'))).pop();
      await tester.pumpAndSettle();

      // 「回到目前位置」 FAB moves camera without recomputing markers.
      await tester.tap(find.byKey(const ValueKey('map-location-fab')));
      await tester.pump();
      expect(shelters.iteratorCalls, scansAfterInit);
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets('caps shelters within 10 km at 150 and shows cap hint', (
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
      // Beyond 10 km: excluded from total count and markers.
      const ShelterLocation(
        name: '遠方避難所',
        latitude: 25.2,
        longitude: 121.5654,
      ),
    ];

    await tester.pumpWidget(
      MaterialApp(
        home: OfflineTilePreviewScreen(
          getCurrentPosition: () async => _testPosition(25.033, 121.5654),
          positionStream: () => streamController.stream,
          loadShelterSites: () async => _sites(shelters),
          loadFacilities: () async => const [],
        ),
      ),
    );
    await tester.pump();
    await tester.pump();

    expect(find.text('目前位置 10 公里內避難所 165 處'), findsOneWidget);
    expect(find.byKey(const ValueKey('shelter-cap-hint')), findsOneWidget);
    expect(
      find.text('顯示最近的 ${OfflineTilePreviewScreen.maxVisibleShelterSites} 個地點'),
      findsOneWidget,
    );
    expect(
      find.descendant(
        of: find.byKey(const ValueKey('offline-map-drag-layer')),
        matching: find.byIcon(Icons.location_on_rounded),
      ),
      findsNWidgets(OfflineTilePreviewScreen.maxVisibleShelterSites),
    );

    // Zooming in does not change the 10 km count or cap hint.
    for (var i = 0; i < 3; i++) {
      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
    }
    expect(find.text('目前位置 10 公里內避難所 165 處'), findsOneWidget);
    expect(find.byKey(const ValueKey('shelter-cap-hint')), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets(
    'caps each public facility type independently at 150 and keeps type chips working',
    (tester) async {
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
        for (var i = 0; i < 155; i++)
          PublicFacilityLocation(
            id: 'fire-$i',
            type: PublicFacilityType.fireStation,
            name: '消防局-$i',
            latitude: 25.0332 + (i % 10) * 0.00005,
            longitude: 121.5652 - (i ~/ 10) * 0.00005,
          ),
      ];

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => const [],
            loadFacilities: () async => facilities,
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Default enables only 避難所, so facility markers start hidden.
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.directions_bus_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        ),
        findsNothing,
      );

      // Enable both 公車站 and 消防局: each independently reaches the 150 cap.
      await tester.tap(find.widgetWithText(FilterChip, '公車站'));
      await tester.pump();
      await tester.tap(find.widgetWithText(FilterChip, '消防局'));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.directions_bus_rounded),
        ),
        findsNWidgets(OfflineTilePreviewScreen.maxVisibleFacilitiesPerType),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        ),
        findsNWidgets(OfflineTilePreviewScreen.maxVisibleFacilitiesPerType),
      );

      // Turning off 公車站 removes only bus stops while keeping all 150 fire stations.
      await tester.tap(find.widgetWithText(FilterChip, '公車站'));
      await tester.pump();

      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        ),
        findsNWidgets(OfflineTilePreviewScreen.maxVisibleFacilitiesPerType),
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.directions_bus_rounded),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'items beyond 10 km are excluded and far-away pin keeps markers around pin even when viewport is elsewhere',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => _sites(const [
              ShelterLocation(
                name: '台北近處',
                latitude: 25.033,
                longitude: 121.5654,
              ),
              // ~13 km north of Taipei: fits in L10 viewport, must still be excluded.
              ShelterLocation(
                name: '台北13公里外',
                latitude: 25.15,
                longitude: 121.5654,
              ),
              ShelterLocation(
                name: '高雄近處',
                latitude: 22.6273,
                longitude: 120.3014,
              ),
            ]),
            loadFacilities: () async => const [],
            loadAdminAreas: () async => _fakeAdminAreas(),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('目前位置 10 公里內避難所 1 處'), findsOneWidget);
      // Zoom out to L10 so 13 km shelter is inside viewport: still only 1 marker.
      for (var i = 0; i < 5; i++) {
        await tester.tap(find.byTooltip('縮小'));
        await tester.pump();
      }
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsOneWidget,
      );

      // Pin Kaohsiung, then tap 「回到目前位置」 FAB to move viewport back to Taipei.
      shelterQueryCenterNotifier.value = const QueryCenter.pinned(
        latitude: 22.6273,
        longitude: 120.3014,
        label: '22.6273, 120.3014',
        source: QueryCenterSource.coordinates,
      );
      await tester.pump();
      expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsOneWidget,
      );

      // Move viewport to Taipei via FAB: Taipei shelter is NOT shown because
      // the marker set belongs to the Kaohsiung pin, not the viewport.
      await tester.tap(find.byKey(const ValueKey('map-location-fab')));
      await tester.pump();
      expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

  testWidgets(
    'shows no markers, count line, or fallback when follow-GPS has no valid position',
    (tester) async {
      final pendingLocation = Completer<Position>();

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () => pendingLocation.future,
            loadShelterSites: () async => _sites(const [
              ShelterLocation(
                name: '台北避難所',
                latitude: 25.033,
                longitude: 121.5654,
              ),
            ]),
            loadFacilities: () async => const [
              PublicFacilityLocation(
                id: 'fire-1',
                type: PublicFacilityType.fireStation,
                name: '信義分隊',
                latitude: 25.033,
                longitude: 121.5654,
              ),
            ],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      // Loading: no markers, no count line, no fallback.
      expect(find.textContaining('10 公里內避難所'), findsNothing);
      expect(
        find.byKey(const ValueKey('shelter-fallback-distance-hint')),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        ),
        findsNothing,
      );

      // Location error: still no markers, no count line, error block shown.
      pendingLocation.completeError(const LocationServiceException('GPS 失敗'));
      await tester.pump();
      await tester.pump();

      expect(find.text('⚠ 無法取得定位'), findsOneWidget);
      expect(find.textContaining('10 公里內避難所'), findsNothing);
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        ),
        findsNothing,
      );
      expect(
        find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        ),
        findsNothing,
      );
      expect(tester.takeException(), isNull);
    },
  );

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
            loadShelterSites: () async => _sites(const [
              ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
              ShelterLocation(name: '遠方2', latitude: 22.17, longitude: 120.52),
              ShelterLocation(name: '遠方3', latitude: 22.14, longitude: 120.48),
              ShelterLocation(name: '更遠', latitude: 24.5, longitude: 121.5),
            ]),
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('目前位置 10 公里內避難所 0 處'), findsOneWidget);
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
            loadShelterSites: () async => _sites(const [
              ShelterLocation(name: '最近避難所', latitude: 22.15, longitude: 120.5),
              ShelterLocation(name: '極遠北', latitude: 25.2, longitude: 121.6),
              ShelterLocation(name: '極遠東北', latitude: 24.8, longitude: 121.8),
            ]),
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.textContaining('L10 /'), findsOneWidget);
      expect(find.text('目前位置 10 公里內避難所 0 處'), findsOneWidget);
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
          loadShelterSites: () async =>
              throw const FormatException('避難所格式錯誤'),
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
    'follow-GPS recomputes markers only when moving at least 100 m and skips scans on chip/zoom',
    (tester) async {
      final streamController = StreamController<Position>();
      addTearDown(streamController.close);

      final shelters = _CountingShelterSiteList(
        _sites(const [
          ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
          ShelterLocation(name: '遠方2', latitude: 22.17, longitude: 120.52),
          ShelterLocation(name: '遠方3', latitude: 22.16, longitude: 120.48),
        ]),
      );

      await tester.pumpWidget(
        MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(22.0, 120.5),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => shelters,
            loadFacilities: () async => const [],
          ),
        ),
      );
      await tester.pump();
      await tester.pump();

      expect(find.text('目前位置 10 公里內避難所 0 處'), findsOneWidget);
      expect(find.text('最近的避難所在 16.7 公里外'), findsOneWidget);

      // Facility chip tap and zoom perform zero shelter scans.
      final callsBeforeChip = shelters.iteratorCalls;
      await tester.tap(find.widgetWithText(FilterChip, '消防局'));
      await tester.pump();
      expect(shelters.iteratorCalls, callsBeforeChip);

      await tester.tap(find.byTooltip('放大'));
      await tester.pump();
      expect(shelters.iteratorCalls, callsBeforeChip);

      // GPS move of ~55 m (< 100 m) does NOT recompute markers.
      streamController.add(_testPosition(22.0005, 120.5));
      await tester.pump();
      expect(shelters.iteratorCalls, callsBeforeChip);

      // GPS move of ~1.1 km (>= 100 m) DOES recompute markers and updates fallback distance.
      streamController.add(_testPosition(22.01, 120.5));
      await tester.pump();
      expect(shelters.iteratorCalls, greaterThan(callsBeforeChip));
      expect(find.text('最近的避難所在 15.6 公里外'), findsOneWidget);
      expect(tester.takeException(), isNull);
    },
  );

  group('Query point (#171)', () {
    testWidgets(
      'entering coordinates pins point, shows label & purple pin, recenters at zoom 16, and clear returns to GPS',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '台北避難所',
                  latitude: 25.033,
                  longitude: 121.5654,
                ),
                ShelterLocation(
                  name: '高雄避難所',
                  latitude: 22.6273,
                  longitude: 120.3014,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('📍 目前位置'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsNothing,
        );

        // Open query-center sheet; 「行政區」 is the first/default tab.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();

        expect(find.text('指定查詢地點'), findsOneWidget);
        expect(find.text('行政區'), findsOneWidget);
        expect(find.text('座標'), findsOneWidget);
        expect(find.text('改在地圖上選擇'), findsOneWidget);

        // Switch to 「座標」 tab.
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();

        // Confirm button starts disabled.
        FilledButton confirmButton() => tester.widget<FilledButton>(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        expect(confirmButton().onPressed, isNull);

        // Invalid input shows red error and keeps button disabled.
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '306000, 2770000',
        );
        await tester.pump();
        expect(
          find.byKey(const ValueKey('coordinate-parse-error')),
          findsOneWidget,
        );
        expect(confirmButton().onPressed, isNull);

        // Valid coordinates show preview line and enable confirm.
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.6273, 120.3014',
        );
        await tester.pump();
        expect(
          find.text('→ 北緯 22.6273°、東經 120.3014°'),
          findsOneWidget,
        );
        expect(confirmButton().onPressed, isNotNull);

        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        // Pinned label, purple push_pin marker, zoom 16, and Kaohsiung shelter.
        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);
        expect(find.textContaining('L16 /'), findsOneWidget);
        expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
        final pinMarker = find.byKey(
          const ValueKey('pinned-query-center-marker'),
        );
        expect(pinMarker, findsOneWidget);
        final pinIcon = tester.widget<Icon>(
          find.descendant(of: pinMarker, matching: find.byIcon(Icons.push_pin)),
        );
        expect(pinIcon.color, const Color(0xFF7B1FA2));

        // Clear button returns to following GPS at Taipei.
        await tester.tap(find.byKey(const ValueKey('query-center-clear')));
        await tester.pump();
        expect(find.text('📍 目前位置'), findsOneWidget);
        expect(pinMarker, findsNothing);
        expect(find.textContaining('L15 /'), findsOneWidget);
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'GPS stream updates while pinned move the blue arrow without changing selected shelters',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        // Pin near (25.033, 121.5654) and put 155 shelters near pin plus 10 near GPS move.
        final shelters = <ShelterLocation>[
          for (var i = 0; i < 155; i++)
            ShelterLocation(
              name: '查詢點旁-$i',
              latitude: 25.033 + (i % 10) * 0.0001,
              longitude: 121.5654 + (i ~/ 10) * 0.0001,
            ),
        ];

        final notifier = ValueNotifier<QueryCenter>(
          const QueryCenter.pinned(
            latitude: 25.033,
            longitude: 121.5654,
            label: '25.0330, 121.5654',
            source: QueryCenterSource.coordinates,
          ),
        );
        addTearDown(notifier.dispose);

        final countingShelters = _CountingShelterSiteList(_sites(shelters));

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              queryCenterNotifier: notifier,
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => countingShelters,
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        await tester.pump();
        expect(streamController.hasListener, isTrue);

        final arrowFinder = find.byKey(const ValueKey('current-location-arrow'));
        expect(arrowFinder, findsOneWidget);
        final arrowBefore = tester.getCenter(arrowFinder);
        final scansBefore = countingShelters.iteratorCalls;

        // Move GPS slightly east; arrow moves, shelter selection does NOT recompute.
        streamController.add(_testPosition(25.033, 121.5694));
        await tester.pump();
        await tester.pump();

        final arrowAfter = tester.getCenter(arrowFinder);
        expect(arrowAfter.dx, greaterThan(arrowBefore.dx + 10));
        expect(countingShelters.iteratorCalls, scansBefore);
        expect(find.text('📌 25.0330, 121.5654'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'map pick mode suppresses marker taps, confirms map center keeping zoom, and cancel exits cleanly',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '測試避難所',
                  latitude: 25.033,
                  longitude: 121.5654,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Zoom in once to L16 so we can verify map pick keeps the current zoom.
        await tester.tap(find.byTooltip('放大'));
        await tester.pump();
        expect(find.textContaining('L16 /'), findsOneWidget);

        // Enter pick mode from the sheet.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('pick-on-map-action')));
        await tester.pumpAndSettle();

        expect(find.byKey(const ValueKey('map-pick-crosshair')), findsOneWidget);
        expect(find.byKey(const ValueKey('map-pick-bottom-bar')), findsOneWidget);

        // Tapping a shelter marker in pick mode does NOT open details.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.text('測試避難所'), findsNothing);

        // Cancel exits pick mode without pinning.
        await tester.tap(find.byKey(const ValueKey('map-pick-cancel')));
        await tester.pump();
        expect(find.byKey(const ValueKey('map-pick-crosshair')), findsNothing);
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());

        // Re-enter pick mode, drag map, and confirm.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('pick-on-map-action')));
        await tester.pumpAndSettle();

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final drag = await tester.startGesture(
          Offset(mapRect.center.dx, mapRect.top + mapRect.height * 0.6),
        );
        await drag.moveBy(const Offset(120, 0));
        await drag.up();
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('map-pick-confirm')));
        await tester.pump();

        final pinned = shelterQueryCenterNotifier.value;
        expect(pinned, isA<PinnedQueryCenter>());
        final pinnedCenter = pinned as PinnedQueryCenter;
        expect(pinnedCenter.source, QueryCenterSource.mapPick);
        expect(pinnedCenter.longitude, lessThan(121.5654));
        expect(find.text('📌 ${pinnedCenter.label}'), findsOneWidget);
        // Kept zoom L16.
        expect(find.textContaining('L16 /'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'long-press pins pressed location with haptic & snackbar undo, restoring previous query center',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        final hapticCalls = <String>[];
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'HapticFeedback.vibrate') {
              hapticCalls.add('${call.arguments}');
            }
            return null;
          },
        );
        addTearDown(() {
          tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
            SystemChannels.platform,
            null,
          );
        });

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final pressPos = Offset(
          mapRect.center.dx + 80,
          mapRect.top + mapRect.height * 0.72,
        );

        final gesture = await tester.startGesture(pressPos);
        await tester.pump(const Duration(milliseconds: 520));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(shelterQueryCenterNotifier.value, isA<PinnedQueryCenter>());
        final firstPin =
            shelterQueryCenterNotifier.value as PinnedQueryCenter;
        expect(firstPin.source, QueryCenterSource.longPress);
        expect(firstPin.longitude, greaterThan(121.5654));
        expect(firstPin.latitude, lessThan(25.033));
        expect(hapticCalls, contains('HapticFeedbackType.mediumImpact'));
        expect(find.text('已將此處設為查詢點'), findsOneWidget);
        expect(find.text('復原'), findsOneWidget);

        // Tap 復原 to restore FollowGps.
        await tester.tap(find.text('復原'));
        await tester.pumpAndSettle();
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());
        expect(find.text('📍 目前位置'), findsOneWidget);

        // Long-press when already pinned restores the previous pin on 復原.
        const initialPin = PinnedQueryCenter(
          latitude: 25.033,
          longitude: 121.5654,
          label: '25.0330, 121.5654',
          source: QueryCenterSource.coordinates,
        );
        shelterQueryCenterNotifier.value = initialPin;
        await tester.pump();

        final secondGesture = await tester.startGesture(pressPos);
        await tester.pump(const Duration(milliseconds: 520));
        await secondGesture.up();
        await tester.pumpAndSettle();

        expect(shelterQueryCenterNotifier.value, isNot(initialPin));
        await tester.tap(find.text('復原'));
        await tester.pumpAndSettle();
        expect(shelterQueryCenterNotifier.value, initialPin);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'drag, pinch, and long-press starting on a shelter marker do not trigger long-press pin',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '中心避難所',
                  latitude: 25.033,
                  longitude: 121.5654,
                ),
              ]),
              loadFacilities: () async => const [
                PublicFacilityLocation(
                  id: 'fire-1',
                  type: PublicFacilityType.fireStation,
                  name: '南側消防局',
                  latitude: 25.0315,
                  longitude: 121.5654,
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final startPos = Offset(
          mapRect.center.dx,
          mapRect.top + mapRect.height * 0.72,
        );

        // 1. Drag > 10px before 500ms does NOT trigger long-press.
        final drag = await tester.startGesture(startPos);
        await drag.moveBy(const Offset(18, 0));
        await tester.pump(const Duration(milliseconds: 600));
        await drag.up();
        await tester.pump();
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());

        // 2. Pinch (second pointer joins before 500ms) does NOT trigger long-press.
        final p1 = await tester.startGesture(startPos);
        await tester.pump(const Duration(milliseconds: 200));
        final p2 = await tester.startGesture(startPos + const Offset(60, 0));
        await tester.pump(const Duration(milliseconds: 400));
        await p2.up();
        await p1.up();
        await tester.pump();
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());

        // 3. Holding on a shelter marker does NOT trigger long-press.
        final shelterMarker = find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        );
        final markerHold = await tester.startGesture(
          tester.getCenter(shelterMarker),
        );
        await tester.pump(const Duration(milliseconds: 600));
        await markerHold.up();
        await tester.pumpAndSettle();
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());
        Navigator.of(tester.element(find.text('中心避難所'))).pop();
        await tester.pumpAndSettle();

        // 4. Holding on a facility marker does NOT trigger long-press.
        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();
        final facilityMarker = find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.local_fire_department_rounded),
        );
        final facilityHold = await tester.startGesture(
          tester.getCenter(facilityMarker),
        );
        await tester.pump(const Duration(milliseconds: 600));
        await facilityHold.up();
        await tester.pump();
        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'location error with nothing pinned shows warning field and manual button opens sheet without auto-opening',
      (tester) async {
        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async =>
                  throw const LocationServiceException('GPS 訊號不足'),
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Warning field appears, initial overlay is gone, sheet is NOT auto-opened.
        expect(find.text('正在取得定位…'), findsNothing);
        expect(find.text('⚠ 無法取得定位'), findsOneWidget);
        expect(find.text('GPS 訊號不足'), findsOneWidget);
        expect(find.text('重試'), findsOneWidget);
        expect(find.text('手動指定地點'), findsOneWidget);
        expect(find.text('指定查詢地點'), findsNothing);

        // Tapping 手動指定地點 opens the sheet.
        await tester.tap(find.byKey(const ValueKey('location-error-manual')));
        await tester.pumpAndSettle();
        expect(find.text('指定查詢地點'), findsOneWidget);

        // Switch to 「座標」 tab and pin a coordinate.
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '25.0330, 121.5654',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('⚠ 無法取得定位'), findsNothing);
        expect(find.text('📌 25.0330, 121.5654'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('current-location-arrow')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('map-location-fab')),
            matching: find.byIcon(Icons.refresh_rounded),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'detail sheets compute fresh distances for following GPS (even < 100 m move), pinned with GPS, pinned without GPS, and clear hides markers without GPS',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        // 1. Following GPS with valid position -> 「距離目前位置 ...」
        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '測試避難所',
                  latitude: 25.035,
                  longitude: 121.5654,
                ),
              ]),
              loadFacilities: () async => const [
                PublicFacilityLocation(
                  id: 'fire-1',
                  type: PublicFacilityType.fireStation,
                  name: '測試消防局',
                  latitude: 25.033,
                  longitude: 121.5674,
                  address: '臺北市信義區',
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Move GPS ~55 m north (below 100 m recompute threshold) toward shelter.
        streamController.add(_testPosition(25.0335, 121.5654));
        await tester.pump();

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        await tester.pumpAndSettle();
        // Distance from 25.0335 to 25.035 is ~167 m (not the stale ~222 m from 25.033).
        expect(find.text('距離目前位置 167 公尺'), findsOneWidget);
        expect(find.textContaining('距離查詢點 '), findsNothing);
        Navigator.of(tester.element(find.text('測試避難所'))).pop();
        await tester.pumpAndSettle();

        // 2. Pinned WITH GPS -> shows BOTH 「距離查詢點 ...」 and 「距離目前位置 ...」
        shelterQueryCenterNotifier.value = const PinnedQueryCenter(
          latitude: 25.033,
          longitude: 121.5654,
          label: '25.0330, 121.5654',
          source: QueryCenterSource.coordinates,
        );
        await tester.pump();

        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.local_fire_department_rounded),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('距離查詢點 '), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsOneWidget);
        Navigator.of(tester.element(find.text('測試消防局'))).pop();
        await tester.pumpAndSettle();

        // 3. Pinned WITHOUT GPS -> shows ONLY 「距離查詢點 ...」
        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              key: const ValueKey('screen-without-gps'),
              getCurrentPosition: () async =>
                  throw const LocationServiceException('無定位'),
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '無定位避難所',
                  latitude: 25.032,
                  longitude: 121.5654,
                ),
              ]),
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('距離查詢點 '), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsNothing);
        Navigator.of(tester.element(find.text('無定位避難所'))).pop();
        await tester.pumpAndSettle();

        // 4. Clearing pin WITHOUT GPS -> no reference point, markers and count line hidden.
        resetShelterQueryCenter();
        await tester.pump();

        expect(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNothing,
        );
        expect(find.textContaining('10 公里內避難所'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'query center survives disposing and re-creating the screen',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        Widget buildScreen() => MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => const [],
            loadFacilities: () async => const [],
            loadAdminAreas: () async => _fakeAdminAreas(),
          ),
        );

        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '24.1477, 120.6736',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('📌 24.1477, 120.6736'), findsOneWidget);

        // Dispose the screen completely.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();

        // Re-create the screen; pinned query center and purple pin persist.
        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();
        expect(find.text('📌 24.1477, 120.6736'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'FAB moves map to GPS without clearing pin when GPS works, and calls refreshLocation on error or missing fix',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);
        var locationCalls = 0;
        var shouldFail = true;

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async {
                locationCalls++;
                if (shouldFail) {
                  throw const LocationServiceException('定位失敗');
                }
                return _testPosition(25.033, 121.5654);
              },
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(locationCalls, 1);

        // With error, FAB calls _refreshLocation().
        shouldFail = false;
        await tester.tap(find.byKey(const ValueKey('map-location-fab')));
        await tester.pump();
        await tester.pump();
        expect(locationCalls, 2);

        // Pin a far-away point (Kaohsiung), then tap FAB.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.6273, 120.3014',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);
        // Blue arrow (Taipei) is off-screen while centered in Kaohsiung.
        expect(
          find.byKey(const ValueKey('current-location-arrow')),
          findsNothing,
        );

        // Tapping FAB with valid GPS moves map back to GPS (Taipei) WITHOUT clearing pin.
        await tester.tap(find.byKey(const ValueKey('map-location-fab')));
        await tester.pump();
        expect(locationCalls, 2);
        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('current-location-arrow')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'initial loading overlay does not block panel and clears when pinning before first fix',
      (tester) async {
        final pendingLocation = Completer<Position>();
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () => pendingLocation.future,
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();

        expect(find.text('正在取得定位…'), findsOneWidget);
        // FAB shows progress indicator while loading.
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('map-location-fab')),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );

        // Panel is not blocked by overlay; user can open sheet and pin Kaohsiung.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.tap(find.text('座標'));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.6273, 120.3014',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        expect(find.text('正在取得定位…'), findsNothing);
        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);

        // Delayed GPS fix (Taipei) resolves later: does NOT yank camera away from pin.
        pendingLocation.complete(_testPosition(25.033, 121.5654));
        await tester.pump();
        await tester.pump();
        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'pinning coordinates far from all shelters fits pin and nearest 3 shelters in viewport with distance hint, while nearby pin uses zoom 16',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                // Near Taipei GPS & later nearby coordinate pin
                ShelterLocation(
                  name: '台北避難所',
                  latitude: 25.033,
                  longitude: 121.5654,
                ),
                // 15–19 km north of (22.0, 120.5)
                ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
                ShelterLocation(
                  name: '遠方2',
                  latitude: 22.17,
                  longitude: 120.52,
                ),
                ShelterLocation(
                  name: '遠方3',
                  latitude: 22.14,
                  longitude: 120.48,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Pin remote coordinates (22.0, 120.5) with no shelter within 10 km.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.0, 120.5',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('📌 22.0000, 120.5000'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsOneWidget,
        );
        expect(find.text('查詢點 10 公里內避難所 0 處'), findsOneWidget);

        // Both purple pin and all 3 nearest shelters project inside the viewport.
        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final pinFinder = find.byKey(
          const ValueKey('pinned-query-center-marker'),
        );
        expect(pinFinder, findsOneWidget);
        expect(mapRect.contains(tester.getCenter(pinFinder)), isTrue);

        final shelterMarkers = find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        );
        expect(shelterMarkers, findsNWidgets(3));
        for (var i = 0; i < 3; i++) {
          expect(
            mapRect.contains(tester.getCenter(shelterMarkers.at(i))),
            isTrue,
          );
        }

        // Pinning coordinates near a shelter (< 10 km) still centers at zoom 16.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '25.0330, 121.5654',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('L16 /'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsNothing,
        );
        expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'pinning far point via long-press fits pin and nearest shelter, and undo restores without moving camera',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(22.0, 120.5),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '最近遠方',
                  latitude: 22.15,
                  longitude: 120.5,
                ),
                ShelterLocation(
                  name: '極遠北1',
                  latitude: 25.1,
                  longitude: 121.5,
                ),
                ShelterLocation(
                  name: '極遠北2',
                  latitude: 25.2,
                  longitude: 121.6,
                ),
              ]),
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Initial fallback centered on 最近遠方 at L10; pressing ~120 px south
        // (~17 km south, between top panel and bottom error card) is > 10 km away.
        expect(find.textContaining('L10 /'), findsOneWidget);

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final pressPos = Offset(
          mapRect.center.dx,
          mapRect.top + mapRect.height * 0.72,
        );

        final gesture = await tester.startGesture(pressPos);
        await tester.pump(const Duration(milliseconds: 520));
        await gesture.up();
        await tester.pumpAndSettle();

        // Fallback fits pin + nearest 1 (all 3 exceed zoom 10); pin & nearest stay in view.
        final pinFinder = find.byKey(
          const ValueKey('pinned-query-center-marker'),
        );
        expect(pinFinder, findsOneWidget);
        expect(mapRect.contains(tester.getCenter(pinFinder)), isTrue);

        final shelterMarkers = find.descendant(
          of: find.byKey(const ValueKey('offline-map-drag-layer')),
          matching: find.byIcon(Icons.location_on_rounded),
        );
        expect(shelterMarkers, findsOneWidget);
        expect(mapRect.contains(tester.getCenter(shelterMarkers)), isTrue);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsOneWidget,
        );

        final shelterPosBeforeUndo = tester.getCenter(shelterMarkers);
        await tester.tap(find.text('復原'));
        await tester.pumpAndSettle();

        expect(shelterQueryCenterNotifier.value, const QueryCenter.followGps());
        expect(pinFinder, findsNothing);
        // Camera was not moved by undo: the shelter stays at the same screen spot.
        expect(tester.getCenter(shelterMarkers), shelterPosBeforeUndo);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'long-press undo SnackBar auto-dismisses after 5 seconds',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final gesture = await tester.startGesture(
          Offset(mapRect.center.dx, mapRect.top + mapRect.height * 0.72),
        );
        await tester.pump(const Duration(milliseconds: 520));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(find.text('已將此處設為查詢點'), findsOneWidget);
        expect(find.text('復原'), findsOneWidget);

        // Still visible before 5 seconds elapse.
        await tester.pump(const Duration(seconds: 4));
        expect(find.text('已將此處設為查詢點'), findsOneWidget);

        // Auto-dismisses once 5 seconds elapse (persist: false).
        await tester.pump(const Duration(seconds: 2));
        await tester.pumpAndSettle();
        expect(find.text('已將此處設為查詢點'), findsNothing);
        expect(find.text('復原'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'long-press undo SnackBar disappears when leaving the shelter screen route',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: Builder(
              builder: (context) => Scaffold(
                body: Center(
                  child: ElevatedButton(
                    onPressed: () {
                      Navigator.of(context).push(
                        MaterialPageRoute<void>(
                          builder: (_) => OfflineTilePreviewScreen(
                            getCurrentPosition: () async =>
                                _testPosition(25.033, 121.5654),
                            positionStream: () => streamController.stream,
                            loadShelterSites: () async => const [],
                            loadFacilities: () async => const [],
                          ),
                        ),
                      );
                    },
                    child: const Text('開啟避難所地圖'),
                  ),
                ),
              ),
            ),
          ),
        );

        await tester.tap(find.text('開啟避難所地圖'));
        await tester.pumpAndSettle();

        final mapRect = tester.getRect(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final gesture = await tester.startGesture(
          Offset(mapRect.center.dx, mapRect.top + mapRect.height * 0.72),
        );
        await tester.pump(const Duration(milliseconds: 520));
        await gesture.up();
        await tester.pumpAndSettle();

        expect(find.text('已將此處設為查詢點'), findsOneWidget);

        // Pop the shelter screen back to the home route: SnackBar must NOT leak onto home.
        await tester.pageBack();
        await tester.pumpAndSettle();

        expect(find.text('開啟避難所地圖'), findsOneWidget);
        expect(find.text('已將此處設為查詢點'), findsNothing);
        expect(find.text('復原'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'changing query center via sheet, clear button, or map pick hides the long-press undo SnackBar',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        Future<void> triggerLongPress() async {
          final mapRect = tester.getRect(
            find.byKey(const ValueKey('offline-map-viewport')),
          );
          final gesture = await tester.startGesture(
            Offset(mapRect.center.dx, mapRect.top + mapRect.height * 0.72),
          );
          await tester.pump(const Duration(milliseconds: 520));
          await gesture.up();
          await tester.pumpAndSettle();
          expect(find.text('已將此處設為查詢點'), findsOneWidget);
        }

        // 1. New pin from the sheet hides the undo SnackBar.
        await triggerLongPress();
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.6273, 120.3014',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();
        expect(find.text('已將此處設為查詢點'), findsNothing);

        // 2. Clearing via ✕ button hides the undo SnackBar.
        await triggerLongPress();
        await tester.tap(find.byKey(const ValueKey('query-center-clear')));
        await tester.pumpAndSettle();
        expect(find.text('已將此處設為查詢點'), findsNothing);

        // 3. Confirming map pick hides the undo SnackBar.
        await triggerLongPress();
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('pick-on-map-action')));
        await tester.pumpAndSettle();
        await tester.tap(find.byKey(const ValueKey('map-pick-confirm')));
        await tester.pumpAndSettle();
        expect(find.text('已將此處設為查詢點'), findsNothing);
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Admin area selector (#172)', () {
    testWidgets(
      'selecting county/town (and optional village) pins area with proper label, resets lower dropdowns on parent change, and fits bounds',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '大安避難所',
                  latitude: 25.0282,
                  longitude: 121.5284,
                ),
                ShelterLocation(
                  name: '高雄苓雅避難所',
                  latitude: 22.626,
                  longitude: 120.312,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Open sheet: 「行政區」 is the first/default tab.
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();

        FilledButton confirmButton() => tester.widget<FilledButton>(
          find.byKey(const ValueKey('admin-area-confirm-button')),
        );
        expect(confirmButton().onPressed, isNull);
        expect(find.text('（不指定）'), findsOneWidget);

        // Select 臺北市 -> button still disabled until town is selected.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-county-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('臺北市').last);
        await tester.pumpAndSettle();
        expect(confirmButton().onPressed, isNull);

        // Select 大安區 -> button enabled; village defaults to （不指定）.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-town-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('大安區').last);
        await tester.pumpAndSettle();
        expect(confirmButton().onPressed, isNotNull);

        // Select 錦安里.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-village-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('錦安里').last);
        await tester.pumpAndSettle();
        expect(find.text('錦安里'), findsOneWidget);

        // Changing town to 信義區 resets village back to （不指定）.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-town-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('信義區').last);
        await tester.pumpAndSettle();
        expect(find.text('錦安里'), findsNothing);
        expect(find.text('（不指定）'), findsOneWidget);

        // Changing county to 高雄市 resets both town and village, disabling button.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-county-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('高雄市').last);
        await tester.pumpAndSettle();
        expect(confirmButton().onPressed, isNull);
        expect(find.text('信義區'), findsNothing);

        // Select 高雄市 苓雅區 (no village) and confirm.
        await tester.tap(
          find.byKey(const ValueKey('admin-area-town-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('苓雅區').last);
        await tester.pumpAndSettle();
        expect(confirmButton().onPressed, isNotNull);

        await tester.tap(
          find.byKey(const ValueKey('admin-area-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('📌 高雄市 苓雅區'), findsOneWidget);
        expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
        final pinned = shelterQueryCenterNotifier.value as PinnedQueryCenter;
        expect(pinned.source, QueryCenterSource.adminArea);
        expect(pinned.label, '高雄市 苓雅區');
        expect(pinned.effectiveRepresentativeAreaName, '苓雅區');
        expect(pinned.bounds, isNotNull);
        // District bounds (~3.3 km x 4 km) fit at zoom < 16 (not coordinate pin L16).
        expect(find.textContaining('L16 /'), findsNothing);
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsOneWidget,
        );

        // Now select 臺北市 大安區 錦安里 (village specified).
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-county-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('臺北市').last);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-town-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('大安區').last);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-village-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('錦安里').last);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('📌 臺北市 大安區 錦安里'), findsOneWidget);
        expect(find.text('查詢點 10 公里內避難所 1 處'), findsOneWidget);
        // Village bounds (~420 m x 475 m) fit tightly at L16.
        expect(find.textContaining('L16 /'), findsOneWidget);
        final villagePinned =
            shelterQueryCenterNotifier.value as PinnedQueryCenter;
        expect(villagePinned.effectiveRepresentativeAreaName, '錦安里');
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'detail sheets use representative-point distance wording for town and village pins while keeping GPS line unchanged',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        // 1. Town-only admin-area pin with valid GPS.
        shelterQueryCenterNotifier.value = const QueryCenter.pinned(
          latitude: 25.02676,
          longitude: 121.53895,
          label: '臺北市 大安區',
          source: QueryCenterSource.adminArea,
          bounds: GeoBounds(
            south: 25.00776,
            north: 25.04546,
            west: 121.52169,
            east: 121.56595,
          ),
          representativeAreaName: '大安區',
        );

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '大安公園避難所',
                  latitude: 25.0282,
                  longitude: 121.535,
                ),
              ]),
              loadFacilities: () async => const [
                PublicFacilityLocation(
                  id: 'fire-daan',
                  type: PublicFacilityType.fireStation,
                  name: '大安分隊',
                  latitude: 25.025,
                  longitude: 121.542,
                  address: '臺北市大安區',
                ),
              ],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Tap shelter marker -> town representative wording + GPS line.
        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('距離查詢點約 '), findsOneWidget);
        expect(find.textContaining('（以大安區代表點估算）'), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsOneWidget);
        Navigator.of(tester.element(find.text('大安公園避難所'))).pop();
        await tester.pumpAndSettle();

        // 2. Village admin-area pin -> uses village name in both shelter & facility sheets.
        shelterQueryCenterNotifier.value = const QueryCenter.pinned(
          latitude: 25.02818,
          longitude: 121.52834,
          label: '臺北市 大安區 錦安里',
          source: QueryCenterSource.adminArea,
          bounds: GeoBounds(
            south: 25.02639,
            north: 25.03018,
            west: 121.52589,
            east: 121.53063,
          ),
          representativeAreaName: '錦安里',
        );
        await tester.pump();
        await tester.pump();

        await tester.tap(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        await tester.pumpAndSettle();
        expect(find.textContaining('距離查詢點約 '), findsOneWidget);
        expect(find.textContaining('（以錦安里代表點估算）'), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsOneWidget);
        Navigator.of(tester.element(find.text('大安公園避難所'))).pop();
        await tester.pumpAndSettle();
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'admin area tab shows loading indicator then error on failure while coordinate tab and map pick still work',
      (tester) async {
        final completer = Completer<AdminAreaCatalog>();
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => const [],
              loadFacilities: () async => const [],
              loadAdminAreas: () => completer.future,
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 300));

        // While loading, shows progress indicator.
        expect(find.byKey(const ValueKey('admin-area-loading')), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('admin-area-loading')),
            matching: find.byType(CircularProgressIndicator),
          ),
          findsOneWidget,
        );

        // Complete with error -> shows error message in 「行政區」 tab.
        completer.completeError(const FormatException('行政區檔案毀損'));
        await tester.pump();
        await tester.pump();

        expect(
          find.byKey(const ValueKey('admin-area-load-error')),
          findsOneWidget,
        );
        expect(find.textContaining('行政區資料載入失敗：'), findsOneWidget);
        expect(find.textContaining('行政區檔案毀損'), findsOneWidget);

        // 「改在地圖上選擇」 button is still available.
        expect(
          find.byKey(const ValueKey('pick-on-map-action')),
          findsOneWidget,
        );

        // 「座標」 tab still works cleanly despite admin-area load failure.
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.6273, 120.3014',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('📌 22.6273, 120.3014'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      're-entering screen with an admin-area pin restores camera by fitting its bounds',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        // Large-ish district bounds (~4.2 km x 4.5 km) that fit below L15.
        const daanBounds = GeoBounds(
          south: 25.00776,
          north: 25.04546,
          west: 121.52169,
          east: 121.56595,
        );
        shelterQueryCenterNotifier.value = const QueryCenter.pinned(
          latitude: 25.02676,
          longitude: 121.53895,
          label: '臺北市 大安區',
          source: QueryCenterSource.adminArea,
          bounds: daanBounds,
          representativeAreaName: '大安區',
        );

        Widget buildScreen() => MaterialApp(
          home: OfflineTilePreviewScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => _sites(const [
              ShelterLocation(
                name: '大安避難所',
                latitude: 25.0268,
                longitude: 121.539,
              ),
            ]),
            loadFacilities: () async => const [],
            loadAdminAreas: () async => _fakeAdminAreas(),
          ),
        );

        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();

        final mapSize = tester.getSize(
          find.byKey(const ValueKey('offline-map-viewport')),
        );
        final expectedZoom = ViewportMarkerSelector.fitCameraToBounds(
          daanBounds,
          fallbackLatitude: 25.02676,
          fallbackLongitude: 121.53895,
          viewportWidth: mapSize.width,
          viewportHeight: mapSize.height,
        ).zoom.round();

        expect(find.text('📌 臺北市 大安區'), findsOneWidget);
        expect(find.textContaining('L$expectedZoom /'), findsOneWidget);

        // Zoom in manually, then dispose and re-enter screen: camera refits bounds.
        await tester.tap(find.byTooltip('放大'));
        await tester.pump();
        expect(find.textContaining('L${expectedZoom + 1} /'), findsOneWidget);

        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();

        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();

        expect(find.text('📌 臺北市 大安區'), findsOneWidget);
        expect(find.textContaining('L$expectedZoom /'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      '10 km no-shelter fallback applies after pinning a remote admin area',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                // ~16 km west of 牡丹鄉 (22.14, 120.78)
                ShelterLocation(
                  name: '恆春避難所1',
                  latitude: 22.005,
                  longitude: 120.745,
                ),
                ShelterLocation(
                  name: '恆春避難所2',
                  latitude: 22.01,
                  longitude: 120.75,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-county-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('屏東縣').last);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-town-dropdown')),
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('牡丹鄉').last);
        await tester.pumpAndSettle();
        await tester.tap(
          find.byKey(const ValueKey('admin-area-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.text('📌 屏東縣 牡丹鄉'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsOneWidget,
        );
        expect(find.text('查詢點 10 公里內避難所 0 處'), findsOneWidget);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNWidgets(2),
        );
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Multi-select legend (#170)', () {
    testWidgets(
      'defaults to only 避難所 in order, toggles layers independently, allows all off, and clears selected marker when layer disabled',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        shelterQueryCenterNotifier.value = const QueryCenter.pinned(
          latitude: 25.033,
          longitude: 121.5654,
          label: '25.0330, 121.5654',
          source: QueryCenterSource.coordinates,
        );

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(
                  name: '測試避難所',
                  latitude: 25.0332,
                  longitude: 121.5654,
                ),
              ]),
              loadFacilities: () async => const [
                PublicFacilityLocation(
                  id: 'fire-1',
                  type: PublicFacilityType.fireStation,
                  name: '測試消防局',
                  latitude: 25.0326,
                  longitude: 121.5654,
                ),
                PublicFacilityLocation(
                  id: 'police-1',
                  type: PublicFacilityType.policeStation,
                  name: '測試警察局',
                  latitude: 25.033,
                  longitude: 121.5662,
                ),
              ],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Exact chip order: 避難所, 消防局, 警察局, 車站, 公車站; no 全部 or 醫院.
        expect(find.widgetWithText(FilterChip, '全部'), findsNothing);
        expect(find.widgetWithText(FilterChip, '醫院'), findsNothing);
        final chipFinder = find.byType(FilterChip);
        expect(chipFinder, findsNWidgets(5));
        final labels = <String>[];
        for (var i = 0; i < 5; i++) {
          final textWidget = tester.widget<Text>(
            find.descendant(of: chipFinder.at(i), matching: find.byType(Text)),
          );
          labels.add(textWidget.data!);
        }
        expect(labels, ['避難所', '消防局', '警察局', '車站', '公車站']);

        // 避難所 chip has shelter icon & color and is the only selected chip.
        final shelterChip = find.widgetWithText(FilterChip, '避難所');
        final shelterChipIcon = tester.widget<Icon>(
          find.descendant(
            of: shelterChip,
            matching: find.byIcon(Icons.location_on_rounded),
          ),
        );
        expect(shelterChipIcon.color, const Color(0xFFB45F42));
        expect(tester.widget<FilterChip>(shelterChip).selected, isTrue);
        for (final other in const ['消防局', '警察局', '車站', '公車站']) {
          expect(
            tester
                .widget<FilterChip>(find.widgetWithText(FilterChip, other))
                .selected,
            isFalse,
          );
        }

        // Only shelter marker is rendered initially.
        final dragLayer = find.byKey(const ValueKey('offline-map-drag-layer'));
        final shelterMarker = find.descendant(
          of: dragLayer,
          matching: find.byIcon(Icons.location_on_rounded),
        );
        final fireMarker = find.descendant(
          of: dragLayer,
          matching: find.byIcon(Icons.local_fire_department_rounded),
        );
        final policeMarker = find.descendant(
          of: dragLayer,
          matching: find.byIcon(Icons.local_police_rounded),
        );
        expect(shelterMarker, findsOneWidget);
        expect(fireMarker, findsNothing);
        expect(policeMarker, findsNothing);

        // Select shelter marker (icon enlarges to 44) then turn off 避難所 and back on:
        // selection must be cleared (returns to 38).
        await tester.tap(shelterMarker);
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.text('測試避難所'))).pop();
        await tester.pumpAndSettle();
        expect(tester.widget<Icon>(shelterMarker).size, 44);

        await tester.tap(shelterChip);
        await tester.pump();
        expect(shelterMarker, findsNothing);
        // With all layers off, pin and GPS arrow still remain.
        expect(
          find.byKey(const ValueKey('pinned-query-center-marker')),
          findsOneWidget,
        );
        expect(
          find.byKey(const ValueKey('current-location-arrow')),
          findsOneWidget,
        );

        await tester.tap(shelterChip);
        await tester.pump();
        expect(tester.widget<Icon>(shelterMarker).size, 38);

        // Enable 消防局 and 警察局 simultaneously.
        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilterChip, '警察局'));
        await tester.pump();
        expect(fireMarker, findsOneWidget);
        expect(policeMarker, findsOneWidget);

        // Select fire station marker (size 36), turn off 消防局 and back on -> reset to 32.
        await tester.tap(fireMarker);
        await tester.pumpAndSettle();
        Navigator.of(tester.element(find.text('測試消防局'))).pop();
        await tester.pumpAndSettle();
        expect(tester.widget<Icon>(fireMarker).size, 36);

        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();
        expect(fireMarker, findsNothing);
        expect(policeMarker, findsOneWidget);

        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();
        expect(tester.widget<Icon>(fireMarker).size, 32);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'disabling 避難所 hides count line, cap hint, fallback hint, and skips fallback auto-fit',
      (tester) async {
        final streamController = StreamController<Position>();
        addTearDown(streamController.close);

        // User at (22.0, 120.5) with nearest shelter > 10 km away.
        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(22.0, 120.5),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => _sites(const [
                ShelterLocation(name: '遠方1', latitude: 22.15, longitude: 120.5),
                ShelterLocation(
                  name: '遠方2',
                  latitude: 22.17,
                  longitude: 120.52,
                ),
              ]),
              loadFacilities: () async => const [],
              loadAdminAreas: () async => _fakeAdminAreas(),
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('目前位置 10 公里內避難所 0 處'), findsOneWidget);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsOneWidget,
        );

        // Turn off 避難所: count line, fallback hint, and shelter markers disappear.
        await tester.tap(find.widgetWithText(FilterChip, '避難所'));
        await tester.pump();

        expect(find.textContaining('10 公里內避難所'), findsNothing);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsNothing,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNothing,
        );

        // Pinning a remote coordinate while 避難所 is off does NOT run fallback auto-fit
        // (stays at coordinate pin zoom L16 instead of zooming out to fit remote shelters).
        await tester.tap(find.byKey(const ValueKey('query-center-field')));
        await tester.pumpAndSettle();
        await tester.tap(find.text('座標'));
        await tester.pumpAndSettle();
        await tester.enterText(
          find.byKey(const ValueKey('coordinate-input-field')),
          '22.0, 120.5',
        );
        await tester.pump();
        await tester.tap(
          find.byKey(const ValueKey('coordinate-confirm-button')),
        );
        await tester.pumpAndSettle();

        expect(find.textContaining('L16 /'), findsOneWidget);
        expect(find.textContaining('10 公里內避難所'), findsNothing);
        expect(
          find.byKey(const ValueKey('shelter-fallback-distance-hint')),
          findsNothing,
        );
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'layer selection survives disposing and re-creating the screen with the same notifier',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);
        final layersNotifier = ValueNotifier<Set<ShelterMapLayer>>(
          defaultShelterMapLayers,
        );
        addTearDown(layersNotifier.dispose);

        Widget buildScreen() => MaterialApp(
          navigatorObservers: [mascotRouteObserver],
          home: ShelterScreen(
            getCurrentPosition: () async => _testPosition(25.033, 121.5654),
            positionStream: () => streamController.stream,
            loadShelterSites: () async => _sites(const [
              ShelterLocation(
                name: '中心避難所',
                latitude: 25.033,
                longitude: 121.5654,
              ),
            ]),
            loadFacilities: () async => const [
              PublicFacilityLocation(
                id: 'fire-1',
                type: PublicFacilityType.fireStation,
                name: '中心消防局',
                latitude: 25.0332,
                longitude: 121.5654,
              ),
            ],
            mapLayersNotifier: layersNotifier,
          ),
        );

        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();

        // Turn off 避難所 and turn on 消防局.
        await tester.tap(find.widgetWithText(FilterChip, '避難所'));
        await tester.pump();
        await tester.tap(find.widgetWithText(FilterChip, '消防局'));
        await tester.pump();
        expect(layersNotifier.value, {ShelterMapLayer.fireStation});

        // Dispose completely and re-create with the same notifier.
        await tester.pumpWidget(const MaterialApp(home: SizedBox.shrink()));
        await tester.pump();

        await tester.pumpWidget(buildScreen());
        await tester.pump();
        await tester.pump();

        expect(
          tester
              .widget<FilterChip>(find.widgetWithText(FilterChip, '避難所'))
              .selected,
          isFalse,
        );
        expect(
          tester
              .widget<FilterChip>(find.widgetWithText(FilterChip, '消防局'))
              .selected,
          isTrue,
        );
        final dragLayer = find.byKey(const ValueKey('offline-map-drag-layer'));
        expect(
          find.descendant(
            of: dragLayer,
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNothing,
        );
        expect(
          find.descendant(
            of: dragLayer,
            matching: find.byIcon(Icons.local_fire_department_rounded),
          ),
          findsOneWidget,
        );
        expect(tester.takeException(), isNull);
      },
    );
  });

  group('Stacked shelter sites (#170)', () {
    testWidgets(
      'stacked site shows one marker with badge 3 and opens list sheet while single site keeps detail sheet without badge',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        final sites = groupSheltersIntoSites(const [
          ShelterLocation(
            name: '仁愛路大樓 A 棟',
            latitude: 25.022,
            longitude: 121.53895,
          ),
          ShelterLocation(
            name: '仁愛路大樓 B 棟',
            latitude: 25.022,
            longitude: 121.53895,
          ),
          ShelterLocation(
            name: '仁愛路大樓 C 棟',
            latitude: 25.02204,
            longitude: 121.53895,
          ),
          ShelterLocation(
            name: '獨立單點避難所',
            latitude: 25.022,
            longitude: 121.54095,
          ),
        ]);
        expect(sites, hasLength(2));

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.022, 121.53895),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => sites,
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        // Header counts total members (4), while only 2 site markers render.
        expect(find.text('目前位置 10 公里內避難所 4 處'), findsOneWidget);
        final dragLayer = find.byKey(const ValueKey('offline-map-drag-layer'));
        final shelterPins = find.descendant(
          of: dragLayer,
          matching: find.byIcon(Icons.location_on_rounded),
        );
        expect(shelterPins, findsNWidgets(2));

        // Stacked site has badge '3'; single site has no badge.
        final badge3 = find.byKey(const ValueKey('shelter-site-count-3'));
        expect(badge3, findsOneWidget);
        expect(find.descendant(of: badge3, matching: find.text('3')), findsOneWidget);
        expect(find.byKey(const ValueKey('shelter-site-count-1')), findsNothing);

        // Tap the stacked site -> highlights, zooms to L17, opens list sheet.
        await tester.tap(badge3);
        await tester.pumpAndSettle();

        expect(find.textContaining('L17 /'), findsOneWidget);
        expect(find.text('此地點有 3 處避難所'), findsOneWidget);
        expect(find.text('仁愛路大樓 A 棟'), findsOneWidget);
        expect(find.text('仁愛路大樓 B 棟'), findsOneWidget);
        expect(find.text('仁愛路大樓 C 棟'), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsOneWidget);
        expect(find.text('緯度 25.022000'), findsOneWidget);
        expect(find.text('經度 121.538950'), findsOneWidget);

        Navigator.of(tester.element(find.text('此地點有 3 處避難所'))).pop();
        await tester.pumpAndSettle();

        // Admin-area pin applies representative-point distance wording once in the list sheet.
        shelterQueryCenterNotifier.value = const QueryCenter.pinned(
          latitude: 25.02676,
          longitude: 121.53895,
          label: '臺北市 大安區',
          source: QueryCenterSource.adminArea,
          bounds: GeoBounds(
            south: 25.00776,
            north: 25.04546,
            west: 121.52169,
            east: 121.56595,
          ),
          representativeAreaName: '大安區',
        );
        await tester.pump();
        await tester.pump();

        // Tap the single-member site -> opens old detail sheet (no 「此地點有」 title).
        final singlePin = find.byWidgetPredicate(
          (widget) =>
              widget is GestureDetector &&
              widget.child is Icon &&
              (widget.child! as Icon).icon == Icons.location_on_rounded,
        );
        expect(singlePin, findsOneWidget);
        await tester.tap(singlePin);
        await tester.pumpAndSettle();

        expect(find.text('獨立單點避難所'), findsOneWidget);
        expect(find.textContaining('此地點有 '), findsNothing);
        expect(find.textContaining('距離查詢點約 '), findsOneWidget);
        expect(find.textContaining('（以大安區代表點估算）'), findsOneWidget);
        Navigator.of(tester.element(find.text('獨立單點避難所'))).pop();
        await tester.pumpAndSettle();

        // Tap stacked site under admin-area pin -> representative wording appears once.
        await tester.tap(badge3);
        await tester.pumpAndSettle();
        expect(find.text('此地點有 3 處避難所'), findsOneWidget);
        expect(find.textContaining('距離查詢點約 '), findsOneWidget);
        expect(find.textContaining('（以大安區代表點估算）'), findsOneWidget);
        expect(find.textContaining('距離目前位置 '), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'multi-member site shows 99+ badge above 99 and opens scrollable list sheet without overflow',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        final sites = groupSheltersIntoSites([
          for (var i = 0; i < 105; i++)
            ShelterLocation(
              name: '超大型大樓-$i',
              latitude: 25.033,
              longitude: 121.5654,
            ),
        ]);
        expect(sites, hasLength(1));

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => sites,
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        final badge = find.byKey(const ValueKey('shelter-site-count-105'));
        expect(badge, findsOneWidget);
        expect(find.descendant(of: badge, matching: find.text('99+')), findsOneWidget);

        await tester.tap(badge);
        await tester.pumpAndSettle();

        expect(find.text('此地點有 105 處避難所'), findsOneWidget);
        expect(find.text('超大型大樓-0'), findsOneWidget);

        // Scroll to the bottom item inside the sheet's ListView.
        await tester.scrollUntilVisible(
          find.text('超大型大樓-104'),
          300,
          scrollable: find.byType(Scrollable).last,
        );
        expect(find.text('超大型大樓-104'), findsOneWidget);
        expect(tester.takeException(), isNull);
      },
    );

    testWidgets(
      'header counts total members while 150 cap and cap hint count sites',
      (tester) async {
        final streamController = StreamController<Position>.broadcast();
        addTearDown(streamController.close);

        // 1 stacked site of 50 members + 149 single sites = 150 sites, 199 members -> NOT truncated.
        final atCapShelters = <ShelterLocation>[
          for (var i = 0; i < 50; i++)
            ShelterLocation(
              name: '堆疊-$i',
              latitude: 25.033,
              longitude: 121.5654,
            ),
          for (var i = 1; i <= 149; i++)
            ShelterLocation(
              name: '單點-$i',
              latitude: 25.033 + ((i % 15) - 7) * 0.00025 + 0.002,
              longitude: 121.5654 + ((i ~/ 15) - 5) * 0.00025,
            ),
        ];
        final atCapSites = groupSheltersIntoSites(atCapShelters);
        expect(atCapSites, hasLength(150));

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              key: const ValueKey('at-cap-screen'),
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => atCapSites,
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('目前位置 10 公里內避難所 199 處'), findsOneWidget);
        expect(find.byKey(const ValueKey('shelter-cap-hint')), findsNothing);
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNWidgets(150),
        );

        // Add 6 more single sites -> 156 sites, 205 members -> truncated at 150 sites.
        final overCapSites = [
          ...atCapSites,
          for (var i = 0; i < 6; i++)
            ShelterSite(
              members: [
                ShelterLocation(
                  name: '超額-$i',
                  latitude: 25.045 + i * 0.0003,
                  longitude: 121.5654,
                ),
              ],
            ),
        ];

        await tester.pumpWidget(
          MaterialApp(
            home: OfflineTilePreviewScreen(
              key: const ValueKey('over-cap-screen'),
              getCurrentPosition: () async => _testPosition(25.033, 121.5654),
              positionStream: () => streamController.stream,
              loadShelterSites: () async => overCapSites,
              loadFacilities: () async => const [],
            ),
          ),
        );
        await tester.pump();
        await tester.pump();

        expect(find.text('目前位置 10 公里內避難所 205 處'), findsOneWidget);
        expect(find.byKey(const ValueKey('shelter-cap-hint')), findsOneWidget);
        expect(
          find.text(
            '顯示最近的 ${OfflineTilePreviewScreen.maxVisibleShelterSites} 個地點',
          ),
          findsOneWidget,
        );
        expect(
          find.descendant(
            of: find.byKey(const ValueKey('offline-map-drag-layer')),
            matching: find.byIcon(Icons.location_on_rounded),
          ),
          findsNWidgets(150),
        );
        expect(tester.takeException(), isNull);
      },
    );
  });
}
