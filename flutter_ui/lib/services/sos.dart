import 'package:shared_preferences/shared_preferences.dart';
import 'package:uuid/uuid.dart';

import '../models/field_caps.dart';
import '../models/health_report.dart';
import '../models/health_survey.dart';
import '../models/user.dart';
import 'mutual_aid_tasks.dart' show mutualAidInjuries;

/// 舉起 SOS 時送出的 Status（ADR-0004）：最近一次是輕傷／重傷就沿用；從未回報過、或最近一次是
/// 安全（安全不能帶 SOS），送「未宣告」。
String sosStatusFor(String? lastStatus) =>
    mutualAidInjuries.contains(lastStatus) ? lastStatus! : statusUndeclared;

/// 發送端持有的 SOS：Reporter 舉起之後，每一份 Health Report 都帶著它，直到撤回或回報安全
/// （GLOSSARY.md 的 SOS）。接收端只看同一 Reporter Handle 最新的一份，所以撤回不需要另外的封包。
class SosState {
  const SosState.lowered() : raisedAt = null;
  const SosState.raisedAt(DateTime this.raisedAt);

  /// 舉起的時間；沒有舉著時為 null。
  final DateTime? raisedAt;

  bool get raised => raisedAt != null;
}

/// 要送出的那一份 Health Report 的 Status 與 SOS 標記。
typedef SosReport = ({String status, bool sos});

/// 一個動作之後的 SOS 狀態，以及隨之要送出的回報。
typedef SosTransition = ({SosState state, SosReport report});

/// SOS 畫面長按送出。已經舉著時再送一次（例如補上位置）不改舉起的時間。
SosTransition raiseSos(SosState current, {required String? lastStatus, required DateTime now}) => (
      state: current.raised ? current : SosState.raisedAt(now),
      report: (status: sosStatusFor(lastStatus), sos: true),
    );

/// Health 畫面回報 [status]：舉著 SOS 時照樣帶著；回報安全就是撤回。
SosTransition reportStatus(SosState current, String status) => status == '安全'
    ? (state: const SosState.lowered(), report: (status: status, sos: false))
    : (state: current, report: (status: status, sos: current.raised));

/// Health 畫面送出一份回報。調查表選到需要立即救援的傷勢、Reporter 也同意時（[raise]），
/// 這份回報同時舉起 SOS，Status 照填的（輕傷／重傷）帶著；否則同 [reportStatus]。
SosTransition healthReportTransition(
  SosState current,
  String status, {
  required bool raise,
  required DateTime now,
}) {
  if (!raise) return reportStatus(current, status);
  if (!mutualAidInjuries.contains(status)) {
    throw ArgumentError.value(status, 'status', '只有受傷時才能一併舉起 SOS（安全不能帶 SOS）');
  }
  return raiseSos(current, lastStatus: status, now: now);
}

/// SOS 畫面的「撤回 SOS」＝回報安全。
///
/// 實機測試時發現，會按撤回的人通常就是已經安全了；再請 Reporter 選一次 Status 只是多一道關卡。
/// 「未宣告」本來就只能和 SOS 同時存在（ADR-0004），撤回時一律送安全也省掉這個問題。
/// 放下 SOS 但仍需協助的人，撤回之後再到 Health 畫面回報傷勢。
SosTransition withdrawSos() =>
    (state: const SosState.lowered(), report: (status: '安全', sos: false));

/// SOS 狀態存在本機，App 重啟後仍保留。
///
/// 鍵值比照 `health_status:<uid>` 綁帳號，換帳號登入不會繼承前一個人的 SOS；登出時也和 Status
/// 快取一樣保留（`AccountService.signOut`）。
abstract final class SosStore {
  static String _key(String uid) => 'sos_raised:$uid';

  static Future<SosState> load(String uid) async {
    final raw = (await SharedPreferences.getInstance()).getString(_key(uid));
    final raisedAt = raw == null ? null : DateTime.tryParse(raw);
    return raisedAt == null ? const SosState.lowered() : SosState.raisedAt(raisedAt);
  }

  static Future<void> save(String uid, SosState state) async {
    final prefs = await SharedPreferences.getInstance();
    final raisedAt = state.raisedAt;
    if (raisedAt == null) {
      await prefs.remove(_key(uid));
    } else {
      await prefs.setString(_key(uid), raisedAt.toUtc().toIso8601String());
    }
  }
}

/// SOS 畫面寫 `health_reports/{uid}` 的方式。兩種都以 merge 寫入：文件不存在時照樣建立，
/// 存在時沒列出的欄位保持原樣。
enum CloudSosWrite {
  /// 回報的內容變了：任務回到等待中（[taskResetFields]），舊的傷勢細項清掉。
  replace,

  /// 只改 Status、SOS、位置與時間：協助者已經在路上時，舉起或撤回 SOS、補送位置都不該讓
  /// 任務退回等待中（#83）。
  patch,
}

/// 這份回報要不要讓任務回到等待中（`taskStatus`／`helperId`）。健康回報與 SOS 都照這條規則。
///
/// 內容變了（Status 改變、還沒有文件時 [previousStatus] 為 null，或 [injuryChanged]），沿用舊的
/// 認領會讓協助者看到對不上的任務。已完成（`done`）的任務又帶著 SOS 也重新開一筆，否則這次求救
/// 不會出現在任何人的待救援清單上。其餘情況不動：重送相同內容不該讓路上的協助者丟掉任務。
bool reportResetsTask({
  required String? previousStatus,
  required String status,
  bool injuryChanged = false,
  required bool sos,
  String? taskStatus,
}) =>
    previousStatus != status || injuryChanged || (sos && taskStatus == 'done');

/// 後端那份回報（`health_reports.reportTime`，ISO-8601 字串）是不是和 [reportTime] 同一份或更新。
///
/// 比到秒，與 `firestore.rules` 的 `reportSecond` 相同：App 寫的帶毫秒，管理後台回填寫的到秒。
/// 讀不懂的值當作後端沒有這份回報。
bool backendHasReport(Object? backendReportTime, DateTime reportTime) {
  if (backendReportTime is! String) return false;
  final backend = DateTime.tryParse(backendReportTime);
  if (backend == null) return false;
  return backend.millisecondsSinceEpoch ~/ 1000 >= reportTime.millisecondsSinceEpoch ~/ 1000;
}

/// [reportResetsTask] 成立時整份寫入，否則只改那幾個欄位。
CloudSosWrite cloudSosWriteFor({
  required String? previousStatus,
  required String status,
  required bool sos,
  String? taskStatus,
}) =>
    reportResetsTask(previousStatus: previousStatus, status: status, sos: sos, taskStatus: taskStatus)
        ? CloudSosWrite.replace
        : CloudSosWrite.patch;

/// 寫進 `health_reports/{uid}` 的欄位（Detail Tier，ADR-0005）。
///
/// Status 一律照寫：本機以為的 Status 可能過期，只改 `sos` 會留下「安全＋SOS」這種救援端查不到
/// 的組合。這次沒有位置時不寫座標——不送假座標，也不把先前回報的真實位置抹成 null。
/// 姓名與居住區域一律在 UTF-8 字元邊界截斷後寫入，既有超長個人檔案不會讓規則擋下 SOS（ADR-0015）。
Map<String, Object?> cloudSosFields(
  CloudSosWrite mode, {
  required ({String id, String name, String area}) reporter,
  required SosReport report,
  required double? lat,
  required double? lng,
  required DateTime now,
}) =>
    {
      'reporterId': reporter.id,
      'name': truncateUtf8(reporter.name, FieldCaps.name),
      'area': truncateUtf8(reporter.area, FieldCaps.area),
      'status': report.status,
      'sos': report.sos,
      'reportTime': now.toUtc().toIso8601String(),
      if (lat != null && lng != null) ...{'lat': lat, 'lng': lng},
      if (mode == CloudSosWrite.replace) ...{
        'id': const Uuid().v4(),
        'description': null,
        ...taskResetFields,
      },
    };

/// 任務回到等待中時寫進 `health_reports` 的欄位。兩條寫入路徑都以 merge 寫，所以 Helper 按下的時間
/// （`acceptedAt`／`doneAt`，#176）要明寫成 null 才會清掉。
const Map<String, Object?> taskResetFields = {
  'taskStatus': 'waiting',
  'helperId': null,
  'acceptedAt': null,
  'doneAt': null,
};

/// 舉起或撤回 SOS 時，放進 Admin Envelope 的狀況調查（docs/ADMIN_ENVELOPE_V1.md 第 5 節）。
///
/// SOS 本身不帶狀況調查，沿用上一次的調查（[lastSurvey]）；從未填過調查時回傳 null（`presence`
/// bit1 為 0）。若這次 SOS 讓 Status 變成「安全」或「未宣告」，後端會清掉舊的傷勢細項
/// （[CloudSosWrite.replace] 的 `description: null`），這裡同步清掉 `injuries`，讓 Admin Envelope
/// 與後端持有的內容一致。
HealthSurvey? sosAdminEnvelopeSurvey(HealthSurvey? lastSurvey, String status) {
  if (lastSurvey == null) return null;
  if (status == '安全' || status == statusUndeclared) {
    return lastSurvey.copyWith(injuries: const []);
  }
  return lastSurvey.forStatus(status);
}

/// 寫進 `health_report_sensitive/{uid}` 的欄位（Sensitive Tier，ADR-0005）：個人檔案裡的電話、血型、
/// 病史與緊急聯絡人，協助你的 Verified Rescuer 才有這些資料。
///
/// 刻意不帶 `surveySensitive`：SOS 沒有狀況調查，以 merge 寫入時少了這個鍵，健康回報填過的
/// 「需要特別照顧的人」與補充說明才會留著（ADR-0007）。
Map<String, Object?> cloudSosSensitiveFields(AppUser user) => HealthReport(
      reporterId: user.id,
      name: user.name,
      status: statusUndeclared,
      reportTime: DateTime.now(),
      phone: user.phone,
      bloodType: user.bloodType,
      medicalInfo: user.medicalInfo,
      emergencyContactName: user.emergencyContactName,
      emergencyContactPhone: user.emergencyContactPhone,
      emergencyContactRelation: user.emergencyContactRelation,
    ).toSensitiveJson()
      ..remove('surveySensitive');
