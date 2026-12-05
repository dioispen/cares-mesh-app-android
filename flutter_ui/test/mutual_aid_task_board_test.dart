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

/// 後端那筆：與 [_bobSos] 是同一份 Health Report（ADR-0010：同一組座標，reportTime 同一秒，Status 與 SOS
/// 相同）。管理後台回填的（到秒）與 Reporter 本人上傳的（到毫秒）都是這個形狀。
ReportEntry _alice({
  String reportTime = '2023-11-14T22:13:20Z',
  String? taskStatus,
  String? helperId,
  DateTime? acceptedAt,
  DateTime? doneAt,
}) => (
  id: 'alice',
  data: {
    'reporterId': 'alice',
    'name': '名字alice',
    'status': '重傷',
    'sos': true,
    'lat': 25.033,
    'lng': 121.5654,
    'reportTime': reportTime,
    'taskStatus': ?taskStatus,
    'helperId': ?helperId,
    'acceptedAt': ?acceptedAt,
    'doneAt': ?doneAt,
  },
);

/// 經 mesh 收到的同一份回報（1700000000 秒 = 2023-11-14T22:13:20Z）。
List<int> _bobSos({int secs = 1700000000}) => _payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: secs);

void main() {
  late InMemoryMutualAidTaskStore store;
  late InMemoryBleTaskProgressStore progressStore;
  late StreamController<Map<String, dynamic>> events;
  late MutualAidTaskBoard board;

  /// 手機的時鐘；測試自己往前撥。從 BLE 回報送出後 17 分鐘開始。
  late DateTime clock;

  /// 登入 Firebase 的帳號（補寫時用）；null 表示沒登入。
  String? signedIn;

  MutualAidTaskBoard newBoard({
    Future<HealthReportPayload?> Function(List<int> payload)? decode,
    int bleCapacity = maxBleReports,
  }) => MutualAidTaskBoard(
    store: store,
    progressStore: progressStore,
    events: () => events.stream,
    ownHandle: () async => _myHandle,
    decode: decode ?? (bytes) async => HealthReportPayload.decode(bytes),
    signedInUid: () => signedIn,
    now: () => clock,
    bleCapacity: bleCapacity,
  );

  setUp(() {
    store = InMemoryMutualAidTaskStore();
    progressStore = InMemoryBleTaskProgressStore();
    events = StreamController.broadcast();
    clock = DateTime.utc(2023, 11, 14, 22, 30);
    signedIn = 'me';
    board = newBoard();
  });

  tearDown(() => events.close());

  /// 開著的清單（[watch]），[closeLists] 一起關掉。
  final openLists = <StreamSubscription<MutualAidTaskList>>[];

  /// 開著清單，回傳最近一次的內容。
  Future<MutualAidTaskList Function()> watch() async {
    MutualAidTaskList? latest;
    final subscription = board.watch().listen((list) => latest = list);
    openLists.add(subscription);
    addTearDown(subscription.cancel);
    await pumpEventQueue();
    return () => latest!;
  }

  /// 關掉所有開著的清單，例如 App 重開之前。
  Future<void> closeLists() async {
    for (final subscription in openLists) {
      await subscription.cancel();
    }
    openLists.clear();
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
      expect(store.updates, [(reportId: uid, status: TaskStatus.done, helperId: 'rescuer-bob', at: clock)]);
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
      final t0 = clock;
      final t2 = t0.add(const Duration(minutes: 2));
      final t3 = t0.add(const Duration(minutes: 3));

      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      expect(list().tasksNear().single.status, TaskStatus.accepted);

      clock = t0.add(const Duration(minutes: 1));
      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.waiting, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      expect(list().tasksNear().single.status, TaskStatus.waiting);

      clock = t2;
      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      clock = t3;
      expect(
        await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me'),
        TaskUpdate.updated,
      );
      await pumpEventQueue();

      expect(list().tasksNear().single.status, TaskStatus.done);
      expect(store.updates, isEmpty);
      // 每一步都記下按下的時間；放棄時兩個時間都清掉，完成時沿用接下的時間。
      expect(store.meshUpdates, [
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.accepted,
          helperId: 'me',
          reportTime: reportTime,
          acceptedAt: t0,
          doneAt: null,
        ),
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.waiting,
          helperId: null,
          reportTime: reportTime,
          acceptedAt: null,
          doneAt: null,
        ),
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.accepted,
          helperId: 'me',
          reportTime: reportTime,
          acceptedAt: t2,
          doneAt: null,
        ),
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.done,
          helperId: 'me',
          reportTime: reportTime,
          acceptedAt: t2,
          doneAt: t3,
        ),
      ]);
    });

    test('手機時鐘倒退時，完成的時間不早於接下的時間（規則要求 doneAt >= acceptedAt）', () async {
      board.startCollecting();
      final list = await watch();
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));

      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      final acceptedAt = clock;
      clock = clock.subtract(const Duration(minutes: 5));
      await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me');
      await pumpEventQueue();

      expect(store.meshUpdates.last.acceptedAt, acceptedAt);
      expect(store.meshUpdates.last.doneAt, acceptedAt);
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
      final (c0, c1, c2) = (clock, clock.add(const Duration(minutes: 1)), clock.add(const Duration(minutes: 2)));

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000000)));
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');

      // 相同 Status 的較新回報不重開任務，完成時仍對應當初接下的 t1，接下的時間也沿用。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, secs: 1700000100)));
      clock = c1;
      await board.updateStatus(list().tasksNear().single, TaskStatus.done, currentUserId: 'me');

      // 舉起 SOS 重開任務，重新接下時用新的 t3。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 2, sos: true, secs: 1700000200)));
      clock = c2;
      await board.updateStatus(list().tasksNear().single, TaskStatus.accepted, currentUserId: 'me');
      await pumpEventQueue();

      expect(store.meshUpdates, [
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.accepted,
          helperId: 'me',
          reportTime: t1,
          acceptedAt: c0,
          doneAt: null,
        ),
        (reporterHandle: 'bbbbbbbbbbbb', status: TaskStatus.done, helperId: 'me', reportTime: t1, acceptedAt: c0, doneAt: c1),
        (
          reporterHandle: 'bbbbbbbbbbbb',
          status: TaskStatus.accepted,
          helperId: 'me',
          reportTime: t3,
          acceptedAt: c2,
          doneAt: null,
        ),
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
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: clock),
        (reportId: 'alice', status: TaskStatus.done, helperId: 'me', at: clock),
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

      // 接下時記下 acceptedAt；放棄時不帶時間（兩個時間都清掉，見 taskStepFields）。
      expect(store.updates, [
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: clock),
        (reportId: 'alice', status: TaskStatus.waiting, helperId: null, at: null),
      ]);
    });

    test('完成 Firestore 任務時記下 doneAt，不早於後端記著的 acceptedAt', () async {
      final list = await watch();
      final acceptedAt = clock.add(const Duration(minutes: 10));
      store.pushReports([
        (
          id: 'alice',
          data: {..._report('alice').data, 'taskStatus': 'accepted', 'helperId': 'me', 'acceptedAt': acceptedAt},
        ),
      ]);
      await pumpEventQueue();
      final task = list().tasksNear(currentUserId: 'me').single;
      expect(task.acceptedAt, acceptedAt);

      // 這支手機的時鐘比接下的那支慢。
      expect(await board.updateStatus(task, TaskStatus.done, currentUserId: 'me'), TaskUpdate.updated);

      expect(store.updates, [(reportId: 'alice', status: TaskStatus.done, helperId: 'me', at: acceptedAt)]);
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

      await board.clear();
      expect(list().tasksNear(), isEmpty);
      expect(progressStore.saved, isEmpty, reason: '磁碟上的進度也一起清掉，下一個登入的人看不到');

      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb')));
      expect(list().tasksNear().single.status, TaskStatus.waiting);
    });

    test('清除前收到、清除後才解碼完的回報不留下來', () async {
      final decoding = Completer<void>();
      board = newBoard(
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
      board = newBoard(bleCapacity: 2);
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

  // #176：合併時（ADR-0010），Rescuer 自己的 App 把在 BLE 那筆上的進度補寫回 health_reports。
  group('合併時補寫自己在 mesh 上的任務進度（#176）', () {
    /// 收到 [_bobSos]，依序按下 [steps]（每一步之間時鐘往前撥一分鐘），回傳每一步按下的時間。
    Future<List<DateTime>> pressOnBle(MutualAidTaskList Function() list, List<TaskStatus> steps, {String? uid = 'me'}) async {
      await receive(_packet(_bobSos()));
      final pressed = <DateTime>[];
      for (final step in steps) {
        final task = list().tasksNear(currentUserId: 'me').singleWhere((t) => t.isBle);
        pressed.add(clock);
        expect(await board.updateStatus(task, step, currentUserId: uid), TaskUpdate.updated);
        clock = clock.add(const Duration(minutes: 1));
      }
      return pressed;
    }

    Future<void> pushBackend(ReportEntry report) async {
      store.pushReports([report]);
      await pumpEventQueue();
    }

    Future<List<BleTaskSyncFailure>> watchFailures() async {
      final failures = <BleTaskSyncFailure>[];
      final subscription = board.watchBleSyncFailures().listen(failures.add);
      addTearDown(subscription.cancel);
      return failures;
    }

    test('順序一：回填時只讀到 waiting（Rescuer 還沒連網），之後依序補寫接下與完成，帶按下的時間', () async {
      board.startCollecting();
      final list = await watch();
      final [acceptedAt, doneAt] = await pressOnBle(list, [TaskStatus.accepted, TaskStatus.done]);
      clock = clock.add(const Duration(hours: 2));

      await pushBackend(_alice(taskStatus: 'waiting'));

      expect(store.updates, [
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt),
        (reportId: 'alice', status: TaskStatus.done, helperId: 'me', at: doneAt),
      ]);
      // 後端還沒跟上之前，合併的那筆也不跑回「待救援」。
      final merged = list().tasksNear(currentUserId: 'me').single;
      expect(merged.isBle, isFalse);
      expect(merged.status, TaskStatus.done);
      expect(merged.helperId, 'me');

      // 後端跟上之後不再寫。
      await pushBackend(_alice(taskStatus: 'done', helperId: 'me', acceptedAt: acceptedAt, doneAt: doneAt));
      expect(store.updates, hasLength(2));
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.done);
    });

    test('順序二：回填已帶入自己的進度，Reporter 離線時送出的寫入後到、把任務蓋回 waiting，再補寫一次', () async {
      board.startCollecting();
      final list = await watch();
      final [acceptedAt] = await pressOnBle(list, [TaskStatus.accepted]);

      // 回填從 task/current 帶入了自己的進度：不寫。
      await pushBackend(_alice(taskStatus: 'accepted', helperId: 'me', acceptedAt: acceptedAt));
      expect(store.updates, isEmpty);
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.accepted);

      // Reporter 本人的寫入後到（毫秒精度、依 reportResetsTask 重置任務）。
      await pushBackend(_alice(reportTime: '2023-11-14T22:13:20.456Z'));

      expect(store.updates, [(reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)]);
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.accepted);
    });

    test('順序三：Reporter 本人的寫入先到（回填沒帶入進度），補寫後接著直接在後端那筆完成', () async {
      board.startCollecting();
      final list = await watch();
      final [acceptedAt] = await pressOnBle(list, [TaskStatus.accepted]);

      await pushBackend(_alice(reportTime: '2023-11-14T22:13:20.456Z', taskStatus: 'waiting'));
      expect(store.updates, [(reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)]);

      await pushBackend(
        _alice(reportTime: '2023-11-14T22:13:20.456Z', taskStatus: 'accepted', helperId: 'me', acceptedAt: acceptedAt),
      );
      final merged = list().tasksNear(currentUserId: 'me').single;
      expect(merged.status, TaskStatus.accepted);
      expect(await board.updateStatus(merged, TaskStatus.done, currentUserId: 'me'), TaskUpdate.updated);

      expect(store.updates.last, (reportId: 'alice', status: TaskStatus.done, helperId: 'me', at: clock));
      // 之後以後端為準：本機進度丟掉，不再補寫（自己放棄後端那筆時也不會被補寫回已接受）。
      await pumpEventQueue();
      expect(progressStore.saved, isEmpty);
      expect(store.meshUpdates.where((u) => u.status == TaskStatus.done), isEmpty);
    });

    test('在 BLE 那筆接下又放棄，回填帶到的是接下：補寫放棄', () async {
      board.startCollecting();
      final list = await watch();
      final [acceptedAt, _] = await pressOnBle(list, [TaskStatus.accepted, TaskStatus.waiting]);

      await pushBackend(_alice(taskStatus: 'accepted', helperId: 'me', acceptedAt: acceptedAt));

      expect(store.updates, [(reportId: 'alice', status: TaskStatus.waiting, helperId: null, at: null)]);
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.waiting);

      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(store.updates, hasLength(1));
      expect(progressStore.saved, isEmpty);
    });

    test('後端已由別人接下：不覆蓋、丟掉本機進度，提示可能已被其他夥伴先接走', () async {
      board.startCollecting();
      final list = await watch();
      final failures = await watchFailures();
      await pressOnBle(list, [TaskStatus.accepted]);

      await pushBackend(_alice(taskStatus: 'accepted', helperId: 'carol', acceptedAt: clock));

      expect(store.updates, isEmpty);
      final merged = list().tasksNear(currentUserId: 'me').single;
      expect(merged.status, TaskStatus.accepted);
      expect(merged.helperId, 'carol');
      expect(failures, hasLength(1));
      expect(failures.single.takenByOther, isTrue);
      expect(failures.single.taskName, '名字alice');
      expect(failures.single.status, TaskStatus.accepted);
      expect(progressStore.saved, isEmpty);

      // 對方之後放棄也不會替自己接回來：已經提示過了。
      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(store.updates, isEmpty);
    });

    test('自己已經放棄、後端由別人接下：什麼都不說', () async {
      board.startCollecting();
      final list = await watch();
      final failures = await watchFailures();
      await pressOnBle(list, [TaskStatus.accepted, TaskStatus.waiting]);

      await pushBackend(_alice(taskStatus: 'done', helperId: 'carol'));
      await pumpEventQueue();

      expect(store.updates, isEmpty);
      expect(failures, isEmpty);
      expect(progressStore.saved, isEmpty);
    });

    test('補寫時被規則擋下（這段期間別人先接走）：提示並丟掉本機進度', () async {
      board.startCollecting();
      final list = await watch();
      final failures = await watchFailures();
      await pressOnBle(list, [TaskStatus.accepted]);
      store.updateError = const TaskAccessDenied();

      await pushBackend(_alice(taskStatus: 'waiting'));
      await pumpEventQueue();

      expect(failures.single.takenByOther, isTrue);
      expect(progressStore.saved, isEmpty);
    });

    test('補寫遇到其他錯誤：本機進度留著，下次收到 health_reports 時再補寫', () async {
      board.startCollecting();
      final list = await watch();
      final failures = await watchFailures();
      final [acceptedAt] = await pressOnBle(list, [TaskStatus.accepted]);
      store.updateError = StateError('unavailable');

      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(failures, isEmpty);
      expect(progressStore.saved, hasLength(1));
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.accepted);

      store.updateError = null;
      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(store.updates, [(reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)]);
    });

    test('App 重開後本機進度仍在：合併時照樣補寫，也不跑回「待救援」', () async {
      board.startCollecting();
      final list = await watch();
      final [acceptedAt, doneAt] = await pressOnBle(list, [TaskStatus.accepted, TaskStatus.done]);
      await pumpEventQueue();
      expect(progressStore.saved.single.status, TaskStatus.done);

      // 重開：記憶體裡收到的 BLE 回報都不在了，磁碟上的進度還在。
      await closeLists();
      board = newBoard();
      board.startCollecting();
      final reopened = await watch();
      clock = clock.add(const Duration(days: 1));
      await pushBackend(_alice(taskStatus: 'waiting'));

      expect(store.updates, [
        (reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt),
        (reportId: 'alice', status: TaskStatus.done, helperId: 'me', at: doneAt),
      ]);
      expect(reopened().tasksNear(currentUserId: 'me').single.status, TaskStatus.done);
    });

    test('重開時，回報時間超過保留期限的進度丟掉', () async {
      board.startCollecting();
      final list = await watch();
      await pressOnBle(list, [TaskStatus.accepted]);
      await pumpEventQueue();

      clock = clock.add(bleTaskProgressRetention + const Duration(days: 1));
      await closeLists();
      board = newBoard();
      final reopened = await watch();
      await pushBackend(_alice(taskStatus: 'waiting'));

      expect(store.updates, isEmpty);
      expect(reopened().tasksNear(currentUserId: 'me').single.status, TaskStatus.waiting);
      expect(progressStore.saved, isEmpty);
    });

    test('未登入時按下的進度，登入後以當下的帳號補寫', () async {
      signedIn = null;
      board.startCollecting();
      final list = await watch();
      final [acceptedAt] = await pressOnBle(list, [TaskStatus.accepted], uid: null);
      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(store.updates, isEmpty, reason: '沒登入時不補寫，本機進度留著');

      signedIn = 'me';
      await pushBackend(_alice(taskStatus: 'waiting'));

      expect(store.updates, [(reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)]);
    });

    test('前一個帳號留下的進度不以現在的帳號補寫', () async {
      board.startCollecting();
      final list = await watch();
      await pressOnBle(list, [TaskStatus.accepted]);

      signedIn = 'someone-else';
      await pushBackend(_alice(taskStatus: 'waiting'));

      expect(store.updates, isEmpty);
      expect(progressStore.saved, isEmpty);
    });

    test('本機進度只適用於同一份回報：Reporter 之後上傳的另一份回報不補寫', () async {
      board.startCollecting();
      final list = await watch();
      await pressOnBle(list, [TaskStatus.accepted]);

      // 同一位 Reporter 十分鐘後送出的回報：reportTime 不同，不是同一份 Health Report。
      await pushBackend(_alice(reportTime: '2023-11-14T22:23:20Z', taskStatus: 'waiting'));

      expect(store.updates, isEmpty);
      final tasks = list().tasksNear(currentUserId: 'me');
      expect(tasks.firstWhere((t) => !t.isBle).status, TaskStatus.waiting);
      expect(tasks.firstWhere((t) => t.isBle).status, TaskStatus.accepted);
    });

    test('對方送出讓任務重置的新回報：本機進度丟掉，不帶到新的那份', () async {
      board.startCollecting();
      final list = await watch();
      await pressOnBle(list, [TaskStatus.accepted]);

      // Status 改變（重傷 → 輕傷）的新回報。
      await receive(_packet(_payload(handle: 'bbbbbbbbbbbb', status: 1, sos: true, secs: 1700000600)));
      await pumpEventQueue();

      expect(progressStore.saved, isEmpty);
      expect(list().tasksNear(currentUserId: 'me').single.status, TaskStatus.waiting);
    });

    test('清單關著時不拿之前收到的 health_reports 補寫；再打開、收到最新的才補寫', () async {
      board.startCollecting();
      final first = board.watch().listen((_) {});
      await pumpEventQueue();
      await pushBackend(_alice(taskStatus: 'waiting'));
      await first.cancel();

      // 清單關著時在 BLE 那筆按下接受（例如從通知進入詳情頁）。
      await receive(_packet(_bobSos()));
      final ble = bleTaskFrom(HealthReportPayload.decode(_bobSos())!.toBroadcastReport(), myLat: null, myLng: null);
      final acceptedAt = clock;
      await board.updateStatus(ble, TaskStatus.accepted, currentUserId: 'me');
      await pumpEventQueue();
      expect(store.updates, isEmpty);

      await watch();
      await pushBackend(_alice(taskStatus: 'waiting'));
      expect(store.updates, [(reportId: 'alice', status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)]);
    });
  });
}
