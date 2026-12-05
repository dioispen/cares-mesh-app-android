import 'package:flutter/foundation.dart' show TargetPlatform;
import 'package:geolocator/geolocator.dart';

import '../models/health_report.dart' show BroadcastHealthReport, statusUndeclared;
import '../protocol/ble_packet_decoder.dart' show coordinateToE7;

/// 互救任務的進度。Firestore 上以 [TaskStatus.name] 存放（waiting / accepted / done）。
enum TaskStatus { waiting, accepted, done }

/// 需要協助的傷勢等級。安全不構成任務。
const mutualAidInjuries = {'輕傷', '重傷'};

/// 可能成為任務的 Status：[mutualAidInjuries] 加上「未宣告」。帶 SOS 的回報其 Status 必定是
/// 其中之一（ADR-0004），所以 Firestore 用這幾個值查詢就涵蓋所有 SOS，不必另外查 `sos`。
const mutualAidQueryStatuses = {...mutualAidInjuries, statusUndeclared};

/// 互救任務清單上的一筆。
///
/// 不可變：清單是每次重繪從 Firestore 文件與 BLE 封包重新組出來的，
/// 就地改欄位會在 build 期間動到別人持有的物件。
class MutualAidTask {
  final String id;
  final String name;
  final String userId;
  final String injury;
  final String location;

  /// 對方的居住區域（Detail Tier）。BLE 任務與沒填的回報為 null。
  final String? area;

  /// 對方的精確座標。沒有回報位置時為 null —— 導航按鈕要據此決定能不能按。
  /// BLE 任務與後端任務一樣是精確座標（ADR-0008）。
  final double? lat;
  final double? lng;

  /// 與自己的距離（公里）。自己或對方缺座標時為 null——這與「0 公里」是兩件事。
  final double? distanceKm;
  final String note;
  final TaskStatus status;

  /// 認領這筆任務的協助者 uid；無人認領時為 null。BLE 任務永遠為 null。
  final String? helperId;
  final bool isBle;

  /// Reporter 正舉著 SOS。[injury] 此時可能是「未宣告」。
  final bool sos;

  /// 這份回報是 Reporter 什麼時候發出的；讀不出來時為 null。BLE 任務不按時間移除，Rescuer 要看得出
  /// 回報有多舊，才不會把幾小時前的狀況當成現況。
  final DateTime? reportTime;

  /// Helper 按下「接受」與「完成」的時間（Helper 手機的時鐘，#176）。只有後端的任務有；沒有記錄、
  /// 放棄或重置之後為 null。
  final DateTime? acceptedAt;
  final DateTime? doneAt;

  const MutualAidTask({
    required this.id,
    required this.name,
    required this.userId,
    required this.injury,
    required this.location,
    this.area,
    this.lat,
    this.lng,
    required this.distanceKm,
    required this.note,
    this.status = TaskStatus.waiting,
    this.helperId,
    this.isBle = false,
    this.sos = false,
    this.reportTime,
    this.acceptedAt,
    this.doneAt,
  });

  MutualAidTask copyWith({TaskStatus? status, double? distanceKm}) =>
      withTaskState(status: status ?? this.status, helperId: helperId, distanceKm: distanceKm);

  /// 換掉進度與 Helper（[helperId] 可以是 null）。合併時以 Rescuer 自己的本機進度顯示後端落後的那筆
  /// 用得到（[buildMutualAidTasks]）。
  MutualAidTask withTaskState({required TaskStatus status, required String? helperId, double? distanceKm}) =>
      MutualAidTask(
        id: id,
        name: name,
        userId: userId,
        injury: injury,
        location: location,
        area: area,
        lat: lat,
        lng: lng,
        distanceKm: distanceKm ?? this.distanceKm,
        note: note,
        status: status,
        helperId: helperId,
        isBle: isBle,
        sos: sos,
        reportTime: reportTime,
        acceptedAt: acceptedAt,
        doneAt: doneAt,
      );

  /// 距離未知時不編故事：顯示「距離未知」而不是 0 公里。
  String get distanceLabel =>
      distanceKm == null ? '距離未知' : '${distanceKm!.toStringAsFixed(1)} km';
}

/// 詳情畫面的 Sensitive Tier（電話、血型、病史、緊急聯絡人）那一區該怎麼呈現（ADR-0005）。
enum SensitiveAccess {
  /// 沒有 Sensitive Tier 可看：BLE 任務只有 Broadcast Tier；舊版隨機 ID 的回報也沒有對應的
  /// health_report_sensitive 文件。
  none,

  /// 讀得到：自己是 Verified Rescuer，而且此刻正接著這筆任務。
  granted,

  /// 自己是 Verified Rescuer，但沒有接著這筆任務（還沒接、被別人接走或已完成）。
  acceptFirst,

  /// 不是 Verified Rescuer：就算接了任務也讀不到。
  verificationRequired,
}

/// 與 firestore.rules 的 health_report_sensitive 讀取條件一致；畫面先用它判斷，
/// 不去讀一定會被規則擋下的文件。
SensitiveAccess sensitiveAccessFor(
  MutualAidTask task, {
  required String? currentUserId,
  required bool isVerifiedRescuer,
}) {
  // 規則是看 health_reports/{reporter uid} 的任務狀態，文件 ID 不是 uid 的舊回報對不上。
  if (task.isBle || task.id != task.userId) return SensitiveAccess.none;
  if (!isVerifiedRescuer) return SensitiveAccess.verificationRequired;
  final helpingNow = currentUserId != null &&
      task.status == TaskStatus.accepted &&
      task.helperId == currentUserId;
  return helpingNow ? SensitiveAccess.granted : SensitiveAccess.acceptFirst;
}

/// Firestore 文件字串 → [TaskStatus]。
///
/// 認不出來（欄位缺席、舊文件、髒資料）一律當「等待中」，與 firestore.rules 裡
/// `resource.data.get('taskStatus', 'waiting')` 的預設一致。
TaskStatus taskStatusFromRaw(Object? raw) => switch (raw) {
      'accepted' => TaskStatus.accepted,
      'done' => TaskStatus.done,
      _ => TaskStatus.waiting,
    };

/// 一份 `health_reports` 文件的最小輸入形狀。
///
/// 刻意不收 `QueryDocumentSnapshot`，好讓這段排序／過濾邏輯能在沒有 Firebase
/// 的單元測試裡驗證。
typedef ReportEntry = ({String id, Map<String, dynamic> data});

/// 把 Firestore 回報與 BLE 廣播組成互救任務清單。
///
/// 規則：
/// * 同一位回報者只留最新的一筆（[latestReportPerReporter]）。
/// * 只留需要協助的傷勢（[mutualAidInjuries]），安全的回報不是任務；帶 SOS 的不論 Status
///   都列出（[isMutualAidTask]）。
/// * 排除自己的回報——自己的狀態在「我的狀態」頁，不該出現在待救援清單。
///   [currentUserId] 還沒讀到時一律不顯示任何 Firestore 任務，否則會閃出自己那筆。
/// * 後端與 BLE 上的同一份 Health Report 只列一筆（[sameHealthReport]，ADR-0010）：列後端那筆，
///   它有姓名，進度也是其他 Rescuer 看得到的那一份。兩邊是不同的 Health Report 時（例如 Reporter
///   上傳後只能經 mesh 更新），同一位 Reporter 仍是兩筆。
/// * 合併的那筆若有 Rescuer 自己在 BLE 那筆上的本機進度（[progress]），而後端落後（[planProgressSync]
///   要補寫），先以本機進度顯示：剛接下或完成的任務不會跑回「待救援」，補寫完成後後端就跟上了（#176）。
/// * SOS 排最前面；同一組內近的排前面，距離未知的排最後——未知不等於 0 公里，
///   不該插隊到最前面。
List<MutualAidTask> buildMutualAidTasks({
  required List<ReportEntry> reports,
  required List<MutualAidTask> bleTasks,
  required String? currentUserId,
  required double? myLat,
  required double? myLng,
  Map<String, TaskStatus> bleStatusOverrides = const {},
  List<BleTaskProgress> progress = const [],
}) {
  final tasks = <MutualAidTask>[];

  if (currentUserId != null) {
    for (final task in backendMutualAidTasks(reports, currentUserId: currentUserId, myLat: myLat, myLng: myLng)) {
      tasks.add(_withOwnProgress(task, progress, currentUserId));
    }
  }

  final backendTasks = [...tasks];
  for (final bleTask in bleTasks) {
    if (!isMutualAidTask(bleTask.injury, sos: bleTask.sos)) continue;
    if (backendTasks.any((backend) => sameHealthReport(backend, bleTask))) continue;
    tasks.add(bleTask.copyWith(
      status: bleStatusOverrides[bleTask.id] ?? bleTask.status,
    ));
  }

  tasks.sort((a, b) {
    if (a.sos != b.sos) return a.sos ? -1 : 1;
    final ad = a.distanceKm;
    final bd = b.distanceKm;
    if (ad == null && bd == null) return 0;
    if (ad == null) return 1;
    if (bd == null) return -1;
    return ad.compareTo(bd);
  });
  return tasks;
}

/// `health_reports` 文件組成的任務：每位 Reporter 只留最新一筆，排除 [currentUserId] 自己與不是任務的
/// 回報，不排序。[buildMutualAidTasks] 與合併時的補寫（[planProgressSync]）都從這裡取後端那筆。
List<MutualAidTask> backendMutualAidTasks(
  List<ReportEntry> reports, {
  required String currentUserId,
  double? myLat,
  double? myLng,
}) {
  final tasks = <MutualAidTask>[];
  for (final report in latestReportPerReporter(reports)) {
    final data = report.data;
    final reporterId = data['reporterId'] as String?;
    if (reporterId == null || reporterId == currentUserId) continue;

    final injury = data['status'] as String?;
    final sos = data['sos'] == true;
    if (injury == null || !isMutualAidTask(injury, sos: sos)) continue;

    final lat = (data['lat'] as num?)?.toDouble();
    final lng = (data['lng'] as num?)?.toDouble();
    final hasLocation = lat != null && lng != null;

    tasks.add(MutualAidTask(
      id: report.id,
      name: (data['name'] as String?)?.trim().isNotEmpty == true
          ? data['name'] as String
          : '未知',
      userId: reporterId,
      injury: injury,
      location: hasLocation ? _locationLabel(lat, lng) : '位置未提供',
      area: (data['area'] as String?)?.trim().isNotEmpty == true
          ? data['area'] as String
          : null,
      lat: lat,
      lng: lng,
      distanceKm: distanceKmBetween(myLat, myLng, lat, lng),
      note: (data['description'] as String?)?.trim().isNotEmpty == true
          ? data['description'] as String
          : '無補充說明',
      status: taskStatusFromRaw(data['taskStatus']),
      helperId: data['helperId'] as String?,
      sos: sos,
      reportTime: _reportTime(report),
      acceptedAt: _taskTime(data['acceptedAt']),
      doneAt: _taskTime(data['doneAt']),
    ));
  }
  return tasks;
}

/// 後端落後於自己的本機進度時，先以本機進度顯示（[buildMutualAidTasks]）。
MutualAidTask _withOwnProgress(MutualAidTask backend, List<BleTaskProgress> progress, String uid) {
  final own = progress.where((p) => p.belongsTo(uid) && p.appliesTo(backend)).firstOrNull;
  if (own == null) return backend;
  final plan = planProgressSync(backendStatus: backend.status, backendHelper: backend.helperId, local: own.status, uid: uid);
  if (plan.action != ProgressSyncAction.writeBack) return backend;
  return backend.withTaskState(status: own.status, helperId: own.status == TaskStatus.waiting ? null : uid);
}

/// `acceptedAt`／`doneAt`：Firestore store 先把 Timestamp 換成 [DateTime]；其他型別一律當作沒有。
DateTime? _taskTime(Object? raw) => raw is DateTime ? raw : null;

/// Rescuer 自己在一筆 BLE 任務上按下的進度（#176）。存在磁碟，App 重開後仍在；登出與緊急清除時清掉。
///
/// 合併時（後端那筆與 BLE 那筆是同一份 Health Report，ADR-0010），依 [planProgressSync] 比較後端與
/// 這份進度：後端落後就以自己的身分補寫 `health_reports`；後端與自己相同時留著，之後被蓋回 `waiting`
/// 時還補寫得回去；後端已經更前面就丟掉；被別人接走就保留後端。
class BleTaskProgress {
  const BleTaskProgress({
    required this.report,
    required this.status,
    required this.taskReportTime,
    this.helperId,
    this.acceptedAt,
    this.doneAt,
  });

  /// 這份進度目前適用的 Health Report：BLE 收到的最新一份。之後收到的較新回報沒讓任務重置
  /// （[reportResetsTask] 的規則）時跟著換成新的那份；重置時整份進度丟掉，不帶到新的回報。
  final BroadcastHealthReport report;

  /// 自己目前的進度。[TaskStatus.waiting] 是自己放棄了：後端還記著自己接下時要補寫放棄。
  final TaskStatus status;

  /// 寫進 `mesh_reports/{handle}/task/current` 的 `reportTime`：接下時那份回報的時間。之後完成或放棄
  /// 沿用它，免得同 Status 的較新回報進來後被 `task/current` 的規則擋下。
  final DateTime taskReportTime;

  /// 按下時登入的帳號；未登入時為 null，補寫時以當下登入的帳號寫。
  final String? helperId;

  /// 按下「接受」與「完成」的時間（自己手機的時鐘）。
  final DateTime? acceptedAt;
  final DateTime? doneAt;

  String get reporterHandle => report.reporterHandle;

  /// 這份進度可以由 [uid] 補寫：按下時是同一個帳號，或當時還沒登入。
  bool belongsTo(String uid) => helperId == null || helperId == uid;

  /// 這份進度屬於 [task] 那份 Health Report：BLE 那筆比 Reporter Handle 與回報時間，後端那筆比
  /// ADR-0010 的精確座標、回報時間（到秒）、Status 與 SOS（[sameHealthReport]）。
  bool appliesTo(MutualAidTask task) {
    if (!task.isBle) return sameHealthReport(task, bleTaskFrom(report, myLat: null, myLng: null));
    final at = task.reportTime;
    return task.userId == reporterHandle && at != null && _sameSecond(at, report.reportTime);
  }

  /// 換成較新、但沒讓任務重置的那份回報。
  BleTaskProgress withReport(BroadcastHealthReport newer) => BleTaskProgress(
        report: newer,
        status: status,
        taskReportTime: taskReportTime,
        helperId: helperId,
        acceptedAt: acceptedAt,
        doneAt: doneAt,
      );

  Map<String, Object?> toJson() => {
        'handle': report.reporterHandle,
        'reportStatus': report.status,
        'sos': report.sos,
        'lat': report.lat,
        'lng': report.lng,
        'reportTime': report.reportTime.millisecondsSinceEpoch,
        'taskStatus': status.name,
        'taskReportTime': taskReportTime.millisecondsSinceEpoch,
        'helperId': helperId,
        'acceptedAt': acceptedAt?.millisecondsSinceEpoch,
        'doneAt': doneAt?.millisecondsSinceEpoch,
      };

  /// 讀回 [toJson] 的內容；格式不對時回傳 null（丟掉那一筆，不讓整份進度讀不出來）。
  static BleTaskProgress? fromJson(Object? json) {
    if (json is! Map) return null;
    final handle = json['handle'];
    final reportStatus = json['reportStatus'];
    final reportTime = _utcFromMillis(json['reportTime']);
    final taskReportTime = _utcFromMillis(json['taskReportTime']);
    final status = TaskStatus.values.where((s) => s.name == json['taskStatus']).firstOrNull;
    final helperId = json['helperId'];
    final lat = json['lat'];
    final lng = json['lng'];
    if (handle is! String || reportStatus is! String || reportTime == null || taskReportTime == null) return null;
    if (status == null || (helperId != null && helperId is! String)) return null;
    if ((lat != null && lat is! num) || (lng != null && lng is! num)) return null;
    return BleTaskProgress(
      report: BroadcastHealthReport(
        reporterHandle: handle,
        status: reportStatus,
        sos: json['sos'] == true,
        lat: (lat as num?)?.toDouble(),
        lng: (lng as num?)?.toDouble(),
        reportTime: reportTime,
      ),
      status: status,
      taskReportTime: taskReportTime,
      helperId: helperId as String?,
      acceptedAt: _utcFromMillis(json['acceptedAt']),
      doneAt: _utcFromMillis(json['doneAt']),
    );
  }

  static DateTime? _utcFromMillis(Object? raw) =>
      raw is int ? DateTime.fromMillisecondsSinceEpoch(raw, isUtc: true) : null;
}

bool _sameSecond(DateTime a, DateTime b) =>
    a.millisecondsSinceEpoch ~/ 1000 == b.millisecondsSinceEpoch ~/ 1000;

/// 合併時，Rescuer 的本機進度與後端那筆比較的結果（#176）。
enum ProgressSyncAction {
  /// 後端已經更前面（例如自己在另一支手機上完成），或兩邊都是等待中：丟掉本機進度。
  discard,

  /// 後端就是自己的進度（自己接下或完成）：不寫，本機進度留著。Reporter 離線時送出的寫入晚到、依
  /// [reportResetsTask] 把任務蓋回 `waiting` 時，下次比較就是 [writeBack]。
  inSync,

  /// 後端落後：依 [ProgressSyncPlan] 的 `steps` 以自己的身分依序補寫 `health_reports`。
  writeBack,

  /// 後端已由別人接下：保留後端、丟掉本機進度，提示「可能已被其他夥伴先接走」。
  takenByOther,
}

/// [planProgressSync] 的結果；`steps` 只有 [ProgressSyncAction.writeBack] 時有內容。
typedef ProgressSyncPlan = ({ProgressSyncAction action, List<TaskStatus> steps});

/// 比較後端那筆（[backendStatus]、[backendHelper]）與 [uid] 自己的本機進度（[local]），決定怎麼補寫。
///
/// 補寫的每一步都是 `health_reports` 規則允許 Helper 走的一步（等待中 → 已接受 → 已完成，或已接受
/// → 等待中的放棄），所以後端落後兩步時依序寫兩次。
ProgressSyncPlan planProgressSync({
  required TaskStatus backendStatus,
  required String? backendHelper,
  required TaskStatus local,
  required String uid,
}) {
  const discard = (action: ProgressSyncAction.discard, steps: <TaskStatus>[]);
  const takenByOther = (action: ProgressSyncAction.takenByOther, steps: <TaskStatus>[]);
  ProgressSyncPlan writeBack(List<TaskStatus> steps) => (action: ProgressSyncAction.writeBack, steps: steps);

  if (backendStatus == TaskStatus.waiting) {
    return switch (local) {
      TaskStatus.waiting => discard,
      TaskStatus.accepted => writeBack(const [TaskStatus.accepted]),
      TaskStatus.done => writeBack(const [TaskStatus.accepted, TaskStatus.done]),
    };
  }
  if (backendHelper != uid) {
    // 別人接下或完成了（Helper 不明的也一樣：規則不讓自己從那裡往下走）。自己已經放棄的就沒什麼好說。
    return local == TaskStatus.waiting ? discard : takenByOther;
  }
  const inSync = (action: ProgressSyncAction.inSync, steps: <TaskStatus>[]);
  if (backendStatus == TaskStatus.done) return local == TaskStatus.done ? inSync : discard;
  // 後端是自己已接受。
  return switch (local) {
    TaskStatus.waiting => writeBack(const [TaskStatus.waiting]),
    TaskStatus.accepted => inSync,
    TaskStatus.done => writeBack(const [TaskStatus.done]),
  };
}

/// Helper 改一次任務進度（[MutualAidTaskStore.updateTask]）。[at] 是按下的時間：接受時是 `acceptedAt`，
/// 完成時是 `doneAt`，放棄時不用。
typedef TaskStep = ({TaskStatus status, String? helperId, DateTime? at});

/// [step] 寫進 `health_reports` 的欄位，與 firestore.rules 的 Helper 狀態機對應：接受時記下
/// `acceptedAt`、清掉 `doneAt`；完成時只記 `doneAt`（`acceptedAt` 不能動）；放棄時兩個時間都清掉。
Map<String, Object?> taskStepFields(TaskStep step) => switch (step.status) {
      TaskStatus.accepted => {
          'taskStatus': 'accepted',
          'helperId': step.helperId,
          'acceptedAt': step.at,
          'doneAt': null,
        },
      TaskStatus.done => {'taskStatus': 'done', 'helperId': step.helperId, 'doneAt': step.at},
      TaskStatus.waiting => {'taskStatus': 'waiting', 'helperId': null, 'acceptedAt': null, 'doneAt': null},
    };

/// 完成的時間不早於接受的時間（規則要求 `doneAt >= acceptedAt`）：兩支手機或改過的時鐘可能倒過來。
DateTime notBefore(DateTime time, DateTime? earliest) =>
    earliest != null && time.isBefore(earliest) ? earliest : time;

/// 後端的一筆與 BLE 的一筆是不是同一份 Health Report（ADR-0010）：精確座標、`reportTime`、Status
/// 與 SOS 全部相同。
///
/// * 座標以線路的解析度比較：後端的 `lat`／`lng` 用與原生端相同的規則換成 1e-7 度的整數
///   （[coordinateToE7]）。
/// * `reportTime` 比到秒：mesh 上只帶到秒，後端存到毫秒。兩邊是 Reporter 送出時的同一個時間。
/// * Status 與 SOS 也要相同：座標與時間相同、內容卻不同，代表其中一份不是 Reporter 送的。
/// * 任一邊沒有位置或時間就不算同一份：只剩 Status 與時間可比，不足以斷定是同一個人，寧可兩筆
///   都列，也不藏掉一個真實的求救。
bool sameHealthReport(MutualAidTask backend, MutualAidTask ble) {
  final (bLat, bLng, mLat, mLng) = (backend.lat, backend.lng, ble.lat, ble.lng);
  final (bTime, mTime) = (backend.reportTime, ble.reportTime);
  if (bLat == null || bLng == null || mLat == null || mLng == null) return false;
  if (bTime == null || mTime == null) return false;
  return coordinateToE7(bLat) == coordinateToE7(mLat) &&
      coordinateToE7(bLng) == coordinateToE7(mLng) &&
      bTime.millisecondsSinceEpoch ~/ 1000 == mTime.millisecondsSinceEpoch ~/ 1000 &&
      backend.injury == ble.injury &&
      backend.sos == ble.sos;
}

/// 任務清單上的座標，後端與 BLE 任務同一個格式。
String _locationLabel(double lat, double lng) =>
    '緯度 ${lat.toStringAsFixed(4)}, 經度 ${lng.toStringAsFixed(4)}';

/// 這份回報是不是互救任務：帶 SOS 的不論 Status 都是，否則只有 [mutualAidInjuries]。
bool isMutualAidTask(String status, {required bool sos}) =>
    sos || mutualAidInjuries.contains(status);

/// 每位回報者只留最新的一筆，維持原本的先後順序。
///
/// 改成一人一筆（文件 ID = uid）之後的過渡期，同一個人可能同時有舊版 add() 留下的
/// 隨機 ID 文件和新的 `{uid}` 文件。舊文件要等本人再回報一次才會被清掉，所以之後
/// 不再回報的人、還在用舊版 App 的人，都會在清單上留下重複或過期的任務。
///
/// reportTime 要先 parse 再比：舊文件是沒有 `Z` 的本地時間、新文件是 UTC，
/// 字串直接比大小會錯。時間相同或讀不出來時，優先留文件 ID 等於 uid 的那筆。
///
/// 只能在拿到的文件裡挑：查詢若已過濾掉「安全」，本人改回安全之後舊的傷勢文件
/// 仍會留在清單上，要等舊文件被清掉。
List<ReportEntry> latestReportPerReporter(List<ReportEntry> reports) {
  final latest = <String, ReportEntry>{};
  final order = <String>[];
  for (final report in reports) {
    final reporterId = report.data['reporterId'];
    // 沒有 reporterId 的文件交給呼叫端自己排除，這裡不去重也不吞掉。
    final key = reporterId is String ? reporterId : '\u0000${report.id}';
    final current = latest[key];
    if (current == null) {
      order.add(key);
      latest[key] = report;
    } else if (_isNewer(report, current, reporterId)) {
      latest[key] = report;
    }
  }
  return [for (final key in order) latest[key]!];
}

bool _isNewer(ReportEntry candidate, ReportEntry current, Object? reporterId) {
  final ct = _reportTime(candidate);
  final cur = _reportTime(current);
  if (ct != null && cur != null && ct != cur) return ct.isAfter(cur);
  if (ct != null && cur == null) return true;
  if (ct == null && cur != null) return false;
  return candidate.id == reporterId && current.id != reporterId;
}

DateTime? _reportTime(ReportEntry report) {
  final raw = report.data['reportTime'];
  return raw is String ? DateTime.tryParse(raw) : null;
}

/// BLE 收到的回報最多記幾位 Reporter，比照 Gateway 暫存的上限（`MeshGateway.MAX_HELD_REPORTS`）。
const maxBleReports = 1000;

/// 把收到的一份 BLE 廣播回報併入清單：同一 Reporter Handle 只留 reportTime 最新的一份。
///
/// 抵達順序不等於回報順序：封包會經不同路徑晚到，anti-entropy 同步也會在重新連上後
/// 補送斷線期間的回報（#91）。reportTime 較舊的直接忽略並回傳原本那份清單（identical），
/// 呼叫端可據此略過重繪。時間相同時以後到的為準——線路上只到秒，分不出先後。
///
/// 不按時間移除：手機沒電、不再更新的 SOS 反而最需要被看見。只有 Reporter 超過 [capacity] 位時，
/// 新來的擠掉回報最舊的那位。
List<BroadcastHealthReport> mergeBleReport(
  List<BroadcastHealthReport> current,
  BroadcastHealthReport incoming, {
  int capacity = maxBleReports,
}) {
  final index = current.indexWhere((r) => r.reporterHandle == incoming.reporterHandle);
  if (index < 0) {
    if (current.length < capacity) return [...current, incoming];
    final oldest = current.reduce((a, b) => b.reportTime.isBefore(a.reportTime) ? b : a);
    return [...current.where((r) => !identical(r, oldest)), incoming];
  }
  if (incoming.reportTime.isBefore(current[index].reportTime)) return current;
  return [...current]..[index] = incoming;
}

/// 一份 BLE 收到的回報在清單上的樣子。只有 Broadcast Tier：沒有名字、聯絡方式，位置是精確座標
/// （ADR-0008）。距離用 [myLat]／[myLng] 現算，所以會跟著自己的位置更新。
MutualAidTask bleTaskFrom(BroadcastHealthReport report, {required double? myLat, required double? myLng}) {
  final (lat, lng) = (report.lat, report.lng);
  return MutualAidTask(
    id: 'ble_${report.reporterHandle}',
    name: '匿名回報 ${report.reporterHandle.substring(0, 4)}',
    userId: report.reporterHandle,
    injury: report.status,
    location: lat != null && lng != null ? _locationLabel(lat, lng) : '位置未提供',
    lat: lat,
    lng: lng,
    distanceKm: distanceKmBetween(myLat, myLng, lat, lng),
    note: '來自 BLE 廣播・聯絡資訊需另行請求',
    isBle: true,
    sos: report.sos,
    reportTime: report.reportTime,
  );
}

/// 回報是多久以前的：「剛剛」、「5 分鐘前」、「3 小時前」、「2 天前」。不知道時間時回傳 null。
///
/// 回報時間由對方裝置的時鐘決定，比自己的晚（在未來）時說「剛剛」，不顯示負數。
String? reportAgeLabel(DateTime? reportTime, {required DateTime now}) {
  if (reportTime == null) return null;
  final age = now.difference(reportTime);
  if (age.inMinutes < 1) return '剛剛';
  if (age.inHours < 1) return '${age.inMinutes} 分鐘前';
  if (age.inDays < 1) return '${age.inHours} 小時前';
  return '${age.inDays} 天前';
}

/// 兩點間距離（公里）。任一端缺座標就回 null。
double? distanceKmBetween(
  double? fromLat,
  double? fromLng,
  double? toLat,
  double? toLng,
) {
  if (fromLat == null || fromLng == null || toLat == null || toLng == null) {
    return null;
  }
  return Geolocator.distanceBetween(fromLat, fromLng, toLat, toLng) / 1000;
}

/// 導航到某個座標時，要依序嘗試的 URI。
///
/// 先試該平台原生的地圖 App（救援者手上多半沒有網路，原生 App 至少能開、
/// 也可能有離線圖資），開不起來才退到 Google Maps 的網頁網址。
///
/// 回傳的是「候選清單」而不是單一 URI：launchUrl 對沒安裝的 App 會失敗，
/// 呼叫端要能往下一個試。
List<Uri> navigationUris({
  required double lat,
  required double lng,
  required TargetPlatform platform,
  String? label,
}) {
  final coords = '$lat,$lng';
  final name = (label == null || label.trim().isEmpty) ? null : label.trim();
  return [
    if (platform == TargetPlatform.iOS)
      Uri.parse('maps://?daddr=$coords')
    else if (platform == TargetPlatform.android)
      // 照 Android 文件的 geo:0,0?q=lat,lng(label) 格式，q= 裡的逗號不編碼。
      Uri.parse('geo:$coords?q=$coords'
          '${name == null ? '' : '(${Uri.encodeComponent(name)})'}'),
    Uri.parse('https://www.google.com/maps/dir/?api=1&destination=$coords'),
  ];
}
