import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'map_viewport_selector.dart';

class AdminArea {
  const AdminArea({
    required this.county,
    required this.town,
    this.village,
    required this.latitude,
    required this.longitude,
    required this.bounds,
  });

  final String county;
  final String town;
  final String? village;
  final double latitude;
  final double longitude;
  final GeoBounds bounds;

  bool get isVillage => village != null;

  String get displayLabel =>
      village != null ? '$county $town $village' : '$county $town';

  String get specificName => village ?? town;

  @override
  bool operator ==(Object other) =>
      other is AdminArea &&
      other.county == county &&
      other.town == town &&
      other.village == village &&
      other.latitude == latitude &&
      other.longitude == longitude &&
      other.bounds == bounds;

  @override
  int get hashCode =>
      Object.hash(county, town, village, latitude, longitude, bounds);
}

class AdminAreaCatalog {
  factory AdminAreaCatalog.fromAreas(List<AdminArea> areas) {
    final countyOrder = <String>[];
    final townsByCounty = <String, List<AdminArea>>{};
    final villagesByTown = <(String, String), List<AdminArea>>{};
    final byKey = <(String, String, String?), AdminArea>{};

    for (final area in areas) {
      final key = (area.county, area.town, area.village);
      if (byKey.containsKey(key)) {
        throw FormatException('Duplicate admin area key: $key');
      }
      byKey[key] = area;

      if (!townsByCounty.containsKey(area.county)) {
        countyOrder.add(area.county);
        townsByCounty[area.county] = <AdminArea>[];
      }

      if (area.village == null) {
        townsByCounty[area.county]!.add(area);
      } else {
        (villagesByTown[(area.county, area.town)] ??= <AdminArea>[]).add(area);
      }
    }

    for (final entry in villagesByTown.entries) {
      final (county, town) = entry.key;
      if (!byKey.containsKey((county, town, null))) {
        throw FormatException(
          'Admin area village references missing town: $county $town',
        );
      }
    }

    return AdminAreaCatalog._(
      all: List<AdminArea>.unmodifiable(areas),
      counties: List<String>.unmodifiable(countyOrder),
      townsByCounty: {
        for (final entry in townsByCounty.entries)
          entry.key: List<AdminArea>.unmodifiable(entry.value),
      },
      villagesByTown: {
        for (final entry in villagesByTown.entries)
          entry.key: List<AdminArea>.unmodifiable(entry.value),
      },
      byKey: byKey,
    );
  }

  AdminAreaCatalog._({
    required this.all,
    required this.counties,
    required Map<String, List<AdminArea>> townsByCounty,
    required Map<(String, String), List<AdminArea>> villagesByTown,
    required Map<(String, String, String?), AdminArea> byKey,
  }) : _townsByCounty = townsByCounty,
       _villagesByTown = villagesByTown,
       _byKey = byKey;

  final List<AdminArea> all;
  final List<String> counties;
  final Map<String, List<AdminArea>> _townsByCounty;
  final Map<(String, String), List<AdminArea>> _villagesByTown;
  final Map<(String, String, String?), AdminArea> _byKey;

  List<AdminArea> townsOf(String county) =>
      _townsByCounty[county] ?? const <AdminArea>[];

  List<AdminArea> villagesOf(String county, String town) =>
      _villagesByTown[(county, town)] ?? const <AdminArea>[];

  AdminArea? findArea(String county, String town, [String? village]) =>
      _byKey[(county, town, village)];
}

class OfflineAdminAreaService {
  OfflineAdminAreaService._();

  static final OfflineAdminAreaService instance = OfflineAdminAreaService._();
  static const String assetPath = 'assets/data/admin_areas_tw.json';

  Future<AdminAreaCatalog>? _catalog;

  Future<AdminAreaCatalog> loadCatalog() {
    return _catalog ??= _loadCatalog().catchError((Object error) {
      _catalog = null;
      throw error;
    });
  }

  Future<AdminAreaCatalog> _loadCatalog() async {
    final json = await rootBundle.loadString(assetPath);
    final areas = await compute(decodeAdminAreasJson, json);
    return AdminAreaCatalog.fromAreas(areas);
  }
}

List<AdminArea> decodeAdminAreasJson(String json) {
  final rows = jsonDecode(json);
  if (rows is! List) {
    throw const FormatException('Admin area data must be a list');
  }

  return rows
      .map((row) {
        if (row is! List || row.length != 9) {
          throw const FormatException('Invalid admin area record');
        }
        final county = row[0];
        final town = row[1];
        final village = row[2];
        if (county is! String || county.trim().isEmpty) {
          throw const FormatException('Admin area county is missing');
        }
        if (town is! String || town.trim().isEmpty) {
          throw const FormatException('Admin area town is missing');
        }
        if (village != null && (village is! String || village.trim().isEmpty)) {
          throw const FormatException('Admin area village is invalid');
        }
        for (var i = 3; i < 9; i++) {
          if (row[i] is! num) {
            throw const FormatException(
              'Admin area coordinates must be numeric',
            );
          }
        }
        final latitude = (row[3] as num).toDouble();
        final longitude = (row[4] as num).toDouble();
        final minLat = (row[5] as num).toDouble();
        final minLon = (row[6] as num).toDouble();
        final maxLat = (row[7] as num).toDouble();
        final maxLon = (row[8] as num).toDouble();

        if (!_isValidLat(latitude) ||
            !_isValidLon(longitude) ||
            !_isValidLat(minLat) ||
            !_isValidLat(maxLat) ||
            !_isValidLon(minLon) ||
            !_isValidLon(maxLon) ||
            minLat > maxLat ||
            minLon > maxLon) {
          throw const FormatException('Admin area coordinates are out of range');
        }

        return AdminArea(
          county: county,
          town: town,
          village: village as String?,
          latitude: latitude,
          longitude: longitude,
          bounds: GeoBounds(
            south: minLat,
            north: maxLat,
            west: minLon,
            east: maxLon,
          ),
        );
      })
      .toList(growable: false);
}

bool _isValidLat(double value) => value.isFinite && value >= -90 && value <= 90;

bool _isValidLon(double value) =>
    value.isFinite && value >= -180 && value <= 180;
