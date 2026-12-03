import 'package:flutter/foundation.dart';

import 'map_viewport_selector.dart';

/// How a pinned query center was chosen.
enum QueryCenterSource { coordinates, mapPick, longPress, adminArea }

/// Reference point state for the offline shelter map.
sealed class QueryCenter {
  const QueryCenter();

  const factory QueryCenter.followGps() = FollowGpsQueryCenter;

  const factory QueryCenter.pinned({
    required double latitude,
    required double longitude,
    required String label,
    required QueryCenterSource source,
    GeoBounds? bounds,
    String? representativeAreaName,
  }) = PinnedQueryCenter;

  bool get isPinned => this is PinnedQueryCenter;
}

final class FollowGpsQueryCenter extends QueryCenter {
  const FollowGpsQueryCenter();

  @override
  bool operator ==(Object other) => other is FollowGpsQueryCenter;

  @override
  int get hashCode => 0;
}

final class PinnedQueryCenter extends QueryCenter {
  const PinnedQueryCenter({
    required this.latitude,
    required this.longitude,
    required this.label,
    required this.source,
    this.bounds,
    this.representativeAreaName,
  });

  final double latitude;
  final double longitude;
  final String label;
  final QueryCenterSource source;
  final GeoBounds? bounds;
  final String? representativeAreaName;

  bool get isAdminAreaRepresentative => source == QueryCenterSource.adminArea;

  String? get effectiveRepresentativeAreaName {
    if (!isAdminAreaRepresentative) return null;
    final explicit = representativeAreaName?.trim();
    if (explicit != null && explicit.isNotEmpty) return explicit;
    final parts = label.trim().split(RegExp(r'\s+'));
    return parts.isEmpty || parts.last.isEmpty ? null : parts.last;
  }

  @override
  bool operator ==(Object other) =>
      other is PinnedQueryCenter &&
      other.latitude == latitude &&
      other.longitude == longitude &&
      other.label == label &&
      other.source == source &&
      other.bounds == bounds &&
      other.representativeAreaName == representativeAreaName;

  @override
  int get hashCode => Object.hash(
    latitude,
    longitude,
    label,
    source,
    bounds,
    representativeAreaName,
  );
}

String formatCoordinateLabel(double latitude, double longitude) =>
    '${latitude.toStringAsFixed(4)}, ${longitude.toStringAsFixed(4)}';

/// App-lifetime in-memory query center; never persisted to disk.
final ValueNotifier<QueryCenter> shelterQueryCenterNotifier =
    ValueNotifier<QueryCenter>(const QueryCenter.followGps());

void resetShelterQueryCenter() {
  shelterQueryCenterNotifier.value = const QueryCenter.followGps();
}
