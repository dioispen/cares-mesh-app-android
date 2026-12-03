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

      final shelters = [
        ShelterLocation(name: '界外', latitude: outside.$1, longitude: outside.$2),
        ShelterLocation(
          name: '邊緣內',
          latitude: edgeInside.$1,
          longitude: edgeInside.$2,
        ),
        ShelterLocation(name: '最近', latitude: near.$1, longitude: near.$2),
        ShelterLocation(name: '中距離', latitude: mid.$1, longitude: mid.$2),
      ];

      final result = ViewportMarkerSelector.selectSheltersWithinRadius(
        shelters,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalWithinRadius, 3);
      expect(result.isTruncated, isFalse);
      expect(result.items.map((item) => item.location.name), [
        '最近',
        '中距離',
        '邊緣內',
      ]);
      expect(
        result.items.first.distanceMeters,
        closeTo(distanceMetersBetween(refLat, refLon, near.$1, near.$2), 0.01),
      );
    });

    test('caps results at 150 while preserving totalWithinRadius and nearest order', () {
      const refLat = 25.033;
      const refLon = 121.5654;
      final shelters = [
        for (var i = 0; i < 200; i++)
          ShelterLocation(
            name: 'S$i',
            // Spread from 0 m to ~8.9 km north (all within 10 km).
            latitude: refLat + (i / 200) * 0.08,
            longitude: refLon,
          ),
        // Add an item > 10 km away to ensure it is excluded from totalWithinRadius.
        const ShelterLocation(
          name: 'FAR',
          latitude: 25.2,
          longitude: refLon,
        ),
      ];

      final result = ViewportMarkerSelector.selectSheltersWithinRadius(
        shelters,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalWithinRadius, 200);
      expect(result.items, hasLength(ViewportMarkerSelector.maxShelters));
      expect(result.isTruncated, isTrue);
      expect(result.items.first.location.name, 'S0');
      expect(result.items.last.location.name, 'S149');
      for (var i = 1; i < result.items.length; i++) {
        expect(
          result.items[i].distanceMeters,
          greaterThanOrEqualTo(result.items[i - 1].distanceMeters),
        );
      }
    });

    test('handles empty input, maxCount 0, and negative radius cleanly', () {
      final empty = ViewportMarkerSelector.selectSheltersWithinRadius(
        const [],
        referenceLatitude: 25.033,
        referenceLongitude: 121.5654,
      );
      expect(empty.items, isEmpty);
      expect(empty.totalWithinRadius, 0);
      expect(empty.isTruncated, isFalse);

      const single = [
        ShelterLocation(name: 'A', latitude: 25.033, longitude: 121.5654),
      ];
      final zeroCap = ViewportMarkerSelector.selectSheltersWithinRadius(
        single,
        referenceLatitude: 25.033,
        referenceLongitude: 121.5654,
        maxCount: 0,
      );
      expect(zeroCap.items, isEmpty);
      expect(zeroCap.totalWithinRadius, 1);
      expect(zeroCap.isTruncated, isTrue);

      final negativeRadius = ViewportMarkerSelector.selectSheltersWithinRadius(
        single,
        referenceLatitude: 25.033,
        referenceLongitude: 121.5654,
        radiusMeters: -1,
      );
      expect(negativeRadius.items, isEmpty);
      expect(negativeRadius.totalWithinRadius, 0);
    });

    test('bounding-box prefilter does not drop items near 10 km edge at Taiwan latitudes', () {
      for (final (refLat, refLon) in const [
        (25.033, 121.5654), // Taipei
        (22.6273, 120.3014), // Kaohsiung
        (24.432, 118.317), // Kinmen
      ]) {
        final candidates = <ShelterLocation>[];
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
          candidates.add(
            ShelterLocation(
              name: 'in-$bearing',
              latitude: inside.$1,
              longitude: inside.$2,
            ),
          );
          candidates.add(
            ShelterLocation(
              name: 'out-$bearing',
              latitude: outside.$1,
              longitude: outside.$2,
            ),
          );
        }

        final result = ViewportMarkerSelector.selectSheltersWithinRadius(
          candidates,
          referenceLatitude: refLat,
          referenceLongitude: refLon,
        );

        expect(result.totalWithinRadius, 24);
        expect(
          result.items.every((item) => item.location.name.startsWith('in-')),
          isTrue,
        );
      }
    });

    test('handles antimeridian wrap without dropping items across +/-180', () {
      const refLat = 0.0;
      const refLon = 179.98;
      const shelters = [
        ShelterLocation(name: '遠方', latitude: 0.0, longitude: 0.0),
        ShelterLocation(name: '跨日界線東側', latitude: 0.0, longitude: -179.98),
        ShelterLocation(name: '西側最近', latitude: 0.0, longitude: 179.99),
      ];

      final result = ViewportMarkerSelector.selectSheltersWithinRadius(
        shelters,
        referenceLatitude: refLat,
        referenceLongitude: refLon,
      );

      expect(result.totalWithinRadius, 2);
      expect(result.items.map((item) => item.location.name), [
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
    test('hasShelterWithinRadius checks 10 km threshold accurately', () {
      const farOnly = [
        ShelterLocation(name: '15km外', latitude: 25.15, longitude: 121.5),
      ];
      expect(
        ViewportMarkerSelector.hasShelterWithinRadius(
          farOnly,
          latitude: 25.0,
          longitude: 121.5,
        ),
        isFalse,
      );

      const withClose = [
        ...farOnly,
        ShelterLocation(name: '5km內', latitude: 25.04, longitude: 121.5),
      ];
      expect(
        ViewportMarkerSelector.hasShelterWithinRadius(
          withClose,
          latitude: 25.0,
          longitude: 121.5,
        ),
        isTrue,
      );
    });

    test('selectNearestShelters picks nearest 3 ordered by distance', () {
      const shelters = [
        ShelterLocation(name: '第4近', latitude: 25.4, longitude: 121.5),
        ShelterLocation(name: '第2近', latitude: 25.2, longitude: 121.5),
        ShelterLocation(name: '第5近', latitude: 25.5, longitude: 121.5),
        ShelterLocation(name: '最近', latitude: 25.15, longitude: 121.5),
        ShelterLocation(name: '第3近', latitude: 25.3, longitude: 121.5),
      ];

      final nearest = ViewportMarkerSelector.selectNearestShelters(
        shelters,
        latitude: 25.0,
        longitude: 121.5,
      );

      expect(nearest.map((item) => item.location.name), ['最近', '第2近', '第3近']);
      expect(
        nearest.first.distanceMeters,
        closeTo(distanceMetersBetween(25.0, 121.5, 25.15, 121.5), 0.01),
      );
    });

    test('selectNearestShelters handles fewer than 3 or empty lists', () {
      expect(
        ViewportMarkerSelector.selectNearestShelters(
          const [],
          latitude: 25.0,
          longitude: 121.5,
        ),
        isEmpty,
      );

      final two = ViewportMarkerSelector.selectNearestShelters(
        const [
          ShelterLocation(name: 'B', latitude: 25.3, longitude: 121.5),
          ShelterLocation(name: 'A', latitude: 25.2, longitude: 121.5),
        ],
        latitude: 25.0,
        longitude: 121.5,
      );
      expect(two.map((item) => item.location.name), ['A', 'B']);
    });

    test('fitCameraToShelters fits nearest 3 inside viewport within zoom range', () {
      const shelters = [
        NearbyShelter(
          location: ShelterLocation(name: 'S1', latitude: 22.15, longitude: 120.5),
          distanceMeters: 15000,
        ),
        NearbyShelter(
          location: ShelterLocation(name: 'S2', latitude: 22.22, longitude: 120.56),
          distanceMeters: 18000,
        ),
        NearbyShelter(
          location: ShelterLocation(name: 'S3', latitude: 22.12, longitude: 120.46),
          distanceMeters: 19000,
        ),
      ];

      final target = ViewportMarkerSelector.fitCameraToShelters(
        shelters,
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
      for (final shelter in shelters) {
        expect(
          bounds.contains(shelter.location.latitude, shelter.location.longitude),
          isTrue,
        );
      }
    });

    test(
      'fitCameraToShelters centers on nearest shelter at minZoom when spread exceeds zoom 10',
      () {
        const shelters = [
          NearbyShelter(
            location: ShelterLocation(
              name: '最近',
              latitude: 22.2,
              longitude: 120.5,
            ),
            distanceMeters: 15000,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠北',
              latitude: 25.1,
              longitude: 121.5,
            ),
            distanceMeters: 330000,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠東',
              latitude: 23.9,
              longitude: 121.6,
            ),
            distanceMeters: 220000,
          ),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelters(
          shelters,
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

    test('fitCameraToShelters wraps correctly across the antimeridian', () {
      const shelters = [
        NearbyShelter(
          location: ShelterLocation(name: '西', latitude: 0.0, longitude: 179.98),
          distanceMeters: 15000,
        ),
        NearbyShelter(
          location: ShelterLocation(name: '東', latitude: 0.0, longitude: -179.98),
          distanceMeters: 16000,
        ),
      ];

      final target = ViewportMarkerSelector.fitCameraToShelters(
        shelters,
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
      'fitCameraToShelters with extraPoints fits pin together with nearest 3 shelters',
      () {
        const pin = (22.0, 120.5);
        const shelters = [
          NearbyShelter(
            location: ShelterLocation(
              name: 'S1',
              latitude: 22.15,
              longitude: 120.5,
            ),
            distanceMeters: 16700,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: 'S2',
              latitude: 22.18,
              longitude: 120.54,
            ),
            distanceMeters: 20400,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: 'S3',
              latitude: 22.13,
              longitude: 120.46,
            ),
            distanceMeters: 15000,
          ),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelters(
          shelters,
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
        for (final shelter in shelters) {
          expect(
            bounds.contains(
              shelter.location.latitude,
              shelter.location.longitude,
            ),
            isTrue,
          );
        }
      },
    );

    test(
      'fitCameraToShelters with extraPoints falls back to pin plus nearest 1 when all 3 do not fit',
      () {
        const pin = (22.0, 120.5);
        const shelters = [
          NearbyShelter(
            location: ShelterLocation(
              name: '最近',
              latitude: 22.15,
              longitude: 120.5,
            ),
            distanceMeters: 16700,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠北',
              latitude: 25.1,
              longitude: 121.5,
            ),
            distanceMeters: 350000,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠東北',
              latitude: 24.8,
              longitude: 121.7,
            ),
            distanceMeters: 330000,
          ),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelters(
          shelters,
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
      'fitCameraToShelters with extraPoints centers on pin at minZoom when even nearest 1 cannot fit',
      () {
        const pin = (22.0, 120.5);
        const shelters = [
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠1',
              latitude: 25.1,
              longitude: 121.5,
            ),
            distanceMeters: 350000,
          ),
          NearbyShelter(
            location: ShelterLocation(
              name: '極遠2',
              latitude: 25.2,
              longitude: 121.6,
            ),
            distanceMeters: 365000,
          ),
        ];

        final target = ViewportMarkerSelector.fitCameraToShelters(
          shelters,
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
