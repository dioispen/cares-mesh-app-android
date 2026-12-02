import 'health_survey.dart';
import 'user.dart';

/// 傳給原生端編成 Admin Envelope 320 bytes 明文的欄位（docs/ADMIN_ENVELOPE_V1.md 第 5、7.1 節）。
///
/// 欄位傳送**原值**（不預先截斷；僅狀況調查的補充說明比照後端先去掉前後空白），由 Kotlin 依
/// 第 6 節的 UTF-8 上限在字元邊界截斷、並設定 `presence` 的截斷旗標（bit2）。選項一律以
/// 字串傳遞，由 Kotlin 依鎖定順序轉成代碼與位元圖。
class AdminEnvelopeFields {
  const AdminEnvelopeFields({
    this.uid,
    this.name = '',
    this.area = '',
    this.phone = '',
    this.bloodType,
    this.medicalInfo = '',
    this.emergencyContactName = '',
    this.emergencyContactPhone = '',
    this.emergencyContactRelation = '',
    this.survey,
  });

  /// Firebase Auth UID；未登入時為 null 或空字串（Kotlin 會設 `presence` bit0 = 0）。
  final String? uid;
  final String name;
  final String area;
  final String phone;
  final String? bloodType;
  final String medicalInfo;
  final String emergencyContactName;
  final String emergencyContactPhone;
  final String emergencyContactRelation;

  /// 這份回報送出後後端應該持有的狀況調查；從未填過調查時為 null（`presence` bit1 = 0）。
  final HealthSurvey? survey;

  /// 由本機的個人檔案（[user]）與狀況調查（[survey]）組出送往原生的明文欄位。
  ///
  /// 未登入（[user] 為 null 或 `user.id` 為空）時 `uid` 留空，其餘本機已知欄位照填。
  factory AdminEnvelopeFields.fromUser(
    AppUser? user, {
    HealthSurvey? survey,
  }) => AdminEnvelopeFields(
    uid: user != null && user.id.isNotEmpty ? user.id : null,
    name: user?.name ?? '',
    area: user?.area ?? '',
    phone: user?.phone ?? '',
    bloodType: user?.bloodType,
    medicalInfo: user?.medicalInfo ?? '',
    emergencyContactName: user?.emergencyContactName ?? '',
    emergencyContactPhone: user?.emergencyContactPhone ?? '',
    emergencyContactRelation: user?.emergencyContactRelation ?? '',
    survey: survey,
  );

  /// 轉成 `BitchatBridge.sendHealthReport` 傳給 Kotlin `HealthReportBridgeMap` 的 map。
  Map<String, dynamic> toBridgeMap() => <String, dynamic>{
    'uid': uid,
    'name': name,
    'area': area,
    'phone': phone,
    'bloodType': bloodType,
    'medicalInfo': medicalInfo,
    'emergencyContactName': emergencyContactName,
    'emergencyContactPhone': emergencyContactPhone,
    'emergencyContactRelation': emergencyContactRelation,
    'survey': survey == null ? null : _surveyToBridgeMap(survey!),
  };

  static Map<String, dynamic> _surveyToBridgeMap(HealthSurvey survey) => <String, dynamic>{
    'injuries': survey.injuries,
    'mobility': survey.mobility,
    'location': survey.location,
    'companions': survey.companions,
    'housing': survey.housing,
    'needs': survey.needs,
    'vulnerable': survey.vulnerable,
    'selfVulnerable': survey.selfVulnerable,
    // 對齊 HealthSurvey.toSensitiveMap()：先去掉前後空白，但不預先截斷，由 Kotlin 截斷並設 bit2。
    'notes': survey.notes.trim(),
  };
}
