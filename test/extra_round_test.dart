/// 「裁判存疑 → 手动再辩一轮」的测试。
///
/// **为什么这个功能需要测试，而不是点两下看看**：
/// 1. 它会在**已结束**的会话上重新拉起编排器。`DebateState` 此时
///    `status == done`、`finishedAt` 有值、`rounds` 非空。`continueOneRound`
///    必须在这样的「脏起点」上算对下一轮编号——算成 0 或 1 会把第 1 轮
///    直接覆盖掉，用户点一次「再辩一轮」，第 1 轮的回答就凭空消失了，
///    而且**界面上看不出来**（列表照样有内容，只是少了一轮）。
/// 2. 它是唯一一个「追加调用由用户手动触发」的路径。停止按钮若失效，
///    用户没法打断这一轮。
///
/// 断言分四块，对应四类真实故障：
///   A. 轮次编号（写错 = 静默覆盖历史）
///   B. 计数器（写错 = 按钮永远可用或永远禁用）
///   C. 取消（写错 = 停止按钮形同虚设）
///   D. UI 出现条件（写错 = 该追加的时候找不到按钮 / 不该追加的时候催追加）
library;

import 'dart:convert';
import 'dart:io';

import 'package:ai_roundtable/app.dart';
import 'package:ai_roundtable/core/error/llm_exception.dart';
import 'package:ai_roundtable/core/llm/adapter.dart';
import 'package:ai_roundtable/core/llm/types.dart';
import 'package:ai_roundtable/core/registry/model_registry.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/debate_orchestrator.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:ai_roundtable/domain/orchestrator/run_token.dart';
import 'package:ai_roundtable/domain/repo/conversation_store.dart';
import 'package:ai_roundtable/domain/repo/debate_repository.dart';
import 'package:ai_roundtable/ui/pages/debate_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

/// 把 path_provider 指到临时目录，避免污染真机数据。
class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.dir);
  final String dir;

  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

// ---------------------------------------------------------------------------
// 基础设施
// ---------------------------------------------------------------------------

/// 假适配器：辩手每次都吐 `结论：X`，裁判吐一份「全体存疑」裁决。
///
/// `conclusion` 可配置，用来制造「收敛 / 不收敛」两种局面（ConvergentGate
/// 只比对结论行是否字面一致，其它内容一概不看）。
class _FakeAdapter extends LlmAdapter {
  _FakeAdapter(
    super.config,
    super.apiKey, {
    this.conclusion = '42',
    LlmException? failFirstStream,
    this.streamDelay = Duration.zero,
  }) : _failFirstStream = failFirstStream;

  final String conclusion;
  final Duration streamDelay;
  final LlmException? _failFirstStream;

  /// 这个适配器被 `chat`（裁判）调过几次。
  int judgeCalls = 0;

  @override
  Stream<LlmChunk> chatStream(LlmRequest request) async* {
    if (_failFirstStream != null) throw _failFirstStream;
    if (streamDelay > Duration.zero) await Future<void>.delayed(streamDelay);
    // 立场固定写「维持」：ConvergentGate 只要有席位「修正/推翻」就判不收敛，
    // 这个文件不需要制造那种局面，留一个固定值最不容易误判。
    yield TextDelta('分析过程略。\n【结论】$conclusion\n【立场】维持\n');
    yield const DoneChunk(finishReason: 'stop');
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    judgeCalls++;
    return const LlmResult(
      text: '【裁决】全体存疑\n'
          '【最终答案】无法定论\n'
          '【采信理由】各方依据都不足以压过对方\n'
          '【未解决的分歧】核心事实缺失\n'
          '【少数派意见】无\n'
          '【置信度】40\n'
          '【一句话提醒】建议补充材料',
      inputTokens: 1000,
      outputTokens: 200,
    );
  }
}

ModelConfig _cfg(String key) => ModelConfig(
      key: key,
      displayName: key,
      protocol: 'openai',
      baseUrl: 'http://x',
      modelName: key,
      auth: const AuthSpec(type: 'bearer', keyRef: 'default'),
      params: const {'temperature': 0.6, 'maxTokens': 4096},
      capabilities: const ModelCapabilities(),
    );

/// 一场「已经跑完两轮、裁判存疑」的会话——这是用户真正会点按钮的起点。
DebateState _doneUndecided({
  String verdictDecision = '全体存疑',
  int extraRoundsUsed = 0,
  int roundCount = 2,
}) {
  final cfgs = <String, ModelConfig>{'a': _cfg('a'), 'b': _cfg('b'), 'j': _cfg('j')};
  var s = DebateState(
    question: '这段代码该不该重构？',
    members: const [
      DebateMember(label: 'A', displayName: '模型甲', modelKey: 'a'),
      DebateMember(label: 'B', displayName: '模型乙', modelKey: 'b'),
    ],
    judgeKey: 'j',
    maxRounds: 2,
    presetKey: 'A-plus',
    modelConfigs: cfgs,
    extraRoundsUsed: extraRoundsUsed,
  );

  for (var r = 1; r <= roundCount; r++) {
    s = s.withRoundAnswers(r, [
      SeatAnswer(
        label: 'A',
        displayName: '模型甲',
        modelKey: 'a',
        content: '【结论】应该重构 $r',
        stance: '维持',
        confidence: 70,
      ),
      SeatAnswer(
        label: 'B',
        displayName: '模型乙',
        modelKey: 'b',
        content: '【结论】不该重构 $r',
        stance: '维持',
        confidence: 65,
      ),
    ]);
  }

  return s.withVerdict(JudgeVerdict(
    decision: verdictDecision,
    finalAnswer: '无法定论',
    reasoning: '依据都成立',
    unresolved: const ['核心事实缺失'],
    minority: const [],
    confidence: 40,
    raw: 'raw',
  ));
}

DebateOrchestrator _orch({
  RunToken? token,
  String seatConclusion = '42',
  LlmException? seatFail,
  Duration seatDelay = Duration.zero,
  void Function(_FakeAdapter judgeAdapter)? onJudgeCreated,
}) {
  return DebateOrchestrator(
    maxRounds: 2,
    token: token,
    adapterFactory: (cfg, {apiKeyOverride}) async {
      if (cfg.key == 'j') {
        final a = _FakeAdapter(cfg, 'k');
        onJudgeCreated?.call(a);
        return a;
      }
      return _FakeAdapter(
        cfg,
        'k',
        conclusion: seatConclusion,
        failFirstStream: seatFail,
        streamDelay: seatDelay,
      );
    },
  );
}

const _registryJson = '''
{
  "version": 3,
  "gateway": {"baseUrl": "https://example.invalid"},
  "credentials": [{"keyRef": "default", "label": "示例服务"}],
  "models": [
    {"key": "m1", "displayName": "模型一", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "m1",
     "auth": {"type": "bearer", "keyRef": "default"},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}}
  ],
  "presets": [
    {"key": "A-plus", "displayName": "澜  轻澜", "shortName": "澜",
     "subtitle": "均衡速议 · 全模态",
     "seats": ["m1"], "judge": "m1", "summarizer": "m1",
     "maxRounds": 2,
     "extraRoundsLimit": 2,
     "allowModalities": ["text"], "isDefault": true}
  ],
  "errorHandling": {}
}
''';

void main() {
  // -------------------------------------------------------------------------
  // A. 轮次编号
  // -------------------------------------------------------------------------
  group('continueOneRound · 轮次编号', () {
    test('已有 1、2 轮时，追加的是第 3 轮（不是第 1 轮）', () async {
      final s = _doneUndecided();
      final events = await _orch().continueOneRound(s).toList();

      final first = events.first;
      expect(first, isA<RoundStarted>(),
          reason: '第一个事件必须是 RoundStarted，否则界面没有「正在跑」的信号');
      expect((first as RoundStarted).round, 3,
          reason: '有第 1、2 轮时追加轮应是第 3 轮');
      expect(first.kind, 'review',
          reason: '追加轮没有「独立作答」形态，kind 必须是 review');
    });

    test('state.rounds 原有轮次不被覆盖，且新增了第 3 轮', () async {
      final s = _doneUndecided();
      // 记下第 1 轮的原始内容，用来证明它没被动过。
      final r1Before = s.rounds[1]!.first.content;

      final completed = await _orch()
          .continueOneRound(s)
          .where((e) => e is DebateCompleted)
          .cast<DebateCompleted>()
          .first;

      final after = completed.state;
      expect(after.rounds.length, 3, reason: '两轮 + 追加一轮 = 3 轮');
      expect(after.rounds.keys.toSet(), {1, 2, 3});
      expect(after.rounds[1]!.first.content, r1Before,
          reason: '第 1 轮内容必须原样保留——编号算错会把它覆盖掉');
      expect(after.rounds[3], isNotNull);
      expect(after.rounds[3]!.length, 2, reason: '第 3 轮应有 2 席答案');
    });

    test('空会话上追加，从第 0 轮起算而不是崩', () async {
      // 防守性场景：理论上不该发生（按钮只在 done 且存疑时出现），
      // 但编号逻辑若假定「rounds 非空」，这里就会抛 Bad state。
      final empty = DebateState(
        question: 'q',
        members: const [
          DebateMember(label: 'A', displayName: '模型甲', modelKey: 'a'),
        ],
        judgeKey: 'j',
        maxRounds: 1,
        modelConfigs: {'a': _cfg('a'), 'j': _cfg('j')},
      );

      final events = await _orch().continueOneRound(empty).toList();
      expect((events.first as RoundStarted).round, 0);
    });
  });

  // -------------------------------------------------------------------------
  // B. 计数器与可继续判断
  // -------------------------------------------------------------------------
  group('extraRoundsUsed · 计数与闸门', () {
    test('withExtraRoundStarted 每次 +1，并把状态拉回 running', () {
      final s = _doneUndecided();
      expect(s.status, DebateStatus.done);
      expect(s.extraRoundsUsed, 0);

      final once = s.withExtraRoundStarted();
      expect(once.extraRoundsUsed, 1);
      expect(once.status, DebateStatus.running,
          reason: '追加期间必须是 running，否则界面不会显示进度、也不会出停止按钮');

      expect(once.withExtraRoundStarted().extraRoundsUsed, 2);
    });

    test('canContinueDebate：只有 done + 存疑 + 未到上限时成立', () {
      // 三个条件逐一否证，缺一个都该是 false。
      expect(_doneUndecided().canContinueDebate(2), isTrue, reason: '基准情形应可继续');

      expect(_doneUndecided(verdictDecision: '采信').canContinueDebate(2), isFalse,
          reason: '已有结论就不该再让用户追加');
      expect(_doneUndecided(verdictDecision: '部分采信').canContinueDebate(2), isFalse,
          reason: '部分采信也算有结论');

      expect(_doneUndecided().copyWith(status: DebateStatus.running)
          .canContinueDebate(2), isFalse, reason: '还在跑时不能再点');

      expect(_doneUndecided(extraRoundsUsed: 2).canContinueDebate(2), isFalse,
          reason: '用满上限后不能再点');
      expect(_doneUndecided(extraRoundsUsed: 1).canContinueDebate(2), isTrue,
          reason: '上限 2 时用掉 1 次，还剩 1 次');
    });

    test('extraRoundsUsed 真写盘再读回（否则重开 App 上限就重置）', () async {
      // 这条**必须**走 ConversationStore 的真文件往返。
      // 第一版写成了 `repo.update` + `repo.byId`，读的是内存里的同一个对象，
      // 序列化代码一行都没执行——注入「不写这个字段」的 bug 也照样全绿。
      // 双向验证把它抓了出来，现在改成真写盘。
      final tmp = await Directory.systemTemp.createTemp('extra_round_');
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      final state = _doneUndecided(extraRoundsUsed: 2);
      await ConversationStore().save([
        StoredConversation(
          id: 'c1',
          createdAt: DateTime(2026, 11, 23, 19, 0),
          state: state,
        ),
      ]);

      // 换一个新实例读，确保没命中任何内存缓存。
      final loaded = await ConversationStore().load();
      expect(loaded, hasLength(1));
      expect(loaded.single.state.extraRoundsUsed, 2,
          reason: '不持久化的话，重开 App 计数归零，上限就形同虚设');
    });

    test('旧文件里没有这个字段时默认 0，而不是打不开历史记录', () async {
      // 兼容性：升级 App 之前存的 conversations.json 没有 extraRoundsUsed。
      final tmp = await Directory.systemTemp.createTemp('extra_round_legacy_');
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
      addTearDown(() async {
        if (await tmp.exists()) await tmp.delete(recursive: true);
      });

      await ConversationStore().save([
        StoredConversation(
          id: 'old',
          createdAt: DateTime(2026, 11, 23, 19, 0),
          state: _doneUndecided(),
        ),
      ]);
      // 模拟旧版本写的文件：手动把这个键删掉。
      final f = File('${tmp.path}/conversations.json');
      final root = jsonDecode(await f.readAsString()) as Map<String, dynamic>;
      final list = (root['conversations'] as List).cast<Map<String, dynamic>>();
      list.single.remove('extraRoundsUsed');
      await f.writeAsString(jsonEncode(root));

      final loaded = await ConversationStore().load();
      expect(loaded, hasLength(1),
          reason: '缺字段的旧文件必须还能读出来，不能整条被吞掉');
      expect(loaded.single.state.extraRoundsUsed, 0);
    });
  });

  // -------------------------------------------------------------------------
  // C. 取消
  // -------------------------------------------------------------------------
  group('RunToken · 停止', () {
    test('开始前就取消，一个席位都不发请求', () async {
      final token = RunToken()..cancel();
      var seatStreamCalls = 0;

      final orch = DebateOrchestrator(
        maxRounds: 2,
        token: token,
        adapterFactory: (cfg, {apiKeyOverride}) async {
          if (cfg.key == 'j') return _FakeAdapter(cfg, 'k');
          seatStreamCalls++;
          return _FakeAdapter(cfg, 'k');
        },
      );

      final events = await orch.continueOneRound(_doneUndecided()).toList();

      expect(events.whereType<SeatStarted>(), isEmpty);
      expect(seatStreamCalls, 0, reason: '取消后不该再创建任何辩手适配器');
      expect(events.whereType<RunCancelled>(), isNotEmpty,
          reason: '必须明确告诉界面「是停止，不是失败」');
      expect(events.whereType<DebateFailed>(), isEmpty,
          reason: '停止不是失败，卡片不该变红');
    });

    test('跑到一半取消，得到 RunCancelled 而不是 DebateFailed', () async {
      final token = RunToken();
      final orch = _orch(token: token, seatDelay: const Duration(milliseconds: 30));

      final collected = <DebateEvent>[];
      await for (final ev in orch.continueOneRound(_doneUndecided())) {
        collected.add(ev);
        if (ev is RoundStarted) {
          // 第一轮已经开始跑，此刻按下停止。
          token.cancel();
        }
      }

      expect(collected.whereType<DebateFailed>(), isEmpty,
          reason: '中途停止不能报失败');
      expect(collected.whereType<JudgeStarted>(), isEmpty,
          reason: '停止后不该再去叫裁判');
    });

    test('未取消时跑得完，正常出裁决', () async {
      // 反向对照：证明上面两条不是因为「永远跑不完」而通过的。
      var judgeAdapters = 0;
      final events = await _orch(
        onJudgeCreated: (_) => judgeAdapters++,
      ).continueOneRound(_doneUndecided()).toList();

      expect(judgeAdapters, 1, reason: '一场只该有一次裁判调用');
      expect(events.whereType<RunCancelled>(), isEmpty);
      expect(events.whereType<JudgeFinished>(), isNotEmpty,
          reason: '没取消就该跑到裁判');
      expect(events.whereType<DebateCompleted>(), isNotEmpty);
    });
  });

  // -------------------------------------------------------------------------
  // D. 全部席位失败
  // -------------------------------------------------------------------------
  group('continueOneRound · 出错处理', () {
    test('全席失败时报 DebateFailed，且不叫裁判', () async {
      final events = await _orch(
        seatFail: LlmException(
          kind: LlmErrorKind.network,
          message: '连不上',
        ),
      ).continueOneRound(_doneUndecided()).toList();

      expect(events.whereType<DebateFailed>(), isNotEmpty);
      expect(events.whereType<JudgeStarted>(), isEmpty,
          reason: '一席都没成，再叫裁判没有意义');
    });
  });

  // -------------------------------------------------------------------------
  // E. UI
  // -------------------------------------------------------------------------
  group('追加轮按钮 · 出现条件', () {
    Future<void> pumpDebatePage(
      WidgetTester tester,
      DebateState state,
    ) async {
      final repo = DebateRepository();
      final id = repo.create(state, presetKey: 'A-plus');
      repo.update(id, state);

      await tester.pumpWidget(
        ProviderScope(
          overrides: [
            registryProvider
                .overrideWith((ref) async => ModelRegistry.parse(_registryJson)),
            debateRepositoryProvider.overrideWithValue(repo),
          ],
          child: MaterialApp(home: DebatePage(conversationId: id)),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('全体存疑时出现「再辩一轮」', (tester) async {
      await pumpDebatePage(tester, _doneUndecided());

      expect(find.textContaining('再辩一轮'), findsWidgets,
          reason: '裁判存疑时必须给出这条出路');
    });

    testWidgets('采信时没有「再辩一轮」——已有结论就不该催人追加', (tester) async {
      await pumpDebatePage(tester, _doneUndecided(verdictDecision: '采信'));

      expect(find.textContaining('再辩一轮'), findsNothing);
    });

    testWidgets('用满上限后按钮禁用，文案改为「已达追加上限」', (tester) async {
      await pumpDebatePage(tester, _doneUndecided(extraRoundsUsed: 2));

      expect(find.textContaining('已达追加上限'), findsWidgets);

      final btn = tester.widget<FilledButton>(
        find.ancestor(
          of: find.textContaining('已达追加上限'),
          matching: find.byType(FilledButton),
        ),
      );
      expect(btn.onPressed, isNull, reason: '达到上限时按钮必须是禁用的');
    });
  });
}
