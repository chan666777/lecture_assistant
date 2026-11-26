import 'package:flutter_test/flutter_test.dart';
import 'package:lecture_assistant/agent/agent_tools.dart';
import 'package:lecture_assistant/agent/codex_agent.dart';
import 'package:lecture_assistant/asr/apple_speech_engine.dart';
import 'package:lecture_assistant/asr/asr_engine.dart';
import 'package:lecture_assistant/asr/windows_live_captions_engine.dart';
import 'package:lecture_assistant/core/app_settings.dart';
import 'package:lecture_assistant/core/segmenter.dart';
import 'package:lecture_assistant/core/session_controller.dart';
import 'package:lecture_assistant/data/database.dart';
import 'package:lecture_assistant/llm/summarizer.dart';
import 'package:lecture_assistant/llm/translator.dart';
import 'package:shared_preferences/shared_preferences.dart';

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

  group('Codex JSONL parser', () {
    test('parses thread, agent message, tool status, error, and ignores noise', () {
      expect(parseCodexJsonLine('2026-11-26 ERROR rmcp noise'), isNull);

      final t = parseCodexJsonLine('{"type":"thread.started","thread_id":"tid-123"}');
      expect(t, isA<CodexThreadStarted>());
      expect((t as CodexThreadStarted).threadId, 'tid-123');

      final msg = parseCodexJsonLine(
        '{"type":"item.completed","item":{"id":"item_0","type":"agent_message","text":"已生成课堂总结"}}',
      );
      expect(msg, isA<CodexAssistantMessage>());
      expect((msg as CodexAssistantMessage).text, '已生成课堂总结');

      final cmd = parseCodexJsonLine(
        '{"type":"item.started","item":{"id":"item_1","type":"command_execution","command":"type 课堂笔记.md"}}',
      );
      expect(cmd, isA<CodexStatus>());

      final err = parseCodexJsonLine(
        '{"type":"turn.failed","error":{"message":"{\\"error\\":{\\"message\\":\\"model not found\\"}}"}}',
      );
      expect(err, isA<CodexErrorEvent>());
      expect((err as CodexErrorEvent).message, 'model not found');
    });
  });

  group('Batch translation, summarizer, and context budget', () {
    test('parseBatchTranslations extracts numbered lines cleanly', () {
      const raw = '''
[1] 今天我们讲解价格弹性。
[2] 生活必需品的需求缺乏弹性。
3. 下周交报告。
''';
      final parsed = parseBatchTranslations(raw, 3);
      expect(parsed[0], '今天我们讲解价格弹性。');
      expect(parsed[1], '生活必需品的需求缺乏弹性。');
      expect(parsed[2], '下周交报告。');
    });

    test('parseSummaryResponse handles fenced JSON and converts 1-based indices', () {
      const raw = '''
```json
{
  "overall_summary": "本节课讲授了价格弹性的定义以及生活必需品与奢侈品的需求差异。",
  "latest_topic": "奢侈品价格上涨对需求量的影响",
  "latest_activity": "布置下周阅读第三章与报告截止日期",
  "sections": [
    {"title": "价格弹性概念引入", "summary": "定义价格变化1%带来的需求变化百分比。", "start_sentence": 1, "end_sentence": 5},
    {"title": "必需品与奢侈品对比", "summary": "对比大米与旅游外食的需求弹性差异。", "start_sentence": 6, "end_sentence": 10}
  ]
}
```
''';
      final res = parseSummaryResponse(raw, 10);
      expect(res.overallSummary, contains('价格弹性'));
      expect(res.latestTopic, contains('奢侈品'));
      expect(res.latestActivity, contains('报告'));
      expect(res.sections.length, 2);
      expect(res.sections.first.startIndex, 0);
      expect(res.sections.first.endIndex, 4);
      expect(res.sections.last.startIndex, 5);
      expect(res.sections.last.endIndex, 9);
    });

    test('buildBudgetedLectureContext strictly caps 60k-char lecture and retrieves matching hit', () {
      final now = DateTime(2026, 11, 26, 10, 0);
      final bigSegments = List.generate(600, (i) {
        if (i == 250) {
          return (
            time: '25:00',
            ja: 'レポートの締め切りは十二月十日です。必ず提出してください。',
            zh: '报告的截止日期是十二月十日，请务必提交。',
          );
        }
        return (
          time: '00:10',
          ja: 'これは第${i + 1}番目の長い講義の発言で、経済学のモデルと事例について詳しく説明しています。',
          zh: '这是第${i + 1}句较长的课堂发言，详细讲解了经济学模型与案例。',
        );
      });

      final snap = LectureContextSnapshot(
        courseName: '経済学入門',
        summary: CourseSummaryRecord(
          courseId: 1,
          overallSummary: '本节课系统介绍了微观经济学中的价格弹性理论。',
          latestTopic: '市场均衡与税收归宿',
          latestActivity: '总结本节课要点',
          summarizedSegmentCount: 600,
          updatedAt: now,
        ),
        sections: [
          CourseSectionRecord(
            id: 1,
            courseId: 1,
            seqOrder: 0,
            startIndex: 0,
            endIndex: 299,
            title: '价格弹性基础与作业通知',
            summary: '讲解弹性公式并公布期末报告提交要求。',
            updatedAt: now,
          ),
        ],
        segments: bigSegments,
      );

      final ctx = buildBudgetedLectureContext(
        snap,
        query: '老师说的报告截止日期是什么时候？',
        maxChars: 8000,
      );
      expect(ctx.length, lessThanOrEqualTo(8000));
      expect(ctx, contains('价格弹性理论')); // 保留整体总结
      expect(ctx, contains('价格弹性基础与作业通知')); // 保留小节大纲
      expect(ctx, contains('十二月十日')); // 成功检索到第 251 句的作业截止日
      expect(ctx, contains('第600番目')); // 保留最新尾部日语原文（不附带中文译文）
      expect(ctx, isNot(contains('=>')));
    });

    test('database stores and retrieves course summaries and sections', () async {
      final db = await LectureDatabase.openInMemory();
      addTearDown(db.close);

      final course = await db.createCourse(name: 'テスト講義');
      await db.upsertCourseSummary(
        courseId: course.id,
        overallSummary: '整体内容总结。',
        latestTopic: '最新讲解主题',
        latestActivity: '讲解例题',
        summarizedSegmentCount: 20,
      );
      await db.replaceCourseSections(course.id, [
        (startIndex: 0, endIndex: 9, title: '第一节', summary: '第一节总结'),
        (startIndex: 10, endIndex: 19, title: '第二节', summary: '第二节总结'),
      ]);

      final sum = await db.getCourseSummary(course.id);
      expect(sum?.overallSummary, '整体内容总结。');
      expect(sum?.latestActivity, '讲解例题');
      final secs = await db.listCourseSections(course.id);
      expect(secs.length, 2);
      expect(secs.last.title, '第二节');
    });

    test('agent tools fetch section full text, range, search hits, and latest sentences', () {
      final now = DateTime(2026, 11, 26, 10, 0);
      final snap = LectureContextSnapshot(
        courseName: '経済学入門',
        sections: [
          CourseSectionRecord(
            id: 1,
            courseId: 1,
            seqOrder: 0,
            startIndex: 0,
            endIndex: 1,
            title: '価格弾力性の定義',
            summary: '定义价格弹性',
            updatedAt: now,
          ),
          CourseSectionRecord(
            id: 2,
            courseId: 1,
            seqOrder: 1,
            startIndex: 2,
            endIndex: 3,
            title: '課題と締め切り',
            summary: '布置下周作业',
            updatedAt: now,
          ),
        ],
        segments: [
          (time: '00:10', ja: '今日は価格弾力性を学びます。', zh: '今天学习价格弹性。'),
          (time: '00:25', ja: '需要の変化率を価格の変化率で割ります。', zh: '用需求变化率除以价格变化率。'),
          (time: '01:00', ja: 'レポートの締め切りは来週の金曜日です。', zh: '报告截止日期是下周五。'),
          (time: '01:15', ja: '以上です。お疲れ様でした。', zh: '以上就是全部内容，辛苦了。'),
        ],
      );

      final sec2 = executeAgentTool('get_section_transcript', {'section_number': 2}, snap);
      expect(sec2.content, contains('来週の金曜日'));
      expect(sec2.content, isNot(contains('需要の変化率')));
      expect(sec2.content, isNot(contains('报告截止日期'))); // Agent 工具只传日语原文

      final search = executeAgentTool('search_transcript', {'keyword': '截止日期'}, snap);
      expect(search.content, contains('レポートの締め切りは来週の金曜日です。'));
      expect(search.content, isNot(contains('=>')));

      final latest = executeAgentTool('get_latest_transcript', {'count': 1}, snap);
      expect(latest.content, contains('お疲れ様でした'));

      final range = executeAgentTool('get_sentence_range', {'start_sentence': 1, 'end_sentence': 2}, snap);
      expect(range.content, contains('価格弾力性'));
      expect(range.content, isNot(contains('お疲れ様でした')));

      expect(estimateTextTokens('価格弾力性 hello world'), greaterThan(5));
      expect(formatTokens(700000), '700k');
      expect(formatTokens(4250), '4.3k');
    });

    test('splitLatestFirstBatches prioritizes newest sentences and enforces char cap on 805 sentences', () {
      final items = List.generate(805, (i) => i + 1);
      final batches = splitLatestFirstBatches<int>(
        items,
        maxBatchSize: 10,
        charLength: (_) => 30,
      );
      expect(batches.length, 81);
      // 第一批是最新 10 句（796~805），批内按先后顺序排列
      expect(batches.first, [796, 797, 798, 799, 800, 801, 802, 803, 804, 805]);
      // 第二批是 786~795
      expect(batches[1], [786, 787, 788, 789, 790, 791, 792, 793, 794, 795]);
      // 最后一批是最老的 1~5
      expect(batches.last, [1, 2, 3, 4, 5]);

      // 验证超长句子会按 maxBatchChars 自动拆小批次，避免单批超时
      final longBatches = splitLatestFirstBatches<String>(
        List.generate(6, (i) => 'あ' * 1000),
        maxBatchSize: 10,
        charLength: (s) => s.length,
        maxBatchChars: 2200,
      );
      expect(longBatches.length, 3);
      expect(longBatches.every((b) => b.length == 2), isTrue);
    });

    test('Agent defaults to high thinking model and allows user override', () async {
      SharedPreferences.setMockInitialValues({
        'llm.baseUrl': 'https://api.deepseek.com/v1',
        'llm.model': 'deepseek-chat',
      });
      final settings = await AppSettings.load();
      expect(settings.agentThinkingLevel, AgentThinkingLevel.high);
      expect(settings.effectiveAgentModel, 'deepseek-reasoner');

      settings.agentThinkingLevel = AgentThinkingLevel.off;
      expect(settings.effectiveAgentModel, 'deepseek-chat');

      settings.agentThinkingLevel = AgentThinkingLevel.medium;
      settings.agentModel = 'custom-thinking-v1';
      expect(settings.effectiveAgentModel, 'custom-thinking-v1');
    });
  });
}
