import 'dart:convert';

import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/models/health_report.dart';
import 'package:flutter_ui/services/mutual_aid_tasks.dart';

/// 台北車站附近的三個點，用來驗證「近的排前面」。
const _taipeiMainStation = (lat: 25.0478, lng: 121.5170);
const _about1km = (lat: 25.0568, lng: 121.5170);
const _about5km = (lat: 25.0928, lng: 121.5170);

ReportEntry _report({
  required String id,
  String? reporterId,
  String status = '輕傷',
  String? name = '小明',
  String? description = '割傷',
  double? lat,
  double? lng,
  String? taskStatus,
  String? helperId,
  String? reportTime,
  String? area,
  bool? sos,
}) =>
    (
      id: id,
      data: <String, dynamic>{
        'reporterId': reporterId ?? id,
        'name': name,
        'area': ?area,
        'status': status,
        'sos': ?sos,
        'description': description,
        'lat': lat,
        'lng': lng,
        'taskStatus': ?taskStatus,
        'helperId': ?helperId,
        'reportTime': ?reportTime,
      },
    );

MutualAidTask _bleTask({
  required String handle,
  String injury = '重傷',
  double? distanceKm,
  bool sos = false,
}) =>
    MutualAidTask(
      id: 'ble_$handle',
      name: '匿名回報 ${handle.substring(0, 4)}',
      userId: handle,
      injury: injury,
      location: '位置未提供',
      distanceKm: distanceKm,
      note: '來自 BLE 廣播',
      isBle: true,
      sos: sos,
    );

void main() {
  group('buildMutualAidTasks', () {
    test('排除自己的回報：自己的狀態不該出現在待救援清單', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'me'),
          _report(id: 'other'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks.map((t) => t.userId), ['other']);
    });

    test('還不知道自己是誰時不顯示任何 Firestore 任務，避免閃出自己那筆', () {
      final tasks = buildMutualAidTasks(
        reports: [_report(id: 'someone')],
        bleTasks: const [],
        currentUserId: null,
        myLat: null,
        myLng: null,
      );

      expect(tasks, isEmpty);
    });

    test('只有輕傷／重傷是任務，安全或未知狀態一律排除', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'a', status: '安全'),
          _report(id: 'b', status: '輕傷'),
          _report(id: 'c', status: '重傷'),
          _report(id: 'd', status: '尚未回報'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks.map((t) => t.userId), ['b', 'c']);
    });

    test('近的排前面，距離未知的排最後而不是當成 0 公里', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'far', lat: _about5km.lat, lng: _about5km.lng),
          _report(id: 'unknown'),
          _report(id: 'near', lat: _about1km.lat, lng: _about1km.lng),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: _taipeiMainStation.lat,
        myLng: _taipeiMainStation.lng,
      );

      expect(tasks.map((t) => t.userId), ['near', 'far', 'unknown']);
      expect(tasks.last.distanceKm, isNull);
      expect(tasks.last.distanceLabel, '距離未知');
      expect(tasks.first.distanceKm, closeTo(1.0, 0.2));
      expect(tasks.first.distanceLabel, '1.0 km');
    });

    test('自己沒有定位時所有距離都是未知，不會謊報 0 公里', () {
      final tasks = buildMutualAidTasks(
        reports: [_report(id: 'other', lat: _about1km.lat, lng: _about1km.lng)],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks.single.distanceKm, isNull);
      expect(tasks.single.distanceLabel, '距離未知');
    });

    test('帶回 taskStatus 與 helperId，欄位缺席時當成等待中／無人認領', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'accepted', taskStatus: 'accepted', helperId: 'helper-1'),
          _report(id: 'done', taskStatus: 'done', helperId: 'helper-2'),
          _report(id: 'legacy'),
          _report(id: 'junk', taskStatus: '???'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      final byId = {for (final t in tasks) t.userId: t};
      expect(byId['accepted']!.status, TaskStatus.accepted);
      expect(byId['accepted']!.helperId, 'helper-1');
      expect(byId['done']!.status, TaskStatus.done);
      expect(byId['legacy']!.status, TaskStatus.waiting);
      expect(byId['legacy']!.helperId, isNull);
      expect(byId['junk']!.status, TaskStatus.waiting);
    });

    test('缺欄位或空字串的文件不會炸掉，顯示可讀的預設值', () {
      final tasks = buildMutualAidTasks(
        reports: [
          (
            id: 'sparse',
            data: <String, dynamic>{'reporterId': 'sparse', 'status': '重傷'},
          ),
          _report(id: 'blank', name: '  ', description: ''),
          // 沒有 reporterId 的髒資料無法判斷是誰的，直接略過。
          (id: 'orphan', data: <String, dynamic>{'status': '輕傷'}),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: _taipeiMainStation.lat,
        myLng: _taipeiMainStation.lng,
      );

      expect(tasks.map((t) => t.userId), containsAll(['sparse', 'blank']));
      expect(tasks.any((t) => t.userId == 'orphan'), isFalse);
      final sparse = tasks.firstWhere((t) => t.userId == 'sparse');
      expect(sparse.name, '未知');
      expect(sparse.location, '位置未提供');
      expect(sparse.note, '無補充說明');
      final blank = tasks.firstWhere((t) => t.userId == 'blank');
      expect(blank.name, '未知');
      expect(blank.note, '無補充說明');
    });

    test('帶回對方的座標，沒有位置的回報是 null（導航按鈕據此決定能不能按）', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'located', lat: _about1km.lat, lng: _about1km.lng),
          _report(id: 'nowhere'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: _taipeiMainStation.lat,
        myLng: _taipeiMainStation.lng,
      );

      final located = tasks.firstWhere((t) => t.userId == 'located');
      expect(located.lat, _about1km.lat);
      expect(located.lng, _about1km.lng);
      final nowhere = tasks.firstWhere((t) => t.userId == 'nowhere');
      expect(nowhere.lat, isNull);
      expect(nowhere.lng, isNull);
    });

    test('BLE 任務：安全狀態不列入，並套用本機的接任務進度', () {
      final tasks = buildMutualAidTasks(
        reports: const [],
        bleTasks: [
          _bleTask(handle: 'aaaaaaaaaaaa'),
          _bleTask(handle: 'bbbbbbbbbbbb', injury: '安全'),
        ],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
        bleStatusOverrides: const {'ble_aaaaaaaaaaaa': TaskStatus.accepted},
      );

      expect(tasks.single.userId, 'aaaaaaaaaaaa');
      expect(tasks.single.status, TaskStatus.accepted);
      expect(tasks.single.isBle, isTrue);
    });

    group('後端與 BLE 上的同一份 Health Report 只列一筆（ADR-0010）', () {
      // 同一份 Health Report：Reporter 送出時，後端存到毫秒，mesh 只帶到秒；座標是同一組。
      const backendTime = '2026-11-23T08:00:00.123Z';
      final meshTime = DateTime.utc(2026, 11, 23, 8);

      // mesh 上的座標是 1e-7 度的整數，解碼後就是這個值。
      MutualAidTask heard({
        double? lat = 250330000 / 10000000,
        double? lng = 1215654000 / 10000000,
        String status = '重傷',
        bool sos = true,
        DateTime? at,
      }) =>
          bleTaskFrom(
            BroadcastHealthReport(
              reporterHandle: 'abcdef012345',
              status: status,
              sos: sos,
              lat: lat,
              lng: lng,
              reportTime: at ?? meshTime,
            ),
            myLat: null,
            myLng: null,
          );

      ReportEntry uploaded({
        double? lat = 25.033,
        double? lng = 121.5654,
        String status = '重傷',
        bool sos = true,
        String reportTime = backendTime,
      }) =>
          _report(
            id: 'alice',
            status: status,
            sos: sos,
            lat: lat,
            lng: lng,
            reportTime: reportTime,
            taskStatus: 'accepted',
            helperId: 'bob',
          );

      List<MutualAidTask> build(ReportEntry report, MutualAidTask ble) => buildMutualAidTasks(
            reports: [report],
            bleTasks: [ble],
            currentUserId: 'me',
            myLat: null,
            myLng: null,
            bleStatusOverrides: {ble.id: TaskStatus.done},
          );

      test('只列後端那筆：有姓名，進度是其他 Rescuer 看得到的那一份，本機在 BLE 那筆的進度不用', () {
        final tasks = build(uploaded(), heard());

        expect(tasks, hasLength(1));
        expect(tasks.single.isBle, isFalse);
        expect(tasks.single.name, '小明');
        expect(tasks.single.status, TaskStatus.accepted);
        expect(tasks.single.helperId, 'bob');
      });

      test('座標以 1e-7 度比較：後端的座標照原生端的規則四捨五入', () {
        expect(build(uploaded(lat: 25.03300004), heard()), hasLength(1));
        expect(build(uploaded(lat: 25.03300006), heard()), hasLength(2));
        expect(build(uploaded(lng: 121.5654001), heard()), hasLength(2));
      });

      test('回報時間比到秒', () {
        expect(build(uploaded(reportTime: '2026-11-23T08:00:00.999Z'), heard()), hasLength(1));
        expect(build(uploaded(reportTime: '2026-11-23T08:00:01Z'), heard()), hasLength(2));
      });

      test('Status 或 SOS 不同就是不同的 Health Report，兩筆都列', () {
        expect(build(uploaded(status: '輕傷'), heard()), hasLength(2));
        expect(build(uploaded(sos: false), heard()), hasLength(2));
      });

      test('兩邊不同步時仍是兩筆：Reporter 上傳之後只經 mesh 送了較新的一份', () {
        final tasks = build(uploaded(), heard(at: meshTime.add(const Duration(minutes: 20))));

        expect([for (final t in tasks) t.isBle], unorderedEquals([false, true]));
      });

      test('任一邊沒有位置就不合併：只剩時間與 Status，不足以斷定是同一個人', () {
        expect(build(uploaded(lat: null, lng: null), heard(lat: null, lng: null)), hasLength(2));
        expect(build(uploaded(), heard(lat: null, lng: null)), hasLength(2));
        expect(build(uploaded(lat: null, lng: null), heard()), hasLength(2));
      });

      test('看不到後端那筆（還沒登入）時，BLE 那筆照列', () {
        final tasks = buildMutualAidTasks(
          reports: [uploaded()],
          bleTasks: [heard()],
          currentUserId: null,
          myLat: null,
          myLng: null,
        );

        expect(tasks.single.isBle, isTrue);
      });

      // #166 / MESH_GATEWAY.md 第 8.5 節：管理後台依契約格式回填寫入的 health_reports
      // （reportTime 精度到秒的 ISO-8601 UTC 字串、description 重傷在前以「、」連接、
      // 並帶入 mesh_reports/{handle}/task/current 的進度）與對應的 BLE 回報合併成一筆。
      test('依契約格式回填的 health_reports 與對應的 BLE 回報合併成一筆，並保留帶入的 task/current 進度', () {
        const uid = 'u1a2b3c4d5e6f7g8h9i0j1k2l3m4';
        final backfilled = (
          id: uid,
          data: <String, dynamic>{
            'id': '550e8400-e29b-41d4-a716-446655440000',
            'reporterId': uid,
            'name': '陳小明',
            'area': '台北市大安區仁愛里',
            'status': '重傷',
            'sos': true,
            'lat': 25.033,
            'lng': 121.5654,
            'reportTime': '2026-11-23T08:00:00Z',
            'description': '大量出血、曾短暫失去意識、擦傷、頭暈 / 頭痛',
            'survey': <String, dynamic>{
              'mobility': '需要協助才能移動',
              'location': '家中',
              'companions': 3,
              'housing': '輕微損壞，仍可居住',
              'needs': ['飲用水', '醫療協助', '心理支持'],
            },
            'taskStatus': 'accepted',
            'helperId': 'rescuer-bob',
          },
        );
        final ble = heard();

        final tasks = build(backfilled, ble);

        expect(tasks, hasLength(1));
        final merged = tasks.single;
        expect(merged.isBle, isFalse);
        expect(merged.id, uid);
        expect(merged.userId, uid);
        expect(merged.name, '陳小明');
        expect(merged.area, '台北市大安區仁愛里');
        expect(merged.injury, '重傷');
        expect(merged.sos, isTrue);
        expect(merged.note, '大量出血、曾短暫失去意識、擦傷、頭暈 / 頭痛');
        expect(merged.reportTime, meshTime);
        expect(merged.status, TaskStatus.accepted);
        expect(merged.helperId, 'rescuer-bob');
        expect(
          sensitiveAccessFor(merged, currentUserId: 'rescuer-bob', isVerifiedRescuer: true),
          SensitiveAccess.granted,
        );
        expect(
          sensitiveAccessFor(merged, currentUserId: 'other-rescuer', isVerifiedRescuer: true),
          SensitiveAccess.acceptFirst,
        );
      });
    });

    test('組任務不會就地改動傳進來的 BLE 任務物件', () {
      final ble = _bleTask(handle: 'cccccccccccc');
      buildMutualAidTasks(
        reports: const [],
        bleTasks: [ble],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
        bleStatusOverrides: const {'ble_cccccccccccc': TaskStatus.done},
      );

      expect(ble.status, TaskStatus.waiting);
    });

    test('BLE：帶 SOS 的不論 Status 都列出，「未宣告」照原樣顯示', () {
      final tasks = buildMutualAidTasks(
        reports: const [],
        bleTasks: [
          _bleTask(handle: 'aaaaaaaaaaaa', injury: '未宣告', sos: true),
          _bleTask(handle: 'bbbbbbbbbbbb', injury: '重傷', sos: true),
        ],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(
        [for (final t in tasks) (t.userId, t.injury, t.sos)],
        [('aaaaaaaaaaaa', '未宣告', true), ('bbbbbbbbbbbb', '重傷', true)],
      );
    });

    test('BLE：SOS 排在距離更近的非 SOS 任務前面', () {
      final tasks = buildMutualAidTasks(
        reports: const [],
        bleTasks: [
          _bleTask(handle: 'aaaaaaaaaaaa', distanceKm: 1),
          _bleTask(handle: 'bbbbbbbbbbbb', injury: '未宣告', sos: true, distanceKm: 5),
          _bleTask(handle: 'cccccccccccc', sos: true),
        ],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      // SOS 組內照舊：近的在前、距離未知排最後
      expect(tasks.map((t) => t.userId), ['bbbbbbbbbbbb', 'cccccccccccc', 'aaaaaaaaaaaa']);
    });

    test('BLE：套用本機進度時不會弄丟 SOS 標記', () {
      final tasks = buildMutualAidTasks(
        reports: const [],
        bleTasks: [_bleTask(handle: 'aaaaaaaaaaaa', sos: true)],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
        bleStatusOverrides: const {'ble_aaaaaaaaaaaa': TaskStatus.accepted},
      );

      expect(tasks.single.sos, isTrue);
      expect(tasks.single.status, TaskStatus.accepted);
    });

    test('Firestore：「未宣告＋SOS」會列出；SOS 撤回後的重傷照常列出但不標示 SOS', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'undeclared', status: '未宣告', sos: true),
          _report(id: 'withdrawn', status: '重傷', sos: false),
          _report(id: 'legacy', status: '輕傷'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(
        {for (final t in tasks) t.userId: (t.injury, t.sos)},
        {'undeclared': ('未宣告', true), 'withdrawn': ('重傷', false), 'legacy': ('輕傷', false)},
      );
    });

    test('Firestore：沒有 SOS 的「未宣告」與安全一樣不是任務', () {
      final tasks = buildMutualAidTasks(
        reports: [_report(id: 'odd', status: '未宣告', sos: false)],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks, isEmpty);
    });

    test('Firestore 與 BLE 的 SOS 一起排在最前面', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'near', lat: _about1km.lat, lng: _about1km.lng),
          _report(id: 'sos-far', status: '未宣告', sos: true, lat: _about5km.lat, lng: _about5km.lng),
        ],
        bleTasks: [_bleTask(handle: 'aaaaaaaaaaaa', sos: true, distanceKm: 3)],
        currentUserId: 'me',
        myLat: _taipeiMainStation.lat,
        myLng: _taipeiMainStation.lng,
      );

      expect(tasks.map((t) => t.userId), ['aaaaaaaaaaaa', 'sos-far', 'near']);
    });

    test('交接期間同一個人有舊（隨機 ID）與新（uid）兩份文件時，只出現最新那筆', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(
            id: 'legacy-random-id',
            reporterId: 'alice',
            status: '重傷',
            reportTime: '2026-10-01T09:00:00.000',
          ),
          _report(
            id: 'alice',
            status: '輕傷',
            reportTime: '2026-10-03T01:00:00.000Z',
          ),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks.map((t) => (t.id, t.injury)), [('alice', '輕傷')]);
    });

    test('居住區域是 Detail Tier，會帶進任務；沒填就是 null', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'a', area: '台北市中正區'),
          _report(id: 'b', area: '  '),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect({for (final t in tasks) t.id: t.area}, {'a': '台北市中正區', 'b': null});
    });
  });

  group('latestReportPerReporter', () {
    test('比的是時間點，不是字串：沒有 Z 的本地時間與 UTC 混在一起也排得對', () {
      // 新文件晚一小時寫入。在台灣（UTC+8），新文件的 UTC 字串是 "…T05:00…Z"，
      // 舊文件的本地字串是 "…T12:00…"，直接比字串會誤把舊的當成最新。
      final legacyLocal = DateTime(2026, 10, 3, 12);
      final newerUtc = legacyLocal.toUtc().add(const Duration(hours: 1));
      final reports = [
        _report(
          id: 'legacy',
          reporterId: 'alice',
          reportTime: legacyLocal.toIso8601String(),
        ),
        _report(
          id: 'alice',
          reportTime: newerUtc.toIso8601String(),
        ),
      ];

      expect(latestReportPerReporter(reports).map((r) => r.id), ['alice']);
    });

    test('時間相同或讀不出來時，留文件 ID 等於 uid 的那筆', () {
      final reports = [
        _report(id: 'legacy', reporterId: 'alice'),
        _report(id: 'alice'),
      ];

      expect(latestReportPerReporter(reports).map((r) => r.id), ['alice']);
    });

    test('讀得到時間的那筆優先於讀不到的', () {
      final reports = [
        _report(
          id: 'legacy',
          reporterId: 'alice',
          reportTime: '2026-10-01T09:00:00.000Z',
        ),
        _report(id: 'alice', reportTime: 'not-a-date'),
      ];

      expect(latestReportPerReporter(reports).map((r) => r.id), ['legacy']);
    });

    test('不同回報者各留一筆，維持原本順序；沒有 reporterId 的不合併', () {
      final reports = [
        _report(id: 'b'),
        _report(id: 'a'),
        (id: 'x', data: <String, dynamic>{'status': '輕傷'}),
        (id: 'y', data: <String, dynamic>{'status': '輕傷'}),
      ];

      expect(
        latestReportPerReporter(reports).map((r) => r.id),
        ['b', 'a', 'x', 'y'],
      );
    });
  });

  group('mergeBleReport', () {
    final t1 = DateTime.utc(2026, 10, 7, 18, 1);
    final t2 = DateTime.utc(2026, 10, 7, 18, 6);
    BroadcastHealthReport ble(String handle, DateTime at, {String status = '重傷'}) =>
        BroadcastHealthReport(reporterHandle: handle, status: status, reportTime: at);

    test('較新的回報取代同一 Reporter Handle 的舊回報', () {
      final merged = mergeBleReport([ble('aaaaaaaaaaaa', t1, status: '輕傷')], ble('aaaaaaaaaaaa', t2));

      expect([for (final r in merged) (r.status, r.reportTime)], [('重傷', t2)]);
    });

    test('較舊的回報晚到（同步補送、繞路）時忽略，回傳原本那份', () {
      final current = [ble('aaaaaaaaaaaa', t2)];

      final merged = mergeBleReport(current, ble('aaaaaaaaaaaa', t1, status: '輕傷'));

      expect(identical(merged, current), isTrue);
      expect(merged.single.status, '重傷');
    });

    test('reportTime 相同時以後到的為準', () {
      final merged = mergeBleReport([ble('aaaaaaaaaaaa', t1, status: '輕傷')], ble('aaaaaaaaaaaa', t1));

      expect(merged.single.status, '重傷');
    });

    test('滿了時新的 Reporter 擠掉回報最舊的那位；同一位的新回報不擠', () {
      final t0 = DateTime.utc(2026, 10, 7, 17, 0);
      final full = [ble('bbbbbbbbbbbb', t2), ble('cccccccccccc', t0)];

      expect([for (final r in mergeBleReport(full, ble('aaaaaaaaaaaa', t1), capacity: 2)) r.reporterHandle],
          ['bbbbbbbbbbbb', 'aaaaaaaaaaaa']);
      expect([for (final r in mergeBleReport(full, ble('bbbbbbbbbbbb', t2), capacity: 2)) r.reporterHandle],
          ['bbbbbbbbbbbb', 'cccccccccccc']);
    });

    // ADR-0012：Reporter 的裝置每 30 分鐘以新的封包重發成立中的回報，payload（含 reportTime）不變
    test('成立中回報的重發只留一筆，Rescuer 已接下的任務狀態不變', () {
      final sent = BroadcastHealthReport(reporterHandle: 'aaaaaaaaaaaa', status: '重傷', sos: true, reportTime: t1);
      final resent = BroadcastHealthReport(reporterHandle: 'aaaaaaaaaaaa', status: '重傷', sos: true, reportTime: t1);

      final merged = mergeBleReport([sent], resent);
      final tasks = buildMutualAidTasks(
        reports: const [],
        bleTasks: [for (final r in merged) bleTaskFrom(r, myLat: null, myLng: null)],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
        bleStatusOverrides: const {'ble_aaaaaaaaaaaa': TaskStatus.accepted},
      );

      expect(merged, hasLength(1));
      expect(tasks.single.status, TaskStatus.accepted);
    });

    test('不同 Reporter Handle 各留一筆，新來的排在後面', () {
      final merged = mergeBleReport([ble('bbbbbbbbbbbb', t2)], ble('aaaaaaaaaaaa', t1));

      expect([for (final r in merged) r.reporterHandle], ['bbbbbbbbbbbb', 'aaaaaaaaaaaa']);
    });
  });

  group('bleTaskFrom', () {
    test('只有 Broadcast Tier：匿名、精確座標，距離隨自己的位置現算', () {
      final report = BroadcastHealthReport(
        reporterHandle: 'abcdef012345',
        status: '重傷',
        sos: true,
        lat: 25.0478,
        lng: 121.5170,
        reportTime: DateTime.utc(2026, 11, 14),
      );

      final near = bleTaskFrom(report, myLat: _about1km.lat, myLng: _about1km.lng);
      final far = bleTaskFrom(report, myLat: _about5km.lat, myLng: _about5km.lng);

      expect(near.name, '匿名回報 abcd');
      expect(near.isBle, isTrue);
      expect(near.sos, isTrue);
      // 與後端任務同一個格式（ADR-0008）
      expect(near.location, '緯度 25.0478, 經度 121.5170');
      expect((near.lat, near.lng), (25.0478, 121.5170));
      expect(near.distanceKm, lessThan(far.distanceKm!));
      expect(bleTaskFrom(report, myLat: null, myLng: null).distanceKm, isNull);
    });

    test('沒有位置的回報不編座標', () {
      final report = BroadcastHealthReport(reporterHandle: 'abcdef012345', status: '輕傷', reportTime: DateTime.utc(2026, 11, 14));

      final task = bleTaskFrom(report, myLat: 25.0, myLng: 121.5);

      expect(task.location, '位置未提供');
      expect(task.lat, isNull);
      expect(task.distanceKm, isNull);
    });
  });

  group('reportAgeLabel：回報是多久以前的', () {
    final now = DateTime.utc(2026, 11, 14, 12, 0);

    test('一分鐘內是剛剛', () {
      expect(reportAgeLabel(now.subtract(const Duration(seconds: 59)), now: now), '剛剛');
    });

    test('一小時內說幾分鐘前', () {
      expect(reportAgeLabel(now.subtract(const Duration(minutes: 1)), now: now), '1 分鐘前');
      expect(reportAgeLabel(now.subtract(const Duration(minutes: 59, seconds: 59)), now: now), '59 分鐘前');
    });

    test('一天內說幾小時前，再久說幾天前', () {
      expect(reportAgeLabel(now.subtract(const Duration(hours: 5, minutes: 40)), now: now), '5 小時前');
      expect(reportAgeLabel(now.subtract(const Duration(days: 2, hours: 3)), now: now), '2 天前');
    });

    test('對方的時鐘比較快、回報時間在未來時說剛剛，不顯示負數', () {
      expect(reportAgeLabel(now.add(const Duration(minutes: 3)), now: now), '剛剛');
    });

    test('不知道回報時間時不編', () {
      expect(reportAgeLabel(null, now: now), isNull);
    });
  });

  group('任務帶著回報時間', () {
    test('Firestore 讀 reportTime，舊文件沒有 Z 的本地時間也讀得懂；讀不出來時是 null', () {
      final tasks = buildMutualAidTasks(
        reports: [
          _report(id: 'a', reporterId: 'a', status: '重傷', reportTime: '2026-11-14T08:00:00Z'),
          _report(id: 'b', reporterId: 'b', status: '重傷', reportTime: 'not a time'),
        ],
        bleTasks: const [],
        currentUserId: 'me',
        myLat: null,
        myLng: null,
      );

      expect(tasks.firstWhere((t) => t.userId == 'a').reportTime, DateTime.utc(2026, 11, 14, 8));
      expect(tasks.firstWhere((t) => t.userId == 'b').reportTime, isNull);
    });

    test('BLE 用 Broadcast Tier 裡的 reportTime，套用本機進度後也還在', () {
      final at = DateTime.utc(2026, 11, 14, 8);
      final task = bleTaskFrom(
        BroadcastHealthReport(reporterHandle: 'abcdef012345', status: '重傷', reportTime: at),
        myLat: null,
        myLng: null,
      );

      expect(task.reportTime, at);
      expect(task.copyWith(status: TaskStatus.accepted).reportTime, at);
    });
  });

  group('navigationUris', () {
    test('iOS 先開原生地圖，再退到 Google Maps 網頁', () {
      final uris = navigationUris(
        lat: 25.0478,
        lng: 121.5170,
        platform: TargetPlatform.iOS,
        label: '小明',
      );

      expect(uris, hasLength(2));
      expect(uris.first.scheme, 'maps');
      expect(uris.first.toString(), contains('daddr=25.0478,121.517'));
      expect(uris.last.host, 'www.google.com');
      expect(uris.last.toString(), contains('destination=25.0478,121.517'));
    });

    test('Android 用 geo: scheme，名稱有跳脫', () {
      final uris = navigationUris(
        lat: 25.0478,
        lng: 121.5170,
        platform: TargetPlatform.android,
        label: '小 明',
      );

      expect(uris.first.scheme, 'geo');
      expect(uris.first.toString(), startsWith('geo:25.0478,121.517'));
      // q= 裡的逗號照文件格式不編碼。
      expect(uris.first.toString(), contains('?q=25.0478,121.517('));
      expect(uris.first.toString(), contains('%E5%B0%8F%20%E6%98%8E'));
      expect(uris.last.host, 'www.google.com');
    });

    test('其他平台只有網頁版', () {
      final uris = navigationUris(
        lat: 25.0478,
        lng: 121.5170,
        platform: TargetPlatform.macOS,
      );

      expect(uris, hasLength(1));
      expect(uris.single.host, 'www.google.com');
    });

    test('沒有名稱時不會產生空的括號', () {
      final uris = navigationUris(
        lat: 25.0,
        lng: 121.5,
        platform: TargetPlatform.android,
        label: '   ',
      );

      expect(uris.first.toString(), isNot(contains('()')));
    });
  });

  group('sensitiveAccessFor', () {
    MutualAidTask task({
      String id = 'alice',
      String userId = 'alice',
      TaskStatus status = TaskStatus.waiting,
      String? helperId,
      bool isBle = false,
    }) =>
        MutualAidTask(
          id: id,
          name: 'Alice',
          userId: userId,
          injury: '重傷',
          location: '',
          distanceKm: null,
          note: '',
          status: status,
          helperId: helperId,
          isBle: isBle,
        );

    test('Verified Rescuer 正接著這筆任務：讀得到', () {
      expect(
        sensitiveAccessFor(
          task(status: TaskStatus.accepted, helperId: 'me'),
          currentUserId: 'me',
          isVerifiedRescuer: true,
        ),
        SensitiveAccess.granted,
      );
    });

    test('Verified Rescuer 還沒接、被別人接走或已完成：要先接下任務', () {
      for (final t in [
        task(),
        task(status: TaskStatus.accepted, helperId: 'someone-else'),
        task(status: TaskStatus.done, helperId: 'me'),
      ]) {
        expect(
          sensitiveAccessFor(t, currentUserId: 'me', isVerifiedRescuer: true),
          SensitiveAccess.acceptFirst,
        );
      }
    });

    test('沒認證的協助者：接了任務也讀不到', () {
      expect(
        sensitiveAccessFor(
          task(status: TaskStatus.accepted, helperId: 'me'),
          currentUserId: 'me',
          isVerifiedRescuer: false,
        ),
        SensitiveAccess.verificationRequired,
      );
    });

    test('BLE 任務與舊版隨機 ID 的回報沒有 Sensitive Tier', () {
      expect(
        sensitiveAccessFor(task(isBle: true), currentUserId: 'me', isVerifiedRescuer: true),
        SensitiveAccess.none,
      );
      expect(
        sensitiveAccessFor(
          task(id: 'legacy-random-id', status: TaskStatus.accepted, helperId: 'me'),
          currentUserId: 'me',
          isVerifiedRescuer: true,
        ),
        SensitiveAccess.none,
      );
    });
  });

  group('distanceKmBetween', () {
    test('任一端缺座標就回 null', () {
      expect(distanceKmBetween(null, 121.5, 25.0, 121.5), isNull);
      expect(distanceKmBetween(25.0, null, 25.0, 121.5), isNull);
      expect(distanceKmBetween(25.0, 121.5, null, 121.5), isNull);
      expect(distanceKmBetween(25.0, 121.5, 25.0, null), isNull);
    });

    test('兩端都有座標時回公里數', () {
      final km = distanceKmBetween(
        _taipeiMainStation.lat,
        _taipeiMainStation.lng,
        _about5km.lat,
        _about5km.lng,
      );
      expect(km, closeTo(5.0, 0.3));
    });
  });

  // #176：合併時把 Rescuer 自己在 BLE 那筆上的進度補寫回 health_reports。
  group('本機進度與合併時的補寫', () {
    final reportTime = DateTime.utc(2023, 11, 14, 22, 13, 20);
    final acceptedAt = DateTime.utc(2023, 11, 14, 22, 30);
    final doneAt = DateTime.utc(2023, 11, 14, 22, 45);

    BleTaskProgress progress({TaskStatus status = TaskStatus.accepted, String? helperId = 'me'}) => BleTaskProgress(
      report: BroadcastHealthReport(
        reporterHandle: 'bbbbbbbbbbbb',
        status: '重傷',
        sos: true,
        lat: 25.033,
        lng: 121.5654,
        reportTime: reportTime,
      ),
      status: status,
      taskReportTime: reportTime,
      helperId: helperId,
      acceptedAt: status == TaskStatus.waiting ? null : acceptedAt,
      doneAt: status == TaskStatus.done ? doneAt : null,
    );

    /// 與 [progress] 是同一份 Health Report 的後端那筆（後端存到毫秒）。
    ReportEntry backend({String reportTime = '2023-11-14T22:13:20.456Z', String? taskStatus, String? helperId}) =>
        _report(
          id: 'alice',
          status: '重傷',
          sos: true,
          lat: 25.033,
          lng: 121.5654,
          reportTime: reportTime,
          taskStatus: taskStatus,
          helperId: helperId,
        );

    group('planProgressSync', () {
      final (waiting, accepted, done) = (TaskStatus.waiting, TaskStatus.accepted, TaskStatus.done);
      final (discard, writeBack, inSync, takenByOther) = (
        ProgressSyncAction.discard,
        ProgressSyncAction.writeBack,
        ProgressSyncAction.inSync,
        ProgressSyncAction.takenByOther,
      );

      // (後端進度, 後端 Helper, 本機進度) → (動作, 依序補寫的步驟)
      final cases = <(TaskStatus, String?, TaskStatus), (ProgressSyncAction, List<TaskStatus>)>{
        // 後端停在等待中（回填沒帶到進度，或 Reporter 後到的寫入把任務蓋回 waiting）。
        (waiting, null, waiting): (discard, []),
        (waiting, null, accepted): (writeBack, [accepted]),
        (waiting, null, done): (writeBack, [accepted, done]),
        // 後端是自己的進度。
        (accepted, 'me', waiting): (writeBack, [waiting]),
        (accepted, 'me', accepted): (inSync, []),
        (accepted, 'me', done): (writeBack, [done]),
        (done, 'me', waiting): (discard, []),
        (done, 'me', accepted): (discard, []),
        (done, 'me', done): (inSync, []),
        // 後端由別人接下或完成；Helper 不明的也一樣。
        (accepted, 'carol', waiting): (discard, []),
        (accepted, 'carol', accepted): (takenByOther, []),
        (accepted, 'carol', done): (takenByOther, []),
        (done, 'carol', accepted): (takenByOther, []),
        (done, 'carol', done): (takenByOther, []),
        (accepted, null, accepted): (takenByOther, []),
      };
      for (final MapEntry(key: (backendStatus, backendHelper, local), value: (action, steps)) in cases.entries) {
        test('後端 ${backendStatus.name}（${backendHelper ?? '無 Helper'}）、本機 ${local.name} → ${action.name} $steps', () {
          final plan = planProgressSync(
            backendStatus: backendStatus,
            backendHelper: backendHelper,
            local: local,
            uid: 'me',
          );
          expect(plan.action, action);
          expect(plan.steps, steps);
        });
      }
    });

    test('taskStepFields：接下記 acceptedAt、清掉 doneAt；完成只記 doneAt；放棄兩個時間都清掉', () {
      expect(taskStepFields((status: TaskStatus.accepted, helperId: 'me', at: acceptedAt)), {
        'taskStatus': 'accepted',
        'helperId': 'me',
        'acceptedAt': acceptedAt,
        'doneAt': null,
      });
      expect(taskStepFields((status: TaskStatus.done, helperId: 'me', at: doneAt)), {
        'taskStatus': 'done',
        'helperId': 'me',
        'doneAt': doneAt,
      });
      expect(taskStepFields((status: TaskStatus.waiting, helperId: null, at: null)), {
        'taskStatus': 'waiting',
        'helperId': null,
        'acceptedAt': null,
        'doneAt': null,
      });
    });

    test('notBefore：完成的時間不早於接受的時間', () {
      expect(notBefore(doneAt, acceptedAt), doneAt);
      expect(notBefore(acceptedAt, doneAt), doneAt);
      expect(notBefore(acceptedAt, null), acceptedAt);
    });

    test('BleTaskProgress 存進磁碟再讀回來內容不變；格式不對的那筆讀成 null', () {
      for (final original in [
        progress(status: TaskStatus.done),
        progress(status: TaskStatus.waiting, helperId: null),
      ]) {
        final restored = BleTaskProgress.fromJson(jsonDecode(jsonEncode(original.toJson())))!;
        expect(restored.toJson(), original.toJson());
        expect(restored.report.reportTime, reportTime);
        expect(restored.acceptedAt, original.acceptedAt);
        expect(restored.doneAt, original.doneAt);
      }

      final valid = progress().toJson();
      expect(BleTaskProgress.fromJson('not a map'), isNull);
      expect(BleTaskProgress.fromJson({...valid, 'taskStatus': 'unknown'}), isNull);
      expect(BleTaskProgress.fromJson({...valid, 'reportTime': '2023-11-14'}), isNull);
      expect(BleTaskProgress.fromJson({...valid, 'helperId': 42}), isNull);
      expect(BleTaskProgress.fromJson({...valid, 'lat': 'north'}), isNull);
      expect(BleTaskProgress.fromJson({...valid}..remove('handle')), isNull);
    });

    test('進度只適用於同一份 Health Report：後端那筆比 ADR-0010 的條件，BLE 那筆比 Handle 與回報時間（到秒）', () {
      final own = progress();
      List<MutualAidTask> backendTasks(ReportEntry entry) => backendMutualAidTasks([entry], currentUserId: 'me');

      expect(own.appliesTo(backendTasks(backend()).single), isTrue);
      expect(own.appliesTo(backendTasks(backend(reportTime: '2023-11-14T22:23:20Z')).single), isFalse);

      final ble = bleTaskFrom(own.report, myLat: null, myLng: null);
      expect(own.appliesTo(ble), isTrue);
      final newer = BroadcastHealthReport(
        reporterHandle: 'bbbbbbbbbbbb',
        status: '重傷',
        sos: true,
        lat: 25.033,
        lng: 121.5654,
        reportTime: reportTime.add(const Duration(minutes: 10)),
      );
      expect(own.appliesTo(bleTaskFrom(newer, myLat: null, myLng: null)), isFalse);
      expect(own.withReport(newer).appliesTo(bleTaskFrom(newer, myLat: null, myLng: null)), isTrue);
      expect(own.withReport(newer).taskReportTime, reportTime, reason: 'task/current 仍對應接下時那份回報');
    });

    test('belongsTo：按下時的帳號，或當時還沒登入', () {
      expect(progress().belongsTo('me'), isTrue);
      expect(progress().belongsTo('someone-else'), isFalse);
      expect(progress(helperId: null).belongsTo('someone-else'), isTrue);
    });

    group('buildMutualAidTasks 套用自己的本機進度', () {
      List<MutualAidTask> build(ReportEntry entry, List<BleTaskProgress> progress, {String uid = 'me'}) =>
          buildMutualAidTasks(
            reports: [entry],
            bleTasks: [for (final p in progress) bleTaskFrom(p.report, myLat: null, myLng: null)],
            currentUserId: uid,
            myLat: null,
            myLng: null,
            progress: progress,
          );

      test('後端落後時先以自己的進度顯示，不跑回「待救援」', () {
        final task = build(backend(taskStatus: 'waiting'), [progress(status: TaskStatus.done)]).single;
        expect(task.isBle, isFalse);
        expect(task.status, TaskStatus.done);
        expect(task.helperId, 'me');
      });

      test('自己放棄、後端還記著自己接下：顯示等待中', () {
        final task = build(backend(taskStatus: 'accepted', helperId: 'me'), [progress(status: TaskStatus.waiting)]).single;
        expect(task.status, TaskStatus.waiting);
        expect(task.helperId, isNull);
      });

      test('後端由別人接下、或已經跟上：顯示後端', () {
        expect(build(backend(taskStatus: 'accepted', helperId: 'carol'), [progress()]).single.helperId, 'carol');
        expect(build(backend(taskStatus: 'done', helperId: 'me'), [progress()]).single.status, TaskStatus.done);
      });

      test('別的帳號的進度、或另一份回報的進度不套用', () {
        expect(build(backend(taskStatus: 'waiting'), [progress()], uid: 'someone-else').single.status, TaskStatus.waiting);
        final tasks = build(backend(reportTime: '2023-11-14T22:23:20Z', taskStatus: 'waiting'), [progress()]);
        expect(tasks.firstWhere((t) => !t.isBle).status, TaskStatus.waiting);
      });
    });

    test('backendMutualAidTasks 讀出 acceptedAt／doneAt；不是 DateTime 的一律當作沒有', () {
      final entry = backend(taskStatus: 'done', helperId: 'carol');
      final task = backendMutualAidTasks([
        (id: entry.id, data: {...entry.data, 'acceptedAt': acceptedAt, 'doneAt': '2023-11-14T22:45:00Z'}),
      ], currentUserId: 'me').single;
      expect(task.acceptedAt, acceptedAt);
      expect(task.doneAt, isNull);
    });
  });
}
