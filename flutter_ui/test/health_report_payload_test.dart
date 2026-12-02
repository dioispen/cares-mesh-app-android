import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/protocol/ble_packet_decoder.dart';

void main() {
  // 跨端共用的固定測試 Admin Envelope —— 與 app/.../protocol/DisasterReportTest.kt 相同。
  final envelopeKey1 = List<int>.generate(
    HealthReportPayload.adminEnvelopeBytes,
    (i) => i == 0 ? 0x01 : (i * 37 + 11) & 0xFF,
  );
  final envelopeKey0 = List<int>.generate(
    HealthReportPayload.adminEnvelopeBytes,
    (i) => i == 0 ? 0x00 : (i * 53 + 7) & 0xFF,
  );

  // 跨端權威向量 —— 與 app/.../protocol/DisasterReportTest.kt 的 vectorBytes 相同。
  // version=4, handle=abcdef012345, status=重傷(2), flags=SOS|有位置,
  // lat=25.0330000（250330000）, lng=121.5654000（1215654000）, reportTime=1_700_000_000 秒,
  // adminEnvelope=envelopeKey1（369 bytes），總長 390 bytes。
  final vector = <int>[
    0x04,
    0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45,
    0x02,
    0x03, // flags: SOS | 有位置
    0x0E, 0xEB, 0xBB, 0x90, // 250330000
    0x48, 0x75, 0x68, 0x70, // 1215654000
    0x65, 0x53, 0xF1, 0x00, // 1700000000 秒
    ...envelopeKey1,
  ];

  // 同上但沒有 SOS（DisasterReportTest.kt 的 vectorNoSosBytes）。
  final vectorNoSos = [...vector]..[8] = 0x02;

  // 同上有位置但使用 keyId 0 的 Admin Envelope（vectorKey0WithLocationBytes，390 bytes）。
  final vectorKey0WithLocation = <int>[
    ...vector.sublist(0, 21),
    ...envelopeKey0,
  ];

  // version=4, status=未宣告(3), flags=SOS, 沒有位置, adminEnvelope=envelopeKey0（vectorUndeclaredSosBytes，382 bytes）。
  final vectorUndeclaredSos = <int>[
    0x04,
    0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45,
    0x03,
    0x01,
    0x65, 0x53, 0xF1, 0x00,
    ...envelopeKey0,
  ];

  // 負的經緯度：status=輕傷, lat=-33.8688, lng=-151.2093（vectorNegativeBytes）。
  final vectorNegative = <int>[
    0x04,
    0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45,
    0x01,
    0x02,
    0xEB, 0xD0, 0x08, 0x00,
    0xA5, 0xDF, 0x4A, 0xB8,
    0x65, 0x53, 0xF1, 0x00,
    ...envelopeKey1,
  ];

  test('decodes the authoritative version-4 vector with location and Admin Envelope', () {
    final p = HealthReportPayload.decode(vector)!;
    expect(p.reporterHandle, 'abcdef012345');
    expect(p.status, '重傷');
    expect(p.sos, isTrue);
    expect((p.latE7, p.lngE7), (250330000, 1215654000));
    expect((p.lat, p.lng), (25.0330, 121.5654));
    expect(p.reportTime.millisecondsSinceEpoch, 1700000000000);
    expect(p.adminEnvelope, orderedEquals(envelopeKey1));
  });

  test('decodes keyId 0 Admin Envelope with location verbatim', () {
    final p = HealthReportPayload.decode(vectorKey0WithLocation)!;
    expect(p.reporterHandle, 'abcdef012345');
    expect(p.status, '重傷');
    expect((p.latE7, p.lngE7), (250330000, 1215654000));
    expect(p.adminEnvelope[0], 0x00);
    expect(p.adminEnvelope, orderedEquals(envelopeKey0));
  });

  test('negative coordinates keep their sign', () {
    final p = HealthReportPayload.decode(vectorNegative)!;
    expect(p.status, '輕傷');
    expect((p.latE7, p.lngE7), (-338688000, -1512093000));
    expect((p.lat, p.lng), (-33.8688, -151.2093));
    expect(p.adminEnvelope, orderedEquals(envelopeKey1));
  });

  test('without SOS only the location flag is set', () {
    final p = HealthReportPayload.decode(vectorNoSos)!;
    expect(p.status, '重傷');
    expect(p.sos, isFalse);
    expect(p.latE7, 250330000);
    expect(p.adminEnvelope, orderedEquals(envelopeKey1));
  });

  test('未宣告 with SOS, no location, and keyId 0 Admin Envelope', () {
    final p = HealthReportPayload.decode(vectorUndeclaredSos)!;
    expect(p.status, '未宣告');
    expect(p.sos, isTrue);
    expect((p.latE7, p.lngE7, p.lat, p.lng), (null, null, null, null));
    expect(p.adminEnvelope[0], 0x00);
    expect(p.adminEnvelope, orderedEquals(envelopeKey0));
  });

  test('reserved flag bits are ignored, only bit0 and bit1 count', () {
    expect(HealthReportPayload.decode([...vector]..[8] = 0xFF)!.sos, isTrue);
    expect(HealthReportPayload.decode([...vector]..[8] = 0xFE)!.sos, isFalse);
    expect(HealthReportPayload.decode([...vectorUndeclaredSos]..[8] = 0xFD)!.latE7, isNull);
  });

  test('rejects 未宣告 without SOS and 安全 with SOS (ADR-0004)', () {
    expect(HealthReportPayload.decode([...vectorUndeclaredSos]..[8] = 0x00), isNull);
    expect(HealthReportPayload.decode([...vector]..[7] = 0x00), isNull);
  });

  test('vector sizes match the version-4 spec', () {
    // ADMIN_ENVELOPE_V1.md 第 3 節：有位置 390 bytes，沒有位置 382 bytes
    expect(HealthReportPayload.adminEnvelopeBytes, 369);
    expect(HealthReportPayload.minEncodedSize, 382);
    expect(HealthReportPayload.maxEncodedSize, 390);
    expect(vector.length, 390);
    expect(vectorUndeclaredSos.length, 382);
  });

  test('carries no name or contact details — handle is opaque hex', () {
    final p = HealthReportPayload.decode(vector)!;
    expect(p.reporterHandle, matches(RegExp(r'^[0-9a-f]{12}$')));
    // 型別上就沒有 name / phone / bloodType / description 欄位
  });

  test('rejects unknown payload versions, including version 3 and geohash versions (ADR-0015)', () {
    for (final version in const [0x00, 0x01, 0x02, 0x03, 0x05, 0xFF]) {
      expect(HealthReportPayload.decode([...vector]..[0] = version), isNull, reason: 'version $version');
    }
  });

  test('rejects version 3 and older geohash reports from un-upgraded devices', () {
    const handle = [0xAB, 0xCD, 0xEF, 0x01, 0x23, 0x45];
    const time = [0x65, 0x53, 0xF1, 0x00];
    final geohash = 'wsqqqm'.codeUnits;
    final v3WithLocation = [...vector.sublist(0, 21)]..[0] = 0x03;
    final v3WithoutLocation = [...vectorUndeclaredSos.sublist(0, 13)]..[0] = 0x03;
    expect(HealthReportPayload.decode(v3WithLocation), isNull);
    expect(HealthReportPayload.decode(v3WithoutLocation), isNull);
    expect(HealthReportPayload.decode([0x02, ...handle, 0x02, 0x01, 0x06, ...geohash, ...time]), isNull);
    expect(HealthReportPayload.decode([0x02, ...handle, 0x03, 0x01, 0x00, ...time]), isNull);
    expect(HealthReportPayload.decode([0x01, ...handle, 0x02, 0x06, ...geohash, ...time]), isNull);
  });

  test('rejects a length that disagrees with the flags or wrong Admin Envelope length', () {
    expect(HealthReportPayload.decode([...vectorUndeclaredSos]..[8] = 0x03), isNull);
    expect(HealthReportPayload.decode([...vector]..[8] = 0x01), isNull);
    expect(HealthReportPayload.decode([...vector, 0x00]), isNull);
    expect(HealthReportPayload.decode([...vectorUndeclaredSos, 0x00]), isNull);
    expect(HealthReportPayload.decode(vector.sublist(0, vector.length - 1)), isNull);
    expect(HealthReportPayload.decode(vectorUndeclaredSos.sublist(0, vectorUndeclaredSos.length - 1)), isNull);
    // 版本 4 但少了 Admin Envelope
    expect(HealthReportPayload.decode(vector.sublist(0, 21)), isNull);
    expect(HealthReportPayload.decode(vectorUndeclaredSos.sublist(0, 13)), isNull);
  });

  test('rejects coordinates outside the globe', () {
    // 900000001 = 0x35A4E901；-1800000001 = 0x94B62DFF
    expect(HealthReportPayload.decode([...vector]..setRange(9, 13, [0x35, 0xA4, 0xE9, 0x01])), isNull);
    expect(HealthReportPayload.decode([...vector]..setRange(13, 17, [0x94, 0xB6, 0x2D, 0xFF])), isNull);
  });

  test('rejects truncated / junk payload', () {
    expect(HealthReportPayload.decode([0x04, 0x02, 0x03]), isNull);
    expect(HealthReportPayload.decode(const []), isNull);
  });

  test('coordinateToE7 rounds like the native side, ties toward positive infinity', () {
    expect(coordinateToE7(25.03300004), 250330000);
    expect(coordinateToE7(25.03300006), 250330001);
    expect(coordinateToE7(-25.03300004), -250330000);
    expect(coordinateToE7(-25.03300006), -250330001);
    // 解碼出來的座標換回去就是線路上的整數
    final p = HealthReportPayload.decode(vector)!;
    expect((coordinateToE7(p.lat!), coordinateToE7(p.lng!)), (p.latE7, p.lngE7));
  });

  test('toBroadcastReport drops every Detail Tier field and keeps the SOS and the precise location', () {
    final r = HealthReportPayload.decode(vector)!.toBroadcastReport();
    expect(r.reporterHandle, 'abcdef012345');
    expect(r.status, '重傷');
    expect(r.sos, isTrue);
    expect((r.lat, r.lng), (25.0330, 121.5654));
  });
}
