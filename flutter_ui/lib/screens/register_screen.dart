import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../models/field_caps.dart';
import '../models/user.dart';
import '../models/profile_validation.dart';
import '../services/auth_service.dart';
import '../widgets/user_avatar.dart';
import '../widgets/utf8_byte_input.dart';
import 'verify_email_screen.dart';
import 'login_screen.dart';

class RegisterScreen extends StatefulWidget {
  const RegisterScreen({super.key});

  @override
  State<RegisterScreen> createState() => _RegisterScreenState();
}

class _RegisterScreenState extends State<RegisterScreen> {
  static const _bg = Color(0xFFF7F3EC);
  static const _textSecondary = Color(0xFF8C7B6E);
  static const _brown = Color(0xFF5C3D2E);

  final _pageController = PageController();
  late final AuthService _authService = AuthService();
  int _currentStep = 0;
  bool _isSaving = false;

  // Step 0：帳號密碼 (Firebase Auth)
  final _emailCtrl = TextEditingController();
  final _passwordCtrl = TextEditingController();
  final _step0Key = GlobalKey<FormState>();

  // Step 1：基本資料
  final _nameCtrl = TextEditingController();
  final _phoneCtrl = TextEditingController();
  final _areaCtrl = TextEditingController();
  final _step1Key = GlobalKey<FormState>();
  String _avatar = avatarPresets.first.id;
  String? _avatarPhoto;

  Future<void> _pickAvatarPhoto() async {
    final result = await pickAvatarPhoto();
    if (!mounted) return;
    // 註冊頁沒有疊 sheet，SnackBar 看得到。
    if (result.error != null) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(result.error!),
        behavior: SnackBarBehavior.floating,
        margin: const EdgeInsets.all(16),
      ));
    }
    final photo = result.photo;
    if (photo == null) return;
    setState(() {
      _avatarPhoto = photo;
      _avatar = photoAvatarId;
    });
  }

  // Step 2：緊急聯絡人
  final _ecNameCtrl = TextEditingController();
  final _ecPhoneCtrl = TextEditingController();
  final _ecRelationCtrl = TextEditingController();
  final _step2Key = GlobalKey<FormState>();

  // Step 3：健康資訊（可選）
  String? _bloodType;
  final _medicalCtrl = TextEditingController();
  final _step3Key = GlobalKey<FormState>();

  @override
  void dispose() {
    _pageController.dispose();
    _emailCtrl.dispose();
    _passwordCtrl.dispose();
    _nameCtrl.dispose();
    _phoneCtrl.dispose();
    _areaCtrl.dispose();
    _ecNameCtrl.dispose();
    _ecPhoneCtrl.dispose();
    _ecRelationCtrl.dispose();
    _medicalCtrl.dispose();
    super.dispose();
  }

  void _nextStep() {
    if (_currentStep == 0 && !_step0Key.currentState!.validate()) return;
    if (_currentStep == 1 && !_step1Key.currentState!.validate()) return;
    if (_currentStep == 2 && !_step2Key.currentState!.validate()) return;
    if (_currentStep == 3 && !(_step3Key.currentState?.validate() ?? true)) return;

    if (_currentStep < 3) {
      _pageController.nextPage(
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOut,
      );
      setState(() => _currentStep++);
    } else {
      _submit();
    }
  }

  void _prevStep() {
    if (_currentStep > 0) {
      _pageController.previousPage(
        duration: const Duration(milliseconds: 350),
        curve: Curves.easeInOut,
      );
      setState(() => _currentStep--);
    }
  }

  Future<void> _submit() async {
    if (_step3Key.currentState != null && !_step3Key.currentState!.validate()) return;
    setState(() => _isSaving = true);
    try {
      // 1. Firebase Auth 註冊
      final userModel = await _authService.registerWithEmailAndPassword(
        _emailCtrl.text.trim(),
        _passwordCtrl.text.trim(),
      );

      if (userModel == null) {
        throw Exception('帳號註冊失敗，請稍後再試');
      }

      // 2. 建立 AppUser 物件並暫存到本地（重啟 App 後可還原驗證流程）
      final user = AppUser(
        id: userModel.uid,
        email: userModel.email,
        name: _nameCtrl.text.trim(),
        phone: _phoneCtrl.text.trim(),
        area: _areaCtrl.text.trim(),
        emergencyContactName: _ecNameCtrl.text.trim(),
        emergencyContactPhone: _ecPhoneCtrl.text.trim(),
        emergencyContactRelation: _ecRelationCtrl.text.trim(),
        bloodType: _bloodType,
        medicalInfo: _medicalCtrl.text.trim().isEmpty ? null : _medicalCtrl.text.trim(),
        registeredAt: DateTime.now(),
        avatar: _avatar,
        avatarPhoto: _avatar == photoAvatarId ? _avatarPhoto : null,
      );

      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('pending_app_user', jsonEncode(user.toJson()));

      // 3. 寄出驗證信（失敗不阻擋流程，VerifyEmailScreen 有重寄功能）
      try {
        await FirebaseAuth.instance.currentUser?.sendEmailVerification();
      } catch (e) {
        debugPrint('sendEmailVerification failed: $e');
      }

      if (mounted) {
        Navigator.of(context).pushReplacement(
          MaterialPageRoute(builder: (_) => VerifyEmailScreen(pendingUser: user)),
        );
      }
    } on FirebaseAuthException catch (e) {
      final msg = switch (e.code) {
        'email-already-in-use' =>
          '此 Email 已被註冊過。\n請至 Firebase Authentication 刪除舊帳號，或直接登入。',
        'invalid-email' => 'Email 格式不正確',
        'weak-password' => '密碼太簡單，請使用至少 6 位字元',
        'network-request-failed' => '網路連線失敗，請確認網路後再試',
        _ => '註冊失敗（${e.code}）：${e.message}',
      };
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text(msg),
            backgroundColor: const Color(0xFFC4553A),
            behavior: SnackBarBehavior.floating,
            margin: const EdgeInsets.all(16),
            duration: const Duration(seconds: 5),
          ),
        );
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(
            content: Text('註冊失敗：${e.toString()}'),
            backgroundColor: const Color(0xFFC4553A),
            behavior: SnackBarBehavior.floating,
            margin: const EdgeInsets.all(16),
          ),
        );
      }
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    // 鍵盤打開時（Android 的鍵盤約佔半個螢幕），上方標題與下方次要按鈕都固定不捲動，
    // 若不收起來，中間的表單只剩一欄高，下一個輸入框會被「下一步」蓋住。
    final keyboardOpen = MediaQuery.viewInsetsOf(context).bottom > 0;

    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: Column(
          children: [
            // ── 頂部進度列 ──
            _StepHeader(currentStep: _currentStep, compact: keyboardOpen),

            // ── 頁面內容 ──
            Expanded(
              child: PageView(
                controller: _pageController,
                physics: const NeverScrollableScrollPhysics(),
                children: [
                  _Step0Account(
                    formKey: _step0Key,
                    emailCtrl: _emailCtrl,
                    passwordCtrl: _passwordCtrl,
                  ),
                  _Step1BasicInfo(
                    formKey: _step1Key,
                    nameCtrl: _nameCtrl,
                    phoneCtrl: _phoneCtrl,
                    areaCtrl: _areaCtrl,
                    avatar: _avatar,
                    avatarPhoto: _avatarPhoto,
                    onAvatarChanged: (v) => setState(() => _avatar = v),
                    onPickAvatarPhoto: _pickAvatarPhoto,
                  ),
                  _Step2EmergencyContact(
                    formKey: _step2Key,
                    nameCtrl: _ecNameCtrl,
                    phoneCtrl: _ecPhoneCtrl,
                    relationCtrl: _ecRelationCtrl,
                  ),
                  _Step3HealthInfo(
                    formKey: _step3Key,
                    bloodType: _bloodType,
                    medicalCtrl: _medicalCtrl,
                    onBloodTypeChanged: (v) => setState(() => _bloodType = v),
                  ),
                ],
              ),
            ),

            // ── 底部按鈕 ──
            Padding(
              padding: EdgeInsets.fromLTRB(24, keyboardOpen ? 8 : 0, 24, keyboardOpen ? 10 : 24),
              child: Column(
                children: [
                  SizedBox(
                    width: double.infinity,
                    height: keyboardOpen ? 46 : 52,
                    child: ElevatedButton(
                      onPressed: _isSaving ? null : _nextStep,
                      style: ElevatedButton.styleFrom(
                        backgroundColor: _brown,
                        foregroundColor: Colors.white,
                        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(16)),
                        elevation: 0,
                      ),
                      child: _isSaving
                          ? const SizedBox(
                              width: 22,
                              height: 22,
                              child: CircularProgressIndicator(strokeWidth: 2, color: Colors.white),
                            )
                          : Text(
                              _currentStep < 3 ? '下一步' : '完成註冊',
                              style: const TextStyle(fontSize: 16, fontWeight: FontWeight.w700),
                            ),
                    ),
                  ),
                  // 打字時只留「下一步」，其他次要按鈕等鍵盤收起再出現。
                  if (_currentStep > 0 && !keyboardOpen) ...[
                    const SizedBox(height: 10),
                    TextButton(
                      onPressed: _prevStep,
                      child: const Text('返回上一步', style: TextStyle(color: _textSecondary)),
                    ),
                  ],
                  if (_currentStep == 3 && !keyboardOpen) ...[
                    const SizedBox(height: 4),
                    TextButton(
                      onPressed: _isSaving ? null : _submit,
                      child: Text('略過健康資訊，直接完成',
                          style: TextStyle(color: _textSecondary.withAlpha(178), fontSize: 13)),
                    ),
                  ],
                  if (!keyboardOpen) ...[
                    const SizedBox(height: 4),
                    Row(
                      mainAxisAlignment: MainAxisAlignment.center,
                      children: [
                        Text('已有帳號？',
                            style: TextStyle(color: _textSecondary, fontSize: 14)),
                        TextButton(
                          onPressed: _isSaving
                              ? null
                              : () => Navigator.of(context).pushReplacement(
                                    MaterialPageRoute(
                                        builder: (_) => const LoginScreen()),
                                  ),
                          child: const Text('返回登入',
                              style: TextStyle(
                                  color: _brown, fontWeight: FontWeight.bold)),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── 步驟標題列 ───────────────────────────────────────────
class _StepHeader extends StatelessWidget {
  final int currentStep;

  /// 鍵盤打開時收起標題列、縮小留白，只留步驟進度。
  final bool compact;
  const _StepHeader({required this.currentStep, this.compact = false});

  static const _steps = ['帳號', '基本資料', '緊急聯絡', '健康資訊'];
  static const _icons = [Icons.vpn_key_rounded, Icons.person_rounded, Icons.contact_phone_rounded, Icons.favorite_rounded];

  @override
  Widget build(BuildContext context) {
    const brown = Color(0xFF5C3D2E);
    const green = Color(0xFF7AA67A);
    const textSecondary = Color(0xFF8C7B6E);

    return AnimatedPadding(
      duration: const Duration(milliseconds: 200),
      padding: EdgeInsets.fromLTRB(24, compact ? 8 : 20, 24, compact ? 6 : 16),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!compact) ...[
            Row(
              children: [
                Image.asset('assets/images/mascot_hi.png', width: 32, height: 32),
                const SizedBox(width: 8),
                const Text('防災 APP 註冊',
                    style: TextStyle(fontSize: 18, fontWeight: FontWeight.w800, color: brown)),
              ],
            ),
            const SizedBox(height: 20),
          ],
          Row(
            children: List.generate(_steps.length, (i) {
              final isDone = i < currentStep;
              final isActive = i == currentStep;
              final color = isDone || isActive ? green : textSecondary.withAlpha(76);

              return Expanded(
                child: Row(
                  children: [
                    Expanded(
                      child: Column(
                        children: [
                          Container(
                            width: 36,
                            height: 36,
                            decoration: BoxDecoration(
                              color: isDone || isActive
                                  ? green.withAlpha(isActive ? 255 : 38)
                                  : Colors.transparent,
                              shape: BoxShape.circle,
                              border: Border.all(color: color, width: 1.5),
                            ),
                            child: Icon(
                              isDone ? Icons.check_rounded : _icons[i],
                              color: isDone ? Colors.white : color,
                              size: 18,
                            ),
                          ),
                          const SizedBox(height: 4),
                          Text(
                            _steps[i],
                            style: TextStyle(
                              fontSize: 10,
                              color: isActive ? green : textSecondary.withAlpha(isDone ? 204 : 102),
                              fontWeight: isActive ? FontWeight.w700 : FontWeight.normal,
                            ),
                          ),
                        ],
                      ),
                    ),
                    if (i < _steps.length - 1)
                      Expanded(
                        child: Container(
                          height: 1.5,
                          margin: const EdgeInsets.only(bottom: 22),
                          color: i < currentStep
                              ? green.withAlpha(127)
                              : textSecondary.withAlpha(51),
                        ),
                      ),
                  ],
                ),
              );
            }),
          ),
        ],
      ),
    );
  }
}

// ── Step 0：帳號設定 ──────────────────────────────────────
class _Step0Account extends StatelessWidget {
  final GlobalKey<FormState> formKey;
  final TextEditingController emailCtrl, passwordCtrl;
  const _Step0Account({required this.formKey, required this.emailCtrl, required this.passwordCtrl});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Form(
        key: formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionTitle('設定登入帳號', '請使用電子郵件註冊，以便同步您的資料'),
            const SizedBox(height: 24),
            _InputField(
              label: '電子郵件',
              controller: emailCtrl,
              hint: 'example@email.com',
              icon: Icons.email_outlined,
              keyboardType: TextInputType.emailAddress,
              validator: (v) {
                if (v == null || v.trim().isEmpty) return '請輸入電子郵件';
                if (!RegExp(r'^[\w-\.]+@([\w-]+\.)+[\w-]{2,4}$').hasMatch(v)) return '格式不正確';
                return null;
              },
            ),
            const SizedBox(height: 16),
            _InputField(
              label: '密碼',
              controller: passwordCtrl,
              hint: '至少 6 位字元',
              icon: Icons.lock_outline_rounded,
              obscureText: true,
              validator: (v) => (v == null || v.length < 6) ? '密碼長度需大於 6 位' : null,
            ),
          ],
        ),
      ),
    );
  }
}

// ── Step 1：基本資料 ──────────────────────────────────────
class _Step1BasicInfo extends StatelessWidget {
  final GlobalKey<FormState> formKey;
  final TextEditingController nameCtrl, phoneCtrl, areaCtrl;
  final String avatar;
  final String? avatarPhoto;
  final ValueChanged<String> onAvatarChanged;
  final VoidCallback onPickAvatarPhoto;
  const _Step1BasicInfo({
    required this.formKey,
    required this.nameCtrl,
    required this.phoneCtrl,
    required this.areaCtrl,
    required this.avatar,
    required this.avatarPhoto,
    required this.onAvatarChanged,
    required this.onPickAvatarPhoto,
  });

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Form(
        key: formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionTitle('基本個人資料', '管理端在緊急狀況時將透過此資料聯繫你'),
            const SizedBox(height: 20),
            const Text('選一個大頭貼',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF3D2C1E))),
            const SizedBox(height: 4),
            const Text('可以用自己的照片，之後也能在個人資料裡更換',
                style: TextStyle(fontSize: 12, color: Color(0xFF8C7B6E))),
            const SizedBox(height: 12),
            AvatarPicker(
              selectedId: avatar,
              onSelected: onAvatarChanged,
              photo: avatarPhoto,
              onPickPhoto: onPickAvatarPhoto,
            ),
            const SizedBox(height: 24),
            _InputField(
              label: '姓名',
              controller: nameCtrl,
              hint: '例：王小明',
              icon: Icons.person_outline_rounded,
              maxBytes: FieldCaps.name,
              validator: ProfileValidation.name,
            ),
            const SizedBox(height: 16),
            _InputField(
              label: '手機號碼',
              controller: phoneCtrl,
              hint: '例：0912-345-678',
              icon: Icons.phone_outlined,
              keyboardType: TextInputType.phone,
              maxBytes: FieldCaps.phone,
              asciiOnly: true,
              inputFormatters: [FilteringTextInputFormatter.allow(ProfileValidation.phoneCharacters)],
              validator: ProfileValidation.phone,
            ),
            const SizedBox(height: 16),
            _InputField(
              label: '居住區域',
              controller: areaCtrl,
              hint: '例：南投縣埔里鎮',
              icon: Icons.location_on_outlined,
              maxBytes: FieldCaps.area,
              validator: ProfileValidation.area,
            ),
          ],
        ),
      ),
    );
  }
}

// ── Step 2：緊急聯絡人 ────────────────────────────────────
class _Step2EmergencyContact extends StatelessWidget {
  final GlobalKey<FormState> formKey;
  final TextEditingController nameCtrl, phoneCtrl, relationCtrl;
  const _Step2EmergencyContact({required this.formKey, required this.nameCtrl, required this.phoneCtrl, required this.relationCtrl});

  @override
  Widget build(BuildContext context) {
    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Form(
        key: formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionTitle('緊急聯絡人', '發生意外時，管理端將聯繫此人'),
            const SizedBox(height: 24),
            _InputField(
              label: '聯絡人姓名',
              controller: nameCtrl,
              hint: '例：王大明',
              icon: Icons.person_outline_rounded,
              maxBytes: FieldCaps.emergencyContactName,
              validator: ProfileValidation.emergencyContactName,
            ),
            const SizedBox(height: 16),
            _InputField(
              label: '聯絡人電話',
              controller: phoneCtrl,
              hint: '例：0923-456-789',
              icon: Icons.phone_outlined,
              keyboardType: TextInputType.phone,
              maxBytes: FieldCaps.emergencyContactPhone,
              asciiOnly: true,
              inputFormatters: [FilteringTextInputFormatter.allow(ProfileValidation.phoneCharacters)],
              validator: ProfileValidation.emergencyContactPhone,
            ),
            const SizedBox(height: 16),
            _InputField(
              label: '與你的關係',
              controller: relationCtrl,
              hint: '例：父親、配偶、朋友',
              icon: Icons.people_outline_rounded,
              maxBytes: FieldCaps.emergencyContactRelation,
              validator: ProfileValidation.emergencyContactRelation,
            ),
          ],
        ),
      ),
    );
  }
}

// ── Step 3：健康資訊（可選）──────────────────────────────
class _Step3HealthInfo extends StatelessWidget {
  final GlobalKey<FormState> formKey;
  final String? bloodType;
  final TextEditingController medicalCtrl;
  final ValueChanged<String?> onBloodTypeChanged;

  const _Step3HealthInfo({
    required this.formKey,
    required this.bloodType,
    required this.medicalCtrl,
    required this.onBloodTypeChanged,
  });

  @override
  Widget build(BuildContext context) {
    const green = Color(0xFF7AA67A);
    const textSecondary = Color(0xFF8C7B6E);

    return SingleChildScrollView(
      padding: const EdgeInsets.symmetric(horizontal: 24),
      child: Form(
        key: formKey,
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const _SectionTitle('健康資訊（可選填）', '提供給救援人員參考，有助於緊急救護'),
            const SizedBox(height: 24),

            // 血型選擇
            const Text('血型',
                style: TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF3D2C1E))),
            const SizedBox(height: 10),
            Wrap(
              spacing: 10,
              children: ProfileValidation.bloodTypes.map((bt) {
                final selected = bloodType == bt;
                return GestureDetector(
                  onTap: () => onBloodTypeChanged(selected ? null : bt),
                  child: AnimatedContainer(
                    duration: const Duration(milliseconds: 200),
                    padding: const EdgeInsets.symmetric(horizontal: 18, vertical: 10),
                    decoration: BoxDecoration(
                      color: selected ? green : Colors.transparent,
                      borderRadius: BorderRadius.circular(30),
                      border: Border.all(color: selected ? green : textSecondary.withAlpha(76)),
                    ),
                    child: Text(
                      bt,
                      style: TextStyle(
                        fontSize: 14,
                        color: selected ? Colors.white : textSecondary,
                        fontWeight: selected ? FontWeight.w700 : FontWeight.normal,
                      ),
                    ),
                  ),
                );
              }).toList(),
            ),
            const SizedBox(height: 24),

            // 慢性病 / 藥物過敏
            _InputField(
              label: '慢性病 / 藥物過敏',
              controller: medicalCtrl,
              hint: '例：糖尿病、青黴素過敏（無則留空）',
              icon: Icons.medical_information_outlined,
              maxBytes: FieldCaps.medicalInfo,
              validator: ProfileValidation.medicalInfo,
              maxLines: 3,
            ),

            const SizedBox(height: 16),
            Container(
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: green.withAlpha(20),
                borderRadius: BorderRadius.circular(12),
              ),
              child: const Row(
                children: [
                  Icon(Icons.lock_outline_rounded, size: 15, color: Color(0xFF7AA67A)),
                  SizedBox(width: 8),
                  Expanded(
                    child: Text(
                      '健康資訊僅供救援使用，不會用於其他用途',
                      style: TextStyle(fontSize: 12, color: Color(0xFF7AA67A)),
                    ),
                  ),
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }
}

// ── 共用元件 ─────────────────────────────────────────────
class _SectionTitle extends StatelessWidget {
  final String title;
  final String subtitle;
  const _SectionTitle(this.title, this.subtitle);

  @override
  Widget build(BuildContext context) {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(title,
            style: const TextStyle(fontSize: 22, fontWeight: FontWeight.w800, color: Color(0xFF3D2C1E))),
        const SizedBox(height: 6),
        Text(subtitle, style: const TextStyle(fontSize: 13, color: Color(0xFF8C7B6E))),
      ],
    );
  }
}

class _InputField extends StatelessWidget {
  final String label;
  final TextEditingController controller;
  final String hint;
  final IconData icon;
  final TextInputType? keyboardType;
  final List<TextInputFormatter>? inputFormatters;
  final String? Function(String?)? validator;
  final int maxLines;
  final bool obscureText;
  final int? maxBytes;
  final bool asciiOnly;

  const _InputField({
    required this.label,
    required this.controller,
    required this.hint,
    required this.icon,
    this.keyboardType,
    this.inputFormatters,
    this.validator,
    this.maxLines = 1,
    this.obscureText = false,
    this.maxBytes,
    this.asciiOnly = false,
  });

  @override
  Widget build(BuildContext context) {
    final formatters = [
      ...?inputFormatters,
      if (maxBytes case final limit?) Utf8ByteLengthLimitingFormatter(limit),
    ];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        Text(label,
            style: const TextStyle(fontSize: 14, fontWeight: FontWeight.w600, color: Color(0xFF3D2C1E))),
        const SizedBox(height: 8),
        TextFormField(
          controller: controller,
          keyboardType: keyboardType,
          inputFormatters: formatters.isEmpty ? null : formatters,
          validator: validator,
          maxLines: maxLines,
          obscureText: obscureText,
          style: const TextStyle(fontSize: 15, color: Color(0xFF3D2C1E)),
          decoration: InputDecoration(
            hintText: hint,
            hintStyle: TextStyle(color: const Color(0xFF8C7B6E).withAlpha(153), fontSize: 14),
            prefixIcon: Icon(icon, size: 20, color: const Color(0xFF8C7B6E)),
            counter: maxBytes == null
                ? null
                : Utf8ByteCounter(controller: controller, maxBytes: maxBytes!, asciiOnly: asciiOnly),
            filled: true,
            fillColor: const Color(0xFFFEFDF9),
            border: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: const Color(0xFF8C7B6E).withAlpha(51)),
            ),
            enabledBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: BorderSide(color: const Color(0xFF8C7B6E).withAlpha(51)),
            ),
            focusedBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: Color(0xFF7AA67A), width: 1.5),
            ),
            errorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: Color(0xFFBF7A5A)),
            ),
            focusedErrorBorder: OutlineInputBorder(
              borderRadius: BorderRadius.circular(14),
              borderSide: const BorderSide(color: Color(0xFFBF7A5A), width: 1.5),
            ),
            contentPadding: const EdgeInsets.symmetric(horizontal: 14, vertical: 14),
          ),
        ),
      ],
    );
  }
}
