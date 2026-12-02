import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/geo_distance.dart';
import 'package:flutter_ui/services/map_viewport_selector.dart';
import 'package:flutter_ui/services/offline_public_facility_service.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';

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

    test('fromViewport computes bounds around center and wraps at +/-180', () {
      final taipei = GeoBounds.fromViewport(
        centerLatitude: 25.033,
        centerLongitude: 121.5654,
        zoom: 15,
        viewportWidth: 400,
        viewportHeight: 800,
      );

      expect(taipei.wrapsAntimeridian, isFalse);
      expect(taipei.contains(25.033, 121.5654), isTrue);
      expect(taipei.south, lessThan(25.033));
      expect(taipei.north, greaterThan(25.033));
      expect(taipei.west, lessThan(121.5654));
      expect(taipei.east, greaterThan(121.5654));
      expect(taipei.contains(24.0, 121.5654), isFalse);

      final wrapped = GeoBounds.fromViewport(
        centerLatitude: 0.0,
        centerLongitude: 179.95,
        zoom: 10,
        viewportWidth: 400,
        viewportHeight: 400,
      );

      expect(wrapped.wrapsAntimeridian, isTrue);
      expect(wrapped.contains(0.0, 179.95), isTrue);
      expect(wrapped.contains(0.0, -179.95), isTrue);
      expect(wrapped.contains(0.0, 0.0), isFalse);
    });

    test('fromViewport clamps to full longitude range when wider than world', () {
      final fullWorld = GeoBounds.fromViewport(
        centerLatitude: 0.0,
        centerLongitude: 121.5,
        zoom: 1,
        viewportWidth: 2000,
        viewportHeight: 500,
      );

      expect(fullWorld.west, -180.0);
      expect(fullWorld.east, 180.0);
      expect(fullWorld.contains(0.0, -179.9), isTrue);
      expect(fullWorld.contains(0.0, 0.0), isTrue);
      expect(fullWorld.contains(0.0, 179.9), isTrue);
    });
  });

  group('ViewportMarkerSelector.selectSheltersInViewport', () {
    test('filters by bounds and orders by distance to reference point', () {
      const bounds = GeoBounds(
        south: 25.0,
        north: 25.1,
        west: 121.5,
        east: 121.6,
      );
      const shelters = [
        ShelterLocation(name: '界外', latitude: 25.2, longitude: 121.55),
        ShelterLocation(name: '較遠', latitude: 25.09, longitude: 121.59),
        ShelterLocation(name: '最近參考點', latitude: 25.01, longitude: 121.51),
        ShelterLocation(name: '次近', latitude: 25.04, longitude: 121.54),
      ];

      // Reference point is near the south-west corner (e.g. GPS away from center).
      final result = ViewportMarkerSelector.selectSheltersInViewport(
        shelters,
        bounds: bounds,
        referenceLatitude: 25.0,
        referenceLongitude: 121.5,
        maxCount: 10,
      );

      expect(result.totalInBounds, 3);
      expect(result.isTruncated, isFalse);
      expect(result.items.map((item) => item.location.name), [
        '最近參考點',
        '次近',
        '較遠',
      ]);
      expect(
        result.items.first.distanceMeters,
        closeTo(distanceMetersBetween(25.0, 121.5, 25.01, 121.51), 0.01),
      );
    });

    test('caps results and marks truncated while keeping nearest to reference', () {
      const bounds = GeoBounds(
        south: 25.0,
        north: 25.1,
        west: 121.5,
        east: 121.6,
      );
      final shelters = [
        for (var i = 0; i < 200; i++)
          ShelterLocation(
            name: 'S$i',
            latitude: 25.0 + (i / 200) * 0.09,
            longitude: 121.55,
          ),
      ];

      final result = ViewportMarkerSelector.selectSheltersInViewport(
        shelters,
        bounds: bounds,
        referenceLatitude: 25.0,
        referenceLongitude: 121.55,
      );

      expect(result.totalInBounds, 200);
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

    test('handles antimeridian wrap for both filtering and distance priority', () {
      const bounds = GeoBounds(
        south: -1.0,
        north: 1.0,
        west: 179.5,
        east: -179.5,
      );
      const shelters = [
        ShelterLocation(name: '遠方', latitude: 0.0, longitude: 0.0),
        ShelterLocation(name: '東側近', latitude: 0.0, longitude: -179.9),
        ShelterLocation(name: '西側較遠', latitude: 0.0, longitude: 179.6),
        ShelterLocation(name: '西側最近', latitude: 0.0, longitude: 179.95),
      ];

      final result = ViewportMarkerSelector.selectSheltersInViewport(
        shelters,
        bounds: bounds,
        referenceLatitude: 0.0,
        referenceLongitude: 179.99,
        maxCount: 2,
      );

      expect(result.totalInBounds, 3);
      expect(result.isTruncated, isTrue);
      expect(result.items.map((item) => item.location.name), ['西側最近', '東側近']);
    });

    test('respects where predicate before applying cap', () {
      const bounds = GeoBounds(
        south: 25.0,
        north: 25.1,
        west: 121.5,
        east: 121.6,
      );
      final facilities = [
        for (var i = 0; i < 20; i++)
          PublicFacilityLocation(
            id: 'bus-$i',
            type: PublicFacilityType.busStop,
            name: '公車站 $i',
            latitude: 25.001 + i * 0.0001,
            longitude: 121.55,
          ),
        const PublicFacilityLocation(
          id: 'fire-1',
          type: PublicFacilityType.fireStation,
          name: '信義分隊',
          latitude: 25.05,
          longitude: 121.55,
        ),
      ];

      final result = ViewportMarkerSelector.selectFacilitiesInViewport(
        facilities,
        bounds: bounds,
        referenceLatitude: 25.0,
        referenceLongitude: 121.55,
        maxCount: 5,
        where: (facility) => facility.type == PublicFacilityType.fireStation,
      );

      expect(result.totalInBounds, 1);
      expect(result.isTruncated, isFalse);
      expect(result.items.map((f) => f.location.id), ['fire-1']);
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

      final bounds = GeoBounds.fromViewport(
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
      final bounds = GeoBounds.fromViewport(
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

        final bounds = GeoBounds.fromViewport(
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
        final bounds = GeoBounds.fromViewport(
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

      final viewport = GeoBounds.fromViewport(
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
      final viewport = GeoBounds.fromViewport(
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
