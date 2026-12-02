import 'dart:async';

import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/protocol/ble_packet_decoder.dart';
import 'package:flutter_ui/services/mutual_aid_task_board.dart';
import 'package:flutter_ui/services/mutual_aid_tasks.dart';

import 'support/in_memory_mutual_aid_task_store.dart';

const _myHandle = 'aaaaaaaaaaaa';

/// Health Report payload（版本 4），格式見 `health_report_payload_test.dart` 的權威向量。
/// [location] 是線路上的座標（1e-7 度）；預設是台北 101 附近。
List<int> _payload({
  required String handle,
  int status = 2,
  bool sos = false,
  (int, int)? location = (250330000, 1215654000),
  int secs = 1700000000,
}) => [
  0x04,
  for (var i = 0; i < 12; i += 2) int.parse(handle.substring(i, i + 2), radix: 16),
  status,
  (sos ? 0x01 : 0x00) | (location != null ? 0x02 : 0x00),
  if (location != null) ...[..._int32(location.$1), ..._int32(location.$2)],
  ..._int32(secs),
  ...List<int>.filled(HealthReportPayload.adminEnvelopeBytes, 0),
];

List<int> _int32(int value) => [for (final shift in const [24, 16, 8, 0]) (value >> shift) & 0xFF];

/// 原生端轉給 Flutter 的封包事件。
Map<String, dynamic> _packet(List<int> payload, {int type = BlePacketType.healthReport}) => {
  'type': 'packet',
  'packetType': type,
  'payload': payload,
};

ReportEntry _report(String uid, {String status = '重傷', String? taskStatus, String? helperId}) => (
  id: uid,
  data: {
    'reporterId': uid,
    'name': '名字$uid',
    'status': status,
    'lat': 25.0,
    'lng': 121.5,
    'reportTime': '2026-11-14T08:00:00Z',
    'taskStatus': ?taskStatus,
    'helperId': ?helperId,
  },
);

void main() {
  late InMemoryMutualAidTaskStore store;
  late StreamController<Map<String, dynamic>> events;
  late MutualAidTaskBoard board;

  setUp(() {
    store = InMemoryMutualAidTaskStore();
    events = StreamController.broadcast();
    board = MutualAidTaskBoard(
      store: store,
      events: () => events.stream,
      ownHandle: () async => _myHandle,
      decode: (bytes) async => HealthReportPayload.decode(bytes),
    );
  });

  tearDown(() => events.close());

  /// 開著清單，回傳最近一次的內容。
  Future<MutualAidTaskList Function()> watch() async {
    MutualAidTaskList? latest;
    final subscription = board.watch().listen((list) => latest = list);
    addTearDown(subscription.cancel);
    await pumpEventQueue();
    return () => latest!;
  }

  Future<void> receive(Map<String, dynamic> event) async {
    events.add(event);
    await pumpEventQueue();
  }

  group('Firestore 的任務', () {
    test('第一批文件還沒到時是載入中；到了之後列出別人的任務', () async {
      final list = await watch();
      expect(list().loaded, isFalse);

      store.pushReports([_report('alice'), _report('me')]);
      await pumpEventQueue();

      expect(list().loaded, isTrue);
      expect(list().tasksNear(currentUserId: 'me').map((t) => t.userId), ['alice']);
    });

    test('讀取被規則擋下時說是權限問題，其他錯誤說載入失敗', () async {
      final list = await watch();

      store.pushReportsError(const TaskAccessDenied());
      await pumpEventQueue();
      expect(list().error, TaskListError.denied);

      store.pushReportsError(StateError('unavailable'));
      await pumpEventQueue();
      expect(list().error, TaskListError.failed);
      expect(list().loaded, isTrue);

      store.pushReports([_report('alice')]);
      await pumpEventQueue();
      expect(list().error, isNull);
    });

    test('還不知道自己是誰時不列任何 Firestore 任務，免得閃出自己那筆', () async {
      final list = await watch();
      store.pushReports([_report('alice'), _report('me')]);
      await pumpEventQueue();

      expect(list().tasksNear(currentUserId: null), isEmpty);
    });

    test('rescuers 名單上的帳號是 Verified Rescuer', () async {
      store.rescuers = {'me'};

      expect(await board.isVerifiedRescuer('me'), isTrue);
      expect(await board.isVerifiedRescuer('someone'), isFalse);
    });

    test('關掉清單之後不再監聽 Firestore', () async {
      final subscription = board.watch().listen((_) {});
      await pumpEventQueue();
      expect(store.watchingReports, isTrue);

      await subscription.cancel();

      expect(store.watchingReports, isFalse);
    });
  });

  group('BLE 收到的 Health Report', () {
    test('別人的回報列成匿名任務，距離用畫面給的位置算', () async {
      board.startCollecting();
      final list = await watch();

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true)));

      final task = list().tasksNear(lat: 25.0, lng: 121.5).single;
      expect(task.isBle, isTrue);
      expect(task.userId, 'bbbbbbbbbbbb');
      expect(task.injury, '重傷');
      expect(task.sos, isTrue);
      expect(task.distanceKm, isNotNull);
      expect(list().tasksNear().single.distanceKm, isNull, reason: '自己沒有定位時距離未知');
    });

    test('後端也收到的同一份 Health Report 只列後端那筆（ADR-0010）', () async {
      board.startCollecting();
      final list = await watch();

      // Reporter 送出時後端存到毫秒；mesh 上是同一組座標，時間只到秒（1700000000 秒）。
      store.pushReports([
        (
          id: 'alice',
          data: {
            'reporterId': 'alice',
            'name': '名字alice',
            'status': '重傷',
            'sos': true,
            'lat': 25.033,
            'lng': 121.5654,
            'reportTime': '2023-11-14T22:13:20.456Z',
          },
        ),
      ]);
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true)));

      final tasks = list().tasksNear(currentUserId: 'me');
      expect(tasks.single.userId, 'alice');
      expect(tasks.single.isBle, isFalse);

      // 同一個 Handle 之後只經 mesh 送了不同的內容：是另一份 Health Report，兩筆都列。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 1, sos: true, secs: 1700000600)));
      expect([for (final t in list().tasksNear(currentUserId: 'me')) t.isBle], unorderedEquals([false, true]));
    });

    // #166 / MESH_GATEWAY.md 第 8.5 節：管理後台回填寫入的 health_reports 與先前收到的 BLE v4 封包合併。
    test('依契約格式回填的 health_reports 與對應的 v4 BLE 回報合併成一筆，並顯示帶入的 task/current 進度', () async {
      board.startCollecting();
      final list = await watch();

      // 1700000000 秒對應 2023-11-14T22:13:20Z（契約規定的精度到秒 ISO-8601 UTC 字串）。
      await receive(
        _packet(_payload(handle: 'a1b2c3d4e5f6', status: 2, sos: true, location: (250330000, 1215654000), secs: 1700000000)),
      );
      expect(list().tasksNear(currentUserId: 'rescuer-bob').single.isBle, isTrue);

      const uid = 'u1a2b3c4d5e6f7g8h9i0j1k2l3m4';
      store.pushReports([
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
            'helperId': 'rescuer-bob',
          },
        ),
      ]);
      await pumpEventQueue();

      final tasks = list().tasksNear(currentUserId: 'rescuer-bob');
      expect(tasks, hasLength(1));
      final merged = tasks.single;
      expect(merged.isBle, isFalse);
      expect(merged.userId, uid);
      expect(merged.name, '陳小明');
      expect(merged.area, '台北市大安區仁愛里');
      expect(merged.note, '大量出血、擦傷');
      expect(merged.status, TaskStatus.accepted);
      expect(merged.helperId, 'rescuer-bob');
      expect(merged.reportTime, DateTime.utc(2023, 11, 14, 22, 13, 20));

      // 合併後 Helper 標記完成時改寫 health_reports，不再寫 mesh_reports/{handle}/task/current。
      expect(
        await board.updateStatus(merged, TaskStatus.done, currentUserId: 'rescuer-bob'),
        TaskUpdate.updated,
      );
      expect(store.updates, [(reportId: uid, status: TaskStatus.done, helperId: 'rescuer-bob')]);
      expect(store.meshUpdates, isEmpty);
    });

    test('自己的廣播、不是 Health Report 的封包、解不開的內容都不列', () async {
      board.startCollecting();
      final list = await watch();

      await receive(_packet(_payload(handle: _myHandle)));
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb'), type: BlePacketType.message));
      await receive(_packet([0x02, 0x01]));
      await receive({'type': 'system_status', 'bluetoothEnabled': true});

      expect(list().tasksNear(), isEmpty);
    });

    test('同一個 Reporter Handle 較舊的回報晚到時，不蓋掉較新的', () async {
      board.startCollecting();
      final list = await watch();

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100)));
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 1, secs: 1700000000)));

      expect(list().tasksNear().single.injury, '重傷');
    });
  });

  group('任務進度', () {
    test('已登入時，接下、放棄、完成 BLE 任務都寫出對應的 mesh 進度，不寫 health_reports', () async {
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', secs: 1700000000)));
      final reportTime = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true);

      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      expect(list().tasksNear().single.status, TaskStatus.accepted);

      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.waiting, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      expect(list().tasksNear().single.status, TaskStatus.waiting);

      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      await pumpEventQueue();

      expect(list().tasksNear().single.status, TaskStatus.done);
      expect(store.updates, isEmpty);
      expect(store.meshUpdates, [
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.accepted, helperId: 'me', reportTime: reportTime),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.waiting, helperId: null, reportTime: reportTime),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.accepted, helperId: 'me', reportTime: reportTime),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.done, helperId: 'me', reportTime: reportTime),
      ]);
    });

    test('未登入時操作 BLE 任務仍更新本機進度，不寫入 Firestore', () async {
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));

      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: null),
        TaskUpdate.updated,
      );
      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: null),
        TaskUpdate.updated,
      );
      await pumpEventQueue();

      expect(list().tasksNear().single.status, TaskStatus.done);
      expect(store.meshUpdates, isEmpty);
      expect(store.updates, isEmpty);
    });

    test('離線時本機進度立刻更新不阻塞；稍後連上網被規則擋下時回報失敗', () async {
      board.startCollecting();
      final list = await watch();
      final failures = <BleTaskSyncFailure>[];
      final failureSub = board.watchBleSyncFailures().listen(failures.add);
      addTearDown(failureSub.cancel);

      final pending = Completer<void>();
      store.pendingMeshUpdate = pending;
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));

      // 不等伺服器確認，本機進度立刻更新且回傳 updated。
      final result = await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      expect(result, TaskUpdate.updated);
      expect(list().tasksNear().single.status, TaskStatus.accepted);
      expect(failures, isEmpty);

      // 稍後連上網，規則擋下（例如別人先接走）。
      pending.completeError(const TaskAccessDenied());
      await pumpEventQueue();

      expect(failures, hasLength(1));
      expect(failures.single.reporterHandle, 'bbbbbbbbbbbb');
      expect(failures.single.taskName, '匿名回報 bbbb');
      expect(failures.single.status, TaskStatus.accepted);
      expect(failures.single.denied, isTrue);
    });

    test('BLE 任務寫入發生其他錯誤也會回報失敗（denied 為 false）', () async {
      board.startCollecting();
      final list = await watch();
      final failures = <BleTaskSyncFailure>[];
      final failureSub = board.watchBleSyncFailures().listen(failures.add);
      addTearDown(failureSub.cancel);

      store.meshUpdateError = StateError('unavailable');
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      await pumpEventQueue();

      expect(failures, hasLength(1));
      expect(failures.single.denied, isFalse);
      expect(failures.single.status, TaskStatus.accepted);
    });

    test('寫入失敗時若畫面未開，下次監聽時補送；登出清除後不再補送', () async {
      board.startCollecting();
      final list = await watch();
      store.meshUpdateError = const TaskAccessDenied();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));

      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      await pumpEventQueue();

      final received = <BleTaskSyncFailure>[];
      final sub = board.watchBleSyncFailures().listen(received.add);
      await pumpEventQueue();
      expect(received, hasLength(1));
      await sub.cancel();

      // 清除前暫存的失敗，清除後不再補送。
      await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me');
      await pumpEventQueue();
      board.clear();
      final afterClear = <BleTaskSyncFailure>[];
      final sub2 = board.watchBleSyncFailures().listen(afterClear.add);
      addTearDown(sub2.cancel);
      await pumpEventQueue();
      expect(afterClear, isEmpty);
    });

    test('進行中收到同一人相同 Status 的較新回報，完成時沿用接下時的 reportTime；重開後用新的', () async {
      board.startCollecting();
      final list = await watch();
      final t1 = DateTime.fromMillisecondsSinceEpoch(1700000000 * 1000, isUtc: true);
      final t3 = DateTime.fromMillisecondsSinceEpoch(1700000200 * 1000, isUtc: true);

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000000)));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');

      // 相同 Status 的較新回報不重開任務，完成時仍對應當初接下的 t1。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100)));
      await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me');

      // 舉起 SOS 重開任務，重新接下時用新的 t3。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000200)));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      await pumpEventQueue();

      expect(store.meshUpdates, [
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.accepted, helperId: 'me', reportTime: t1),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.done, helperId: 'me', reportTime: t1),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.accepted, helperId: 'me', reportTime: t3),
      ]);
    });

    test('後端與 mesh 合併成一筆的任務（ADR-0010）照舊寫 health_reports，不寫 mesh 任務進度', () async {
      board.startCollecting();
      final list = await watch();
      store.pushReports([
        (
          id: 'alice',
          data: {
            'reporterId': 'alice',
            'name': '名字alice',
            'status': '重傷',
            'sos': true,
            'lat': 25.033,
            'lng': 121.5654,
            'reportTime': '2023-11-14T22:13:20.456Z',
          },
        ),
      ]);
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000000)));

      final merged = list().tasksNear(currentUserId: 'me').single;
      expect(merged.isBle, isFalse);

      expect(await board.updateStatus(merged, TaskStatus.accepted, currentUserId: 'me'), TaskUpdate.updated);
      expect(await board.updateStatus(merged, TaskStatus.done, currentUserId: 'me'), TaskUpdate.updated);
      await pumpEventQueue();

      expect(store.updates, [
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me'),
        (reportId: 'alice', status: TaskStatus.done, helperId: 'me'),
      ]);
      expect(store.meshUpdates, isEmpty);
    });

    test('Firestore 任務寫回進度與 Helper；放棄時清掉 Helper', () async {
      final list = await watch();
      store.pushReports([_report('alice')]);
      await pumpEventQueue();
      final task = list().tasksNear(currentUserId: 'me').single;

      expect(await board.updateStatus(task, TaskStatus.accepted, currentUserId: 'me'), TaskUpdate.updated);
      expect(await board.updateStatus(task, TaskStatus.waiting, currentUserId: 'me'), TaskUpdate.updated);

      expect(store.updates, [
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me'),
        (reportId: 'alice', status: TaskStatus.waiting, helperId: null),
      ]);
    });

    test('沒有帳號不能接 Firestore 任務，也不送出必定被擋的寫入', () async {
      final list = await watch();
      store.pushReports([_report('alice')]);
      await pumpEventQueue();

      final result = await board.updateStatus(
        list().tasksNear(currentUserId: 'me').single,
        TaskStatus.accepted,
        currentUserId: null,
      );

      expect(result, TaskUpdate.signInRequired);
      expect(store.updates, isEmpty);
    });

    test('寫入失敗時如實回報', () async {
      final list = await watch();
      store.pushReports([_report('alice')]);
      await pumpEventQueue();
      store.updateError = StateError('denied');

      expect(
        await board.updateStatus(
          list().tasksNear(currentUserId: 'me').single,
          TaskStatus.accepted,
          currentUserId: 'me',
        ),
        TaskUpdate.failed,
      );
    });
  });

  test('讀對方的 Sensitive Tier；讀不到時把錯誤交給畫面', () async {
    store.sensitive = {
      'alice': {'phone': '0912345678'},
    };
    expect(await board.readSensitive('alice'), {'phone': '0912345678'});

    store.sensitiveError = const TaskAccessDenied();
    await expectLater(board.readSensitive('alice'), throwsA(isA<TaskAccessDenied>()));
  });

  group('BLE 任務收到同一人較新的回報時，本機進度要不要回到等待中', () {
    /// 收到 [first]、把進度改成 [progress]，再收到 [next]，回傳任務最後的進度。
    Future<TaskStatus> progressAfter(List<int> first, TaskStatus progress, List<int> next) async {
      board.startCollecting();
      final list = await watch();
      await receive(_packet(first));
      await board.updateStatus(list().tasksNear().single, progress, currentUserId: 'me');
      await receive(_packet(next));
      return list().tasksNear().single.status;
    }

    test('已完成，對方又舉起 SOS：重新開一筆，不然這次求救沒人看得到', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000000),
          TaskStatus.done,
          _payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000100),
        ),
        TaskStatus.waiting,
      );
    });

    test('進行中，對方的 Status 改變：回到等待中', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 1, secs: 1700000000),
          TaskStatus.accepted,
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100),
        ),
        TaskStatus.waiting,
      );
    });

    test('進行中，對方重送相同的 Status：進度保留，路上的協助者不會丟掉任務', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000000),
          TaskStatus.accepted,
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100),
        ),
        TaskStatus.accepted,
      );
    });

    test('已完成，對方送相同的 Status 而沒有 SOS：維持已完成', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000000),
          TaskStatus.done,
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100),
        ),
        TaskStatus.done,
      );
    });

    // ADR-0012：Reporter 的裝置每 30 分鐘重發舉著 SOS 的回報，reportTime 不變。
    test('已完成，收到同一則舉著 SOS 的回報的重發：維持已完成', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000000),
          TaskStatus.done,
          _payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000000),
        ),
        TaskStatus.done,
      );
    });

    test('較舊的回報晚到時不影響進度', () async {
      expect(
        await progressAfter(
          _payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100),
          TaskStatus.done,
          _payload(handle: 'bbbbbbbbbbbb', status: 1, sos: true, secs: 1700000000),
        ),
        TaskStatus.done,
      );
    });
  });

  group('BLE 回報從 app 啟動就開始收，不必開著清單', () {
    test('關掉清單時照樣收，再打開時看得到', () async {
      board.startCollecting();
      final first = board.watch().listen((_) {});
      await pumpEventQueue();
      await first.cancel();

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      final list = await watch();

      expect(list().tasksNear().single.userId, 'bbbbbbbbbbbb');
    });

    test('本機的進度在關掉清單後也留著', () async {
      board.startCollecting();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      final first = await watch();
      await board.updateStatus(first().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');

      final again = await watch();

      expect(again().tasksNear().single.status, TaskStatus.accepted);
    });

    test('登出或緊急清除時忘掉收到的回報與本機進度，之後照常收', () async {
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');

      board.clear();
      await pumpEventQueue();
      expect(list().tasksNear(), isEmpty);

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      expect(list().tasksNear().single.status, TaskStatus.waiting);
    });

    test('清除前收到、清除後才解碼完的回報不留下來', () async {
      final decoding = Completer<void>();
      board = MutualAidTaskBoard(
        store: store,
        events: () => events.stream,
        ownHandle: () async => _myHandle,
        decode: (bytes) async {
          await decoding.future;
          return HealthReportPayload.decode(bytes);
        },
      );
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));

      board.clear();
      decoding.complete();
      await pumpEventQueue();

      expect(list().tasksNear(), isEmpty);
    });

    test('Reporter 太多時丟掉回報最舊的那位，連同本機進度', () async {
      board = MutualAidTaskBoard(
        store: store,
        events: () => events.stream,
        ownHandle: () async => _myHandle,
        decode: (bytes) async => HealthReportPayload.decode(bytes),
        bleCapacity: 2,
      );
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', secs: 1700000000)));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      await receive(_packet(_payload(handle: 'cccccccccccc', secs: 1700000200)));

      await receive(_packet(_payload(handle: 'dddddddddddd', secs: 1700000100)));

      expect(list().tasksNear().map((t) => t.userId).toSet(), {'cccccccccccc', 'dddddddddddd'});
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', secs: 1700000300)));
      expect(list().tasksNear().firstWhere((t) => t.userId == 'bbbbbbbbbbbb').status, TaskStatus.waiting);
    });
  });
}
