import 'dart:async';
import 'dart:convert';

import 'package:cloud_firestore/cloud_firestore.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:flutter/foundation.dart' show compute, debugPrint;
import 'package:shared_preferences/shared_preferences.dart';

import '../bridge/bitchat_bridge.dart';
import '../models/health_report.dart';
import '../protocol/ble_packet_decoder.dart';
import 'health_report_publisher.dart';
import 'mutual_aid_tasks.dart';
import 'sos.dart' show reportResetsTask;

/// 讀取或寫入被 firestore.rules 擋下。
class TaskAccessDenied implements Exception {
  const TaskAccessDenied();

  @override
  String toString() => 'TaskAccessDenied';
}

/// BLE 任務的進度沒能寫進後端：寫入 `mesh_reports/{handle}/task/current` 失敗，或合併時發現後端那筆
/// 已由別人接下，自己的本機進度不寫回 `health_reports`（[takenByOther]，#176）。
class BleTaskSyncFailure {
  const BleTaskSyncFailure({
    required this.taskName,
    required this.reporterHandle,
    required this.status,
    required this.denied,
    this.takenByOther = false,
  });

  final String taskName;
  final String reporterHandle;

  /// 自己想寫進去的進度。
  final TaskStatus status;

  /// 被 firestore.rules 擋下（例如已被其他夥伴先接走）。
  final bool denied;

  /// 合併到後端那筆時，那筆已由別人接下或完成：保留後端，自己的本機進度丟掉。
  final bool takenByOther;
}

/// [MutualAidTaskBoard] 與 Firestore 之間的 seam。被規則擋下時以 [TaskAccessDenied] 表示。
abstract interface class MutualAidTaskStore {
  /// 監聽可能成為任務的 `health_reports`（[mutualAidQueryStatuses]）。
  Stream<List<ReportEntry>> watchReports();

  /// [uid] 在 `rescuers` 名單上。讀不到（離線、逾時）時當作不是：詳情畫面頂多少顯示聯絡資訊。
  Future<bool> isVerifiedRescuer(String uid);

  /// 寫回 `health_reports/{reportId}` 的任務進度（欄位見 [taskStepFields]）。
  ///
  /// 呼叫當下寫入就進了 Firestore 的離線佇列，同一支手機的寫入依呼叫的順序送到伺服器；回傳的 Future
  /// 等伺服器確認才完成，被規則擋下時以 [TaskAccessDenied] 表示。
  Future<void> updateTask(String reportId, TaskStep step);

  /// 寫入 `mesh_reports/{reporterHandle}/task/current` 的任務進度（ADMIN_ENVELOPE_V1.md 第 11 節）。
  /// [acceptedAt]／[doneAt] 是 Helper 按下的時間，放棄時兩者都是 null。
  ///
  /// 呼叫當下寫入就進了 Firestore 的離線佇列；回傳的 Future 等伺服器確認才完成，被規則擋下時以
  /// [TaskAccessDenied] 表示。
  Future<void> updateMeshTask(
    String reporterHandle, {
    required TaskStatus status,
    required String? helperId,
    required DateTime reportTime,
    required DateTime? acceptedAt,
    required DateTime? doneAt,
  });

  /// Reporter 的 `health_report_sensitive` 文件；不存在時回傳 null。
  Future<Map<String, dynamic>?> readSensitive(String reporterUid);
}

class _FirestoreMutualAidTaskStore implements MutualAidTaskStore {
  const _FirestoreMutualAidTaskStore();

  FirebaseFirestore get _db => FirebaseFirestore.instance;

  static Object _classify(Object error) =>
      error is FirebaseException && error.code == 'permission-denied' ? const TaskAccessDenied() : error;

  @override
  Stream<List<ReportEntry>> watchReports() => _db
      .collection('health_reports')
      .where('status', whereIn: mutualAidQueryStatuses.toList())
      .snapshots()
      .map((snapshot) => [for (final doc in snapshot.docs) (id: doc.id, data: _withTaskTimes(doc.data()))])
      .handleError((Object e) => throw _classify(e));

  /// `acceptedAt`／`doneAt` 在 Firestore 是 Timestamp，換成 [DateTime]，讓 [backendMutualAidTasks] 不必
  /// 認得 Firestore 的型別。
  static Map<String, dynamic> _withTaskTimes(Map<String, dynamic> data) {
    final (acceptedAt, doneAt) = (data['acceptedAt'], data['doneAt']);
    if (acceptedAt is! Timestamp && doneAt is! Timestamp) return data;
    return {
      ...data,
      'acceptedAt': acceptedAt is Timestamp ? acceptedAt.toDate().toUtc() : acceptedAt,
      'doneAt': doneAt is Timestamp ? doneAt.toDate().toUtc() : doneAt,
    };
  }

  @override
  Future<bool> isVerifiedRescuer(String uid) async {
    try {
      final doc = await _db.collection('rescuers').doc(uid).get().timeout(const Duration(seconds: 5));
      return doc.exists;
    } catch (e) {
      debugPrint('load rescuer status failed: $e');
      return false;
    }
  }

  @override
  Future<void> updateTask(String reportId, TaskStep step) async {
    try {
      await _db.collection('health_reports').doc(reportId).update({
        for (final MapEntry(:key, :value) in taskStepFields(step).entries)
          key: value is DateTime ? Timestamp.fromDate(value) : value,
      });
    } catch (e) {
      throw _classify(e);
    }
  }

  @override
  Future<void> updateMeshTask(
    String reporterHandle, {
    required TaskStatus status,
    required String? helperId,
    required DateTime reportTime,
    required DateTime? acceptedAt,
    required DateTime? doneAt,
  }) async {
    try {
      await _db.collection('mesh_reports').doc(reporterHandle).collection('task').doc('current').set({
        'taskStatus': status.name,
        'helperId': helperId,
        'reportTime': Timestamp.fromDate(reportTime),
        'updatedAt': FieldValue.serverTimestamp(),
        'acceptedAt': acceptedAt == null ? null : Timestamp.fromDate(acceptedAt),
        'doneAt': doneAt == null ? null : Timestamp.fromDate(doneAt),
      });
    } catch (e) {
      throw _classify(e);
    }
  }

  @override
  Future<Map<String, dynamic>?> readSensitive(String reporterUid) async {
    try {
      return (await _db.collection('health_report_sensitive').doc(reporterUid).get()).data();
    } catch (e) {
      throw _classify(e);
    }
  }
}

/// Rescuer 在 BLE 任務上的本機進度存放處（#176）。整份讀、整份寫：筆數很少（[maxBleTaskProgress]）。
abstract interface class BleTaskProgressStore {
  Future<List<BleTaskProgress>> load();

  /// 整份換掉；空的就是清掉。
  Future<void> save(List<BleTaskProgress> progress);
}

/// 存在 SharedPreferences（App 的私有儲存空間）。只記自己按過的任務，不記收到的每一份回報：
/// 收到的 BLE 回報仍只放記憶體（[MutualAidTaskBoard]）。
class _PrefsBleTaskProgressStore implements BleTaskProgressStore {
  const _PrefsBleTaskProgressStore();

  static const _key = 'mutual_aid_ble_progress';

  @override
  Future<List<BleTaskProgress>> load() async {
    final raw = (await SharedPreferences.getInstance()).getString(_key);
    if (raw == null) return const [];
    final decoded = jsonDecode(raw);
    if (decoded is! List) return const [];
    return [for (final item in decoded) ?BleTaskProgress.fromJson(item)];
  }

  @override
  Future<void> save(List<BleTaskProgress> progress) async {
    final prefs = await SharedPreferences.getInstance();
    if (progress.isEmpty) {
      await prefs.remove(_key);
    } else {
      await prefs.setString(_key, jsonEncode([for (final p in progress) p.toJson()]));
    }
  }
}

/// 本機進度最多記幾位 Reporter；超過時丟掉回報最舊的那位。
const maxBleTaskProgress = 200;

/// 本機進度保留多久：回報時間超過這麼久的，App 讀回進度時就丟掉，不留成長期紀錄。
const bleTaskProgressRetention = Duration(days: 7);

/// 任務清單讀不到的原因。
enum TaskListError {
  /// 被 firestore.rules 擋下。離線時監聽不會報錯，而是給本機快取，所以多半是這個。
  denied,

  /// 其他錯誤。
  failed,
}

/// 改任務進度的結果。
enum TaskUpdate {
  updated,

  /// Firestore 任務要有帳號才能接：規則要求 helperId 等於登入的 uid。
  signInRequired,

  /// 寫入失敗，例如已被別人接走。
  failed,
}

/// 某一刻的互救任務清單。
class MutualAidTaskList {
  const MutualAidTaskList._({
    required List<ReportEntry> reports,
    required List<BroadcastHealthReport> bleReports,
    required Map<String, TaskStatus> bleProgress,
    required List<BleTaskProgress> progress,
    required this.loaded,
    required this.error,
  }) : _reports = reports,
       _bleReports = bleReports,
       _bleProgress = bleProgress,
       _progress = progress;

  final List<ReportEntry> _reports;
  final List<BroadcastHealthReport> _bleReports;
  final Map<String, TaskStatus> _bleProgress;
  final List<BleTaskProgress> _progress;

  /// 第一批 Firestore 文件到了（或讀取失敗）。還沒到時清單是空的不代表沒有人需要協助。
  final bool loaded;

  /// Firestore 那一路讀不到的原因；讀得到時為 null。BLE 收到的任務照樣列出。
  final TaskListError? error;

  /// 依自己目前的位置（[lat]／[lng]）排好的任務；沒有定位時距離未知。[currentUserId] 還不知道時不列
  /// 任何 Firestore 任務，免得閃出自己那筆。
  List<MutualAidTask> tasksNear({double? lat, double? lng, String? currentUserId}) => buildMutualAidTasks(
    reports: _reports,
    bleTasks: [for (final report in _bleReports) bleTaskFrom(report, myLat: lat, myLng: lng)],
    currentUserId: currentUserId,
    myLat: lat,
    myLng: lng,
    bleStatusOverrides: _bleProgress,
    progress: _progress,
  );
}

/// 互救任務清單：Firestore 上別人的 Health Report，加上 BLE 收到的匿名回報。
class MutualAidTaskBoard {
  MutualAidTaskBoard({
    MutualAidTaskStore store = const _FirestoreMutualAidTaskStore(),
    BleTaskProgressStore progressStore = const _PrefsBleTaskProgressStore(),
    Stream<Map<String, dynamic>> Function() events = BitchatBridge.events,
    Future<String> Function()? ownHandle,
    Future<HealthReportPayload?> Function(List<int> payload) decode = _decodeInBackground,
    String? Function() signedInUid = _firebaseUid,
    DateTime Function() now = DateTime.now,
    int bleCapacity = maxBleReports,
  }) : _store = store,
       _progressStore = progressStore,
       _events = events,
       _ownHandle = ownHandle ?? HealthReportPublisher.instance.reporterHandle,
       _decode = decode,
       _signedInUid = signedInUid,
       _now = now,
       _bleCapacity = bleCapacity;

  /// app 層級的那一份；screen 的建構子可以換成測試替身。
  static final MutualAidTaskBoard instance = MutualAidTaskBoard();

  final MutualAidTaskStore _store;
  final BleTaskProgressStore _progressStore;
  final Stream<Map<String, dynamic>> Function() _events;
  final Future<String> Function() _ownHandle;
  final Future<HealthReportPayload?> Function(List<int> payload) _decode;

  /// 寫入 Firestore 用的帳號（規則看的 `request.auth.uid`）；沒登入時為 null。
  final String? Function() _signedInUid;
  final DateTime Function() _now;
  final int _bleCapacity;

  StreamSubscription<Map<String, dynamic>>? _collecting;

  /// 每次 [clear] 加一。清除之前收到、清除之後才解碼完的回報不能留下來。
  int _generation = 0;

  /// BLE 收到的回報，每個 Reporter Handle 一份。只放記憶體：寫進磁碟會累積成「誰在何時出現在附近」
  /// 的長期紀錄（ADR-0006 同樣的考量）。
  List<BroadcastHealthReport> _bleReports = const [];

  /// 自己在 BLE 任務上按下的進度，以 Reporter Handle 為鍵（#176）。和收到的回報不同，這份存到磁碟：
  /// 只記自己接下過的任務，App 重開後合併到後端那筆時才補寫得回去。已登入時每一步也同時寫進
  /// `mesh_reports/{handle}/task/current` 給 Administrator，其他 Rescuer 仍看不到。
  final Map<String, BleTaskProgress> _progress = {};

  /// 讀回磁碟上的進度；讀完之前不改 [_progress]，免得寫回磁碟時蓋掉還沒讀到的那些。
  Future<void>? _loading;
  bool _loaded = false;

  /// 依序寫進磁碟。
  Future<void> _saving = Future.value();

  /// 正在補寫 `health_reports` 的 Reporter Handle：補寫完成前不重複發出。
  final Set<String> _writingBack = {};

  /// 開著的清單最近收到的 `health_reports`。沒有人開著清單時為 null：只在有最新後端資料時補寫。
  List<ReportEntry>? _latestReports;

  /// 開著的清單，BLE 那一路有變化時通知它們。
  final Set<void Function()> _watchers = {};

  /// 開著的畫面，BLE 任務寫入 Firestore 失敗時通知它們。
  final Set<void Function(BleTaskSyncFailure)> _failureWatchers = {};

  /// 沒有畫面監聽時先暫存的寫入失敗（例如離線接下後在背景連上網被規則擋下），下次監聽時補送。
  final List<BleTaskSyncFailure> _pendingFailures = [];

  /// 開始收 BLE 廣播的 Health Report。app 啟動時呼叫一次，之後不必開著清單也照樣收：只在頁面
  /// 開著時收，會漏掉 Rescuer 沒在看清單時經過的回報。可重複呼叫，只有第一次有效。
  void startCollecting() {
    unawaited(_ensureLoaded());
    _collecting ??= _events().listen(
      (event) => unawaited(_receive(event)),
      // 沒有原生端的平台（iOS 模擬機、桌機）會丟 MissingPluginException。收不到 BLE 廣播不影響
      // Firestore 那條路，記錄下來就好。
      onError: (Object e) => debugPrint('bitchat bridge stream unavailable: $e'),
    );
  }

  /// 忘掉收到的回報與本機的進度（連同磁碟上的），之後照常收。登出與緊急清除時呼叫：下一個登入的人
  /// 不該看到前一個人接了哪些任務。回傳的 Future 在磁碟上的進度清掉後完成。
  Future<void> clear() {
    _generation++;
    _bleReports = const [];
    _progress.clear();
    _writingBack.clear();
    _pendingFailures.clear();
    // 磁碟上的也一起清掉，不必再讀；還在讀的那次看到 generation 變了就不採用。
    _loading = Future.value();
    _loaded = true;
    _notifyWatchers();
    // 不排在之前的寫入後面（那些看到 generation 變了就不寫）：清除不必等它們，也不會被它們寫回去。
    final cleared = _progressStore.save(const []).catchError(
      (Object e) => debugPrint('clear mutual aid progress failed: $e'),
    );
    _saving = cleared;
    return cleared;
  }

  Future<void> _ensureLoaded() => _loading ??= _load();

  Future<void> _load() async {
    final generation = _generation;
    List<BleTaskProgress> stored;
    try {
      stored = await _progressStore.load();
    } catch (e) {
      // 讀不到（例如沒有原生端的測試環境）就當作沒有，照樣能接任務。
      debugPrint('load mutual aid progress failed: $e');
      stored = const [];
    }
    if (generation != _generation) return;
    final cutoff = _now().subtract(bleTaskProgressRetention);
    var expired = false;
    for (final progress in stored) {
      if (progress.report.reportTime.isBefore(cutoff)) {
        expired = true;
        continue;
      }
      _progress.putIfAbsent(progress.reporterHandle, () => progress);
    }
    _loaded = true;
    if (expired) _persist();
    _notifyWatchers();
    _reconcile();
  }

  /// 把目前的本機進度寫進磁碟，依呼叫的順序。寫不進去只留 log：記憶體裡的進度照常使用。輪到時已經
  /// [clear] 過就不寫，免得把清掉的進度寫回去。
  void _persist() {
    final snapshot = List<BleTaskProgress>.of(_progress.values);
    final generation = _generation;
    _saving = _saving
        .then((_) => generation == _generation ? _progressStore.save(snapshot) : null)
        .catchError((Object e) => debugPrint('save mutual aid progress failed: $e'));
  }

  /// 記下一份本機進度；超過 [maxBleTaskProgress] 時丟掉回報最舊的那位（不會是剛記下的這位）。
  void _putProgress(BleTaskProgress progress) {
    _progress[progress.reporterHandle] = progress;
    while (_progress.length > maxBleTaskProgress) {
      final oldest = _progress.values
          .where((p) => p.reporterHandle != progress.reporterHandle)
          .reduce((a, b) => b.report.reportTime.isBefore(a.report.reportTime) ? b : a);
      _progress.remove(oldest.reporterHandle);
    }
  }

  Future<void> _receive(Map<String, dynamic> event) async {
    // 原生端轉來的是原始封包，Flutter 自己解析。
    if (event['type'] != 'packet') return;
    if ((event['packetType'] as num?)?.toInt() != BlePacketType.healthReport) return;
    final payload = event['payload'];
    if (payload is! List) return;
    final generation = _generation;

    final decoded = await _decode(List<int>.from(payload));
    if (decoded == null) return;
    // 不列自己發出的回報（Broadcast Tier 沒有帳號 ID，以 Reporter Handle 比對）。
    if (decoded.reporterHandle == await _ownHandle()) return;
    await _ensureLoaded();
    if (generation != _generation) return;

    final incoming = decoded.toBroadcastReport();
    final merged = mergeBleReport(_bleReports, incoming, capacity: _bleCapacity);
    if (identical(merged, _bleReports)) return;
    final before = {for (final report in _bleReports) report.reporterHandle};
    _bleReports = merged;
    var progressChanged = _followNewerReport(incoming);
    // 被擠掉的 Reporter，本機進度也一起忘掉。
    final kept = {for (final report in merged) report.reporterHandle};
    for (final handle in before.difference(kept)) {
      progressChanged = _progress.remove(handle) != null || progressChanged;
    }
    if (progressChanged) _persist();
    _notifyWatchers();
    if (progressChanged) _reconcile();
  }

  /// 同一位 Reporter 較新的回報進來時，本機進度跟著換成新的那份，或回到等待中（整份丟掉）。規則與
  /// Firestore 任務相同（[reportResetsTask]）：Status 變了，或已完成的任務又帶著 SOS。重送相同內容
  /// 不重置，路上的協助者不會丟掉任務。
  ///
  /// `reportTime` 沒有比較新的是同一則陳述，不是較新的回報：Reporter 的裝置每 30 分鐘重發舉著 SOS
  /// 的回報，`reportTime` 不變（ADR-0012）。否則 Rescuer 標成已完成之後，每次重發都會讓它重開。
  ///
  /// 比較的是進度記著的那份回報，不是記憶體裡上一份：App 重開後記憶體是空的，進度仍在磁碟上。
  bool _followNewerReport(BroadcastHealthReport incoming) {
    final handle = incoming.reporterHandle;
    final progress = _progress[handle];
    if (progress == null || !incoming.reportTime.isAfter(progress.report.reportTime)) return false;
    if (reportResetsTask(
      previousStatus: progress.report.status,
      status: incoming.status,
      sos: incoming.sos,
      taskStatus: progress.status.name,
    )) {
      _progress.remove(handle);
    } else {
      _progress[handle] = progress.withReport(incoming);
    }
    return true;
  }

  void _notifyWatchers() {
    for (final watcher in [..._watchers]) {
      watcher();
    }
  }

  /// BLE 那筆顯示的本機進度：只套用在進度所屬的那份回報上。
  Map<String, TaskStatus> _bleStatusOverrides() {
    final overrides = <String, TaskStatus>{};
    for (final report in _bleReports) {
      final progress = _progress[report.reporterHandle];
      if (progress == null) continue;
      final task = bleTaskFrom(report, myLat: null, myLng: null);
      if (progress.appliesTo(task)) overrides[task.id] = progress.status;
    }
    return overrides;
  }

  /// 監聽任務清單。Firestore 只在有人監聽時讀：頁面關著時不必在背景持續讀整個 collection。
  Stream<MutualAidTaskList> watch() {
    StreamSubscription<List<ReportEntry>>? reportsSubscription;
    var reports = const <ReportEntry>[];
    var loaded = false;
    TaskListError? error;
    late final StreamController<MutualAidTaskList> controller;

    void emit() {
      if (controller.isClosed) return;
      controller.add(
        MutualAidTaskList._(
          reports: reports,
          bleReports: _bleReports,
          bleProgress: Map.unmodifiable(_bleStatusOverrides()),
          progress: List.unmodifiable(_progress.values),
          loaded: loaded,
          error: error,
        ),
      );
    }

    controller = StreamController<MutualAidTaskList>(
      onListen: () {
        _watchers.add(emit);
        emit();
        unawaited(_ensureLoaded());
        reportsSubscription = _store.watchReports().listen(
          (latest) {
            reports = latest;
            _latestReports = latest;
            loaded = true;
            error = null;
            emit();
            _reconcile();
          },
          onError: (Object e) {
            debugPrint('health_reports stream failed: $e');
            loaded = true;
            error = e is TaskAccessDenied ? TaskListError.denied : TaskListError.failed;
            emit();
          },
        );
      },
      onCancel: () async {
        _watchers.remove(emit);
        if (_watchers.isEmpty) _latestReports = null;
        await reportsSubscription?.cancel();
        await controller.close();
      },
    );
    return controller.stream;
  }

  /// 監聽 BLE 任務進度寫入 Firestore 失敗的事件（例如兩位 Rescuer 離線接下同一筆，後到者在連回網路
  /// 時被規則擋下），以及合併時發現後端那筆已由別人接下（[BleTaskSyncFailure.takenByOther]）。
  /// 發生時若沒有監聽者，先暫存起來，下次監聽時補送，直到 [clear]。
  Stream<BleTaskSyncFailure> watchBleSyncFailures() {
    late final StreamController<BleTaskSyncFailure> controller;
    void deliver(BleTaskSyncFailure failure) {
      if (!controller.isClosed) controller.add(failure);
    }

    controller = StreamController<BleTaskSyncFailure>(
      onListen: () {
        _failureWatchers.add(deliver);
        if (_pendingFailures.isNotEmpty) {
          final pending = [..._pendingFailures];
          _pendingFailures.clear();
          for (final failure in pending) {
            deliver(failure);
          }
        }
      },
      onCancel: () async {
        _failureWatchers.remove(deliver);
        await controller.close();
      },
    );
    return controller.stream;
  }

  void _emitBleSyncFailure(BleTaskSyncFailure failure) {
    if (_failureWatchers.isEmpty) {
      _pendingFailures.add(failure);
      return;
    }
    for (final watcher in [..._failureWatchers]) {
      watcher(failure);
    }
  }

  /// [uid] 是不是 Verified Rescuer，只用來決定詳情畫面怎麼說明，真正的把關在 firestore.rules。
  /// 讀不到時當作不是。
  Future<bool> isVerifiedRescuer(String uid) => _store.isVerifiedRescuer(uid);

  /// 按下的時間，到毫秒：存進磁碟後讀回來仍是同一個值，`task/current` 規則比對 `acceptedAt` 時才對得上。
  DateTime _clock() => DateTime.fromMillisecondsSinceEpoch(_now().millisecondsSinceEpoch, isUtc: true);

  /// 把 [task] 的進度改成 [next]。Firestore 任務寫回 `health_reports`，讓 Reporter 與其他協助者看到
  /// 同一份進度；BLE 任務立即更新本機進度（存到磁碟），已登入時同時寫入
  /// `mesh_reports/{handle}/task/current` 給 Administrator（沒網路時交給離線佇列，不阻塞畫面；寫入失敗
  /// 經 [watchBleSyncFailures] 回報）。兩者都記下按下的時間（`acceptedAt`／`doneAt`）。
  Future<TaskUpdate> updateStatus(MutualAidTask task, TaskStatus next, {required String? currentUserId}) async {
    // 已讀回時不 await：BLE 任務的進度在同一輪就更新完，清單先收到新進度，呼叫端才接著往下。
    if (!_loaded) await _ensureLoaded();
    final now = _clock();
    if (task.isBle) {
      final reportTime = task.reportTime;
      if (reportTime == null) return TaskUpdate.failed;
      final previous = _progress[task.userId];
      final current = previous != null && previous.appliesTo(task) ? previous : null;
      final progress = BleTaskProgress(
        report: BroadcastHealthReport(
          reporterHandle: task.userId,
          status: task.injury,
          sos: task.sos,
          lat: task.lat,
          lng: task.lng,
          reportTime: reportTime,
        ),
        status: next,
        // 完成或放棄時沿用接下時的 reportTime，task/current 的規則才認得是同一件任務。
        taskReportTime: next == TaskStatus.accepted ? reportTime : (current?.taskReportTime ?? reportTime),
        helperId: currentUserId,
        acceptedAt: switch (next) {
          TaskStatus.accepted => now,
          TaskStatus.done => current?.acceptedAt,
          TaskStatus.waiting => null,
        },
        doneAt: next == TaskStatus.done ? notBefore(now, current?.acceptedAt) : null,
      );
      _putProgress(progress);
      _persist();
      _notifyWatchers();
      if (currentUserId != null) {
        unawaited(_syncMeshTask(task: task, progress: progress, uid: currentUserId, generation: _generation));
      }
      _reconcile();
      return TaskUpdate.updated;
    }
    if (currentUserId == null) return TaskUpdate.signInRequired;
    // 自己直接改了後端那筆：之後以後端為準，BLE 那筆的本機進度不再補寫（否則放棄之後又被補寫回已接受）。
    _dropProgressFor(task);
    try {
      await _store.updateTask(task.id, (
        status: next,
        helperId: next == TaskStatus.waiting ? null : currentUserId,
        at: switch (next) {
          TaskStatus.accepted => now,
          TaskStatus.done => notBefore(now, task.acceptedAt),
          TaskStatus.waiting => null,
        },
      ));
      return TaskUpdate.updated;
    } catch (e) {
      debugPrint('updateTaskStatus failed: $e');
      return TaskUpdate.failed;
    }
  }

  void _dropProgressFor(MutualAidTask backend) {
    final handles = [
      for (final progress in _progress.values)
        if (progress.appliesTo(backend)) progress.reporterHandle,
    ];
    if (handles.isEmpty) return;
    handles.forEach(_progress.remove);
    _persist();
    _notifyWatchers();
  }

  Future<void> _syncMeshTask({
    required MutualAidTask task,
    required BleTaskProgress progress,
    required String uid,
    required int generation,
  }) async {
    try {
      await _store.updateMeshTask(
        task.userId,
        status: progress.status,
        helperId: progress.status == TaskStatus.waiting ? null : uid,
        reportTime: progress.taskReportTime,
        acceptedAt: progress.acceptedAt,
        doneAt: progress.doneAt,
      );
    } catch (e) {
      debugPrint('updateMeshTask failed: $e');
      if (generation != _generation) return;
      _emitBleSyncFailure(
        BleTaskSyncFailure(
          taskName: task.name,
          reporterHandle: task.userId,
          status: progress.status,
          denied: e is TaskAccessDenied,
        ),
      );
    }
  }

  /// 合併時補寫（#176）：後端那筆與 BLE 那筆是同一份 Health Report（ADR-0010），而自己有那份回報的
  /// 本機進度時，依 [planProgressSync] 比較。不論管理後台的回填與 Reporter 本人上傳誰先誰後，
  /// 自己的進度最後都會出現在 `health_reports`：
  ///
  /// * 後端落後（例如回填只帶到 `waiting`、Reporter 本人的寫入先到而回填沒有帶入進度）：以自己的
  ///   身分依序補寫缺少的步驟。
  /// * 後端就是自己的進度：不寫，本機進度留著，之後後端又落後時再補寫一次。Reporter 本人晚到的寫入
  ///   已經由規則擋下、不會把同一份回報的進度蓋回 `waiting`（firestore.rules 的
  ///   `ownerResetsOnlyWithNewerReport`），這裡仍留著補寫當作保險。留到 [bleTaskProgressRetention]
  ///   過了、對方送出新的回報、自己直接改了後端那筆，或登出為止。
  /// * 後端已由別人接下：保留後端、丟掉本機進度，提示可能已被其他夥伴先接走。
  /// * 後端已經更前面（自己在別處完成），或兩邊都是等待中：丟掉本機進度。
  ///
  /// 要有開著的清單（最新的 `health_reports`）與登入的帳號才做；沒有時本機進度留著，下次再比。
  void _reconcile() {
    final reports = _latestReports;
    if (!_loaded || reports == null || _progress.isEmpty) return;
    final uid = _signedInUid();
    if (uid == null) return;
    final backend = backendMutualAidTasks(reports, currentUserId: uid);
    var changed = false;
    for (final progress in [..._progress.values]) {
      final handle = progress.reporterHandle;
      if (_writingBack.contains(handle)) continue;
      if (!progress.belongsTo(uid)) {
        // 前一個帳號留下的進度（登出時本來就會清掉）：不以現在的帳號補寫。
        _progress.remove(handle);
        changed = true;
        continue;
      }
      final match = backend.where(progress.appliesTo).firstOrNull;
      if (match == null) continue;
      final plan = planProgressSync(
        backendStatus: match.status,
        backendHelper: match.helperId,
        local: progress.status,
        uid: uid,
      );
      switch (plan.action) {
        case ProgressSyncAction.discard:
          _progress.remove(handle);
          changed = true;
        case ProgressSyncAction.inSync:
          break;
        case ProgressSyncAction.takenByOther:
          _progress.remove(handle);
          changed = true;
          _emitTakenByOther(match, progress);
        case ProgressSyncAction.writeBack:
          _writingBack.add(handle);
          unawaited(_writeBack(match, progress, plan.steps, uid));
      }
    }
    if (changed) {
      _persist();
      _notifyWatchers();
    }
  }

  /// 依序發出補寫，不等前一步的伺服器確認：Firestore 依呼叫的順序送出同一支手機的寫入，離線時一起
  /// 排在佇列裡，伺服器上的規則看到的是前一步寫完的文件。
  Future<void> _writeBack(MutualAidTask backend, BleTaskProgress progress, List<TaskStatus> steps, String uid) async {
    final generation = _generation;
    final handle = progress.reporterHandle;
    var acceptedAt = backend.acceptedAt;
    final writes = <Future<void>>[];
    for (final step in steps) {
      final at = switch (step) {
        TaskStatus.accepted => progress.acceptedAt ?? _clock(),
        TaskStatus.done => notBefore(progress.doneAt ?? _clock(), acceptedAt),
        TaskStatus.waiting => null,
      };
      if (step == TaskStatus.accepted) acceptedAt = at;
      writes.add(_store.updateTask(backend.id, (status: step, helperId: step == TaskStatus.waiting ? null : uid, at: at)));
    }
    final errors = <Object>[];
    await Future.wait([for (final write in writes) write.catchError((Object e) => errors.add(e))]);
    if (generation != _generation) return;
    _writingBack.remove(handle);

    if (errors.isEmpty) return; // 本機進度留著：下次比較時後端與自己相同（inSync）。
    if (!errors.any((e) => e is TaskAccessDenied)) {
      // 其他錯誤：本機進度留著，下次合併時再補寫。
      debugPrint('write back mutual aid progress failed: ${errors.first}');
      return;
    }
    // 被規則擋下：補寫的這段期間別人先接走了。補寫期間自己又按了別的（進度換了一份）就留著新的那份。
    if (identical(_progress[handle], progress)) {
      _progress.remove(handle);
      _persist();
      _notifyWatchers();
    }
    _emitTakenByOther(backend, progress);
  }

  void _emitTakenByOther(MutualAidTask backend, BleTaskProgress progress) => _emitBleSyncFailure(
    BleTaskSyncFailure(
      taskName: backend.name,
      reporterHandle: progress.reporterHandle,
      status: progress.status,
      denied: true,
      takenByOther: true,
    ),
  );

  /// Reporter 的 Sensitive Tier（電話、血型、病史、緊急聯絡人）。只有正接著這筆任務的 Verified
  /// Rescuer 讀得到（ADR-0005）；被擋下時拋 [TaskAccessDenied]。
  Future<Map<String, dynamic>?> readSensitive(String reporterUid) => _store.readSensitive(reporterUid);
}

/// 目前登入 Firebase 的帳號。Firebase 沒有初始化（例如單元測試）時當作沒登入。
String? _firebaseUid() {
  try {
    return FirebaseAuth.instance.currentUser?.uid;
  } catch (e) {
    return null;
  }
}

/// 在背景 isolate 解碼，避免佔用 UI thread。
Future<HealthReportPayload?> _decodeInBackground(List<int> payload) => compute(_decode, payload);

// compute() 要的是頂層函式。
HealthReportPayload? _decode(List<int> payload) => HealthReportPayload.decode(payload);
