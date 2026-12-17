/// 持久化往返测试（真跑文件读写，不是 mock）。
///
/// 为什么必须有这个：`ConversationStore` 的序列化/反序列化是一大段手写映射，
/// 字段写漏一个不会有任何编译错误，表现是「历史记录打开后某个字段空了」。
/// 唯一的验证方式是真写一个文件再读回来比对。
library;

import 'dart:io';

import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:ai_roundtable/domain/repo/conversation_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 把 path_provider 指到临时目录，这样测试不会污染真机数据。
class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.dir);
  final String dir;

  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

void main() {
  late Directory tmp;

  setUp(() async {
    tmp = await Directory.systemTemp.createTemp('roundtable_test_');
    PathProviderPlatform.instance = _FakePathProvider(tmp.path);
  });

  tearDown(() async {
    if (await tmp.exists()) await tmp.delete(recursive: true);
  });

  DebateState buildState() {
    const answers = [
      SeatAnswer(
        label: 'A',
        displayName: '示例模型 A',
        modelKey: 'example-a',
        content: '结论：3 人\n理由：40-25-20+8=3',
        reasoning: '先用容斥原理：|A∪B| = 25+20-8 = 37，所以都不学的 40-37=3。',
        stance: '维持',
        confidence: 95,
      ),
      SeatAnswer(
        label: 'B',
        displayName: '示例模型 B',
        modelKey: 'example-b',
        content: '结论：3',
        reasoning: '总数减并集。',
        confidence: 90,
      ),
    ];

    return DebateState(
      question: '一个班级有 40 人，其中 25 人学法语，20 人学德语，8 人两种都学。问两种都不学的人有多少？',
      members: const [
        DebateMember(
            modelKey: 'example-a', displayName: '示例模型 A', label: 'A'),
        DebateMember(
            modelKey: 'example-b',
            displayName: '示例模型 B',
            label: 'B'),
      ],
      judgeKey: 'example-judge',
      maxRounds: 2,
      presetKey: 'A-plus',
      modelConfigs: const {},
      rounds: {0: answers},
      currentRound: 0,
      status: DebateStatus.done,
      startedAt: DateTime(2026, 11, 23, 19, 0),
      finishedAt: DateTime(2026, 11, 23, 19, 2),
    ).withVerdict(const JudgeVerdict(
      decision: '采信',
      finalAnswer: '3 人',
      reasoning: '两席结论一致，推导过程无误。',
      unresolved: ['是否需要考虑既没学法语也没学德语之外的第三门语言'],
      minority: ['B 席的表述过于简略'],
      confidence: 92,
      caution: '若「两种都学」包含第三门语言的交集，需重新计算。',
      raw: '原始输出……',
      judgeModelKey: 'example-judge',
    ));
  }

  test('写入后读回，关键字段一个都不能少', () async {
    final store = ConversationStore();
    final original = buildState();

    await store.save([
      StoredConversation(
        id: 'c1',
        createdAt: DateTime(2026, 11, 23, 19, 0),
        state: original,
        tokensIn: 4567,
        tokensOut: 890,
      ),
    ]);

    final loaded = await store.load();
    expect(loaded, hasLength(1));

    final it = loaded.single;
    expect(it.id, 'c1');
    expect(it.tokensIn, 4567);
    expect(it.tokensOut, 890);

    final s = it.state;
    expect(s.question, original.question);
    expect(s.presetKey, 'A-plus');
    expect(s.judgeKey, 'example-judge');
    expect(s.maxRounds, 2);
    expect(s.status, DebateStatus.done);
    expect(s.members, hasLength(2));
    expect(s.members.first.label, 'A');

    // 答案与思考内容
    final round0 = s.rounds[0]!;
    expect(round0, hasLength(2));
    expect(round0.first.content, contains('结论：3'));
    expect(round0.first.reasoning, contains('容斥原理'),
        reason: '思考内容必须落盘，否则退出再进就看不到了');
    expect(round0.first.stance, '维持');
    expect(round0.first.confidence, 95);

    // 裁决
    final v = s.verdict!;
    expect(v.decision, '采信');
    expect(v.finalAnswer, '3 人');
    expect(v.confidence, 92);
    expect(v.unresolved, hasLength(1));
    expect(v.minority, hasLength(1));
    expect(v.caution, contains('第三门语言'));
    expect(v.judgeModelKey, 'example-judge');
  });

  test('文件不存在时返回空列表，不抛异常', () async {
    final store = ConversationStore();
    final loaded = await store.load();
    expect(loaded, isEmpty);
  });

  test('文件内容损坏时不崩溃，返回空列表', () async {
    final f = File('${tmp.path}/conversations.json');
    await f.writeAsString('{ this is not valid json ');

    final store = ConversationStore();
    final loaded = await store.load();
    expect(loaded, isEmpty,
        reason: '存储层损坏不能导致 App 打不开');
  });

  test('单条记录损坏时跳过它，其余照常返回', () async {
    final store = ConversationStore();
    await store.save([
      StoredConversation(
        id: 'good',
        createdAt: DateTime(2026, 11, 23),
        state: buildState(),
      ),
    ]);

    // 手动往文件里塞一条畸形记录。
    final f = File('${tmp.path}/conversations.json');
    final raw = await f.readAsString();
    final patched = raw.replaceFirst(
      '"conversations":[',
      '"conversations":[{"id":"broken"},',
    );
    await f.writeAsString(patched);

    final store2 = ConversationStore();
    final loaded = await store2.load();
    expect(loaded, hasLength(1));
    expect(loaded.single.id, 'good');
  });

  test('clear 之后读不到任何东西', () async {
    final store = ConversationStore();
    await store.save([
      StoredConversation(
        id: 'c1',
        createdAt: DateTime(2026, 11, 23),
        state: buildState(),
      ),
    ]);
    expect(await store.load(), hasLength(1));

    await store.clear();
    expect(await ConversationStore().load(), isEmpty);
  });
}
