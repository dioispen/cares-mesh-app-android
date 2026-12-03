import 'dart:math' as math;

import 'geo_distance.dart';
import 'offline_public_facility_service.dart';
import 'offline_shelter_service.dart';

const double minMercatorLatitude = -85.05112878;
const double maxMercatorLatitude = 85.05112878;

int sourceZoomFor(double zoom) => zoom.round().clamp(1, 15).toInt();

double sourceScaleFor(double zoom) => zoom >= 15
    ? math.pow(2, (zoom.round() - 15).clamp(0, 4)).toDouble()
    : 1;

double worldPixelsForZoom(double zoom) =>
    (1 << sourceZoomFor(zoom)) * 256.0 * sourceScaleFor(zoom);

double mercatorY(double latitude) {
  final radians =
      latitude.clamp(minMercatorLatitude, maxMercatorLatitude) * math.pi / 180;
  return (1 - math.log(math.tan(radians) + 1 / math.cos(radians)) / math.pi) / 2;
}

double inverseMercatorY(double y) {
  final clamped = y.clamp(0.0, 1.0);
  final mercator = math.pi * (1 - 2 * clamped);
  return (2 * math.atan(math.exp(mercator)) - math.pi / 2) * 180 / math.pi;
}

double normalizeLongitude(double longitude) {
  if (longitude >= -180.0 && longitude <= 180.0) return longitude;
  final wrapped = ((longitude + 180.0) % 360.0 + 360.0) % 360.0 - 180.0;
  if (wrapped == -180.0 && longitude > 0) return 180.0;
  return wrapped;
}

class GeoBounds {
  const GeoBounds({
    required this.south,
    required this.north,
    required this.west,
    required this.east,
  });

  final double south;
  final double north;
  final double west;
  final double east;

  bool get wrapsAntimeridian => west > east;

  bool contains(double latitude, double longitude) {
    if (latitude < south || latitude > north) return false;
    final lon = normalizeLongitude(longitude);
    if (west <= east) {
      return lon >= west && lon <= east;
    }
    return lon >= west || lon <= east;
  }

  @override
  bool operator ==(Object other) =>
      other is GeoBounds &&
      other.south == south &&
      other.north == north &&
      other.west == west &&
      other.east == east;

  @override
  int get hashCode => Object.hash(south, north, west, east);
}

class RadiusSelectionResult<T> {
  const RadiusSelectionResult({
    required this.items,
    required this.totalWithinRadius,
  });

  final List<T> items;
  final int totalWithinRadius;

  bool get isTruncated => totalWithinRadius > items.length;
}

class ShelterSiteSelectionResult {
  const ShelterSiteSelectionResult({
    required this.items,
    required this.totalSitesWithinRadius,
    required this.totalMembersWithinRadius,
  });

  final List<NearbyShelterSite> items;
  final int totalSitesWithinRadius;
  final int totalMembersWithinRadius;

  bool get isTruncated => totalSitesWithinRadius > items.length;
}

class ViewportCameraTarget {
  const ViewportCameraTarget({
    required this.latitude,
    required this.longitude,
    required this.zoom,
  });

  final double latitude;
  final double longitude;
  final double zoom;
}

class ViewportMarkerSelector {
  const ViewportMarkerSelector._();

  static const int maxShelterSites = 150;
  static const int maxFacilitiesPerType = 150;
  static const double fallbackRadiusMeters = 10000;
  static const int fallbackNearestCount = 3;

  static ShelterSiteSelectionResult selectShelterSitesWithinRadius(
    Iterable<ShelterSite> sites, {
    required double referenceLatitude,
    required double referenceLongitude,
    double radiusMeters = fallbackRadiusMeters,
    int maxCount = maxShelterSites,
    bool Function(ShelterSite site)? where,
  }) {
    var totalMembersWithinRadius = 0;
    final result = selectWithinRadius<ShelterSite, NearbyShelterSite>(
      sites,
      referenceLatitude: referenceLatitude,
      referenceLongitude: referenceLongitude,
      radiusMeters: radiusMeters,
      maxCount: maxCount,
      latitudeOf: (site) => site.latitude,
      longitudeOf: (site) => site.longitude,
      where: where,
      onIncluded: (site) => totalMembersWithinRadius += site.members.length,
      buildResult: (site, distanceMeters) =>
          NearbyShelterSite(site: site, distanceMeters: distanceMeters),
    );
    return ShelterSiteSelectionResult(
      items: result.items,
      totalSitesWithinRadius: result.totalWithinRadius,
      totalMembersWithinRadius: totalMembersWithinRadius,
    );
  }

  static RadiusSelectionResult<NearbyPublicFacility>
  selectFacilitiesWithinRadius(
    Iterable<PublicFacilityLocation> facilities, {
    required double referenceLatitude,
    required double referenceLongitude,
    double radiusMeters = fallbackRadiusMeters,
    int maxCount = maxFacilitiesPerType,
    bool Function(PublicFacilityLocation facility)? where,
  }) {
    return selectWithinRadius<PublicFacilityLocation, NearbyPublicFacility>(
      facilities,
      referenceLatitude: referenceLatitude,
      referenceLongitude: referenceLongitude,
      radiusMeters: radiusMeters,
      maxCount: maxCount,
      latitudeOf: (facility) => facility.latitude,
      longitudeOf: (facility) => facility.longitude,
      where: where,
      buildResult: (facility, distanceMeters) => NearbyPublicFacility(
        location: facility,
        distanceMeters: distanceMeters,
      ),
    );
  }

  static RadiusSelectionResult<R> selectWithinRadius<T, R>(
    Iterable<T> items, {
    required double referenceLatitude,
    required double referenceLongitude,
    required double radiusMeters,
    required int maxCount,
    required double Function(T item) latitudeOf,
    required double Function(T item) longitudeOf,
    required R Function(T item, double distanceMeters) buildResult,
    bool Function(T item)? where,
    void Function(T item)? onIncluded,
  }) {
    validateCoordinates(referenceLatitude, referenceLongitude);
    if (!radiusMeters.isFinite) {
      throw ArgumentError.value(radiusMeters, 'radiusMeters', 'Must be finite');
    }
    if (maxCount < 0) {
      throw ArgumentError.value(maxCount, 'maxCount', 'Must be non-negative');
    }
    if (radiusMeters < 0) {
      return const RadiusSelectionResult(items: [], totalWithinRadius: 0);
    }

    const earthRadiusMeters = 6371000.0;
    const degToRad = math.pi / 180.0;
    const radToDeg = 180.0 / math.pi;
    final refLatRad = referenceLatitude * degToRad;
    final refLonRad = referenceLongitude * degToRad;
    final cosRefLat = math.cos(refLatRad);

    final angularRadius = radiusMeters / earthRadiusMeters;
    final halfArc = (angularRadius * 0.5).clamp(0.0, math.pi / 2);
    final sinHalfArc = math.sin(halfArc);
    final maxScore = sinHalfArc * sinHalfArc;

    // Exact spherical bounding-box prefilter with a tiny margin (~1 cm) so no
    // item within radiusMeters is ever dropped due to floating-point rounding.
    final bool checkLat = angularRadius < math.pi;
    final latDeltaDeg = angularRadius * radToDeg + 1e-7;
    final minLat = referenceLatitude - latDeltaDeg;
    final maxLat = referenceLatitude + latDeltaDeg;

    var checkLon = false;
    var wrapsAntimeridian = false;
    var minLon = -180.0;
    var maxLon = 180.0;
    if (angularRadius < math.pi / 2 && minLat > -90.0 && maxLat < 90.0) {
      final ratio = math.sin(angularRadius) / cosRefLat;
      if (ratio < 1.0) {
        final lonDeltaDeg = math.asin(ratio) * radToDeg + 1e-7;
        if (lonDeltaDeg < 180.0) {
          checkLon = true;
          final rawMin = referenceLongitude - lonDeltaDeg;
          final rawMax = referenceLongitude + lonDeltaDeg;
          if (rawMin < -180.0) {
            minLon = rawMin + 360.0;
            maxLon = rawMax;
            wrapsAntimeridian = true;
          } else if (rawMax > 180.0) {
            minLon = rawMin;
            maxLon = rawMax - 360.0;
            wrapsAntimeridian = true;
          } else {
            minLon = rawMin;
            maxLon = rawMax;
          }
        }
      }
    }

    var totalWithinRadius = 0;
    final heap = <_ScoredItem<T>>[];

    for (final item in items) {
      final lat = latitudeOf(item);
      if (checkLat && (lat < minLat || lat > maxLat)) continue;
      final rawLon = longitudeOf(item);
      if (checkLon) {
        final lon = (rawLon >= -180.0 && rawLon <= 180.0)
            ? rawLon
            : normalizeLongitude(rawLon);
        if (wrapsAntimeridian) {
          if (lon < minLon && lon > maxLon) continue;
        } else {
          if (lon < minLon || lon > maxLon) continue;
        }
      }
      if (where != null && !where(item)) continue;

      final score = _haversineScore(
        refLatRad,
        cosRefLat,
        refLonRad,
        lat,
        rawLon,
      );
      if (score > maxScore) continue;

      totalWithinRadius++;
      onIncluded?.call(item);
      if (maxCount == 0) continue;

      if (heap.length < maxCount) {
        _heapPush(heap, _ScoredItem(item, score));
      } else if (score < heap[0].score) {
        _heapReplaceRoot(heap, _ScoredItem(item, score));
      }
    }

    heap.sort((a, b) => a.score.compareTo(b.score));
    final selected = heap
        .map(
          (entry) =>
              buildResult(entry.item, _metersFromHaversineScore(entry.score)),
        )
        .toList(growable: false);

    return RadiusSelectionResult(
      items: selected,
      totalWithinRadius: totalWithinRadius,
    );
  }

  static bool hasShelterSiteWithinRadius(
    Iterable<ShelterSite> sites, {
    required double latitude,
    required double longitude,
    double radiusMeters = fallbackRadiusMeters,
  }) {
    validateCoordinates(latitude, longitude);
    if (radiusMeters < 0) return false;

    const earthRadiusMeters = 6371000.0;
    const degToRad = math.pi / 180.0;
    final refLatRad = latitude * degToRad;
    final refLonRad = longitude * degToRad;
    final cosRefLat = math.cos(refLatRad);
    final halfArc = (radiusMeters / (2 * earthRadiusMeters)).clamp(
      0.0,
      math.pi / 2,
    );
    final sinHalfArc = math.sin(halfArc);
    final maxScore = sinHalfArc * sinHalfArc;

    for (final site in sites) {
      final score = _haversineScore(
        refLatRad,
        cosRefLat,
        refLonRad,
        site.latitude,
        site.longitude,
      );
      if (score <= maxScore) return true;
    }
    return false;
  }

  static List<NearbyShelterSite> selectNearestShelterSites(
    Iterable<ShelterSite> sites, {
    required double latitude,
    required double longitude,
    int count = fallbackNearestCount,
  }) {
    validateCoordinates(latitude, longitude);
    if (count < 0) {
      throw ArgumentError.value(count, 'count', 'Must be non-negative');
    }
    if (count == 0) return const [];

    const degToRad = math.pi / 180.0;
    final refLatRad = latitude * degToRad;
    final refLonRad = longitude * degToRad;
    final cosRefLat = math.cos(refLatRad);
    final heap = <_ScoredItem<ShelterSite>>[];

    for (final site in sites) {
      final score = _haversineScore(
        refLatRad,
        cosRefLat,
        refLonRad,
        site.latitude,
        site.longitude,
      );
      if (heap.length < count) {
        _heapPush(heap, _ScoredItem(site, score));
      } else if (score < heap[0].score) {
        _heapReplaceRoot(heap, _ScoredItem(site, score));
      }
    }

    heap.sort((a, b) => a.score.compareTo(b.score));
    return heap
        .map(
          (entry) => NearbyShelterSite(
            site: entry.item,
            distanceMeters: _metersFromHaversineScore(entry.score),
          ),
        )
        .toList(growable: false);
  }

  static ViewportCameraTarget fitCameraToShelterSites(
    List<NearbyShelterSite> sites, {
    required double viewportWidth,
    required double viewportHeight,
    double minZoom = 10.0,
    double maxZoom = 15.0,
    List<(double latitude, double longitude)> extraPoints = const [],
  }) {
    if (sites.isEmpty) {
      throw ArgumentError.value(sites, 'sites', 'Must not be empty');
    }
    for (final (lat, lon) in extraPoints) {
      validateCoordinates(lat, lon);
    }

    final nearest = sites.first.site;
    final (fallbackLat, fallbackLon) = extraPoints.isNotEmpty
        ? extraPoints.first
        : (nearest.latitude, nearest.longitude);
    final lowZoom = minZoom.ceil();
    final highZoom = math.max(lowZoom, maxZoom.floor());

    if (viewportWidth <= 0 || viewportHeight <= 0) {
      return ViewportCameraTarget(
        latitude: fallbackLat,
        longitude: fallbackLon,
        zoom: lowZoom.toDouble(),
      );
    }

    final allPoints = <(double, double)>[
      ...extraPoints,
      for (final entry in sites) (entry.site.latitude, entry.site.longitude),
    ];
    final fitAll = _fitPointsToViewport(
      allPoints,
      viewportWidth: viewportWidth,
      viewportHeight: viewportHeight,
      lowZoom: lowZoom,
      highZoom: highZoom,
    );
    if (fitAll != null) return fitAll;

    if (extraPoints.isNotEmpty && sites.length > 1) {
      final fitNearest = _fitPointsToViewport(
        [...extraPoints, (nearest.latitude, nearest.longitude)],
        viewportWidth: viewportWidth,
        viewportHeight: viewportHeight,
        lowZoom: lowZoom,
        highZoom: highZoom,
      );
      if (fitNearest != null) return fitNearest;
    }

    return ViewportCameraTarget(
      latitude: fallbackLat,
      longitude: fallbackLon,
      zoom: lowZoom.toDouble(),
    );
  }

  static ViewportCameraTarget fitCameraToBounds(
    GeoBounds bounds, {
    required double fallbackLatitude,
    required double fallbackLongitude,
    required double viewportWidth,
    required double viewportHeight,
    double minZoom = 10.0,
    double maxZoom = 16.0,
  }) {
    validateCoordinates(fallbackLatitude, fallbackLongitude);
    validateCoordinates(bounds.south, bounds.west);
    validateCoordinates(bounds.north, bounds.east);

    final lowZoom = minZoom.ceil();
    final highZoom = math.max(lowZoom, maxZoom.floor());

    if (viewportWidth <= 0 || viewportHeight <= 0) {
      return ViewportCameraTarget(
        latitude: fallbackLatitude,
        longitude: fallbackLongitude,
        zoom: lowZoom.toDouble(),
      );
    }

    final northY = mercatorY(bounds.north);
    final southY = mercatorY(bounds.south);
    final minY = math.min(northY, southY);
    final maxY = math.max(northY, southY);
    final spanY = maxY - minY;
    final centerLat = inverseMercatorY((minY + maxY) / 2);

    final west = normalizeLongitude(bounds.west);
    final east = normalizeLongitude(bounds.east);
    final double lonSpanDeg;
    if (west <= east) {
      lonSpanDeg = (east - west).clamp(0.0, 360.0);
    } else {
      lonSpanDeg = (east + 360.0 - west).clamp(0.0, 360.0);
    }
    final centerLon = normalizeLongitude(west + lonSpanDeg / 2);
    final spanX = lonSpanDeg / 360.0;

    final paddingX = math.min(40.0, viewportWidth * 0.15);
    final paddingY = math.min(40.0, viewportHeight * 0.15);
    final usableWidth = math.max(1.0, viewportWidth - 2 * paddingX);
    final usableHeight = math.max(1.0, viewportHeight - 2 * paddingY);

    for (var z = highZoom; z >= lowZoom; z--) {
      final worldPixels = worldPixelsForZoom(z.toDouble());
      if (spanX * worldPixels <= usableWidth &&
          spanY * worldPixels <= usableHeight) {
        return ViewportCameraTarget(
          latitude: centerLat,
          longitude: centerLon,
          zoom: z.toDouble(),
        );
      }
    }

    return ViewportCameraTarget(
      latitude: fallbackLatitude,
      longitude: fallbackLongitude,
      zoom: lowZoom.toDouble(),
    );
  }

  static ViewportCameraTarget? _fitPointsToViewport(
    List<(double latitude, double longitude)> points, {
    required double viewportWidth,
    required double viewportHeight,
    required int lowZoom,
    required int highZoom,
  }) {
    if (points.length == 1) {
      return ViewportCameraTarget(
        latitude: points.first.$1,
        longitude: points.first.$2,
        zoom: highZoom.toDouble(),
      );
    }

    var minY = double.infinity;
    var maxY = double.negativeInfinity;
    final longitudes = <double>[];

    for (final (latitude, longitude) in points) {
      final y = mercatorY(latitude);
      if (y < minY) minY = y;
      if (y > maxY) maxY = y;
      longitudes.add(normalizeLongitude(longitude));
    }

    final spanY = maxY - minY;
    final centerLat = inverseMercatorY((minY + maxY) / 2);

    longitudes.sort();
    var maxGap = -1.0;
    var maxGapIndex = 0;
    for (var i = 0; i < longitudes.length; i++) {
      final next = i + 1 < longitudes.length
          ? longitudes[i + 1]
          : longitudes[0] + 360.0;
      final gap = next - longitudes[i];
      if (gap > maxGap) {
        maxGap = gap;
        maxGapIndex = i;
      }
    }
    final lonSpanDeg = (360.0 - maxGap).clamp(0.0, 360.0);
    final arcWest = longitudes[(maxGapIndex + 1) % longitudes.length];
    final centerLon = normalizeLongitude(arcWest + lonSpanDeg / 2);
    final spanX = lonSpanDeg / 360.0;

    final paddingX = math.min(40.0, viewportWidth * 0.15);
    final paddingY = math.min(40.0, viewportHeight * 0.15);
    final usableWidth = math.max(1.0, viewportWidth - 2 * paddingX);
    final usableHeight = math.max(1.0, viewportHeight - 2 * paddingY);

    for (var z = highZoom; z >= lowZoom; z--) {
      final worldPixels = worldPixelsForZoom(z.toDouble());
      if (spanX * worldPixels <= usableWidth &&
          spanY * worldPixels <= usableHeight) {
        return ViewportCameraTarget(
          latitude: centerLat,
          longitude: centerLon,
          zoom: z.toDouble(),
        );
      }
    }

    return null;
  }
}

class _ScoredItem<T> {
  const _ScoredItem(this.item, this.score);

  final T item;
  final double score;
}

double _haversineScore(
  double refLatRad,
  double cosRefLat,
  double refLonRad,
  double targetLat,
  double targetLon,
) {
  const degToRad = math.pi / 180.0;
  final targetLatRad = targetLat * degToRad;
  final dLat = (targetLatRad - refLatRad) * 0.5;
  final dLon = (targetLon * degToRad - refLonRad) * 0.5;
  final sinLat = math.sin(dLat);
  final sinLon = math.sin(dLon);
  return sinLat * sinLat + cosRefLat * math.cos(targetLatRad) * sinLon * sinLon;
}

double _metersFromHaversineScore(double score) {
  const earthRadiusMeters = 6371000.0;
  return 2 * earthRadiusMeters * math.asin(math.sqrt(score.clamp(0.0, 1.0)));
}

void _heapPush<T>(List<_ScoredItem<T>> heap, _ScoredItem<T> entry) {
  heap.add(entry);
  var index = heap.length - 1;
  while (index > 0) {
    final parent = (index - 1) >> 1;
    if (heap[parent].score >= heap[index].score) break;
    final temp = heap[parent];
    heap[parent] = heap[index];
    heap[index] = temp;
    index = parent;
  }
}

void _heapReplaceRoot<T>(List<_ScoredItem<T>> heap, _ScoredItem<T> entry) {
  heap[0] = entry;
  var index = 0;
  final length = heap.length;
  while (true) {
    final left = (index << 1) + 1;
    if (left >= length) break;
    final right = left + 1;
    var largest = left;
    if (right < length && heap[right].score > heap[left].score) {
      largest = right;
    }
    if (heap[index].score >= heap[largest].score) break;
    final temp = heap[index];
    heap[index] = heap[largest];
    heap[largest] = temp;
    index = largest;
  }
}
