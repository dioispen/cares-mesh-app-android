/// Pure offline parser for WGS84 coordinates within the Taiwan coverage box.
///
/// Supports decimal degrees and DMS/DM notations, automatic lon/lat swap when
/// unambiguous, and rejects TWD97 TM2 or out-of-range coordinates.
const double taiwanMinLatitude = 21.5;
const double taiwanMaxLatitude = 26.5;
const double taiwanMinLongitude = 118.0;
const double taiwanMaxLongitude = 122.5;

const String coordinateInvalidFormatMessage =
    '無法辨識的座標格式，請輸入經緯度（例如 25.0330, 121.5654）';
const String coordinateOutOfTaiwanMessage = '此座標不在臺灣範圍內，沒有避難所資料';

enum CoordinateParseErrorKind { empty, invalidFormat, outOfTaiwanBounds }

sealed class CoordinateParseResult {
  const CoordinateParseResult();
}

final class CoordinateParseSuccess extends CoordinateParseResult {
  const CoordinateParseSuccess({
    required this.latitude,
    required this.longitude,
  });

  final double latitude;
  final double longitude;

  @override
  bool operator ==(Object other) =>
      other is CoordinateParseSuccess &&
      other.latitude == latitude &&
      other.longitude == longitude;

  @override
  int get hashCode => Object.hash(latitude, longitude);
}

final class CoordinateParseFailure extends CoordinateParseResult {
  const CoordinateParseFailure({required this.kind, required this.message});

  final CoordinateParseErrorKind kind;
  final String message;

  @override
  bool operator ==(Object other) =>
      other is CoordinateParseFailure &&
      other.kind == kind &&
      other.message == message;

  @override
  int get hashCode => Object.hash(kind, message);
}

String formatCoordinatePreview(double latitude, double longitude) {
  final latDir = latitude >= 0 ? '北緯' : '南緯';
  final lonDir = longitude >= 0 ? '東經' : '西經';
  return '→ $latDir ${latitude.abs().toStringAsFixed(4)}°、'
      '$lonDir ${longitude.abs().toStringAsFixed(4)}°';
}

enum _Hemisphere { north, south, east, west }

extension on _Hemisphere {
  bool get isLatitude =>
      this == _Hemisphere.north || this == _Hemisphere.south;

  bool get isNegative => this == _Hemisphere.south || this == _Hemisphere.west;
}

class _ParsedComponent {
  const _ParsedComponent(this.value, this.hemisphere);

  final double value;
  final _Hemisphere? hemisphere;
}

// A single coordinate component: either DMS/DM/D with degree symbol or decimal.
// Supports optional prefix or suffix N/S/E/W, or an explicit +/- sign.
const String _dmsCore =
    r"(?:\d+\s*[°º]\s*\d+\s*['′’]\s*\d+(?:\.\d+)?\s*(?:"
    '"'
    r"|″|”|'')|"
    r"\d+\s*[°º]\s*\d+(?:\.\d+)?\s*['′’]|"
    r'\d+(?:\.\d+)?\s*[°º]|'
    r'\d+(?:\.\d+)?)';

const String _componentBody =
    r'(?:[NSEW]\s*'
    '$_dmsCore'
    r'|[+-]?'
    '$_dmsCore'
    r'(?:\s*[NSEW])?)';

final RegExp _pairPattern = RegExp(
  '^($_componentBody)'
  r'(?:\s*[,，]\s*|\s+)'
  '($_componentBody)\$',
  caseSensitive: false,
);

final RegExp _dmsDetailPattern = RegExp(
  r'^(?:([NSEW])\s*)?([+-])?'
  r"(?:(\d+)\s*[°º]\s*(\d+)\s*['′’]\s*(\d+(?:\.\d+)?)\s*(?:"
  '"'
  r"|″|”|'')|"
  r"(\d+)\s*[°º]\s*(\d+(?:\.\d+)?)\s*['′’]|"
  r'(\d+(?:\.\d+)?)\s*[°º]|'
  r'(\d+(?:\.\d+)?))'
  r'(?:\s*([NSEW]))?$',
  caseSensitive: false,
);

CoordinateParseResult parseTaiwanCoordinate(String rawInput) {
  final trimmed = rawInput.trim();
  if (trimmed.isEmpty) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.empty,
      message: '',
    );
  }

  final pairMatch = _pairPattern.firstMatch(trimmed);
  if (pairMatch == null) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.invalidFormat,
      message: coordinateInvalidFormatMessage,
    );
  }

  final first = _parseComponent(pairMatch.group(1)!);
  final second = _parseComponent(pairMatch.group(2)!);
  if (first == null || second == null) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.invalidFormat,
      message: coordinateInvalidFormatMessage,
    );
  }

  final resolved = _assignLatLon(first, second);
  if (resolved == null) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.invalidFormat,
      message: coordinateInvalidFormatMessage,
    );
  }

  final (latitude, longitude) = resolved;
  if (!latitude.isFinite ||
      !longitude.isFinite ||
      latitude.abs() > 90 ||
      longitude.abs() > 180) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.invalidFormat,
      message: coordinateInvalidFormatMessage,
    );
  }

  if (latitude < taiwanMinLatitude ||
      latitude > taiwanMaxLatitude ||
      longitude < taiwanMinLongitude ||
      longitude > taiwanMaxLongitude) {
    return const CoordinateParseFailure(
      kind: CoordinateParseErrorKind.outOfTaiwanBounds,
      message: coordinateOutOfTaiwanMessage,
    );
  }

  return CoordinateParseSuccess(latitude: latitude, longitude: longitude);
}

_ParsedComponent? _parseComponent(String raw) {
  final match = _dmsDetailPattern.firstMatch(raw.trim());
  if (match == null) return null;

  final prefixHemi = _parseHemisphere(match.group(1));
  final sign = match.group(2);
  final suffixHemi = _parseHemisphere(match.group(10));

  if (prefixHemi != null && suffixHemi != null) return null;
  final hemisphere = prefixHemi ?? suffixHemi;
  if (hemisphere != null && sign != null) return null;

  double? magnitude;
  if (match.group(3) != null) {
    final deg = double.tryParse(match.group(3)!);
    final min = double.tryParse(match.group(4)!);
    final sec = double.tryParse(match.group(5)!);
    if (deg == null || min == null || sec == null) return null;
    if (min >= 60 || sec >= 60) return null;
    magnitude = deg + min / 60.0 + sec / 3600.0;
  } else if (match.group(6) != null) {
    final deg = double.tryParse(match.group(6)!);
    final min = double.tryParse(match.group(7)!);
    if (deg == null || min == null) return null;
    if (min >= 60) return null;
    magnitude = deg + min / 60.0;
  } else if (match.group(8) != null) {
    magnitude = double.tryParse(match.group(8)!);
  } else if (match.group(9) != null) {
    magnitude = double.tryParse(match.group(9)!);
  }

  if (magnitude == null || !magnitude.isFinite) return null;

  final isNegative = sign == '-' || (hemisphere?.isNegative ?? false);
  final signedValue = isNegative ? -magnitude : magnitude;
  return _ParsedComponent(signedValue, hemisphere);
}

_Hemisphere? _parseHemisphere(String? token) {
  if (token == null) return null;
  return switch (token.toUpperCase()) {
    'N' => _Hemisphere.north,
    'S' => _Hemisphere.south,
    'E' => _Hemisphere.east,
    'W' => _Hemisphere.west,
    _ => null,
  };
}

(double, double)? _assignLatLon(
  _ParsedComponent first,
  _ParsedComponent second,
) {
  final firstHemi = first.hemisphere;
  final secondHemi = second.hemisphere;

  if (firstHemi != null && secondHemi != null) {
    if (firstHemi.isLatitude == secondHemi.isLatitude) return null;
    return firstHemi.isLatitude
        ? (first.value, second.value)
        : (second.value, first.value);
  }
  if (firstHemi != null) {
    return firstHemi.isLatitude
        ? (first.value, second.value)
        : (second.value, first.value);
  }
  if (secondHemi != null) {
    return secondHemi.isLatitude
        ? (second.value, first.value)
        : (first.value, second.value);
  }

  // No hemisphere tags: if the first number looks like a longitude (> 90, <= 180)
  // and the second looks like a latitude (<= 90), swap them.
  if (first.value.abs() > 90 &&
      first.value.abs() <= 180 &&
      second.value.abs() <= 90) {
    return (second.value, first.value);
  }
  return (first.value, second.value);
}
