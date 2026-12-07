import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/bridge/bitchat_bridge.dart';
import 'package:flutter_ui/models/admin_envelope_fields.dart';
import 'package:flutter_ui/models/health_survey.dart';

/// `BitchatBridge.sendHealthReport` tells its caller when the Health Report did not go out over
/// the mesh, instead of pretending it did, and sends the exact Broadcast Tier + Admin Envelope
/// keys Kotlin's `HealthReportBridgeMap` expects.
void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  const channel = MethodChannel('com.bitchat/bridge/methods');
  final messenger = TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;

  const fullEnvelope = AdminEnvelopeFields(
    uid: 'uid-alice-1234',
    name: '陳小明',
    area: '台北市大安區',
    phone: '0912-345-678',
    bloodType: 'O 型',
    medicalInfo: '高血壓',
    emergencyContactName: '陳大明',
    emergencyContactPhone: '0987-654-321',
    emergencyContactRelation: '父親',
    survey: HealthSurvey(
      injuries: ['擦傷', '大量出血'],
      mobility: '需要協助才能移動',
      location: '家中',
      companions: 2,
      housing: '輕微損壞，仍可居住',
      needs: ['飲用水', '醫療協助'],
      vulnerable: ['長者', '寵物'],
      selfVulnerable: ['慢性病患'],
      notes: '  需要每日服用的藥  ',
    ),
  );

  Future<void> send({
    bool sos = false,
    AdminEnvelopeFields adminEnvelope = fullEnvelope,
  }) => BitchatBridge.sendHealthReport(
    reporterHandle: 'abcdef012345',
    status: '重傷',
    lat: 23.97,
    lng: 120.97,
    sos: sos,
    reportTime: DateTime.utc(2023, 11, 14, 22, 13, 20, 123),
    adminEnvelope: adminEnvelope,
  );

  Future<List<MethodCall>> recordCalls(Future<void> Function() action) async {
    final calls = <MethodCall>[];
    messenger.setMockMethodCallHandler(channel, (call) async {
      calls.add(call);
      return true;
    });
    await action();
    return calls;
  }

  tearDown(() => messenger.setMockMethodCallHandler(channel, null));

  test('hands Broadcast Tier and Admin Envelope plaintext fields to native and completes once taken', () async {
    final calls = await recordCalls(send);

    expect(calls.single.method, 'sendHealthReport');
    expect(calls.single.arguments, {
      'reporterHandle': 'abcdef012345',
      'status': '重傷',
      'lat': 23.97,
      'lng': 120.97,
      'sos': false,
      // 後端寫的是同一個時間，原生端不另取時鐘（ADR-0010）
      'reportTimeMs': 1700000000123,
      'adminEnvelope': {
        'uid': 'uid-alice-1234',
        'name': '陳小明',
        'area': '台北市大安區',
        'phone': '0912-345-678',
        'bloodType': 'O 型',
        'medicalInfo': '高血壓',
        'emergencyContactName': '陳大明',
        'emergencyContactPhone': '0987-654-321',
        'emergencyContactRelation': '父親',
        'survey': {
          'injuries': ['擦傷', '大量出血'],
          'mobility': '需要協助才能移動',
          'location': '家中',
          'companions': 2,
          'housing': '輕微損壞，仍可居住',
          'needs': ['飲用水', '醫療協助'],
          'vulnerable': ['長者', '寵物'],
          'selfVulnerable': ['慢性病患'],
          // 去掉前後空白（對齊後端 toSensitiveMap），但不預先截斷
          'notes': '需要每日服用的藥',
        },
      },
    });
  });

  test('carries the SOS mark and supports no survey or signed-out empty uid', () async {
    final calls = await recordCalls(
      () => send(
        sos: true,
        adminEnvelope: const AdminEnvelopeFields(uid: null, name: '陳小明', survey: null),
      ),
    );

    final args = calls.single.arguments as Map;
    expect(args['sos'], isTrue);
    final envelope = args['adminEnvelope'] as Map;
    expect(envelope['uid'], isNull);
    expect(envelope['name'], '陳小明');
    expect(envelope['survey'], isNull);
  });

  test('passes raw overlong profile fields and trimmed raw notes so Kotlin truncates and sets bit2', () async {
    final overlongName = '一二三四五六七八九';
    final overlongNotes = '  ${'說' * 30}  ';
    final calls = await recordCalls(
      () => send(
        adminEnvelope: AdminEnvelopeFields(
          uid: 'uid-1',
          name: overlongName,
          survey: HealthSurvey(notes: overlongNotes),
        ),
      ),
    );

    final envelope = (calls.single.arguments as Map)['adminEnvelope'] as Map;
    expect(envelope['name'], overlongName);
    expect((envelope['survey'] as Map)['notes'], '說' * 30);
  });

  test('sends exactly the fields the native side reads across top-level, adminEnvelope and survey maps', () async {
    // flutter test 的工作目錄是 flutter_ui/，../app 是同一份 checkout 的 Kotlin 端。
    final kotlin = File('../app/src/main/java/com/bitchat/android/flutter/HealthReportBridgeMap.kt')
        .readAsStringSync();
    final nativeTopKeys = {for (final m in RegExp(r'map\["(\w+)"\]').allMatches(kotlin)) m.group(1)!};
    final nativeEnvelopeKeys = {for (final m in RegExp(r'envelope\["(\w+)"\]').allMatches(kotlin)) m.group(1)!};
    final nativeSurveyKeys = {for (final m in RegExp(r'survey\["(\w+)"\]').allMatches(kotlin)) m.group(1)!};

    final calls = await recordCalls(send);
    final args = calls.single.arguments as Map;
    final envelope = args['adminEnvelope'] as Map;
    final survey = envelope['survey'] as Map;

    expect(args.keys.toSet(), nativeTopKeys);
    expect(envelope.keys.toSet(), nativeEnvelopeKeys);
    expect(survey.keys.toSet(), nativeSurveyKeys);
  });

  test('a native error is passed on, with its code', () async {
    messenger.setMockMethodCallHandler(channel, (call) async {
      throw PlatformException(code: HealthReportErrors.serviceNotReady, message: 'Mesh service is not running');
    });

    await expectLater(
      send(),
      throwsA(isA<PlatformException>().having((e) => e.code, 'code', HealthReportErrors.serviceNotReady)),
    );
  });

  test('without a native mesh the caller learns nothing was broadcast', () async {
    await expectLater(send(), throwsA(isA<MissingPluginException>()));
  });
}
