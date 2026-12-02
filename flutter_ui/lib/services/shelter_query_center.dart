import 'package:flutter/foundation.dart';

/// How a pinned query center was chosen.
///
/// Designed for extension (e.g., `adminArea` in #172).
enum QueryCenterSource { coordinates, mapPick, longPress }

/// Reference point state for the offline shelter map.
sealed class QueryCenter {
  const QueryCenter();

  const factory QueryCenter.followGps() = FollowGpsQueryCenter;

  const factory QueryCenter.pinned({
    required double latitude,
    required double longitude,
    required String label,
    required QueryCenterSource source,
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
  });

  final double latitude;
  final double longitude;
  final String label;
  final QueryCenterSource source;

  @override
  bool operator ==(Object other) =>
      other is PinnedQueryCenter &&
      other.latitude == latitude &&
      other.longitude == longitude &&
      other.label == label &&
      other.source == source;

  @override
  int get hashCode => Object.hash(latitude, longitude, label, source);
}

String formatCoordinateLabel(double latitude, double longitude) =>
    '${latitude.toStringAsFixed(4)}, ${longitude.toStringAsFixed(4)}';

/// App-lifetime in-memory query center; never persisted to disk.
final ValueNotifier<QueryCenter> shelterQueryCenterNotifier =
    ValueNotifier<QueryCenter>(const QueryCenter.followGps());

void resetShelterQueryCenter() {
  shelterQueryCenterNotifier.value = const QueryCenter.followGps();
}
