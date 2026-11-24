import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:xuefo/settings/display_settings.dart';
import 'package:xuefo/settings/display_settings_ui.dart';

Future<void> _openSettings(WidgetTester tester) async {
  await tester.pumpWidget(
    MaterialApp(
      home: Scaffold(
        body: Builder(
          builder: (context) => TextButton(
            onPressed: () => showDisplaySettings(context),
            child: const Text('open'),
          ),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
}

void main() {
  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    await scriptureDisplaySettings.load();
  });

  testWidgets('字号滑杆拖动中不提交，松手才写设置', (tester) async {
    await _openSettings(tester);
    final slider = find.byKey(const ValueKey('scriptureFontSize'));
    expect(slider, findsOneWidget);
    final before = scriptureDisplaySettings.fontSize;

    final gesture = await tester.startGesture(tester.getCenter(slider));
    await tester.pump();
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    // 拖动期间只更新本地预览：首页和阅读器不该跟着重排版。
    expect(scriptureDisplaySettings.fontSize, before);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(scriptureDisplaySettings.fontSize, isNot(before));
  });

  testWidgets('行高滑杆同样只在松手时提交', (tester) async {
    await _openSettings(tester);
    final slider = find.byKey(const ValueKey('scriptureLineHeight'));
    expect(slider, findsOneWidget);
    final before = scriptureDisplaySettings.lineHeight;

    final gesture = await tester.startGesture(tester.getCenter(slider));
    await tester.pump();
    await gesture.moveBy(const Offset(30, 0));
    await tester.pump();
    expect(scriptureDisplaySettings.lineHeight, before);

    await gesture.up();
    await tester.pumpAndSettle();
    expect(scriptureDisplaySettings.lineHeight, isNot(before));
  });
}
