/// 用量统计与限速重试的测试。
///
/// 这个文件盯两件事：
///   1. 编排层真的把每次调用的 token 用量上报（含裁判），并正确累加进仓储。
///   2. 编排层真的会为 429 退避重试、不可重试的错误立即失败、重试前清空半截内容。
library;

import 'package:ai_roundtable/core/error/llm_exception.dart';
import 'package:ai_roundtable/core/llm/adapter.dart';
import 'package:ai_roundtable/core/llm/types.dart';
import 'package:ai_roundtable/core/ratelimit/rate_limiter.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/debate_orchestrator.dart';
import 'package:ai_roundtable/domain/repo/debate_repository.dart';
import 'package:flutter_test/flutter_test.dart';

/// 可控的假适配器：按脚本吐出 chunk，或按脚本抛错。
///
/// 脚本里每一项可以是：
///   - `LlmException`    → 这次调用立刻抛错（连不上）
///   - `List<Object>`    → 依次处理：`LlmChunk` 就吐出，
///                         `LlmException` 就吐到那里为止再抛（模拟中途断流）
class _ScriptedAdapter extends LlmAdapter {
  _ScriptedAdapter(
    super.config,
    super.apiKey,
    this._script,
  );

  /// 每次调用消费一项。
  final List<Object?> _script;
  int _call = 0;

  int get callCount => _call;

  @override
  Stream<LlmChunk> chatStream(LlmRequest request) async* {
    final step = _call < _script.length ? _script[_call] : null;
    _call++;

    if (step is LlmException) throw step;

    if (step is List<Object>) {
      for (final item in step) {
        if (item is LlmException) throw item; // 吐到这儿断掉
        if (item is LlmChunk) yield item;
      }
      return;
    }

    yield const TextDelta('结论：');
    yield const TextDelta('42');
    yield const DoneChunk(finishReason: 'stop');
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    final step = _call < _script.length ? _script[_call] : null;
    _call++;
    if (step is LlmException) throw step;
    return const LlmResult(
      text: '【裁决】采信\n【最终答案】42\n【采信理由】A 的推导完整\n'
          '【未解决的分歧】无\n【少数派意见】无\n【置信度】90\n'
          '【一句话提醒】无',
      inputTokens: 1000,
      outputTokens: 200,
    );
  }
}

ModelConfig _cfg({required String key}) => ModelConfig(
      key: key,
      displayName: key,
      protocol: 'openai',
      baseUrl: 'http://x',
      modelName: key,
      auth: const AuthSpec(type: 'bearer', keyRef: 'default'),
      params: const {'temperature': 0.6, 'maxTokens': 4096},
      capabilities: const ModelCapabilities(),
    );

DebateState _state({
  required List<String> seats,
  String judge = 'judge',
}) {
  final cfgs = <String, ModelConfig>{
    for (final s in seats) s: _cfg(key: s),
    judge: _cfg(key: judge),
  };
  return DebateState(
    question: '3+5 等于几？',
    members: [
      for (var i = 0; i < seats.length; i++)
        DebateMember(
          modelKey: seats[i],
          displayName: seats[i],
          label: String.fromCharCode(65 + i), // A/B/C/D
        ),
    ],
    judgeKey: judge,
    maxRounds: 1,
    modelConfigs: cfgs,
  );
}

void main() {
  group('编排层 · 用量真的上报了', () {
    test('辩手流结束后要发 UsageReported，token 数与上游一致', () async {
      final adapter = _ScriptedAdapter(
        _cfg(key: 'a'),
        'k',
        [
          [
            const TextDelta('结论：42'),
            // 上限 2000 in / 500 out
            const UsageChunk(inputTokens: 2000, outputTokens: 500),
            const DoneChunk(finishReason: 'stop'),
          ],
        ],
      );

      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async =>
            _ScriptedAdapter(c, 'k', adapter._script),
        maxRounds: 1,
      );

      final events = await orch.run(_state(seats: ['a'])).toList();
      final usages = events.whereType<UsageReported>().toList();

      // 一席 + 一次裁判 = 2 条用量。少一条就意味着漏统计。
      expect(usages.length, 2,
          reason: '每席一次 + 裁判一次，都该有 UsageReported');

      final seatUsage = usages.firstWhere((u) => u.modelKey == 'a');
      expect(seatUsage.inputTokens, 2000);
      expect(seatUsage.outputTokens, 500);
    });

    test('裁判的用量也要上报', () async {
      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async =>
            _ScriptedAdapter(c, 'k', const []),
        maxRounds: 1,
      );

      final events = await orch.run(_state(seats: ['a'])).toList();
      final judgeUsage =
          events.whereType<UsageReported>().where((u) => u.modelKey == 'judge');

      expect(judgeUsage, isNotEmpty, reason: '漏掉裁判会导致总 token 统计偏小');
      expect(judgeUsage.first.inputTokens, 1000);
      expect(judgeUsage.first.outputTokens, 200);
    });

    test('裁判报告要带上裁判模型 key', () async {
      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async =>
            _ScriptedAdapter(c, 'k', const []),
        maxRounds: 1,
      );

      final events = await orch.run(_state(seats: ['a'], judge: 'judge'))
          .toList();
      final verdict = events.whereType<JudgeFinished>().first.verdict;
      expect(verdict.judgeModelKey, 'judge');
    });
  });

  group('编排层 · 429 会真的退避重试', () {
    test('限速错误第一次失败、第二次成功时最终要拿到答案', () async {
      final script = <Object?>[
        // 第 1 次：429
        LlmException(kind: LlmErrorKind.rateLimited, message: '请求过于频繁'),
        // 第 2 次：正常
        [const TextDelta('结论：42'), const DoneChunk(finishReason: 'stop')],
      ];

      var calls = 0;
      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async {
          calls++;
          return _ScriptedAdapter(c, 'k', script);
        },
        maxRounds: 1,
      );

      final events = await orch.run(_state(seats: ['a'])).toList();

      // 要有重试提示，用户才知道刚才发生了什么。
      expect(events.whereType<SeatRetrying>(), isNotEmpty);
      // 最终这一席要成功。
      final finished = events
          .whereType<SeatFinished>()
          .where((e) => e.modelKey == 'a')
          .toList();
      expect(finished.last.answer.failed, isFalse);
      expect(finished.last.answer.content, contains('42'));
      expect(calls, greaterThan(1));
    });

    test('不可重试的错误（密钥无效）要立即失败，不能反复撞墙', () async {
      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async => _ScriptedAdapter(
          c,
          'k',
          [LlmException(kind: LlmErrorKind.authInvalid, message: '密钥无效')],
        ),
        maxRounds: 1,
      );

      final events = await orch.run(_state(seats: ['a'])).toList();

      // 认证错重试毫无意义，只会让用户多等几十秒。
      expect(events.whereType<SeatRetrying>(), isEmpty);
      final failed = events
          .whereType<SeatFinished>()
          .where((e) => e.modelKey == 'a')
          .toList();
      expect(failed.last.answer.failed, isTrue);
    });

    test('撞 429 后要让整把钥匙一起冷静，而不只是这一席', () async {
      final limiter = KeyRateLimiter(capacity: 100, refillPerSecond: 100);
      final orch = DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async => _ScriptedAdapter(
          c,
          'k',
          [
            LlmException(kind: LlmErrorKind.rateLimited, message: '429'),
            LlmException(kind: LlmErrorKind.rateLimited, message: '429'),
            LlmException(kind: LlmErrorKind.rateLimited, message: '429'),
          ],
        ),
        maxRounds: 1,
        limiter: limiter,
        maxAttempts: 1, // 只试一次，测的是「是否登记了退避」
      );

      await orch.run(_state(seats: ['a'])).toList();

      // 配额是共享的，只让这一席等没意义——其他席照样会撞上。
      expect(limiter.isCoolingDown('default'), isTrue,
          reason: '撞 429 后必须给整把钥匙登记退避');
    });

    test('重试时先清空半截内容，不能让同一段文字出现两遍', () async {
      final events = await DebateOrchestrator(
        adapterFactory: (c, {apiKeyOverride}) async => _ScriptedAdapter(
          c,
          'k',
          [
            // 第 1 次：吐出半句就断流（网络抖动）。
            // 这里必须真抛错——只吐 chunk 不抛错等于「正常结束」，
            // 引擎会把它当成一次成功的答案，根本不会重试。
            <Object>[
              const TextDelta('结论：4'),
              const TextDelta('3'),
              LlmException(kind: LlmErrorKind.network, message: '流中断'),
            ],
            // 第 2 次：完整
            <Object>[
              const TextDelta('结论：42'),
              const DoneChunk(finishReason: 'stop'),
            ],
          ],
        ),
        maxRounds: 1,
      ).run(_state(seats: ['a'])).toList();

      // 关键：重试前引擎会重发 SeatStarted，UI 靠它清空缓冲。
      final startedCount = events
          .whereType<SeatStarted>()
          .where((e) => e.modelKey == 'a')
          .length;
      expect(startedCount, greaterThanOrEqualTo(2),
          reason: '重试必须重发 SeatStarted，否则界面会把两段内容接在一起');

      // 最终答案必须只有一份「42」，不能被拼成「4342」。
      final finalAnswer = events
          .whereType<SeatFinished>()
          .where((e) => e.modelKey == 'a')
          .first
          .answer
          .content;
      expect(finalAnswer.trim(), '结论：42');
    });
  });

  group('仓储 · 用量累加', () {
    test('addUsage 要真的累加 token', () {
      final repo = DebateRepository();
      final id = repo.create(_state(seats: ['a']), presetKey: 'A-plus');

      repo.addUsage(id, tokensIn: 1000, tokensOut: 200);
      repo.addUsage(id, tokensIn: 500, tokensOut: 100);

      final r = repo.byId(id)!;
      expect(r.tokensIn, 1500);
      expect(r.tokensOut, 300);
    });

    test('addUsage 对不存在的 id 要静默忽略，不能崩', () {
      final repo = DebateRepository();
      // 辩论页可能在记录被删掉之后还收到在途的用量事件。
      repo.addUsage('不存在的id', tokensIn: 1, tokensOut: 1);
      expect(repo.count, 0);
    });

    test('exportText 应包含用量信息', () {
      final repo = DebateRepository();
      final id = repo.create(_state(seats: ['a']), presetKey: 'A-plus');
      repo.addUsage(id, tokensIn: 4000, tokensOut: 1200);
      final text = repo.exportText(id);
      expect(text, contains('in 4000'));
      expect(text, contains('out 1200'));
    });
  });
}
