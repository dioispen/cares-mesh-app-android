import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/geo_distance.dart';
import 'package:flutter_ui/services/offline_shelter_service.dart';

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
  return (lat2 * radToDeg, lon2 * radToDeg);
}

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

    test('decodeShelterSitesJson decodes and groups in one pure step', () {
      final rawJson = jsonEncode([
        [25.033000, 121.565400, '同棟 A 棟'],
        [25.033000, 121.565400, '同棟 B 棟'],
        [25.034000, 121.565400, '隔壁街區'],
      ]);

      final sites = decodeShelterSitesJson(rawJson);

      expect(sites, hasLength(2));
      expect(sites[0].latitude, 25.033);
      expect(sites[0].longitude, 121.5654);
      expect(sites[0].members.map((m) => m.name), ['同棟 A 棟', '同棟 B 棟']);
      expect(sites[1].members.map((m) => m.name), ['隔壁街區']);

      expect(
        () => decodeShelterSitesJson('[["bad",121,"避難所"]]'),
        throwsFormatException,
      );
    });
  });

  group('ShelterSite and groupSheltersIntoSites', () {
    test('ShelterSite enforces non-empty unmodifiable members and first-member anchor', () {
      expect(() => ShelterSite(members: const []), throwsArgumentError);

      final input = [
        const ShelterLocation(name: '首筆', latitude: 25.033, longitude: 121.5654),
        const ShelterLocation(name: '次筆', latitude: 25.03305, longitude: 121.56545),
      ];
      final site = ShelterSite(members: input);
      expect(site.latitude, 25.033);
      expect(site.longitude, 121.5654);
      expect(site.members, hasLength(2));
      expect(() => site.members.add(input.first), throwsUnsupportedError);
    });

    test('merges identical coordinates and preserves input order', () {
      const shelters = [
        ShelterLocation(name: 'B1', latitude: 25.033, longitude: 121.5654),
        ShelterLocation(name: 'B2', latitude: 25.033, longitude: 121.5654),
        ShelterLocation(name: 'B3', latitude: 25.033, longitude: 121.5654),
      ];

      final sites = groupSheltersIntoSites(shelters);

      expect(sites, hasLength(1));
      expect(sites.first.latitude, 25.033);
      expect(sites.first.longitude, 121.5654);
      expect(sites.first.members.map((m) => m.name), ['B1', 'B2', 'B3']);
    });

    test('merges shelters 14 m apart and separates shelters 16 m apart', () {
      const lat = 25.033;
      const lon = 121.5654;
      final at14m = _offsetPoint(lat, lon, distanceMeters: 14, bearingDegrees: 90);
      final at16m = _offsetPoint(lat, lon, distanceMeters: 16, bearingDegrees: 270);

      expect(distanceMetersBetween(lat, lon, at14m.$1, at14m.$2), closeTo(14, 0.1));
      expect(distanceMetersBetween(lat, lon, at16m.$1, at16m.$2), closeTo(16, 0.1));

      final sites = groupSheltersIntoSites([
        const ShelterLocation(name: '基準', latitude: lat, longitude: lon),
        ShelterLocation(name: '14公尺', latitude: at14m.$1, longitude: at14m.$2),
        ShelterLocation(name: '16公尺', latitude: at16m.$1, longitude: at16m.$2),
      ]);

      expect(sites, hasLength(2));
      expect(sites[0].members.map((m) => m.name), ['基準', '14公尺']);
      expect(sites[1].members.map((m) => m.name), ['16公尺']);
    });

    test('uses anchor rule rather than transitive chaining (A-B 10 m, B-C 10 m, A-C 20 m)', () {
      const lat = 25.033;
      const lon = 121.5654;
      final pointB = _offsetPoint(lat, lon, distanceMeters: 10, bearingDegrees: 90);
      final pointC = _offsetPoint(lat, lon, distanceMeters: 20, bearingDegrees: 90);

      expect(
        distanceMetersBetween(pointB.$1, pointB.$2, pointC.$1, pointC.$2),
        closeTo(10, 0.1),
      );
      expect(distanceMetersBetween(lat, lon, pointC.$1, pointC.$2), closeTo(20, 0.1));

      final sites = groupSheltersIntoSites([
        const ShelterLocation(name: 'A', latitude: lat, longitude: lon),
        ShelterLocation(name: 'B', latitude: pointB.$1, longitude: pointB.$2),
        ShelterLocation(name: 'C', latitude: pointC.$1, longitude: pointC.$2),
      ]);

      expect(sites, hasLength(2));
      expect(sites[0].members.map((m) => m.name), ['A', 'B']);
      expect(sites[0].latitude, lat);
      expect(sites[0].longitude, lon);
      expect(sites[1].members.map((m) => m.name), ['C']);
      expect(sites[1].latitude, pointC.$1);
      expect(sites[1].longitude, pointC.$2);
    });

    test('is deterministic in input order and joins earliest-created site when multiple anchors match', () {
      // A and B are 20 m apart (separate sites, potentially in different cells);
      // C sits right between them (10 m from both A and B).
      const lat = 25.033;
      const lon = 121.5654;
      final pointB = _offsetPoint(lat, lon, distanceMeters: 20, bearingDegrees: 90);
      final pointC = _offsetPoint(lat, lon, distanceMeters: 10, bearingDegrees: 90);

      final a = const ShelterLocation(name: 'A', latitude: lat, longitude: lon);
      final b = ShelterLocation(name: 'B', latitude: pointB.$1, longitude: pointB.$2);
      final c = ShelterLocation(name: 'C', latitude: pointC.$1, longitude: pointC.$2);

      // Order [A, B, C]: C joins A (earliest-created site).
      final abc = groupSheltersIntoSites([a, b, c]);
      expect(abc, hasLength(2));
      expect(abc[0].members.map((m) => m.name), ['A', 'C']);
      expect(abc[1].members.map((m) => m.name), ['B']);

      // Order [B, A, C]: C joins B (earliest-created site).
      final bac = groupSheltersIntoSites([b, a, c]);
      expect(bac, hasLength(2));
      expect(bac[0].members.map((m) => m.name), ['B', 'C']);
      expect(bac[1].members.map((m) => m.name), ['A']);

      // Repeated calls with identical input produce identical sites.
      final repeat = groupSheltersIntoSites([a, b, c]);
      expect(repeat, hasLength(abc.length));
      for (var i = 0; i < abc.length; i++) {
        expect(repeat[i].latitude, abc[i].latitude);
        expect(repeat[i].longitude, abc[i].longitude);
        expect(
          repeat[i].members.map((m) => m.name).toList(),
          abc[i].members.map((m) => m.name).toList(),
        );
      }
    });

    test('merges pairs <= 15 m straddling grid-cell boundaries in both axes at lat 21.9, 23.5, and 26.4', () {
      const baseLon = 120.8;
      for (final lat in const [21.9, 23.5, 26.4]) {
        final cell = shelterSiteGridCellDegreesForTesting(latitude: lat);
        final latBoundary = (lat / cell.latCellDeg).round() * cell.latCellDeg;
        final lonBoundary =
            ((baseLon + 180.0) / cell.lonCellDeg).round() * cell.lonCellDeg -
            180.0;

        // 1. Straddling latitude cell boundary (7.4 m south & 7.4 m north -> ~14.8 m).
        final south = _offsetPoint(
          latBoundary,
          baseLon,
          distanceMeters: 7.4,
          bearingDegrees: 180,
        );
        final north = _offsetPoint(
          latBoundary,
          baseLon,
          distanceMeters: 7.4,
          bearingDegrees: 0,
        );
        expect(south.$1, lessThan(latBoundary));
        expect(north.$1, greaterThan(latBoundary));
        expect(
          distanceMetersBetween(south.$1, south.$2, north.$1, north.$2),
          lessThanOrEqualTo(15.0),
        );
        final latSites = groupSheltersIntoSites([
          ShelterLocation(name: 'south', latitude: south.$1, longitude: south.$2),
          ShelterLocation(name: 'north', latitude: north.$1, longitude: north.$2),
        ]);
        expect(
          latSites,
          hasLength(1),
          reason: 'Latitude boundary pair at lat $lat should merge',
        );

        // 2. Straddling longitude cell boundary (7.4 m west & 7.4 m east -> ~14.8 m).
        final west = _offsetPoint(
          lat,
          lonBoundary,
          distanceMeters: 7.4,
          bearingDegrees: 270,
        );
        final east = _offsetPoint(
          lat,
          lonBoundary,
          distanceMeters: 7.4,
          bearingDegrees: 90,
        );
        expect(west.$2, lessThan(lonBoundary));
        expect(east.$2, greaterThan(lonBoundary));
        expect(
          distanceMetersBetween(west.$1, west.$2, east.$1, east.$2),
          lessThanOrEqualTo(15.0),
        );
        final lonSites = groupSheltersIntoSites([
          ShelterLocation(name: 'west', latitude: west.$1, longitude: west.$2),
          ShelterLocation(name: 'east', latitude: east.$1, longitude: east.$2),
        ]);
        expect(
          lonSites,
          hasLength(1),
          reason: 'Longitude boundary pair at lat $lat should merge',
        );

        // 3. Straddling both latitude and longitude boundaries diagonally (~14.8 m).
        final sw = _offsetPoint(
          latBoundary,
          lonBoundary,
          distanceMeters: 7.4,
          bearingDegrees: 225,
        );
        final ne = _offsetPoint(
          latBoundary,
          lonBoundary,
          distanceMeters: 7.4,
          bearingDegrees: 45,
        );
        expect(sw.$1, lessThan(latBoundary));
        expect(sw.$2, lessThan(lonBoundary));
        expect(ne.$1, greaterThan(latBoundary));
        expect(ne.$2, greaterThan(lonBoundary));
        expect(
          distanceMetersBetween(sw.$1, sw.$2, ne.$1, ne.$2),
          lessThanOrEqualTo(15.0),
        );
        final diagSites = groupSheltersIntoSites([
          ShelterLocation(name: 'sw', latitude: sw.$1, longitude: sw.$2),
          ShelterLocation(name: 'ne', latitude: ne.$1, longitude: ne.$2),
        ]);
        expect(
          diagSites,
          hasLength(1),
          reason: 'Diagonal cell-corner pair at lat $lat should merge',
        );

        // 4. Pair just over 15 m across longitude boundary must NOT merge.
        final farWest = _offsetPoint(
          lat,
          lonBoundary,
          distanceMeters: 8.0,
          bearingDegrees: 270,
        );
        final farEast = _offsetPoint(
          lat,
          lonBoundary,
          distanceMeters: 8.0,
          bearingDegrees: 90,
        );
        expect(
          distanceMetersBetween(farWest.$1, farWest.$2, farEast.$1, farEast.$2),
          greaterThan(15.0),
        );
        final separatedSites = groupSheltersIntoSites([
          ShelterLocation(name: 'fw', latitude: farWest.$1, longitude: farWest.$2),
          ShelterLocation(name: 'fe', latitude: farEast.$1, longitude: farEast.$2),
        ]);
        expect(
          separatedSites,
          hasLength(2),
          reason: '16 m pair across longitude boundary at lat $lat must not merge',
        );
      }
    });

    test('preserves total member count across empty, single, and mixed inputs', () {
      expect(groupSheltersIntoSites(const []), isEmpty);

      final mixed = <ShelterLocation>[
        for (var i = 0; i < 5; i++)
          ShelterLocation(name: 'stackA-$i', latitude: 25.033, longitude: 121.5654),
        for (var i = 0; i < 3; i++)
          ShelterLocation(name: 'stackB-$i', latitude: 25.034, longitude: 121.5654),
        for (var i = 0; i < 10; i++)
          ShelterLocation(
            name: 'single-$i',
            latitude: 25.04 + i * 0.001,
            longitude: 121.57,
          ),
      ];

      final sites = groupSheltersIntoSites(mixed);
      final totalMembers = sites.fold<int>(
        0,
        (sum, site) => sum + site.members.length,
      );
      expect(totalMembers, mixed.length);
      expect(sites, hasLength(12));
    });
  });
}
