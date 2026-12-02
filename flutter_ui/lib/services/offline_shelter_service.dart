import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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

class NearbyShelter {
  const NearbyShelter({required this.location, required this.distanceMeters});

  final ShelterLocation location;
  final double distanceMeters;
}

class OfflineShelterService {
  OfflineShelterService._();

  static final OfflineShelterService instance = OfflineShelterService._();
  static const String assetPath = 'assets/data/shelters_tw.json';

  Future<List<ShelterLocation>>? _shelters;

  Future<List<ShelterLocation>> loadAll() {
    return _shelters ??= _loadShelters().catchError((Object error) {
      _shelters = null;
      throw error;
    });
  }

  Future<List<ShelterLocation>> _loadShelters() async {
    final json = await rootBundle.loadString(assetPath);
    return compute(decodeSheltersJson, json);
  }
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
