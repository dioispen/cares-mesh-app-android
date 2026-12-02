import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:flutter_ui/screens/register_screen.dart';

void main() {
  Future<void> pumpRegister(WidgetTester tester) async {
    tester.view.physicalSize = const Size(800, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    await tester.pumpWidget(const MaterialApp(home: RegisterScreen()));
  }

  Future<void> goToStep1(WidgetTester tester) async {
    await pumpRegister(tester);
    await tester.enterText(find.byType(TextFormField).at(0), 'alice@example.com');
    await tester.enterText(find.byType(TextFormField).at(1), 'secret123');
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
  }

  Future<void> goToStep2(WidgetTester tester) async {
    await goToStep1(tester);
    await tester.enterText(find.byType(TextFormField).at(0), '王小明');
    await tester.enterText(find.byType(TextFormField).at(1), '0912-345-678');
    await tester.enterText(find.byType(TextFormField).at(2), '南投縣埔里鎮');
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
  }

  Future<void> goToStep3(WidgetTester tester) async {
    await goToStep2(tester);
    await tester.enterText(find.byType(TextFormField).at(0), '王大明');
    await tester.enterText(find.byType(TextFormField).at(1), '0923-456-789');
    await tester.enterText(find.byType(TextFormField).at(2), '父親');
    await tester.tap(find.text('下一步'));
    await tester.pumpAndSettle();
  }

  testWidgets('Step 1 基本資料顯示剩餘字數並依 UTF-8 bytes 限制輸入', (tester) async {
    await goToStep1(tester);

    expect(find.text('剩餘 6 中字／18 英數'), findsOneWidget);
    expect(find.text('剩餘 16 碼'), findsOneWidget);
    expect(find.text('剩餘 10 中字／30 英數'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField).at(0), '一二三四五六七');
    await tester.pump();
    expect(tester.widget<TextFormField>(find.byType(TextFormField).at(0)).controller!.text, '一二三四五六');
    expect(find.text('剩餘 0 中字／0 英數'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField).at(1), '0912-345-678-901234');
    await tester.pump();
    expect(tester.widget<TextFormField>(find.byType(TextFormField).at(1)).controller!.text, '0912-345-678-901');
    expect(find.text('剩餘 0 碼'), findsOneWidget);
  });

  testWidgets('Step 2 緊急聯絡人顯示剩餘字數並依 UTF-8 bytes 限制輸入', (tester) async {
    await goToStep2(tester);

    expect(find.text('剩餘 6 中字／18 英數'), findsOneWidget);
    expect(find.text('剩餘 16 碼'), findsOneWidget);
    expect(find.text('剩餘 4 中字／12 英數'), findsOneWidget);

    await tester.enterText(find.byType(TextFormField).at(2), '一二三四五');
    await tester.pump();
    expect(tester.widget<TextFormField>(find.byType(TextFormField).at(2)).controller!.text, '一二三四');
    expect(find.text('剩餘 0 中字／0 英數'), findsOneWidget);
  });

  testWidgets('Step 3 病史顯示剩餘字數，超過上限時無法送出', (tester) async {
    await goToStep3(tester);

    expect(find.text('剩餘 20 中字／60 英數'), findsOneWidget);

    final medicalFinder = find.byType(TextFormField);
    final medicalField = tester.widget<TextFormField>(medicalFinder);
    await tester.enterText(medicalFinder, '一' * 21);
    await tester.pump();
    expect(medicalField.controller!.text, '一' * 20);
    expect(find.text('剩餘 0 中字／0 英數'), findsOneWidget);

    // 即使透過程式寫入超長值，驗證也會擋下送出
    medicalField.controller!.text = '一' * 21;
    await tester.pump();
    expect(find.text('超出 1 中字／3 英數'), findsOneWidget);

    await tester.tap(find.text('完成註冊'));
    await tester.pump();
    expect(find.textContaining('超過上限'), findsOneWidget);
  });
}
