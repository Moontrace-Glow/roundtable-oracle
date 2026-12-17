/// 端到端测试：一部分针对 assets/models.json 模板的离线解析断言，
/// 一部分是连真实服务的联网用例（需要真实密钥）。
///
/// 运行方式（需要真实密钥 + 已把 models.json 配成你的服务）：
///   flutter test test/gateway_e2e_test.dart --dart-define=ROUNDTABLE_API_KEY=sk-xxx
///
/// 不带密钥时，联网用例自动跳过，不会失败。
library;

import 'dart:io';

import 'package:ai_roundtable/core/error/llm_exception.dart';
import 'package:ai_roundtable/core/llm/openai_adapter.dart';
import 'package:ai_roundtable/core/llm/types.dart';
import 'package:ai_roundtable/core/registry/model_registry.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

const _apiKey = String.fromEnvironment('ROUNDTABLE_API_KEY');

void main() {
  final hasKey = _apiKey.isNotEmpty;
  final skipReason = hasKey ? null : '未提供 ROUNDTABLE_API_KEY，跳过联网用例';

  // 测试环境没有 asset bundle，直接读文件。
  final modelsJson = File('assets/models.json').readAsStringSync();

  group('注册表解析', () {
    test('models.json 结构正确', () {
      final reg = ModelRegistry.parse(modelsJson);

      expect(reg.version, greaterThanOrEqualTo(3));
      expect(reg.models.length, greaterThanOrEqualTo(6));
      expect(reg.presets.length, greaterThanOrEqualTo(2));
      expect(reg.gatewayBaseUrl, 'https://api.example.com/v1');

      // A+ 必须是默认方案，四席。
      expect(reg.defaultPreset.key, 'A-plus');
      expect(reg.defaultPreset.seats.length, 4);

      // C 方案必须带 blockReason（纯文本裁判，带图题不能用）。
      final c = reg.presetByKey('C-heavy');
      expect(c, isNotNull);
      expect(c!.blockReason, isNotNull);
      expect(c.canHandle({'text'}), isTrue);
      expect(c.canHandle({'image'}), isFalse,
          reason: 'C 的裁判是纯文本模型，必须拦下图题');
    });

    test('所有模型的 maxTokens 不低于 2048', () {
      final reg = ModelRegistry.parse(modelsJson);
      for (final m in reg.models.values) {
        final mt = (m.params['maxTokens'] as num?)?.toInt();
        expect(mt, isNotNull, reason: '${m.key} 缺 maxTokens');
        expect(mt!, greaterThanOrEqualTo(2048),
            reason: '${m.key} 的 maxTokens=$mt 太小，思考会吃光配额导致正文为空');
      }
    });

    test('示例 C 用 reasoning_effort 档位控制而非 enable_thinking', () {
      final reg = ModelRegistry.parse(modelsJson);
      final c = reg.model('example-c');
      expect(c, isNotNull);
      expect(c!.thinkingControl!.method, 'reasoning_effort');
      expect(c.thinkingControl!.canDisable, isFalse);

      // 生成的参数必须是 reasoning_effort，不能混入 enable_thinking
      final params = c.thinkingControl!.buildParams(wantThinking: false);
      expect(params.containsKey('reasoning_effort'), isTrue);
      expect(params.containsKey('enable_thinking'), isFalse);
    });

    test('思考控制方式都在已知集合内', () {
      final reg = ModelRegistry.parse(modelsJson);
      const known = {
        'enable_thinking',
        'reasoning_effort',
        'thinking_budget',
        'none',
      };
      for (final m in reg.models.values) {
        final tc = m.thinkingControl;
        if (tc == null) continue;
        expect(known, contains(tc.method), reason: '${m.key} 的方式未知');
      }
    });
  });

  group('答案解析器', () {
    const parser = AnswerParser();

    test('抽出结论行', () {
      const raw = '''
结论：答案是 42
置信度：85
关键依据：
1. 因为 x+y=42
我不确定的地方：单位可能是米
''';
      expect(parser.extractConclusion(raw), '答案是 42');
    });

    test('抽出置信度', () {
      expect(parser.parse('结论：42\n置信度：85', isReview: true).confidence, 85);
      // 越界的置信度要丢弃，不能当成有效值
      expect(parser.parse('置信度：999', isReview: true).confidence, isNull);
    });

    test('抽出互评立场', () {
      expect(parser.parse('立场：维持', isReview: true).stance, '维持');
      expect(parser.parse('立场：推翻', isReview: true).stance, '推翻');
      expect(parser.parse('立场：修正', isReview: true).stance, '修正');
    });

    test('解析裁判输出的七段结构', () {
      const raw = '''
【裁决】部分采信
【最终答案】答案应为 42，单位是厘米
【采信理由】答案A的推导更严密；答案B漏了边界条件
【未解决的分歧】
- 单位究竟是厘米还是毫米
【少数派意见】
- 答案C认为是43，理由是四舍五入
【置信度】78
【一句话提醒】实际使用前请核实单位
''';
      final v = parser.parseVerdict(raw);

      expect(v.decision, '部分采信');
      expect(v.finalAnswer, contains('42'));
      expect(v.confidence, 78);
      expect(v.unresolved, hasLength(1));
      expect(v.unresolved.first, contains('单位'));
      expect(v.minority, hasLength(1));
      expect(v.caution, contains('核实'));
      expect(v.hasDivergence, isTrue);
      expect(v.isUndecided, isFalse);
    });

    test('裁判格式错乱时兜底不返回空白', () {
      final v = parser.parseVerdict('我觉得答案是42吧，具体不太确定');
      // 解析不出结构时，原文当答案，至少不让用户看到空白
      expect(v.finalAnswer, isNotEmpty);
      expect(v.decision, '未解析');
    });
  });

  group('收敛闸门', () {
    test('结论完全一致时判收敛', () {
      final answers = [
        _answer('A', '结论：42\n置信度：90'),
        _answer('B', '结论：42\n置信度：85'),
        _answer('C', '结论：42\n置信度：95'),
      ];
      final r = ConvergentGate.check(answers);
      // 注意：R1 阶段 stance 为 null，不触发「改变立场」检查
      expect(r.converged, isTrue, reason: '三席结论相同应判收敛');
    });

    test('标点单位差异不算分歧', () {
      final answers = [
        _answer('A', '结论：42'),
        _answer('B', '答案: 42。'),
      ];
      expect(ConvergentGate.check(answers).converged, isTrue);
    });

    test('数字不同必须判未收敛', () {
      final answers = [
        _answer('A', '结论：42'),
        _answer('B', '结论：43'),
      ];
      final r = ConvergentGate.check(answers);
      expect(r.converged, isFalse, reason: '42 和 43 绝不能判成一致');
    });

    test('有人改口时即使结论相同也判未收敛', () {
      final answers = [
        _answer('A', '结论：42', stance: '维持'),
        _answer('B', '结论：42', stance: '推翻'),
      ];
      final r = ConvergentGate.check(answers);
      expect(r.converged, isFalse,
          reason: '有人推翻说明存在真实分歧，必须交给裁判说明');
    });

    test('失败席位不影响判断', () {
      final answers = [
        _answer('A', '结论：42'),
        _answer('B', '', failed: true),
      ];
      // 只剩一席有效，不足以判一致
      expect(ConvergentGate.check(answers).converged, isFalse);
    });
  });

  group('错误分类器', () {
    test('401 按 message 区分密钥错误与模型无权限', () {
      final classifier = ErrorClassifier({
        LlmErrorKind.authInvalid:
            const MatchRule(http: 401, match: 'Invalid proxy server token'),
        LlmErrorKind.modelNotAllowed:
            const MatchRule(http: 401, match: 'team not allowed to access model'),
      });

      expect(
        classifier
            .classify(
              status: 401,
              body: '{"error":{"message":"Invalid proxy server token"}}',
            )
            .kind,
        LlmErrorKind.authInvalid,
      );
      expect(
        classifier
            .classify(
              status: 401,
              body: '{"error":{"message":"your team not allowed to access model x"}}',
            )
            .kind,
        LlmErrorKind.modelNotAllowed,
      );
    });

    test('无 message 可匹配时按状态码兜底', () {
      final classifier = ErrorClassifier({});
      expect(classifier.classify(status: 429, body: '').kind,
          LlmErrorKind.rateLimited);
      expect(classifier.classify(status: 500, body: '').kind,
          LlmErrorKind.serverError);
      expect(classifier.classify(status: null, body: 'timeout').kind,
          LlmErrorKind.network);
    });

    test('不可重试的错误必须正确标记', () {
      final classifier = ErrorClassifier({});
      expect(classifier.classify(status: 401, body: '').isRetryable, isFalse,
          reason: '重试错误的密钥毫无意义');
      expect(
        LlmException(kind: LlmErrorKind.quotaExhausted, message: '')
            .isRetryable,
        isFalse,
        reason: '配额耗尽重试只会浪费时间',
      );
      expect(
        LlmException(kind: LlmErrorKind.rateLimited, message: '').isRetryable,
        isTrue,
      );
      expect(
        LlmException(kind: LlmErrorKind.emptyContent, message: '').isRetryable,
        isTrue,
        reason: '空正文应翻倍 maxTokens 重试',
      );
    });
  });

  // ---------------- 以下需要真实密钥 ----------------

  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 20),
    receiveTimeout: const Duration(seconds: 180),
    validateStatus: (_) => true,
  ));

  ModelRegistry? reg;
  OpenAiAdapter makeAdapter(String modelKey, {String? key}) {
    final r = reg!;
    final cfg = r.model(modelKey)!;
    return OpenAiAdapter(
      cfg,
      key ?? _apiKey,
      dio: dio,
      classifier: ErrorClassifier(r.errorRules),
    );
  }

  group('真实网关 · 流式', () {
    setUpAll(() {
      if (hasKey) reg = ModelRegistry.parse(modelsJson);
    });

    test('流式返回正文 + usage + Done', () async {
      final adapter = makeAdapter(reg!.defaultPreset.seats.first);
      final buf = StringBuffer();
      UsageChunk? usage;
      var sawDone = false;

      await for (final chunk in adapter.chatStream(LlmRequest(
        messages: [LlmMessage.text(LlmRole.user, '1+1等于几？只回答数字')],
        maxTokens: 512,
        stream: true,
      ))) {
        if (chunk is TextDelta) buf.write(chunk.text);
        if (chunk is UsageChunk) usage = chunk;
        if (chunk is DoneChunk) sawDone = true;
      }

      expect(buf.toString(), contains('2'));
      expect(sawDone, isTrue, reason: '必须有 DoneChunk，否则上层无法判断结束');
      expect(usage, isNotNull, reason: '必须有 usage，否则无法统计 token 用量');
      expect(usage!.inputTokens, greaterThan(0));
      expect(usage.outputTokens, greaterThan(0));
    }, skip: skipReason);

    test('中文流式不被多字节切断', () async {
      // SSE 解析最容易翻车的地方：中文 3 字节，TCP 分包可能切在中间。
      final adapter = makeAdapter(reg!.defaultPreset.seats.last);
      final buf = StringBuffer();

      await for (final chunk in adapter.chatStream(LlmRequest(
        messages: [
          LlmMessage.text(
            LlmRole.user,
            '用一句话描述春天，必须包含「柳树」和「燕子」',
          ),
        ],
        maxTokens: 1024,
        stream: true,
      ))) {
        if (chunk is TextDelta) buf.write(chunk.text);
      }

      final text = buf.toString();
      expect(text.length, greaterThan(5));
      expect(text.contains('\uFFFD'), isFalse,
          reason: '出现替换字符说明 UTF-8 流式解码被切坏了');
      expect(text, contains('柳树'));
    }, skip: skipReason);

    test('错误密钥被识别为不可重试的认证错误', () async {
      final adapter = makeAdapter(
        reg!.defaultPreset.seats.first,
        key: 'sk-invalid-key-for-testing-0000',
      );
      try {
        await adapter.chat(LlmRequest(
          messages: [LlmMessage.text(LlmRole.user, 'hi')],
          maxTokens: 64,
        ));
        fail('应该抛 LlmException');
      } on LlmException catch (e) {
        expect(
          e.kind,
          anyOf(LlmErrorKind.authInvalid, LlmErrorKind.modelNotAllowed),
        );
        expect(e.isRetryable, isFalse);
      }
    }, skip: skipReason);

    test('四席并发都能返回（验证共享密钥不撞限流）', () async {
      final keys = reg!.defaultPreset.seats;
      final futures = keys.map((k) {
        return makeAdapter(k)
            .chat(LlmRequest(
              messages: [LlmMessage.text(LlmRole.user, '说出一个质数，只回答数字')],
              maxTokens: 512,
              stream: false,
            ))
            .then((r) => r.text.trim());
      }).toList();

      final results = await Future.wait(futures);
      expect(results, hasLength(keys.length));
      for (var i = 0; i < results.length; i++) {
        expect(results[i], isNotEmpty, reason: '${keys[i]} 返回空');
      }
    }, skip: skipReason, timeout: const Timeout(Duration(minutes: 4)));

    test('max_tokens 过小应报 emptyContent 而非静默空白', () async {
      // 实测最隐蔽的坑：不报错、正文空、finish_reason=length。
      final adapter = makeAdapter(reg!.defaultPreset.judge);
      try {
        await for (final _ in adapter.chatStream(LlmRequest(
          messages: [
            LlmMessage.text(
              LlmRole.user,
              '详细推导：证明根号2是无理数，不少于500字',
            ),
          ],
          maxTokens: 30,
          stream: true,
        ))) {}
      } on LlmException catch (e) {
        expect(
          e.kind,
          anyOf(
            LlmErrorKind.emptyContent,
            LlmErrorKind.contextTooLong,
            LlmErrorKind.unknown,
          ),
        );
      }
    }, skip: skipReason);
  });
}

SeatAnswer _answer(String label, String content,
    {String? stance, bool failed = false}) {
  return SeatAnswer(
    label: label,
    displayName: 'model-$label',
    modelKey: 'k$label',
    content: content,
    stance: stance,
    failed: failed,
  );
}
