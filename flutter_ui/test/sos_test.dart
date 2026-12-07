import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/models/health_report_delivery.dart';
import 'package:flutter_ui/models/health_survey.dart';
import 'package:flutter_ui/models/user.dart';
import 'package:flutter_ui/screens/sos_screen.dart' show sosDeliveryMessage;
import 'package:flutter_ui/services/sos.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  final t1 = DateTime.utc(2026, 10, 22, 9, 30);
  final t2 = DateTime.utc(2026, 10, 22, 9, 45);

  group('sosStatusFor：舉起 SOS 時送出的 Status', () {
    test('從未回報過 → 未宣告', () => expect(sosStatusFor(null), '未宣告'));
    test('最近一次是安全 → 未宣告', () => expect(sosStatusFor('安全'), '未宣告'));
    test('輕傷沿用', () => expect(sosStatusFor('輕傷'), '輕傷'));
    test('重傷沿用', () => expect(sosStatusFor('重傷'), '重傷'));
    test('已經是未宣告 → 未宣告', () => expect(sosStatusFor('未宣告'), '未宣告'));
  });

  group('SOS 的狀態轉移', () {
    test('舉起：記下時間，送出帶 SOS 的回報', () {
      final t = raiseSos(const SosState.lowered(), lastStatus: null, now: t1);

      expect(t.state.raisedAt, t1);
      expect(t.report, (status: '未宣告', sos: true));
    });

    test('已經舉著再按一次：舉起的時間不變', () {
      final t = raiseSos(SosState.raisedAt(t1), lastStatus: '重傷', now: t2);

      expect(t.state.raisedAt, t1);
      expect(t.report, (status: '重傷', sos: true));
    });

    test('舉起期間回報輕傷：仍帶 SOS，SOS 沒有消失', () {
      final t = reportStatus(SosState.raisedAt(t1), '輕傷');

      expect(t.state.raised, isTrue);
      expect(t.report, (status: '輕傷', sos: true));
    });

    test('回報安全＝撤回 SOS', () {
      final t = reportStatus(SosState.raisedAt(t1), '安全');

      expect(t.state.raised, isFalse);
      expect(t.report, (status: '安全', sos: false));
    });

    test('沒有舉著時回報傷勢不帶 SOS', () {
      final t = reportStatus(const SosState.lowered(), '重傷');

      expect(t.state.raised, isFalse);
      expect(t.report, (status: '重傷', sos: false));
    });

    test('撤回 SOS＝回報安全：送出安全、不帶 SOS，SOS 放下', () {
      final t = withdrawSos();

      expect(t.report, (status: '安全', sos: false));
      expect(t.state.raised, isFalse);
    });
  });

  group('healthReportTransition：Health 畫面送出時一併舉起 SOS', () {
    test('選了舉起：記下舉起時間，回報照原本的 Status 帶 SOS', () {
      final t = healthReportTransition(const SosState.lowered(), '重傷', raise: true, now: t1);

      expect(t.state.raisedAt, t1);
      expect(t.report, (status: '重傷', sos: true));
    });

    test('沒選舉起：與一般回報相同', () {
      expect(
        healthReportTransition(const SosState.lowered(), '重傷', raise: false, now: t1).report,
        (status: '重傷', sos: false),
      );
      expect(
        healthReportTransition(SosState.raisedAt(t1), '重傷', raise: false, now: t2).report,
        (status: '重傷', sos: true),
      );
    });

    test('只有受傷時才能一併舉起：安全不能帶 SOS', () {
      expect(() => healthReportTransition(const SosState.lowered(), '安全', raise: true, now: t1), throwsArgumentError);
    });
  });

  group('SosStore：重啟後狀態保留，各帳號分開', () {
    setUp(() => SharedPreferences.setMockInitialValues({}));

    test('存了再讀回來是同一個時間點', () async {
      await SosStore.save('alice', SosState.raisedAt(t1));

      expect((await SosStore.load('alice')).raisedAt, t1);
    });

    test('換帳號不會繼承前一個人的 SOS', () async {
      await SosStore.save('alice', SosState.raisedAt(t1));

      expect((await SosStore.load('bob')).raised, isFalse);
    });

    test('放下之後讀回來是沒有舉著', () async {
      await SosStore.save('alice', SosState.raisedAt(t1));
      await SosStore.save('alice', const SosState.lowered());

      expect((await SosStore.load('alice')).raised, isFalse);
    });

    test('讀不懂的值當作沒有舉著', () async {
      SharedPreferences.setMockInitialValues({'sos_raised:alice': 'garbage'});

      expect((await SosStore.load('alice')).raised, isFalse);
    });
  });

  group('cloudSosWriteFor：health_reports 的任務要不要退回等待中', () {
    CloudSosWrite decide({String? previousStatus, required String status, bool sos = true, String? taskStatus}) =>
        cloudSosWriteFor(previousStatus: previousStatus, status: status, sos: sos, taskStatus: taskStatus);

    test('文件還不存在（沒有已知的 Status）→ 整份寫入', () {
      expect(decide(status: '未宣告'), CloudSosWrite.replace);
    });

    test('Status 改變 → 整份寫入，任務回到等待中', () {
      expect(decide(previousStatus: '安全', status: '未宣告'), CloudSosWrite.replace);
      expect(decide(previousStatus: '未宣告', status: '重傷', sos: false), CloudSosWrite.replace);
    });

    test('只改 SOS 或位置 → 只改那幾個欄位，協助者的認領不受影響', () {
      expect(decide(previousStatus: '重傷', status: '重傷', taskStatus: 'accepted'), CloudSosWrite.patch);
      expect(decide(previousStatus: '未宣告', status: '未宣告'), CloudSosWrite.patch);
      expect(decide(previousStatus: '重傷', status: '重傷', sos: false, taskStatus: 'accepted'), CloudSosWrite.patch);
    });

    test('已完成的任務又舉起 SOS → 重新開一筆，不然沒有人看得到', () {
      expect(decide(previousStatus: '重傷', status: '重傷', taskStatus: 'done'), CloudSosWrite.replace);
      // 撤回 SOS 不必把已完成的任務翻回來
      expect(decide(previousStatus: '重傷', status: '重傷', sos: false, taskStatus: 'done'), CloudSosWrite.patch);
    });
  });

  group('backendHasReport：後端是不是已經有這份或更新的回報（比到秒，同 firestore.rules）', () {
    final reportTime = DateTime.utc(2026, 12, 6, 14, 8, 47, 123);

    test('同一秒：管理後台回填寫的到秒、App 寫的帶毫秒，都算同一份', () {
      expect(backendHasReport('2026-12-06T14:08:47Z', reportTime), isTrue);
      expect(backendHasReport('2026-12-06T14:08:47.999Z', reportTime), isTrue);
      expect(backendHasReport('2026-12-06T14:08:47.000Z', reportTime), isTrue);
    });

    test('後端較新算有，較舊算沒有', () {
      expect(backendHasReport('2026-12-06T14:08:48Z', reportTime), isTrue);
      expect(backendHasReport('2026-12-06T14:08:46.999Z', reportTime), isFalse);
    });

    test('沒有或讀不懂的回報時間算沒有', () {
      expect(backendHasReport(null, reportTime), isFalse);
      expect(backendHasReport(1765030127, reportTime), isFalse);
      expect(backendHasReport('昨天', reportTime), isFalse);
    });
  });

  group('cloudSosFields：寫進 health_reports 的欄位', () {
    final user = (id: 'alice', name: 'Alice', area: '台北市中正區');
    final now = DateTime.utc(2026, 10, 22, 10);

    test('一律寫入 Status 與 SOS：快取的 Status 過期時也不會留下「安全＋SOS」', () {
      final fields = cloudSosFields(CloudSosWrite.patch,
          reporter: user, report: (status: '重傷', sos: true), lat: null, lng: null, now: now);

      expect(fields['status'], '重傷');
      expect(fields['sos'], isTrue);
      expect(fields['reporterId'], 'alice');
      expect(fields['reportTime'], '2026-10-22T10:00:00.000Z');
    });

    test('這次沒有位置時不動既有的座標，不把真的位置抹成 null', () {
      final fields = cloudSosFields(CloudSosWrite.replace,
          reporter: user, report: (status: '未宣告', sos: true), lat: null, lng: null, now: now);

      expect(fields.containsKey('lat'), isFalse);
      expect(fields.containsKey('lng'), isFalse);
    });

    test('有位置就寫入', () {
      final fields = cloudSosFields(CloudSosWrite.patch,
          reporter: user, report: (status: '重傷', sos: true), lat: 25.03, lng: 121.56, now: now);

      expect((fields['lat'], fields['lng']), (25.03, 121.56));
    });

    test('整份寫入時任務回到等待中、舊的傷勢細項清掉', () {
      final fields = cloudSosFields(CloudSosWrite.replace,
          reporter: user, report: (status: '未宣告', sos: true), lat: null, lng: null, now: now);

      expect(fields['taskStatus'], 'waiting');
      expect(fields.containsKey('helperId'), isTrue);
      expect(fields['helperId'], isNull);
      // merge 寫入，Helper 按下的時間要明寫 null 才會清掉（#176）。
      expect(fields.containsKey('acceptedAt'), isTrue);
      expect(fields['acceptedAt'], isNull);
      expect(fields.containsKey('doneAt'), isTrue);
      expect(fields['doneAt'], isNull);
      expect(fields.containsKey('description'), isTrue);
      expect(fields['description'], isNull);
      expect(fields['name'], 'Alice');
      expect(fields['area'], '台北市中正區');
    });

    test('只改欄位時不碰任務狀態與傷勢細項', () {
      final fields = cloudSosFields(CloudSosWrite.patch,
          reporter: user, report: (status: '重傷', sos: true), lat: null, lng: null, now: now);

      expect(fields.keys, isNot(contains('taskStatus')));
      expect(fields.keys, isNot(contains('helperId')));
      expect(fields.keys, isNot(contains('acceptedAt')));
      expect(fields.keys, isNot(contains('doneAt')));
      expect(fields.keys, isNot(contains('description')));
    });

    test('欄位都在 firestore.rules 的 detailTierKeys() 之內', () {
      final fields = cloudSosFields(CloudSosWrite.replace,
          reporter: user, report: (status: '重傷', sos: true), lat: 25.0, lng: 121.5, now: now);

      expect(
        fields.keys.toSet().difference({
          'id', 'reporterId', 'name', 'area', 'status', 'description',
          'lat', 'lng', 'reportTime', 'sos', 'taskStatus', 'helperId', 'acceptedAt', 'doneAt',
        }),
        isEmpty,
      );
    });
  });

  group('cloudSosSensitiveFields：寫進 health_report_sensitive 的欄位', () {
    final user = AppUser(
      id: 'alice',
      name: 'Alice',
      phone: '0912345678',
      area: '台北市中正區',
      emergencyContactName: '王大明',
      emergencyContactPhone: '0987654321',
      emergencyContactRelation: '父親',
      bloodType: 'O',
      medicalInfo: '盤尼西林過敏',
      registeredAt: DateTime(2024),
    );

    test('只帶個人檔案的聯絡與醫療資訊', () {
      expect(cloudSosSensitiveFields(user), {
        'reporterId': 'alice',
        'phone': '0912345678',
        'bloodType': 'O',
        'medicalInfo': '盤尼西林過敏',
        'emergencyContactName': '王大明',
        'emergencyContactPhone': '0987654321',
        'emergencyContactRelation': '父親',
      });
    });

    test('不帶 surveySensitive：merge 寫入時才不會清掉健康回報填過的調查（ADR-0007）', () {
      expect(cloudSosSensitiveFields(user).keys, isNot(contains('surveySensitive')));
    });

    test('既有的超長個人檔案在 SOS 寫入時於字元邊界截斷，不擋下 SOS（ADR-0015）', () {
      final overlongUser = AppUser(
        id: 'alice',
        name: 'a王小明王大明王',
        phone: '0912-345-678-901234',
        area: '南投縣埔里鎮超長居住區域地址一二三',
        emergencyContactName: '一二三四五六七',
        emergencyContactPhone: '0987-654-321-012345',
        emergencyContactRelation: '表哥的鄰居',
        bloodType: 'O',
        medicalInfo: 'a${'病' * 25}',
        registeredAt: DateTime(2024),
      );
      final now = DateTime.utc(2026, 10, 22, 10);

      for (final mode in CloudSosWrite.values) {
        final detail = cloudSosFields(
          mode,
          reporter: (id: overlongUser.id, name: overlongUser.name, area: overlongUser.area),
          report: (status: '重傷', sos: true),
          lat: null,
          lng: null,
          now: now,
        );
        expect(detail['name'], 'a王小明王大', reason: 'mode=$mode');
        expect(detail['area'], '南投縣埔里鎮超長居住', reason: 'mode=$mode');
      }

      final sensitive = cloudSosSensitiveFields(overlongUser);
      expect(sensitive.containsKey('surveySensitive'), isFalse);
      expect(sensitive['phone'], '0912-345-678-901');
      expect(sensitive['medicalInfo'], 'a${'病' * 19}');
      expect(sensitive['emergencyContactName'], '一二三四五六');
      expect(sensitive['emergencyContactPhone'], '0987-654-321-012');
      expect(sensitive['emergencyContactRelation'], '表哥的鄰');
    });
  });

  group('sosDeliveryMessage 與兩條路的結果', () {
    test('都送出、有位置', () {
      const d = HealthReportDelivery(withLocation: true);

      expect(sosDeliveryMessage(d), 'SOS 已發送，請保持冷靜等待救援。');
      expect(d.complete, isTrue);
      expect(d.failed, isFalse);
    });

    test('都送出、沒有位置', () {
      const d = HealthReportDelivery(withLocation: false);

      expect(sosDeliveryMessage(d), 'SOS 已發送，但沒有附上位置，請設法告知所在地。');
    });

    test('mesh 已送出、雲端逾時：說附近裝置已收到，不是失敗', () {
      const d = HealthReportDelivery(withLocation: true, uploadQueued: true);

      expect(sosDeliveryMessage(d), '附近裝置已收到求救，雲端尚未上傳，恢復連線後會自動送出。');
      expect(d.failed, isFalse);
      expect(d.complete, isFalse);
    });

    test('mesh 已送出、雲端失敗', () {
      const d = HealthReportDelivery(withLocation: true, uploadFailure: 'permission-denied');

      expect(sosDeliveryMessage(d), '附近裝置已收到求救，但雲端上傳失敗（permission-denied）。');
      expect(d.failed, isFalse);
    });

    test('mesh 失敗、雲端送到', () {
      const d = HealthReportDelivery(withLocation: true, broadcastFailure: 'mesh 尚未啟動');

      expect(sosDeliveryMessage(d), '求救已上傳雲端，但附近廣播失敗（mesh 尚未啟動）。');
      expect(d.failed, isFalse);
    });

    test('mesh 失敗、雲端暫存', () {
      const d = HealthReportDelivery(withLocation: true, broadcastFailure: 'mesh 尚未啟動', uploadQueued: true);

      expect(sosDeliveryMessage(d), '目前離線，附近廣播也失敗（mesh 尚未啟動）。求救已暫存，恢復連線後會自動送出。');
      expect(d.failed, isFalse);
    });

    test('兩條路都失敗', () {
      const d = HealthReportDelivery(withLocation: true, broadcastFailure: 'mesh 尚未啟動', uploadFailure: 'unavailable');

      expect(sosDeliveryMessage(d), '發送失敗：附近廣播失敗（mesh 尚未啟動），雲端上傳也失敗（unavailable）。請再試一次。');
      expect(d.failed, isTrue);
    });

    test('reachedSomeone：mesh 送出、或雲端確認收到，才算有人收到', () {
      expect(const HealthReportDelivery(withLocation: true).reachedSomeone, isTrue);
      expect(const HealthReportDelivery(withLocation: true, uploadQueued: true).reachedSomeone, isTrue);
      expect(const HealthReportDelivery(withLocation: true, broadcastFailure: 'x').reachedSomeone, isTrue);
      expect(const HealthReportDelivery(withLocation: true, broadcastFailure: 'x', uploadQueued: true).reachedSomeone, isFalse);
      expect(const HealthReportDelivery(withLocation: true, broadcastFailure: 'x', uploadFailure: 'y').reachedSomeone, isFalse);
    });

    test('withUpload：暫存的上傳之後送到或失敗，其餘結果不變', () {
      const queued = HealthReportDelivery(withLocation: false, broadcastFailure: 'x', uploadQueued: true);

      final arrived = queued.withUpload();
      expect((arrived.withLocation, arrived.broadcastFailure, arrived.uploadQueued, arrived.uploadFailure),
          (false, 'x', false, null));

      final lost = queued.withUpload(failure: 'permission-denied');
      expect((lost.uploadQueued, lost.uploadFailure, lost.failed), (false, 'permission-denied', true));
    });

    test('有但書又沒有位置時，兩件事都要說', () {
      const d = HealthReportDelivery(withLocation: false, uploadQueued: true);

      expect(sosDeliveryMessage(d), '附近裝置已收到求救，雲端尚未上傳，恢復連線後會自動送出。沒有附上位置，請設法告知所在地。');
    });
  });

  group('sosAdminEnvelopeSurvey：舉起或撤回 SOS 時沿用上一次的狀況調查', () {
    const previous = HealthSurvey(
      injuries: ['四肢骨折', '擦傷'],
      mobility: '需要協助才能移動',
      location: '家中',
      companions: 2,
      housing: '輕微損壞，仍可居住',
      needs: ['飲用水'],
      vulnerable: ['長者'],
      selfVulnerable: ['慢性病患'],
      notes: '需要藥物',
    );

    test('沒有填過調查時回傳 null', () {
      expect(sosAdminEnvelopeSurvey(null, '未宣告'), isNull);
      expect(sosAdminEnvelopeSurvey(null, '安全'), isNull);
    });

    test('Status 維持重傷時保留全部傷勢與調查欄位', () {
      final result = sosAdminEnvelopeSurvey(previous, '重傷')!;
      expect(result.injuries, ['四肢骨折', '擦傷']);
      expect(result.mobility, '需要協助才能移動');
      expect(result.notes, '需要藥物');
    });

    test('Status 為輕傷時只保留輕傷選項', () {
      final result = sosAdminEnvelopeSurvey(previous, '輕傷')!;
      expect(result.injuries, ['擦傷']);
      expect(result.notes, '需要藥物');
    });

    test('Status 為安全或未宣告時清掉傷勢、保留其餘調查欄位', () {
      for (final status in ['安全', '未宣告']) {
        final result = sosAdminEnvelopeSurvey(previous, status)!;
        expect(result.injuries, isEmpty, reason: status);
        expect(result.mobility, '需要協助才能移動', reason: status);
        expect(result.location, '家中', reason: status);
        expect(result.companions, 2, reason: status);
        expect(result.housing, '輕微損壞，仍可居住', reason: status);
        expect(result.needs, ['飲用水'], reason: status);
        expect(result.vulnerable, ['長者'], reason: status);
        expect(result.selfVulnerable, ['慢性病患'], reason: status);
        expect(result.notes, '需要藥物', reason: status);
      }
    });
  });
}
