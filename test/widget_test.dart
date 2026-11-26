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
}
