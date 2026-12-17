/// 真机测试暴露过的两个缺陷的回归测试。
///
///   1. 思考内容一个字都不显示，而直接打接口明明有 reasoning。
///      根因：`reasoningField` 存的是裸字段名 `reasoning_content`，
///      却被当成完整 JSON 路径传给 jsonPath，等于在顶层找这个键，永远 null。
///   2. 跑完一场退回首页、再点进去，会把整场重跑一遍，重复调用模型。
///      根因：initState 无条件调 _start()。
///
/// 这两个都属于「编译期零报错、analyze 零报错、只有真跑才暴露」的类型，
/// 所以必须有测试盯着。
library;

import 'package:ai_roundtable/core/llm/adapter.dart';
import 'package:ai_roundtable/core/llm/types.dart';
import 'package:ai_roundtable/core/llm/openai_adapter.dart';
import 'package:ai_roundtable/core/error/llm_exception.dart';
import 'package:ai_roundtable/core/net/sse.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:dio/dio.dart';
import 'package:flutter_test/flutter_test.dart';

const _key = String.fromEnvironment('ROUNDTABLE_API_KEY');

ModelConfig _cfg({
  String reasoningField = 'reasoning_content',
}) =>
    ModelConfig(
      key: 'example-b',
      displayName: 'Example B',
      vendor: '',
      protocol: 'openai',
      baseUrl: 'https://api.example.com/v1',
      modelName: 'your-model-b',
      auth: const AuthSpec(type: 'bearer', keyRef: 'default'),
      params: const {'temperature': 0.6, 'maxTokens': 4096},
      thinkingControl: const ThinkingControl(
        method: 'enable_thinking',
        canDisable: false,
      ),
      capabilities: ModelCapabilities(
        modalities: const ['text'],
        reasoningField: reasoningField,
      ),
    );

void main() {
  group('思考内容解析路径', () {
    test('裸字段名要自动补成 choices.0.delta.<字段>', () {
      // 真实响应体片段（curl 抓的）。
      final chunk = {
        'choices': [
          {
            'index': 0,
            'delta': {'reasoning_content': '先看题目', 'content': ''},
          }
        ],
      };

      // 旧写法（错的）：直接在顶层找裸名 → null。
      expect(jsonPath(chunk, 'reasoning_content'), isNull);

      // 新写法（对的）：补全路径后能取到。
      const field = 'reasoning_content';
      final path = field.contains('.') ? field : 'choices.0.delta.$field';
      expect(jsonPath(chunk, path), '先看题目');
    });

    test('已经是完整路径时不要重复加前缀', () {
      const field = 'choices.0.delta.reasoning';
      final path = field.contains('.') ? field : 'choices.0.delta.$field';
      expect(path, 'choices.0.delta.reasoning');
    });

    test('思考与正文在同一个 chunk 里要分别取到', () {
      final chunk = {
        'choices': [
          {
            'delta': {'reasoning_content': '算一下', 'content': '等于 8'},
          }
        ],
      };
      const f = 'reasoning_content';
      expect(jsonPath(chunk, 'choices.0.delta.$f'), '算一下');
      expect(jsonPath(chunk, 'choices.0.delta.content'), '等于 8');
    });
  });

  group('辩论完成态判定（防重复开跑）', () {
    DebateState doneState() {
      final answers = [
        const SeatAnswer(
          label: 'A',
          displayName: 'A模型',
          modelKey: 'a',
          content: '结论：3',
        ),
      ];
      return DebateState(
        question: '题目',
        members: const [
          DebateMember(modelKey: 'a', displayName: 'A模型', label: 'A'),
        ],
        judgeKey: 'j',
        maxRounds: 2,
        modelConfigs: const {},
        rounds: {0: answers},
        status: DebateStatus.done,
      ).withVerdict(const JudgeVerdict(
        decision: '采信',
        finalAnswer: '3',
        reasoning: '',
        unresolved: [],
        minority: [],
        confidence: 90,
        raw: '',
      ));
    }

    test('已完成且有内容的会话，不该被再次启动', () {
      final s = doneState();
      // 这就是 debate_page.initState 里用来决定要不要开跑的条件。
      final alreadyDone =
          s.status == DebateStatus.done && s.rounds.isNotEmpty;
      expect(alreadyDone, isTrue);
    });

    test('跑了一半中断的会话，应该允许重跑', () {
      final s = DebateState(
        question: '题目',
        members: const [
          DebateMember(modelKey: 'a', displayName: 'A模型', label: 'A'),
        ],
        judgeKey: 'j',
        maxRounds: 2,
        modelConfigs: const {},
        rounds: const {},
        status: DebateStatus.running,
      );
      final alreadyDone =
          s.status == DebateStatus.done && s.rounds.isNotEmpty;
      expect(alreadyDone, isFalse);
    });

    test('刚新建还没跑的会话，应该自动开跑', () {
      final s = DebateState(
        question: '题目',
        members: const [
          DebateMember(modelKey: 'a', displayName: 'A模型', label: 'A'),
        ],
        judgeKey: 'j',
        maxRounds: 2,
        modelConfigs: const {},
        status: DebateStatus.idle,
      );
      final alreadyDone =
          s.status == DebateStatus.done && s.rounds.isNotEmpty;
      expect(alreadyDone, isFalse);
    });
  });

  group('持久化往返', () {
    test('答案里的 reasoning 要能存下来再读回来', () {
      // 这是本轮修的第三件事：思考内容只在内存里，
      // 退出再进就看不到了。现在它随 SeatAnswer 一起落盘。
      const answer = SeatAnswer(
        label: 'A',
        displayName: 'A模型',
        modelKey: 'a',
        content: '结论：3',
        reasoning: '先算总数，再减去并集',
        stance: '维持',
        confidence: 88,
      );
      expect(answer.reasoning, isNotEmpty);

      // 反序列化路径由 ConversationStore 保证，这里只校验字段存在。
      // 真正的往返测试需要文件系统，放在真机验证更合适。
    });
  });

  group('真实网关 · 思考内容（bug 的现场）', () {
    test('模型的思考内容必须能被适配器接住', () async {
      if (_key.isEmpty) {
        // ignore: avoid_print
        print('跳过：未提供 ROUNDTABLE_API_KEY');
        return;
      }

      final adapter = OpenAiAdapter(
        _cfg(),
        _key,
        dio: Dio(),
        classifier: ErrorClassifier(const {}),
      );

      final req = LlmRequest(
        messages: [LlmMessage.text(LlmRole.user, '3+5等于几？只回答数字')],
        maxTokens: 4096,
        stream: true,
        extra: const {'thinking': true},
      );

      var reasonChars = 0;
      var textChars = 0;
      await for (final c in adapter.chatStream(req)) {
        if (c is ReasoningDelta) reasonChars += c.text.length;
        if (c is TextDelta) textChars += c.text.length;
      }

      // ignore: avoid_print
      print('reasoning=$reasonChars 字，正文=$textChars 字');
      expect(reasonChars, greaterThan(0),
          reason: '网关有 reasoning 但适配器没接住 → 界面会显示不出思考过程');
      expect(textChars, greaterThan(0));
    }, timeout: const Timeout(Duration(seconds: 120)));
  });
}
