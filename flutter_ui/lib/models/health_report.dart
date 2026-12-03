import 'package:uuid/uuid.dart';

import 'field_caps.dart';
import 'health_survey.dart';

const _uuid = Uuid();

/// Status「未宣告」：Reporter 舉起 SOS 時沒有說明自己的狀況。只會和 SOS 一起出現（ADR-0004）。
///
/// 這是存進 Firestore、與 Kotlin `HealthStatus.label` 對應的值，畫面上改用 [statusDisplayLabel]。
const statusUndeclared = '未宣告';

/// 畫面上怎麼稱呼一個 Status。「未宣告」直接顯示，使用者會以為回報沒送出去，所以改說
/// 「傷勢不明」；其餘照原樣。只換顯示文字，存進 Firestore 與線路上的值不變。
String statusDisplayLabel(String status) => status == statusUndeclared ? '傷勢不明' : status;

/// 本機自填的完整 Health Report。上傳到後端時拆成兩份文件（ADR-0005）：
///
/// * [toDetailJson] → `health_reports/{uid}`：Detail Tier（姓名、居住區域、Status 與傷勢
///   細項、精確座標、回報時間），任何登入帳號都讀得到。
/// * [toSensitiveJson] → `health_report_sensitive/{uid}`：Sensitive Tier（電話、血型、
///   病史、緊急聯絡人），只有本人與正接著這筆任務的 Verified Rescuer 讀得到。
///
/// 兩者都**不會**原樣進入 BLE 廣播；廣播出去的是 [BroadcastHealthReport] 對應的
/// Broadcast Tier（見 ADR-0003）。精確座標與回報時間是兩邊共用的同一份（ADR-0008）。
class HealthReport {
  final String id;          // UUID v4，管理端追蹤用唯一識別碼
  final String reporterId;  // 回報者 ID

  // ── Detail Tier ──
  final String name;        // 回報者姓名
  final String? area;       // 居住區域
  final String status;      // 健康狀態：'安全' / '輕傷' / '重傷' / '未宣告'（只和 SOS 一起出現）
  final String? description; // 傷勢細項（選項，不是自由輸入；可選）
  final double? lat;         // 緯度（可選）
  final double? lng;         // 經度（可選）
  final DateTime reportTime; // 回報時間
  final bool sos;            // Reporter 正舉著 SOS（ADR-0004）

  // ── Sensitive Tier ──
  final String? phone;                    // 聯絡電話
  final String? bloodType;                // 血型（可選）
  final String? medicalInfo;              // 慢性病 / 藥物過敏（可選）
  final String? emergencyContactName;     // 緊急聯絡人姓名
  final String? emergencyContactPhone;    // 緊急聯絡人電話
  final String? emergencyContactRelation; // 與緊急聯絡人關係

  // ── 狀況調查：依分級拆進兩份文件（ADR-0007）──
  final HealthSurvey? survey;

  HealthReport({
    String? id,
    required this.reporterId,
    required this.name,
    this.area,
    required this.status,
    this.description,
    this.lat,
    this.lng,
    required this.reportTime,
    this.sos = false,
    this.phone,
    this.bloodType,
    this.medicalInfo,
    this.emergencyContactName,
    this.emergencyContactPhone,
    this.emergencyContactRelation,
    this.survey,
  }) : id = id ?? _uuid.v4();

  /// `health_reports/{uid}` 的內容。欄位必須與 firestore.rules 的 detailTierKeys() 一致，
  /// 規則會擋下任何多出來的欄位——這份文件大家都讀得到。
  /// 既有的超長文字欄位在 UTF-8 字元邊界截斷後才寫進後端，不擋住送出（ADR-0015）。
  Map<String, dynamic> toDetailJson() => {
        'id': id,
        'reporterId': reporterId,
        'name': truncateUtf8(name, FieldCaps.name),
        'area': truncateUtf8OrNull(area, FieldCaps.area),
        'status': status,
        'description': description,
        'lat': lat,
        'lng': lng,
        // 一律存 UTC（結尾帶 Z）。存本地時間的字串沒有時區資訊，不同時區的裝置
        // 混在同一個 collection 裡就無法比較先後，字典序也不再等於時間序。
        'reportTime': reportTime.toUtc().toIso8601String(),
        'sos': sos,
        // 一律寫入（沒有調查時為 null）：merge 寫入時才會清掉上一次的調查內容。
        'survey': survey?.toDetailMap(),
      };

  /// `health_report_sensitive/{uid}` 的內容。
  /// 既有的超長文字欄位在 UTF-8 字元邊界截斷後才寫進後端，不擋住送出（ADR-0015）。
  Map<String, dynamic> toSensitiveJson() => {
        'reporterId': reporterId,
        'phone': truncateUtf8OrNull(phone, FieldCaps.phone),
        'bloodType': bloodType,
        'medicalInfo': truncateUtf8OrNull(medicalInfo, FieldCaps.medicalInfo),
        'emergencyContactName': truncateUtf8OrNull(emergencyContactName, FieldCaps.emergencyContactName),
        'emergencyContactPhone': truncateUtf8OrNull(emergencyContactPhone, FieldCaps.emergencyContactPhone),
        'emergencyContactRelation':
            truncateUtf8OrNull(emergencyContactRelation, FieldCaps.emergencyContactRelation),
        // 與 Detail Tier 的 survey 刻意不同名：兩份文件不共用任何個人資料欄位。
        'surveySensitive': survey?.toSensitiveMap(),
      };

  /// 從 `health_reports/{uid}`（[detail]）組回一份回報；讀得到 Sensitive Tier 時一併傳入
  /// [sensitive]。
  factory HealthReport.fromJson(
    Map<String, dynamic> detail, {
    Map<String, dynamic>? sensitive,
  }) =>
      HealthReport(
        id: detail['id'] as String?,
        reporterId: detail['reporterId'] as String,
        name: detail['name'] as String,
        area: detail['area'] as String?,
        status: detail['status'] as String,
        description: detail['description'] as String?,
        lat: (detail['lat'] as num?)?.toDouble(),
        lng: (detail['lng'] as num?)?.toDouble(),
        // 舊文件是沒有時區的本地時間字串，parse 後當成本地時間；帶 Z 的新文件
        // 會解析成 UTC，這裡統一轉回本地時間再交給 UI。
        reportTime: DateTime.parse(detail['reportTime'] as String).toLocal(),
        // #83 之前的文件沒有 sos 欄位。
        sos: detail['sos'] == true,
        phone: sensitive?['phone'] as String?,
        bloodType: sensitive?['bloodType'] as String?,
        medicalInfo: sensitive?['medicalInfo'] as String?,
        emergencyContactName: sensitive?['emergencyContactName'] as String?,
        emergencyContactPhone: sensitive?['emergencyContactPhone'] as String?,
        emergencyContactRelation: sensitive?['emergencyContactRelation'] as String?,
        survey: detail['survey'] is Map || sensitive?['surveySensitive'] is Map
            ? HealthSurvey.fromMaps(
                description: detail['description'] as String?,
                detail: detail['survey'] is Map
                    ? Map<String, dynamic>.from(detail['survey'] as Map)
                    : null,
                sensitive: sensitive?['surveySensitive'] is Map
                    ? Map<String, dynamic>.from(sensitive!['surveySensitive'] as Map)
                    : null,
              )
            : null,
      );
}

/// 從 BLE 廣播收到的 Health Report —— 只有 Broadcast Tier。
///
/// 與本機自填的 [HealthReport] 是**不同來源**：這裡永遠沒有真實姓名、電話、血型或傷勢細項。
/// UI 不得假設收到的回報帶有這些欄位。位置則是精確座標，與 Detail Tier 是同一份（ADR-0008）。
class BroadcastHealthReport {
  /// 隨機的固定長度識別碼，本身不能反推回帳號或 Firestore 文件。
  final String reporterHandle;

  /// '安全' / '輕傷' / '重傷' / '未宣告'。
  final String status;

  /// Reporter 是否正舉著 SOS。
  final bool sos;

  /// Reporter 的精確座標；無位置時兩者都是 null。
  final double? lat;
  final double? lng;

  final DateTime reportTime;

  const BroadcastHealthReport({
    required this.reporterHandle,
    required this.status,
    this.sos = false,
    this.lat,
    this.lng,
    required this.reportTime,
  });
}
