import 'package:flutter_test/flutter_test.dart';
import 'package:lecture_assistant/core/app_settings.dart';
import 'package:lecture_assistant/core/session_controller.dart';
import 'package:lecture_assistant/data/database.dart';
import 'package:lecture_assistant/ui/course_page.dart';
import 'package:material_ui/material_ui.dart';
import 'package:shared_preferences/shared_preferences.dart';

void main() {
  testWidgets('course page listens in demo mode and switches translation view', (tester) async {
    SharedPreferences.setMockInitialValues({});
    final settings = await AppSettings.load();
    final now = DateTime(2026, 11, 26, 9, 0);
    final course = CourseRecord(
      id: 1,
      folderId: null,
      name: '経済学入門 第1回',
      glossary: '',
      createdAt: now,
      updatedAt: now,
    );

    final controller = SessionController(settings, course: course);
    await tester.pumpWidget(
      MaterialApp(
        home: CoursePage(settings: settings, course: course, controller: controller),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('経済学入門 第1回'), findsOneWidget);
    expect(find.text('开始听课'), findsOneWidget);

    await tester.tap(find.text('开始听课'));
    for (var i = 0; i < 30; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }
    expect(find.text('それでは、今日の授業を始めます。'), findsOneWidget);
    expect(find.text('（未配置翻译模型）'), findsOneWidget);
    expect(find.text('正在听课'), findsOneWidget);

    await tester.tap(find.text('中文翻译'));
    await tester.pump();

    await tester.tap(find.text('结束'));
    await tester.pumpAndSettle();
    expect(controller.status, SessionStatus.idle);
    expect(find.text('继续听课'), findsOneWidget);
    expect(find.text('已暂停'), findsOneWidget);

    controller.dispose();
  });

  testWidgets('mobile 390x844 course page renders cleanly without overflow and shows batch retry', (tester) async {
    tester.view.physicalSize = const Size(390, 844);
    tester.view.devicePixelRatio = 1.0;
    addTearDown(() {
      tester.view.resetPhysicalSize();
      tester.view.resetDevicePixelRatio();
    });

    SharedPreferences.setMockInitialValues({
      'llm.baseUrl': 'https://api.deepseek.com/v1',
      'llm.key': 'sk-test-key',
      'llm.model': 'deepseek-chat',
    });
    final settings = await AppSettings.load();
    final now = DateTime(2026, 11, 26, 9, 0);
    final course = CourseRecord(
      id: 2,
      folderId: null,
      name: '非常に長い講義タイトル：現代日本経済学特論 第十二回',
      glossary: '',
      createdAt: now,
      updatedAt: now,
    );

    final controller = SessionController(settings, course: course);
    // 模拟 3 句未翻译 + 2 句翻译失败，验证手机端操作条与分段控件零溢出
    for (var i = 0; i < 5; i++) {
      final seg = Segment(i, 'テスト文第${i + 1}句です。', Duration(seconds: i * 10), sessionKey: -1);
      if (i < 2) {
        seg.state = TranslationState.failed;
        seg.error = '超时错误';
      } else {
        seg.state = TranslationState.waiting;
      }
      controller.segments.add(seg);
    }

    await tester.pumpWidget(
      MaterialApp(
        home: CoursePage(settings: settings, course: course, controller: controller),
      ),
    );
    await tester.pumpAndSettle();

    expect(find.text('立即翻译 (5)'), findsOneWidget);
    expect(find.text('重试失败 (2)'), findsOneWidget);
    expect(find.text('立即总结'), findsOneWidget);
    expect(find.text('对照'), findsOneWidget);
    expect(find.text('日语'), findsOneWidget);
    expect(find.text('中文'), findsOneWidget);
    expect(find.text('大纲'), findsOneWidget);

    await tester.tap(find.text('大纲'));
    await tester.pumpAndSettle();
    expect(find.text('课堂整体实时总结'), findsOneWidget);

    controller.dispose();
  });
}
