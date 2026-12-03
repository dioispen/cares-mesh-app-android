import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/services/coordinate_parser.dart';
import 'package:flutter_ui/services/geo_distance.dart';

void main() {
  group('parseTaiwanCoordinate', () {
    CoordinateParseSuccess expectSuccess(
      String input, {
      required double lat,
      required double lon,
      double tolerance = 1e-4,
    }) {
      final result = parseTaiwanCoordinate(input);
      expect(
        result,
        isA<CoordinateParseSuccess>(),
        reason: 'Expected success for "$input", got $result',
      );
      final success = result as CoordinateParseSuccess;
      expect(success.latitude, closeTo(lat, tolerance));
      expect(success.longitude, closeTo(lon, tolerance));
      return success;
    }

    void expectFailure(String input, CoordinateParseErrorKind kind) {
      final result = parseTaiwanCoordinate(input);
      expect(
        result,
        isA<CoordinateParseFailure>(),
        reason: 'Expected failure for "$input", got $result',
      );
      final failure = result as CoordinateParseFailure;
      expect(failure.kind, kind, reason: 'Input: "$input" -> ${failure.message}');
    }

    test('parses decimal degrees with ASCII comma, full-width comma, and space', () {
      expectSuccess('25.033, 121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033,121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('  25.033 , 121.5654  ', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033，121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033， 121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033 121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033   121.5654', lat: 25.033, lon: 121.5654);
      expectSuccess('+25.033, +121.5654', lat: 25.033, lon: 121.5654);
    });

    test('automatically swaps longitude-first Taiwan coordinates', () {
      expectSuccess('121.5654, 25.033', lat: 25.033, lon: 121.5654);
      expectSuccess('121.5654，25.033', lat: 25.033, lon: 121.5654);
      expectSuccess('121.5654 25.033', lat: 25.033, lon: 121.5654);
      expectSuccess('118.3225, 24.4367', lat: 24.4367, lon: 118.3225);
    });

    test('parses DMS with seconds and ASCII, prime, and curly quote variants', () {
      // 25°01'58.8" = 25 + 1/60 + 58.8/3600 = 25.0330
      // 121°33'55.4" = 121 + 33/60 + 55.4/3600 = 121.565388...
      expectSuccess(
        '25°01\'58.8"N 121°33\'55.4"E',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '25°01′58.8″N 121°33′55.4″E',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '25°01’58.8”N 121°33’55.4”E',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '25° 01\' 58.8" N, 121° 33\' 55.4" E',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '25°01\'58.8\'\'N 121°33\'55.4\'\'E',
        lat: 25.033,
        lon: 121.5654,
      );
    });

    test('parses DMS with prefix/suffix hemispheres, swapped order, and omitted seconds or minutes', () {
      expectSuccess(
        'N25°01\'58.8" E121°33\'55.4"',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        'N 25°01\'58.8", E 121°33\'55.4"',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '121°33\'55.4"E 25°01\'58.8"N',
        lat: 25.033,
        lon: 121.5654,
      );
      expectSuccess(
        '25°01.98\'N 121°33.92\'E',
        lat: 25.033,
        lon: 121.5653,
      );
      expectSuccess(
        '25°02\'N 121°34\'E',
        lat: 25 + 2 / 60,
        lon: 121 + 34 / 60,
      );
      expectSuccess('25.033°N, 121.5654°E', lat: 25.033, lon: 121.5654);
      expectSuccess('25.033n 121.5654e', lat: 25.033, lon: 121.5654);
      expectSuccess('25°01\'58.8" 121°33\'55.4"', lat: 25.033, lon: 121.5654);
      expectSuccess('121°33\'55.4" 25°01\'58.8"', lat: 25.033, lon: 121.5654);
    });

    test('accepts points on Taiwan + Penghu + Kinmen + Matsu boundaries', () {
      expectSuccess('21.5, 118.0', lat: 21.5, lon: 118.0);
      expectSuccess('26.5, 122.5', lat: 26.5, lon: 122.5);
      // Penghu, Kinmen, Matsu
      expectSuccess('23.5711, 119.5793', lat: 23.5711, lon: 119.5793);
      expectSuccess('24.4367, 118.3225', lat: 24.4367, lon: 118.3225);
      expectSuccess('26.1506, 119.9499', lat: 26.1506, lon: 119.9499);
    });

    test('rejects valid WGS84 coordinates outside Taiwan bounds', () {
      expectFailure('35.6762, 139.6503', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('-25.033, 121.5654', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('25°01\'58.8"S 121°33\'55.4"E', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('25°01\'58.8"N 121°33\'55.4"W', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('21.49, 121.5', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('26.51, 121.5', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('25.0, 117.99', CoordinateParseErrorKind.outOfTaiwanBounds);
      expectFailure('25.0, 122.51', CoordinateParseErrorKind.outOfTaiwanBounds);
      final failure =
          parseTaiwanCoordinate('35.6762, 139.6503') as CoordinateParseFailure;
      expect(failure.message, '此座標不在臺灣範圍內，沒有避難所資料');
    });

    test('rejects TWD97 TM2-looking input as invalid format', () {
      expectFailure('306000, 2770000', CoordinateParseErrorKind.invalidFormat);
      expectFailure('306000 2770000', CoordinateParseErrorKind.invalidFormat);
      expectFailure('306000.5, 2770000.2', CoordinateParseErrorKind.invalidFormat);
      final failure =
          parseTaiwanCoordinate('306000, 2770000') as CoordinateParseFailure;
      expect(failure.message, contains('無法辨識的座標格式'));
    });

    test('rejects empty, malformed, and garbage input', () {
      expectFailure('', CoordinateParseErrorKind.empty);
      expectFailure('   ', CoordinateParseErrorKind.empty);
      expectFailure('台北101', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25.033', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25.033, abc', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25.033, 121.5654, 10', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25°60\'00"N 121°33\'00"E', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25°01\'60"N 121°33\'00"E', CoordinateParseErrorKind.invalidFormat);
      expectFailure('25°01\'58.8"N 121°33\'55.4"N', CoordinateParseErrorKind.invalidFormat);
      expectFailure('-25°01\'58.8"N 121°33\'55.4"E', CoordinateParseErrorKind.invalidFormat);
      expectFailure('95.0, 121.5654', CoordinateParseErrorKind.invalidFormat);
    });

    test('formats coordinate preview text', () {
      expect(
        formatCoordinatePreview(25.033, 121.5654),
        '→ 北緯 25.0330°、東經 121.5654°',
      );
    });
  });

  group('formatDistanceMeters', () {
    test('formats meters under 1 km and kilometers at or above 1 km', () {
      expect(formatDistanceMeters(0), '0 公尺');
      expect(formatDistanceMeters(349.6), '350 公尺');
      expect(formatDistanceMeters(999.4), '999 公尺');
      expect(formatDistanceMeters(1000), '1.0 公里');
      expect(formatDistanceMeters(1520), '1.5 公里');
      expect(formatDistanceMeters(16700), '16.7 公里');
    });
  });
}
