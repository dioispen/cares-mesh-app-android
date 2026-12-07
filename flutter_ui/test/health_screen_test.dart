import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/models/health_report.dart' show statusUndeclared;
import 'package:flutter_ui/models/user.dart';
import 'package:flutter_ui/protocol/ble_packet_decoder.dart';
import 'package:flutter_ui/screens/health_screen.dart';
import 'package:flutter_ui/services/health_report_publisher.dart';
import 'package:flutter_ui/services/mutual_aid_task_board.dart';
import 'package:flutter_ui/services/mutual_aid_tasks.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'support/in_memory_health_report_store.dart';
import 'support/in_memory_mutual_aid_task_store.dart';

/// Rescuer 按下任務按鈕時手機的時鐘（[MutualAidTaskBoard] 的 `now`）。
final _pressedAt = DateTime.utc(2023, 11, 15, 1, 2, 3);

final _user = AppUser(
  id: 'me',
  name: '我',
  phone: '0912345678',
  area: '台北市中正區',
  emergencyContactName: '王大明',
  emergencyContactPhone: '0987654321',
  emergencyContactRelation: '父親',
  registeredAt: DateTime(2024),
);

/// 載入中的轉圈不會停，pumpAndSettle 等不到：跑完分頁與底部面板的動畫就好。
Future<void> animate(WidgetTester tester) async {
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 500));
}

/// 版本 4 Health Report payload（帶 keyId 0 的 369 bytes Admin Envelope）。
List<int> _v4Payload(
  int handleByte,
  int statusByte, {
  bool sos = false,
  (int, int)? location,
  int secs = 0x6553F100,
}) {
  List<int> int32(int v) => [(v >> 24) & 0xFF, (v >> 16) & 0xFF, (v >> 8) & 0xFF, v & 0xFF];
  return [
    0x04,
    handleByte, handleByte, handleByte, handleByte, handleByte, handleByte,
    statusByte,
    (sos ? 0x01 : 0x00) | (location != null ? 0x02 : 0x00),
    if (location != null) ...[...int32(location.$1), ...int32(location.$2)],
    ...int32(secs),
    ...List<int>.filled(HealthReportPayload.adminEnvelopeBytes, 0),
  ];
}

/// 互救任務分頁：Firestore 與 BLE 兩路任務怎麼出現在畫面上。送出與任務規則各自有 module 的測試。
void main() {
  late InMemoryMutualAidTaskStore tasks;
  late StreamController<Map<String, dynamic>> events;
  late MutualAidTaskBoard board;
  late HealthReportPublisher publisher;

  setUp(() {
    SharedPreferences.setMockInitialValues({'app_user': jsonEncode(_user.toJson())});
    tasks = InMemoryMutualAidTaskStore();
    events = StreamController.broadcast();
    board = MutualAidTaskBoard(
      store: tasks,
      progressStore: InMemoryBleTaskProgressStore(),
      events: () => events.stream,
      ownHandle: () async => 'aaaaaaaaaaaa',
      decode: (bytes) async => HealthReportPayload.decode(bytes),
      signedInUid: () => 'me',
      now: () => _pressedAt,
    );
    publisher = HealthReportPublisher(
      store: InMemoryHealthReportStore(),
      broadcast: ({
        required reporterHandle,
        required status,
        required lat,
        required lng,
        required sos,
        required reportTime,
        required adminEnvelope,
      }) async {},
    );
    // 正式環境由 main.dart 在 app 啟動時開始收。
    board.startCollecting();
  });

  tearDown(() => events.close());

  Future<void> openMutualAidTab(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(
        home: HealthScreen(publisher: publisher, taskBoard: board),
      ),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    await tester.tap(find.textContaining('互救任務'));
    await animate(tester);
  }

  Future<void> settle(WidgetTester tester) async {
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await animate(tester);
  }

  testWidgets('第一批任務還沒到時說載入中，不說附近沒有人需要協助', (tester) async {
    await openMutualAidTab(tester);

    expect(find.text('載入附近的求助任務…'), findsOneWidget);
    expect(find.text('附近目前無求助任務'), findsNothing);
  });

  testWidgets('讀取被規則擋下時說是權限問題', (tester) async {
    await openMutualAidTab(tester);

    tasks.pushReportsError(const TaskAccessDenied());
    await settle(tester);

    expect(find.text('你的帳號目前沒有權限查看互救任務清單'), findsOneWidget);
  });

  testWidgets('Firestore 的任務列出名字；BLE 收到的列成匿名回報', (tester) async {
    await openMutualAidTab(tester);

    tasks.pushReports([
      (id: 'alice', data: {'reporterId': 'alice', 'name': '陳小美', 'status': '重傷', 'reportTime': '2026-01-01T00:00:00Z'}),
    ]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x01),
    });
    await settle(tester);

    expect(find.text('陳小美'), findsOneWidget);
    expect(find.text('匿名回報 bbbb'), findsOneWidget);
    // 兩筆都看得出回報有多舊。
    expect(find.textContaining('天前'), findsNWidgets(2));
  });

  // #166 / MESH_GATEWAY.md 第 8.5 節：回填後的 health_reports 與同筆 BLE 回報在畫面上只列一筆，
  // 並顯示帶入的 task/current 進度。
  testWidgets('依契約格式回填的 health_reports 與對應的 BLE 回報在清單上合併成一筆，並顯示帶入的進度', (tester) async {
    await openMutualAidTab(tester);

    const uid = 'u1a2b3c4d5e6f7g8h9i0j1k2l3m4';
    tasks.pushReports([
      (
        id: uid,
        data: {
          'id': '550e8400-e29b-41d4-a716-446655440000',
          'reporterId': uid,
          'name': '陳小明',
          'area': '台北市大安區仁愛里',
          'status': '重傷',
          'sos': true,
          'lat': 25.033,
          'lng': 121.5654,
          'reportTime': '2023-11-14T22:13:20Z',
          'description': '大量出血、擦傷',
          'survey': {
            'mobility': '需要協助才能移動',
            'location': '家中',
            'companions': 3,
            'housing': '輕微損壞，仍可居住',
            'needs': ['飲用水', '醫療協助'],
          },
          'taskStatus': 'accepted',
          'helperId': 'me',
        },
      ),
    ]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x02, sos: true, location: (250330000, 1215654000), secs: 1700000000),
    });
    await settle(tester);

    // 合併後不再出現待救援的匿名 BLE 任務，而是歸在「進行中」。
    expect(find.text('匿名回報 bbbb'), findsNothing);
    expect(find.text('目前沒有待救援的求助'), findsOneWidget);

    await tester.tap(find.text('進行中'));
    await animate(tester);

    expect(find.text('陳小明'), findsOneWidget);
    expect(find.text('匿名回報 bbbb'), findsNothing);
    expect(find.text('協助中'), findsOneWidget);
  });

  testWidgets('接下 BLE 任務後切到進行中，並寫入 mesh 任務進度', (tester) async {
    await openMutualAidTab(tester);
    tasks.pushReports([]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x02),
    });
    await settle(tester);

    await tester.tap(find.text('匿名回報 bbbb'));
    await animate(tester);
    await tester.ensureVisible(find.text('前往協助'));
    await tester.tap(find.text('前往協助'));
    await settle(tester);

    expect(find.text('協助中'), findsOneWidget);
    expect(tasks.updates, isEmpty, reason: 'BLE 任務不寫 health_reports');
    expect(tasks.meshUpdates, [
      (
        reporterHandle: 'bbbbbbbbbbbb',
        status: TaskStatus.accepted,
        helperId: 'me',
        reportTime: DateTime.fromMillisecondsSinceEpoch(0x6553F100 * 1000, isUtc: true),
        acceptedAt: _pressedAt,
        doneAt: null,
      ),
    ]);
  });

  testWidgets('離線接下 BLE 任務立刻切到進行中；稍後寫入被規則擋下時提示 Rescuer', (tester) async {
    final pending = Completer<void>();
    tasks.pendingMeshUpdate = pending;
    await openMutualAidTab(tester);
    tasks.pushReports([]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x02),
    });
    await settle(tester);

    await tester.tap(find.text('匿名回報 bbbb'));
    await animate(tester);
    await tester.ensureVisible(find.text('前往協助'));
    await tester.tap(find.text('前往協助'));
    await settle(tester);

    // 寫入還在佇列裡，畫面已不阻塞地切到進行中。
    expect(find.text('協助中'), findsOneWidget);

    // 連上網後被規則擋下（例如別人先接走了）。
    pending.completeError(const TaskAccessDenied());
    await settle(tester);

    expect(find.textContaining('匿名回報 bbbb'), findsWidgets);
    expect(find.textContaining('可能已被其他夥伴先接走'), findsOneWidget);
  });

  testWidgets('BLE 任務進度寫入發生一般錯誤時提示同步失敗', (tester) async {
    tasks.meshUpdateError = StateError('unavailable');
    await openMutualAidTab(tester);
    tasks.pushReports([]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x02),
    });
    await settle(tester);

    await tester.tap(find.text('匿名回報 bbbb'));
    await animate(tester);
    await tester.ensureVisible(find.text('前往協助'));
    await tester.tap(find.text('前往協助'));
    await settle(tester);

    expect(find.textContaining('任務進度同步失敗'), findsOneWidget);
  });

  testWidgets('頁面關著時收到的回報，打開時看得到；先前收到的也還在', (tester) async {
    await openMutualAidTab(tester);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xBB, 0x02),
    });
    await settle(tester);

    await tester.pumpWidget(const SizedBox());
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      'payload': _v4Payload(0xCC, 0x02),
    });
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await openMutualAidTab(tester);

    expect(find.text('匿名回報 bbbb'), findsOneWidget);
    expect(find.text('匿名回報 cccc'), findsOneWidget);
  });

  testWidgets('讀本機帳號失敗時，任務清單照樣載入', (tester) async {
    SharedPreferences.setMockInitialValues({'app_user': 'not json'});
    // 解析失敗本身沒有被畫面接住（既有行為）；這裡要確認的是清單不會因此卡在載入中。
    final errors = <Object>[];
    await runZonedGuarded(
      () => tester.pumpWidget(
        MaterialApp(
          home: HealthScreen(publisher: publisher, taskBoard: board),
        ),
      ),
      (error, _) => errors.add(error),
    );
    await tester.runAsync(() => Future<void>.delayed(const Duration(milliseconds: 50)));
    await tester.pump();
    await tester.tap(find.textContaining('互救任務'));
    await animate(tester);
    expect(errors, [isFormatException]);

    tasks.pushReports([]);
    await settle(tester);

    expect(find.text('附近目前無求助任務'), findsOneWidget);
  });

  // 窄螢幕（360 dp）：SOS、傷勢、協助中與藍牙圖示並排時，整列不能溢出。
  void useNarrowScreen(WidgetTester tester) {
    tester.view.physicalSize = const Size(360, 780);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(tester.view.reset);
  }

  testWidgets('傷勢不明的 SOS 任務接下後，任務列不重複 SOS 標籤，窄螢幕也不溢出', (tester) async {
    useNarrowScreen(tester);
    await openMutualAidTab(tester);
    tasks.pushReports([]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      // Status 3（未宣告）、flags bit0（SOS），沒有位置。
      'payload': _v4Payload(0xBB, 0x03, sos: true),
    });
    await settle(tester);

    expect(find.text('傷勢不明'), findsOneWidget);
    expect(find.text('未宣告'), findsNothing);
    expect(find.text('SOS'), findsNothing, reason: '左邊的圖示已經是 SOS');

    await tester.tap(find.text('匿名回報 bbbb'));
    await animate(tester);
    await tester.ensureVisible(find.text('前往協助'));
    await tester.tap(find.text('前往協助'));
    await settle(tester);

    expect(find.text('協助中'), findsOneWidget);
    expect(find.text('傷勢不明'), findsOneWidget);
    expect(find.text('SOS'), findsNothing);
    expect(tester.takeException(), isNull);
  });

  testWidgets('重傷的 SOS 任務接下後，SOS、重傷、協助中與藍牙圖示在窄螢幕放不下時換行，不溢出', (tester) async {
    useNarrowScreen(tester);
    await openMutualAidTab(tester);
    tasks.pushReports([]);
    events.add({
      'type': 'packet',
      'packetType': BlePacketType.healthReport,
      // Status 2（重傷）、flags bit0（SOS），沒有位置。
      'payload': _v4Payload(0xBB, 0x02, sos: true),
    });
    await settle(tester);

    await tester.tap(find.text('匿名回報 bbbb'));
    await animate(tester);
    await tester.ensureVisible(find.text('前往協助'));
    await tester.tap(find.text('前往協助'));
    await settle(tester);

    expect(find.text('協助中'), findsOneWidget);
    expect(find.text('SOS'), findsOneWidget);
    expect(find.text('重傷'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('有說明傷勢的 SOS 任務仍然標出 SOS', (tester) async {
    useNarrowScreen(tester);
    await openMutualAidTab(tester);
    tasks.pushReports([
      (
        id: 'alice',
        data: {'reporterId': 'alice', 'name': '陳小美', 'status': '重傷', 'sos': true, 'reportTime': '2026-01-01T00:00:00Z'},
      ),
    ]);
    await settle(tester);

    expect(find.text('SOS'), findsOneWidget);
    expect(find.text('重傷'), findsOneWidget);
    expect(tester.takeException(), isNull);
  });

  testWidgets('自己舉著 SOS、沒說明傷勢時，我的狀態寫「傷勢不明」而不是「未宣告」', (tester) async {
    SharedPreferences.setMockInitialValues({
      'app_user': jsonEncode(_user.toJson()),
      'health_status:me': statusUndeclared,
    });
    await tester.pumpWidget(
      MaterialApp(
        home: HealthScreen(publisher: publisher, taskBoard: board),
      ),
    );
    await settle(tester);

    expect(find.text('傷勢不明'), findsOneWidget);
    expect(find.text('未宣告'), findsNothing);
  });
}
