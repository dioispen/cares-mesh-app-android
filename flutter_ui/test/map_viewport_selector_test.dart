import 'dart:math' as math;

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/geo_distance.dart';
import 'package:flutter_ui/services/map_viewport_selector.dart';
import 'package:flutter_ui/services/offline_public_facility_service.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';

GeoBounds _viewportBounds({
  required double centerLatitude,
  required double centerLongitude,
  required double zoom,
  required double viewportWidth,
  required double viewportHeight,
}) {
  final worldPixels = worldPixelsForZoom(zoom);
  final halfHeight = math.max(0.0, viewportHeight) / 2;
  final centerY = mercatorY(centerLatitude) * worldPixels;
  final north = inverseMercatorY((centerY - halfHeight) / worldPixels);
  final south = inverseMercatorY((centerY + halfHeight) / worldPixels);
  final lonSpan = math.max(0.0, viewportWidth) / worldPixels * 360.0;
  if (lonSpan >= 360.0) {
    return GeoBounds(south: south, north: north, west: -180.0, east: 180.0);
  }
  return GeoBounds(
    south: south,
    north: north,
    west: normalizeLongitude(centerLongitude - lonSpan / 2),
    east: normalizeLongitude(centerLongitude + lonSpan / 2),
  );
}

/// Returns a point at [distanceMeters] and [bearingDegrees] (0 = N, 90 = E)
/// from ([latitude], [longitude]) on the spherical Earth (R = 6371000 m).
(double, double) _offsetPoint(
  double latitude,
  double longitude, {
  required double distanceMeters,
  required double bearingDegrees,
}) {
  const earthRadiusMeters = 6371000.0;
  const degToRad = math.pi / 180.0;
  const radToDeg = 180.0 / math.pi;
  final angular = distanceMeters / earthRadiusMeters;
  final bearing = bearingDegrees * degToRad;
  final lat1 = latitude * degToRad;
  final lon1 = longitude * degToRad;

  final sinLat2 =
      math.sin(lat1) * math.cos(angular) +
      math.cos(lat1) * math.sin(angular) * math.cos(bearing);
  final lat2 = math.asin(sinLat2.clamp(-1.0, 1.0));
  final lon2 =
      lon1 +
      math.atan2(
        math.sin(bearing) * math.sin(angular) * math.cos(lat1),
        math.cos(angular) - math.sin(lat1) * math.sin(lat2),
      );
  return (lat2 * radToDeg, normalizeLongitude(lon2 * radToDeg));
}

ShelterSite _site(String name, double latitude, double longitude) => ShelterSite(
  members: [
    ShelterLocation(name: name, latitude: latitude, longitude: longitude),
  ],
);

NearbyShelterSite _nearbySite(
  String name,
  double latitude,
  double longitude,
  double distanceMeters,
) => NearbyShelterSite(
  site: _site(name, latitude, longitude),
  distanceMeters: distanceMeters,
);

void main() {
  group('GeoBounds', () {
    test('checks normal latitude and longitude containment', () {
      const bounds = GeoBounds(
        south: 25.0,
        north: 25.1,
        west: 121.5,
        east: 121.6,
      );

      expect(bounds.wrapsAntimeridian, isFalse);
      expect(bounds.contains(25.05, 121.55), isTrue);
      expect(bounds.contains(25.0, 121.5), isTrue);
      expect(bounds.contains(25.1, 121.6), isTrue);
      expect(bounds.contains(24.99, 121.55), isFalse);
      expect(bounds.contains(25.11, 121.55), isFalse);
      expect(bounds.contains(25.05, 121.49), isFalse);
      expect(bounds.contains(25.05, 121.61), isFalse);
    });

    test('handles antimeridian longitude wrap correctly', () {
      const bounds = GeoBounds(
        south: -10.0,
        north: 10.0,
        west: 179.5,
        east: -179.5,
      );

      expect(bounds.wrapsAntimeridian, isTrue);
      expect(bounds.contains(0.0, 179.8), isTrue);
      expect(bounds.contains(0.0, 180.0), isTrue);
      expect(bounds.contains(0.0, -180.0), isTrue);
      expect(bounds.contains(0.0, -179.8), isTrue);
      expect(bounds.contains(0.0, 179.5), isTrue);
      expect(bounds.contains(0.0, -179.5), isTrue);
      expect(bounds.contains(0.0, 179.4), isFalse);
      expect(bounds.contains(0.0, -179.4), isFalse);
      expect(bounds.contains(0.0, 0.0), isFalse);
      expect(bounds.contains(10.1, 180.0), isFalse);
    });
  });

  group('ViewportMarkerSelector.selectWithinRadius', () {
    test('filters by 10 km radius and orders nearest first', () {
      const refLat = 25.033;
      const refLon = 121.5654;
      final near = _offsetPoint(
        refLat,
        refLon,
        distanceMeters: 800,
        bearingDegrees: 30,
      );
      final mid = _offsetPoint(
        refLat,
        refLon,
        distanceMeters: 4500,
        bearingDegrees: 140,
      );
      final edgeInside = _offsetPoint(
        refLat,
        refLon,
        distanceMeters: 9900,
        bearingDegrees: 260,
      );
      final outside = _offsetPoint(
        refLat,
        refLon,
        distanceMeters: 10100,
        bearingDegrees: 45,
      );

      final sites = [
        _site('界外', outside.$1, outside.$2),
        _site('邊緣內', edgeInside.$1, edgeInside.$2),
        _site('最近', near.$1, near.$2),
        _site('中距離', mid.$1, mid.$2),
      ];

      final result = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        sites,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalSitesWithinRadius, 3);
      expect(result.totalMembersWithinRadius, 3);
      expect(result.isTruncated, isFalse);
      expect(result.items.map((item) => item.site.members.first.name), [
        '最近',
        '中距離',
        '邊緣內',
      ]);
      expect(
        result.items.first.distanceMeters,
        closeTo(distanceMetersBetween(refLat, refLon, near.$1, near.$2), 0.01),
      );
    });

    test('caps results at 150 sites while preserving totalSitesWithinRadius, totalMembersWithinRadius, and nearest order', () {
      const refLat = 25.033;
      const refLon = 121.5654;
      final sites = [
        for (var i = 0; i < 200; i++)
          _site(
            'S$i',
            // Spread from 0 m to ~8.9 km north (all within 10 km).
            refLat + (i / 200) * 0.08,
            refLon,
          ),
        // Add an item > 10 km away to ensure it is excluded from counts.
        _site('FAR', 25.2, refLon),
      ];

      final result = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        sites,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalSitesWithinRadius, 200);
      expect(result.totalMembersWithinRadius, 200);
      expect(result.items, hasLength(ViewportMarkerSelector.maxShelterSites));
      expect(result.isTruncated, isTrue);
      expect(result.items.first.site.members.first.name, 'S0');
      expect(result.items.last.site.members.first.name, 'S149');
      for (var i = 1; i < result.items.length; i++) {
        expect(
          result.items[i].distanceMeters,
          greaterThanOrEqualTo(result.items[i - 1].distanceMeters),
        );
      }
    });

    test('150 cap counts sites rather than rows while summing all members within 10 km', () {
      const refLat = 25.033;
      const refLon = 121.5654;

      // 200 rows stacked at one point -> 1 site; plus 149 single sites -> 150 sites total.
      final stackedRows = [
        for (var i = 0; i < 200; i++)
          ShelterLocation(
            name: '同點-$i',
            latitude: refLat,
            longitude: refLon,
          ),
      ];
      final singleRows = [
        for (var i = 1; i <= 149; i++)
          ShelterLocation(
            name: '單點-$i',
            latitude: refLat + i * 0.0005,
            longitude: refLon,
          ),
      ];
      final sitesAtCap = groupSheltersIntoSites([...stackedRows, ...singleRows]);
      expect(sitesAtCap, hasLength(150));

      final atCapResult = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        sitesAtCap,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );
      expect(atCapResult.items, hasLength(150));
      expect(atCapResult.totalSitesWithinRadius, 150);
      expect(atCapResult.totalMembersWithinRadius, 349);
      expect(atCapResult.isTruncated, isFalse);
      expect(atCapResult.items.first.site.members, hasLength(200));

      // Adding one more multi-member site within 10 km (151 sites, 354 members)
      // triggers truncation at 150 sites while totalMembersWithinRadius includes all 354.
      final extraSite = ShelterSite(
        members: [
          for (var i = 0; i < 5; i++)
            ShelterLocation(
              name: '第151點-$i',
              latitude: refLat + 0.08,
              longitude: refLon,
            ),
        ],
      );
      final overCapResult =
          ViewportMarkerSelector.selectShelterSitesWithinRadius(
            [...sitesAtCap, extraSite],
            referenceLatitude: refLat,
            referenceLongitude: refLon,
          );
      expect(overCapResult.items, hasLength(150));
      expect(overCapResult.totalSitesWithinRadius, 151);
      expect(overCapResult.totalMembersWithinRadius, 354);
      expect(overCapResult.isTruncated, isTrue);
    });

    test('handles empty input, maxCount 0, and negative radius cleanly', () {
      final empty = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        const [],
        referenceLatitude: 25.033,
        referenceLongitude: 121.5654,
      );
      expect(empty.items, isEmpty);
      expect(empty.totalSitesWithinRadius, 0);
      expect(empty.totalMembersWithinRadius, 0);
      expect(empty.isTruncated, isFalse);

      final single = [_site('A', 25.033, 121.5654)];
      final zeroCap = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        single,
        referenceLatitude: 25.033,
        referenceLongitude: 121.5654,
        maxCount: 0,
      );
      expect(zeroCap.items, isEmpty);
      expect(zeroCap.totalSitesWithinRadius, 1);
      expect(zeroCap.totalMembersWithinRadius, 1);
      expect(zeroCap.isTruncated, isTrue);

      final negativeRadius =
          ViewportMarkerSelector.selectShelterSitesWithinRadius(
            single,
            referenceLatitude: 25.033,
            referenceLongitude: 121.5654,
            radiusMeters: -1,
          );
      expect(negativeRadius.items, isEmpty);
      expect(negativeRadius.totalSitesWithinRadius, 0);
      expect(negativeRadius.totalMembersWithinRadius, 0);
    });

    test('bounding-box prefilter does not drop items near 10 km edge at Taiwan latitudes', () {
      for (final (refLat, refLon) in const [
        (25.033, 121.5654), // Taipei
        (22.6273, 120.3014), // Kaohsiung
        (24.432, 118.317), // Kinmen
      ]) {
        final candidates = <ShelterSite>[];
        for (var bearing = 0; bearing < 360; bearing += 15) {
          final inside = _offsetPoint(
            refLat,
            refLon,
            distanceMeters: 9995,
            bearingDegrees: bearing.toDouble(),
          );
          final outside = _offsetPoint(
            refLat,
            refLon,
            distanceMeters: 10005,
            bearingDegrees: bearing.toDouble(),
          );
          candidates.add(_site('in-$bearing', inside.$1, inside.$2));
          candidates.add(_site('out-$bearing', outside.$1, outside.$2));
        }

        final result = ViewportMarkerSelector.selectShelterSitesWithinRadius(
          candidates,
          referenceLatitude: refLat,
          referenceLongitude: refLon,
        );

        expect(result.totalSitesWithinRadius, 24);
        expect(result.totalMembersWithinRadius, 24);
        expect(
          result.items.every(
            (item) => item.site.members.first.name.startsWith('in-'),
          ),
          isTrue,
        );
      }
    });

    test('handles antimeridian wrap without dropping items across +/-180', () {
      const refLat = 0.0;
      const refLon = 179.98;
      final sites = [
        _site('遠方', 0.0, 0.0),
        _site('跨日界線東側', 0.0, -179.98),
        _site('西側最近', 0.0, 179.99),
      ];

      final result = ViewportMarkerSelector.selectShelterSitesWithinRadius(
        sites,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalSitesWithinRadius, 2);
      expect(result.items.map((item) => item.site.members.first.name), [
        '西側最近',
        '跨日界線東側',
      ]);
    });

    test('enforces per-type independence so dense bus stops do not crowd out fire stations', () {
      const refLat = 25.033;
      const refLon = 121.5654;
      final facilities = [
        for (var i = 0; i < 160; i++)
          PublicFacilityLocation(
            id: 'bus-$i',
            type: PublicFacilityType.busStop,
            name: '公車站 $i',
            latitude: refLat + i * 0.00002,
            longitude: refLon,
          ),
        for (var i = 0; i < 160; i++)
          PublicFacilityLocation(
            id: 'fire-$i',
            type: PublicFacilityType.fireStation,
            name: '消防局 $i',
            latitude: refLat + 0.01 + i * 0.00002,
            longitude: refLon,
          ),
      ];

      final busResult = ViewportMarkerSelector.selectFacilitiesWithinRadius(
        facilities,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
        where: (facility) => facility.type == PublicFacilityType.busStop,
      );
      final fireResult = ViewportMarkerSelector.selectFacilitiesWithinRadius(
        facilities,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
        where: (facility) => facility.type == PublicFacilityType.fireStation,
      );

      expect(busResult.totalWithinRadius, 160);
      expect(
        busResult.items,
        hasLength(ViewportMarkerSelector.maxFacilitiesPerType),
      );
      expect(busResult.items.first.location.id, 'bus-0');
      expect(busResult.items.last.location.id, 'bus-149');

      expect(fireResult.totalWithinRadius, 160);
      expect(
        fireResult.items,
        hasLength(ViewportMarkerSelector.maxFacilitiesPerType),
      );
      expect(fireResult.items.first.location.id, 'fire-0');
      expect(fireResult.items.last.location.id, 'fire-149');
    });
  });

  group('ViewportMarkerSelector fallback', () {
    test('hasShelterSiteWithinRadius checks 10 km threshold accurately', () {
      final farOnly = [_site('15km外', 25.15, 121.5)];
      expect(
        ViewportMarkerSelector.hasShelterSiteWithinRadius(
          farOnly,
          latitude: 25.0,
          longitude: 121.5,
        ),
        isFalse,
      );

      final withClose = [...farOnly, _site('5km內', 25.04, 121.5)];
      expect(
        ViewportMarkerSelector.hasShelterSiteWithinRadius(
          withClose,
          latitude: 25.0,
          longitude: 121.5,
        ),
        isTrue,
      );
    });

    test('selectNearestShelterSites picks nearest 3 sites ordered by distance', () {
      final sites = [
        _site('第4近', 25.4, 121.5),
        _site('第2近', 25.2, 121.5),
        _site('第5近', 25.5, 121.5),
        _site('最近', 25.15, 121.5),
        _site('第3近', 25.3, 121.5),
      ];

      final nearest = ViewportMarkerSelector.selectNearestShelterSites(
        sites,
        latitude: 25.0,
        longitude: 121.5,
      );

      expect(nearest.map((item) => item.site.members.first.name), [
        '最近',
        '第2近',
        '第3近',
      ]);
      expect(
        nearest.first.distanceMeters,
        closeTo(distanceMetersBetween(25.0, 121.5, 25.15, 121.5), 0.01),
      );
    });

    test('selectNearestShelterSites counts stacked rows as one site', () {
      final sites = groupSheltersIntoSites([
        for (var i = 0; i < 10; i++)
          ShelterLocation(name: '最近棟-$i', latitude: 25.15, longitude: 121.5),
        for (var i = 0; i < 4; i++)
          ShelterLocation(name: '第二棟-$i', latitude: 25.2, longitude: 121.5),
        const ShelterLocation(name: '第三點', latitude: 25.3, longitude: 121.5),
        const ShelterLocation(name: '第四點', latitude: 25.4, longitude: 121.5),
      ]);

      final nearest = ViewportMarkerSelector.selectNearestShelterSites(
        sites,
        latitude: 25.0,
        longitude: 121.5,
      );

      expect(nearest, hasLength(3));
      expect(nearest.map((item) => item.site.members.first.name), [
        '最近棟-0',
        '第二棟-0',
        '第三點',
      ]);
      expect(nearest[0].site.members, hasLength(10));
      expect(nearest[1].site.members, hasLength(4));
      expect(nearest[2].site.members, hasLength(1));
    });

    test('selectNearestShelterSites handles fewer than 3 or empty lists', () {
      expect(
        ViewportMarkerSelector.selectNearestShelterSites(
          const [],
          latitude: 25.0,
          longitude: 121.5,
        ),
        isEmpty,
      );

      final two = ViewportMarkerSelector.selectNearestShelterSites(
        [_site('B', 25.3, 121.5), _site('A', 25.2, 121.5)],
        latitude: 25.0,
        longitude: 121.5,
      );
      expect(two.map((item) => item.site.members.first.name), ['A', 'B']);
    });

    test('fitCameraToShelterSites fits nearest 3 inside viewport within zoom range', () {
      final sites = [
        _nearbySite('S1', 22.15, 120.5, 15000),
        _nearbySite('S2', 22.22, 120.56, 18000),
        _nearbySite('S3', 22.12, 120.46, 19000),
      ];

      final target = ViewportMarkerSelector.fitCameraToShelterSites(
        sites,
        viewportWidth: 400,
        viewportHeight: 600,
        minZoom: 10,
        maxZoom: 15,
      );

      expect(target.zoom, greaterThanOrEqualTo(10));
      expect(target.zoom, lessThanOrEqualTo(15));

      final bounds = _viewportBounds(
        centerLatitude: target.latitude,
        centerLongitude: target.longitude,
        zoom: target.zoom,
        viewportWidth: 400,
        viewportHeight: 600,
      );
      for (final entry in sites) {
        expect(
          bounds.contains(entry.site.latitude, entry.site.longitude),
          isTrue,
        );
      }
    });

    test(
      'fitCameraToShelterSites centers on nearest site at minZoom when spread exceeds zoom 10',
      () {
        final sites = [
          _nearbySite('最近', 22.2, 120.5, 15000),
          _nearbySite('極遠北', 25.1, 121.5, 330000),
          _nearbySite('極遠東', 23.9, 121.6, 220000),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelterSites(
          sites,
          viewportWidth: 400,
          viewportHeight: 600,
          minZoom: 10,
          maxZoom: 15,
        );

        expect(target.zoom, 10.0);
        expect(target.latitude, 22.2);
        expect(target.longitude, 120.5);
      },
    );

    test('fitCameraToShelterSites wraps correctly across the antimeridian', () {
      final sites = [
        _nearbySite('西', 0.0, 179.98, 15000),
        _nearbySite('東', 0.0, -179.98, 16000),
      ];

      final target = ViewportMarkerSelector.fitCameraToShelterSites(
        sites,
        viewportWidth: 400,
        viewportHeight: 600,
        minZoom: 10,
        maxZoom: 15,
      );

      expect(target.zoom, greaterThan(10));
      final bounds = _viewportBounds(
        centerLatitude: target.latitude,
        centerLongitude: target.longitude,
        zoom: target.zoom,
        viewportWidth: 400,
        viewportHeight: 600,
      );
      expect(bounds.contains(0.0, 179.98), isTrue);
      expect(bounds.contains(0.0, -179.98), isTrue);
    });

    test(
      'fitCameraToShelterSites with extraPoints fits pin together with nearest 3 sites',
      () {
        const pin = (22.0, 120.5);
        final sites = [
          _nearbySite('S1', 22.15, 120.5, 16700),
          _nearbySite('S2', 22.18, 120.54, 20400),
          _nearbySite('S3', 22.13, 120.46, 15000),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelterSites(
          sites,
          viewportWidth: 400,
          viewportHeight: 600,
          minZoom: 10,
          maxZoom: 16,
          extraPoints: const [pin],
        );

        expect(target.zoom, greaterThanOrEqualTo(10));
        expect(target.zoom, lessThanOrEqualTo(16));

        final bounds = _viewportBounds(
          centerLatitude: target.latitude,
          centerLongitude: target.longitude,
          zoom: target.zoom,
          viewportWidth: 400,
          viewportHeight: 600,
        );
        expect(bounds.contains(pin.$1, pin.$2), isTrue);
        for (final entry in sites) {
          expect(
            bounds.contains(entry.site.latitude, entry.site.longitude),
            isTrue,
          );
        }
      },
    );

    test(
      'fitCameraToShelterSites with extraPoints falls back to pin plus nearest 1 when all 3 do not fit',
      () {
        const pin = (22.0, 120.5);
        final sites = [
          _nearbySite('最近', 22.15, 120.5, 16700),
          _nearbySite('極遠北', 25.1, 121.5, 350000),
          _nearbySite('極遠東北', 24.8, 121.7, 330000),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelterSites(
          sites,
          viewportWidth: 400,
          viewportHeight: 600,
          minZoom: 10,
          maxZoom: 16,
          extraPoints: const [pin],
        );

        expect(target.zoom, greaterThanOrEqualTo(10));
        final bounds = _viewportBounds(
          centerLatitude: target.latitude,
          centerLongitude: target.longitude,
          zoom: target.zoom,
          viewportWidth: 400,
          viewportHeight: 600,
        );
        expect(bounds.contains(pin.$1, pin.$2), isTrue);
        expect(bounds.contains(22.15, 120.5), isTrue);
        expect(bounds.contains(25.1, 121.5), isFalse);
      },
    );

    test(
      'fitCameraToShelterSites with extraPoints centers on pin at minZoom when even nearest 1 cannot fit',
      () {
        const pin = (22.0, 120.5);
        final sites = [
          _nearbySite('極遠1', 25.1, 121.5, 350000),
          _nearbySite('極遠2', 25.2, 121.6, 365000),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelterSites(
          sites,
          viewportWidth: 400,
          viewportHeight: 600,
          minZoom: 10,
          maxZoom: 16,
          extraPoints: const [pin],
        );

        expect(target.zoom, 10.0);
        expect(target.latitude, pin.$1);
        expect(target.longitude, pin.$2);
      },
    );
  });

  group('ViewportMarkerSelector.fitCameraToBounds', () {
    test('fits an administrative district bounds inside the viewport', () {
      // Da'an District bounds (~4.2 km x 4.5 km).
      const daanBounds = GeoBounds(
        south: 25.00776,
        north: 25.04546,
        west: 121.52169,
        east: 121.56595,
      );

      final target = ViewportMarkerSelector.fitCameraToBounds(
        daanBounds,
        fallbackLatitude: 25.02676,
        fallbackLongitude: 121.53895,
        viewportWidth: 400,
        viewportHeight: 600,
        minZoom: 10,
        maxZoom: 16,
      );

      expect(target.zoom, greaterThan(10));
      expect(target.zoom, lessThan(16));

      final viewport = _viewportBounds(
        centerLatitude: target.latitude,
        centerLongitude: target.longitude,
        zoom: target.zoom,
        viewportWidth: 400,
        viewportHeight: 600,
      );
      expect(viewport.contains(daanBounds.south, daanBounds.west), isTrue);
      expect(viewport.contains(daanBounds.north, daanBounds.east), isTrue);
    });

    test('clamps tiny village bounds to maxZoom', () {
      const tinyBounds = GeoBounds(
        south: 25.0280,
        north: 25.0286,
        west: 121.5280,
        east: 121.5286,
      );

      final target = ViewportMarkerSelector.fitCameraToBounds(
        tinyBounds,
        fallbackLatitude: 25.0283,
        fallbackLongitude: 121.5283,
        viewportWidth: 400,
        viewportHeight: 600,
        minZoom: 10,
        maxZoom: 16,
      );

      expect(target.zoom, 16.0);
      expect(target.latitude, closeTo(25.0283, 0.0002));
      expect(target.longitude, closeTo(121.5283, 0.0002));
    });

    test(
      'centers on representative point at zoom 10 when bounds exceed zoom 10',
      () {
        // E.g. Qijin District whose bounds span Taiping Island to Kaohsiung.
        const hugeBounds = GeoBounds(
          south: 10.37135,
          north: 22.61958,
          west: 114.35928,
          east: 120.32034,
        );

        final target = ViewportMarkerSelector.fitCameraToBounds(
          hugeBounds,
          fallbackLatitude: 22.58239,
          fallbackLongitude: 120.28886,
          viewportWidth: 400,
          viewportHeight: 600,
          minZoom: 10,
          maxZoom: 16,
        );

        expect(target.zoom, 10.0);
        expect(target.latitude, 22.58239);
        expect(target.longitude, 120.28886);
      },
    );

    test('falls back to representative point at minZoom when viewport is empty', () {
      const bounds = GeoBounds(
        south: 25.0,
        north: 25.05,
        west: 121.5,
        east: 121.55,
      );

      final target = ViewportMarkerSelector.fitCameraToBounds(
        bounds,
        fallbackLatitude: 25.02,
        fallbackLongitude: 121.52,
        viewportWidth: 0,
        viewportHeight: 0,
        minZoom: 10,
        maxZoom: 16,
      );

      expect(target.zoom, 10.0);
      expect(target.latitude, 25.02);
      expect(target.longitude, 121.52);
    });

    test('handles antimeridian-wrapping bounds cleanly', () {
      const wrappedBounds = GeoBounds(
        south: -0.02,
        north: 0.02,
        west: 179.98,
        east: -179.98,
      );

      final target = ViewportMarkerSelector.fitCameraToBounds(
        wrappedBounds,
        fallbackLatitude: 0.0,
        fallbackLongitude: 180.0,
        viewportWidth: 400,
        viewportHeight: 600,
        minZoom: 10,
        maxZoom: 16,
      );

      expect(target.zoom, greaterThan(10));
      final viewport = _viewportBounds(
        centerLatitude: target.latitude,
        centerLongitude: target.longitude,
        zoom: target.zoom,
        viewportWidth: 400,
        viewportHeight: 600,
      );
      expect(viewport.contains(0.0, 179.98), isTrue);
      expect(viewport.contains(0.0, -179.98), isTrue);
    });
  });
}
