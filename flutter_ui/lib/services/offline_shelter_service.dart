import 'dart:convert';
import 'dart:math' as math;

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

import 'geo_distance.dart';

const double defaultShelterSiteRadiusMeters = 15.0;

class ShelterLocation {
  const ShelterLocation({
    required this.name,
    required this.latitude,
    required this.longitude,
  });

  final String name;
  final double latitude;
  final double longitude;
}

class ShelterSite {
  ShelterSite({required List<ShelterLocation> members})
    : members = _validateMembers(members),
      latitude = members.first.latitude,
      longitude = members.first.longitude;

  final double latitude;
  final double longitude;
  final List<ShelterLocation> members;

  static List<ShelterLocation> _validateMembers(List<ShelterLocation> members) {
    if (members.isEmpty) {
      throw ArgumentError.value(members, 'members', 'Must not be empty');
    }
    return List<ShelterLocation>.unmodifiable(members);
  }
}

class NearbyShelterSite {
  const NearbyShelterSite({required this.site, required this.distanceMeters});

  final ShelterSite site;
  final double distanceMeters;
}

class OfflineShelterService {
  OfflineShelterService._();

  static final OfflineShelterService instance = OfflineShelterService._();
  static const String assetPath = 'assets/data/shelters_tw.json';

  Future<List<ShelterSite>>? _sites;

  Future<List<ShelterSite>> loadSites() {
    return _sites ??= _loadSites().catchError((Object error) {
      _sites = null;
      throw error;
    });
  }

  Future<List<ShelterSite>> _loadSites() async {
    final json = await rootBundle.loadString(assetPath);
    return compute(decodeShelterSitesJson, json);
  }
}

List<ShelterSite> decodeShelterSitesJson(String json) {
  return groupSheltersIntoSites(decodeSheltersJson(json));
}

const double _earthRadiusMeters = 6371000.0;
const double _degToRad = math.pi / 180.0;
const double _radToDeg = 180.0 / math.pi;

double _latCellDegFor(double effectiveRadius) {
  final latDeltaDeg = (effectiveRadius / _earthRadiusMeters) * _radToDeg;
  // Slightly wider than the exact spherical latitude span for effectiveRadius
  // so any pair within radiusMeters differs by at most one latitude row.
  return latDeltaDeg * 1.01 + 1e-9;
}

int _numColsForGridRow({
  required int row,
  required double latCellDeg,
  required double latDeltaDeg,
  required double sinHalfArc,
}) {
  final rowMaxAbsLat = math.max(
    (row * latCellDeg).abs(),
    ((row + 1) * latCellDeg).abs(),
  );
  final worstAbsLat = (rowMaxAbsLat + latDeltaDeg).clamp(0.0, 90.0);
  if (worstAbsLat >= 90.0) return 1;
  final cosLat = math.cos(worstAbsLat * _degToRad);
  if (cosLat <= 0.0) return 1;
  final ratio = sinHalfArc / cosLat;
  if (ratio >= 1.0) return 1;
  final lonDeltaDeg = 2.0 * math.asin(ratio) * _radToDeg * 1.01 + 1e-9;
  if (lonDeltaDeg >= 180.0) return 1;
  return math.max(1, (360.0 / lonDeltaDeg).floor());
}

List<ShelterSite> groupSheltersIntoSites(
  List<ShelterLocation> shelters, {
  double radiusMeters = defaultShelterSiteRadiusMeters,
}) {
  if (!radiusMeters.isFinite || radiusMeters < 0) {
    throw ArgumentError.value(
      radiusMeters,
      'radiusMeters',
      'Must be finite and non-negative',
    );
  }
  if (shelters.isEmpty) return const [];

  final effectiveRadius = radiusMeters > 0 ? radiusMeters : 1.0;
  final latDeltaDeg = (effectiveRadius / _earthRadiusMeters) * _radToDeg;
  final latCellDeg = _latCellDegFor(effectiveRadius);
  final sinHalfArc = math.sin(effectiveRadius / (2.0 * _earthRadiusMeters));

  final grid = <int, _SpatialGridRow>{};
  final anchors = <ShelterLocation>[];
  final siteMembers = <List<ShelterLocation>>[];

  for (final shelter in shelters) {
    final lat = shelter.latitude;
    final lon = shelter.longitude;
    final normLon = (lon >= -180.0 && lon <= 180.0)
        ? lon
        : ((lon + 180.0) % 360.0) - 180.0;
    final latRow = (lat / latCellDeg).floor();

    int? bestSiteIndex;

    void checkCell(List<int>? candidates) {
      if (candidates == null) return;
      for (final siteIndex in candidates) {
        if (bestSiteIndex != null && siteIndex >= bestSiteIndex!) continue;
        final anchor = anchors[siteIndex];
        final dist = distanceMetersBetween(
          anchor.latitude,
          anchor.longitude,
          lat,
          lon,
        );
        if (dist <= radiusMeters) {
          bestSiteIndex = siteIndex;
        }
      }
    }

    for (var dr = -1; dr <= 1; dr++) {
      final row = grid[latRow + dr];
      if (row == null) continue;
      final numCols = row.numCols;
      if (numCols == 1) {
        checkCell(row.cells[0]);
      } else if (numCols == 2) {
        checkCell(row.cells[0]);
        checkCell(row.cells[1]);
      } else {
        final col = _lonCol(normLon, row.lonCellDeg, numCols);
        checkCell(row.cells[(col - 1) % numCols]);
        checkCell(row.cells[col]);
        checkCell(row.cells[(col + 1) % numCols]);
      }
    }

    if (bestSiteIndex != null) {
      siteMembers[bestSiteIndex!].add(shelter);
    } else {
      final siteIndex = anchors.length;
      anchors.add(shelter);
      siteMembers.add(<ShelterLocation>[shelter]);
      final row = grid.putIfAbsent(
        latRow,
        () => _SpatialGridRow(
          _numColsForGridRow(
            row: latRow,
            latCellDeg: latCellDeg,
            latDeltaDeg: latDeltaDeg,
            sinHalfArc: sinHalfArc,
          ),
        ),
      );
      final col = _lonCol(normLon, row.lonCellDeg, row.numCols);
      (row.cells[col] ??= <int>[]).add(siteIndex);
    }
  }

  return [
    for (final members in siteMembers) ShelterSite(members: members),
  ];
}

int _lonCol(double normalizedLon, double lonCellDeg, int numCols) {
  if (numCols == 1) return 0;
  return ((normalizedLon + 180.0) / lonCellDeg).floor() % numCols;
}

class _SpatialGridRow {
  _SpatialGridRow(this.numCols) : lonCellDeg = 360.0 / numCols;

  final int numCols;
  final double lonCellDeg;
  final Map<int, List<int>> cells = <int, List<int>>{};
}

/// Exposes the spatial-grid cell sizes used by [groupSheltersIntoSites] so
/// tests can construct pairs straddling exact latitude and longitude boundaries.
@visibleForTesting
({double latCellDeg, double lonCellDeg}) shelterSiteGridCellDegreesForTesting({
  required double latitude,
  double radiusMeters = defaultShelterSiteRadiusMeters,
}) {
  final effectiveRadius = radiusMeters > 0 ? radiusMeters : 1.0;
  final latDeltaDeg = (effectiveRadius / _earthRadiusMeters) * _radToDeg;
  final latCellDeg = _latCellDegFor(effectiveRadius);
  final sinHalfArc = math.sin(effectiveRadius / (2.0 * _earthRadiusMeters));
  final row = (latitude / latCellDeg).floor();
  final numCols = _numColsForGridRow(
    row: row,
    latCellDeg: latCellDeg,
    latDeltaDeg: latDeltaDeg,
    sinHalfArc: sinHalfArc,
  );
  return (latCellDeg: latCellDeg, lonCellDeg: 360.0 / numCols);
}

List<ShelterLocation> decodeSheltersJson(String json) {
  final rows = jsonDecode(json);
  if (rows is! List) {
    throw const FormatException('Shelter data must be a list');
  }

  return rows
      .map((row) {
        if (row is! List || row.length != 3) {
          throw const FormatException('Invalid shelter record');
        }
        if (row[0] is! num || row[1] is! num) {
          throw const FormatException('Shelter coordinates must be numeric');
        }
        final latitude = (row[0] as num).toDouble();
        final longitude = (row[1] as num).toDouble();
        if (!latitude.isFinite ||
            latitude < -90 ||
            latitude > 90 ||
            !longitude.isFinite ||
            longitude < -180 ||
            longitude > 180) {
          throw const FormatException('Shelter coordinates are out of range');
        }
        final name = row[2];
        if (name is! String || name.trim().isEmpty) {
          throw const FormatException('Shelter name is missing');
        }
        return ShelterLocation(
          name: name,
          latitude: latitude,
          longitude: longitude,
        );
      })
      .toList(growable: false);
}
