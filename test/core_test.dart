import 'package:flutter_test/flutter_test.dart';
import 'package:lecture_assistant/asr/apple_speech_engine.dart';
import 'package:lecture_assistant/asr/asr_engine.dart';
import 'package:lecture_assistant/asr/windows_live_captions_engine.dart';
import 'package:lecture_assistant/core/segmenter.dart';
import 'package:lecture_assistant/data/database.dart';

void main() {
  group('Segmenter', () {
    test('splits on Japanese sentence endings', () {
      final out = <String>[];
      final s = Segmenter(onSentence: out.add);
      s.addFinal('今日は経済学について');
      expect(out, isEmpty);
      expect(s.pending, '今日は経済学について');
      s.addFinal('話します。質問はありますか？はい');
      expect(out, ['今日は経済学について話します。', '質問はありますか？']);
      expect(s.pending, 'はい');
      s.endpoint();
      expect(out.last, 'はい');
      expect(s.pending, '');
      s.dispose();
    });

    test('keeps closing brackets with the sentence', () {
      final out = <String>[];
      final s = Segmenter(onSentence: out.add);
      s.addFinal('先生は「来週テストです。」と言った。');
      expect(out, ['先生は「来週テストです。」', 'と言った。']);
      s.dispose();
    });

    test('cuts very long text at the last comma', () {
      final out = <String>[];
      final s = Segmenter(onSentence: out.add, maxLength: 30);
      s.addFinal('あいうえおかきくけこさしすせそ、たちつてとなにぬねのはひふへほまみむめも');
      expect(out.first, 'あいうえおかきくけこさしすせそ、');
      s.dispose();
    });
  });

  test('parseGlossary supports = ＝ and tab', () {
    final g = parseGlossary('価格弾力性=价格弹性\n需要曲線＝需求曲线\n限界効用\t边际效用\n# 注释\n\n機会費用');
    expect(g, {
      '価格弾力性': '价格弹性',
      '需要曲線': '需求曲线',
      '限界効用': '边际效用',
      '機会費用': '',
    });
  });

  test('tidyCjk removes spaces between Japanese characters only', () {
    expect(tidyCjk('今日 は 経済 学 です'), '今日は経済学です');
    expect(tidyCjk('GDP の 定義'), 'GDP の定義');
  });

  group('LectureDatabase', () {
    test('supports nested folders, courses, sessions, search, move, and delete', () async {
      final db = await LectureDatabase.openInMemory();
      addTearDown(db.close);

      final semester = await db.createFolder(name: '2026秋学期');
      final sub = await db.createFolder(
        name: '経済学',
        parentId: semester.id,
        glossary: '需要曲線=需求曲线',
      );
      expect(await db.isNameTaken(semester.id, '経済学'), isTrue);
      expect(await db.isNameTaken(semester.id, '法学'), isFalse);

      final path = await db.folderPath(sub.id);
      expect(path.map((f) => f.name).toList(), ['2026秋学期', '経済学']);

      // 防止把父文件夹移动到子文件夹里形成环
      await expectLater(db.moveFolder(semester.id, sub.id), throwsArgumentError);

      final course = await db.createCourse(
        name: '第8回 価格弾力性',
        folderId: sub.id,
        glossary: '価格弾力性=价格弹性',
      );
      expect(course.id, greaterThan(0));

      final sid = await db.createSession(
        courseId: course.id,
        startedAt: DateTime(2026, 11, 26, 9, 0),
        asrProvider: 'Windows 自带实时字幕',
      );
      final segId = await db.insertSegment(
        sessionId: sid,
        seq: 0,
        time: const Duration(seconds: 12),
        ja: '今日は価格弾力性について説明します。',
      );
      await db.updateSegment(
        id: segId,
        zh: '今天我们讲解价格弹性。',
        state: 'done',
      );

      final hits = await db.search('价格弹性');
      expect(hits.length, 1);
      expect(hits.first.course.name, '第8回 価格弾力性');
      expect(hits.first.course.sessionCount, 1);
      expect(hits.first.course.segmentCount, 1);

      final segs = await db.listCourseSegments(course.id);
      expect(segs.length, 1);
      expect(segs.first.zh, '今天我们讲解价格弹性。');

      // 移动课程到根目录
      await db.moveCourse(course.id, null);
      expect((await db.listCourses(null)).map((c) => c.id), [course.id]);
      expect(await db.listCourses(sub.id), isEmpty);

      // 删除整个学期文件夹（级联删除子文件夹）
      final (subFolders, subCourses) = await db.countFolderContents(semester.id);
      expect(subFolders, 1);
      expect(subCourses, 0);
      await db.deleteFolder(semester.id);
      expect(await db.listFolders(null), isEmpty);
    });
  });

  group('CaptionTracker', () {
    void expectUpdate(
      (List<String>, String) actual,
      List<String> sentences,
      String tail,
    ) {
      expect(actual.$1, sentences);
      expect(actual.$2, tail);
    }

    test('handles rolling window and repeated sentences', () {
      final tracker = CaptionTracker();
      expect(normalizeLiveCaption('今日は\n晴れ です。'), '今日は晴れです。');
      final t0 = DateTime(2026, 11, 26, 9, 0, 0);
      expectUpdate(tracker.update('今日は晴れ', now: t0), [], '今日は晴れ');
      expectUpdate(
        tracker.update('今日は晴れです。次は', now: t0.add(const Duration(seconds: 1))),
        ['今日は晴れです。'],
        '次は',
      );
      expectUpdate(
        tracker.update('今日は晴れです。次は', now: t0.add(const Duration(seconds: 2))),
        [],
        '次は',
      );
      expectUpdate(
        tracker.update('次は雨です。', now: t0.add(const Duration(seconds: 3))),
        ['次は雨です。'],
        '',
      );
      expectUpdate(
        tracker.update('次は雨です。次は雨です。', now: t0.add(const Duration(seconds: 4))),
        ['次は雨です。'],
        '',
      );
    });

    test('splits on commas as well as sentence endings', () {
      final tracker = CaptionTracker();
      final t0 = DateTime(2026, 11, 26, 9, 0, 0);
      expectUpdate(
        tracker.update('価格が上がると、需要が減ります。次は', now: t0),
        ['価格が上がると、', '需要が減ります。'],
        '次は',
      );
    });

    test('idle commit after 1s is not repeated when sentence completes', () {
      final tracker = CaptionTracker();
      final t0 = DateTime(2026, 11, 26, 9, 0, 0);
      expectUpdate(tracker.update('これは大切', now: t0), [], 'これは大切');
      expect(tracker.checkIdle(now: t0.add(const Duration(milliseconds: 800))), '');
      expect(tracker.checkIdle(now: t0.add(const Duration(seconds: 1))), 'これは大切');
      expect(tracker.checkIdle(now: t0.add(const Duration(seconds: 2))), '');
      expectUpdate(
        tracker.update('これは大切です。', now: t0.add(const Duration(seconds: 3))),
        ['です。'],
        '',
      );
    });

    test('existing window text seeded before start is ignored', () {
      final tracker = CaptionTracker();
      final t0 = DateTime(2026, 11, 26, 9, 0, 0);
      tracker.seed('前の話です。今日は', now: t0);
      expectUpdate(
        tracker.update('前の話です。今日は晴れです。', now: t0.add(const Duration(seconds: 10))),
        ['晴れです。'],
        '',
      );
    });
  });

  group('AppleTranscriptTracker', () {
    test('does not duplicate when Apple retroactively edits commas or prefix words', () {
      final tracker = AppleTranscriptTracker();
      final t0 = DateTime(2026, 11, 26, 10, 9, 0);
      final emitted = <String>[];

      void feed(String text, int ms) {
        final (sentences, _) = tracker.update(text, now: t0.add(Duration(milliseconds: ms)));
        emitted.addAll(sentences);
      }

      // 回放真实 iPhone 日志中的连续改写序列
      feed('小説だったりね', 1000);
      feed('小説だったり、', 1500);
      feed('小説だったり、投稿だったりで', 2000);
      feed('小説だったり投稿だったりで考えられている。', 3000);
      feed('小説だったり、投稿だったりで考えられている。', 3500);
      expect(emitted, isEmpty); // 末尾刚出现句号、仍在变化中，不提前提交

      // 下一句开始后，前一句稳定提交一次
      feed('小説だったり投稿だったりで考えられている。リアルっていうのはある限定された範囲', 4500);
      expect(emitted, ['小説だったり投稿だったりで考えられている。']);

      // 苹果突然把前文改成「携帯小説だったりね。投稿だったりで…」，绝不能重复提交
      feed('携帯小説だったりね。投稿だったりで考えられている。リアルっていうのはある限定された範囲が通用するものなんですよ。', 5500);
      expect(emitted, ['小説だったり投稿だったりで考えられている。']);

      // 再说下一句，才提交第二句
      feed('携帯小説だったりね。投稿だったりで考えられている。リアルっていうのはある限定された範囲が通用するものなんですよ。はいだから本当かどうか', 6500);
      expect(emitted, [
        '小説だったり投稿だったりで考えられている。',
        'リアルっていうのはある限定された範囲が通用するものなんですよ。',
      ]);

      // 停顿超过 1.2s 后提交尾句
      expect(tracker.checkIdle(now: t0.add(const Duration(milliseconds: 7800))), 'はいだから本当かどうか');
    });

    test('splits very long clause on stable comma only after following text appears', () {
      final tracker = AppleTranscriptTracker(minCommaClauseLength: 15);
      final t0 = DateTime(2026, 11, 26, 10, 9, 0);
      final (s1, _) = tracker.update(
        '突き止めるとかほんとに証拠を集めてとかって言うわけじゃなくて、',
        now: t0,
      );
      expect(s1, isEmpty); // 逗号后还没有后续词，不急着切

      final (s2, tail) = tracker.update(
        '突き止めるとかほんとに証拠を集めてとかって言うわけじゃなくて、なんかすごい悲しい話だったね',
        now: t0.add(const Duration(milliseconds: 500)),
      );
      expect(s2, ['突き止めるとかほんとに証拠を集めてとかって言うわけじゃなくて、']);
      expect(tail, 'なんかすごい悲しい話だったね');
    });

    test('recovers immediately without blackout when Apple internally resets transcript', () {
      var resetCount = 0;
      final tracker = AppleTranscriptTracker(
        onResetDetected: (_, _) => resetCount++,
      );
      final t0 = DateTime(2026, 11, 26, 10, 30, 0);

      // 先积累一段较长的已提交文本
      final (s1, _) = tracker.update(
        '前回は需要と供給の基本的な考え方について説明しましたね。今日は価格弾力性',
        now: t0,
      );
      expect(s1, ['前回は需要と供給の基本的な考え方について説明しましたね。']);

      // 苹果在没有触发 isFinal 的情况下内部把快照清空重头开始新句
      final (s2, tail2) = tracker.update(
        '次のページを見てください',
        now: t0.add(const Duration(seconds: 2)),
      );
      expect(resetCount, 1);
      expect(s2, ['今日は価格弾力性']); // 上一段未提交尾巴被保住
      expect(tail2, '次のページを見てください'); // 新句立刻可见，不会被吞掉

      final (s3, tail3) = tracker.update(
        '次のページを見てください。ここにグラフがあります。',
        now: t0.add(const Duration(seconds: 3)),
      );
      expect(s3, ['次のページを見てください。']);
      expect(tail3, 'ここにグラフがあります。');
    });
  });
}
