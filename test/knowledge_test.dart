/// 知识库优先机制测试。
///
/// **这个文件里最重要的一条不是「知识库进去了」，而是「没知识库时什么都没变」。**
///
/// 理由：新增一个可选能力，最大的风险不是它自己不好用，而是它悄悄改坏了
/// 原来的路径。所以这里用「逐字节相同」这种最笨的断言守着——
/// 将来谁在提示词里多加一个换行、一个空格，测试立刻红。
/// 如果用 `contains` 之类的宽松断言，「没变化」这件事根本测不出来。
///
/// 另外两条需求里的语义也在这里落地：
///   - 冲突时以知识库为准（三段提示词各自都写了，且互相不矛盾）
///   - 知识库不是唯一来源（缺口要用正常能力补，并标明补的部分）
///   - 空知识库不生效（null / 空白 / 单标点 三种都算空）
library;

import 'dart:io';

import 'package:ai_roundtable/core/llm/types.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/model/knowledge_base.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:ai_roundtable/domain/repo/conversation_store.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path_provider_platform_interface/path_provider_platform_interface.dart';
import 'package:plugin_platform_interface/plugin_platform_interface.dart';

class _FakePathProvider extends PathProviderPlatform
    with MockPlatformInterfaceMixin {
  _FakePathProvider(this.dir);
  final String dir;

  @override
  Future<String?> getApplicationSupportPath() async => dir;
}

const _kb = KnowledgeBase(
  title: '人教版必修一 第三章',
  content: '函数 f(x)=x² 在区间 (0, +∞) 上单调递增。\n'
      '注意：教材在 3.2 节明确要求「单调性必须在定义域区间上讨论」。',
);

void main() {
  group('KnowledgeBase 的「空」判定', () {
    test('null 不算可用', () {
      expect(KnowledgeBlock.shouldInclude(null), isFalse);
    });

    test('空串不算可用', () {
      expect(const KnowledgeBase(title: '', content: '').isUsable, isFalse);
    });

    test('只有空白不算可用', () {
      const kb = KnowledgeBase(title: '', content: '   \n\n\t  ');
      expect(kb.isUsable, isFalse);
      expect(KnowledgeBlock.shouldInclude(kb), isFalse);
    });

    test('只有一个标点不算可用', () {
      // 真实场景：用户手滑打了个「，」就切走了。
      // 这种东西塞进提示词只会让模型困惑「材料是什么」。
      const kb = KnowledgeBase(title: '', content: '，');
      expect(kb.isUsable, isFalse);
    });

    test('两个字符起算可用（中文单字词如「是 非」）', () {
      expect(const KnowledgeBase(title: '', content: '增函数').isUsable, isTrue);
    });

    test('字数用 runes 统计，emoji 算 1 个而不是 2 个', () {
      // 用 length 的话「📘📘」会显示成 4 字，用户数着是 2 个。
      const kb = KnowledgeBase(title: '', content: '📘📘');
      expect(kb.charCount, 2);
      expect(kb.charCount, isNot(kb.content.length));
    });
  });

  group('空知识库时提示词逐字节不变（不破坏现有流程）', () {
    // 这组是「不破坏现有流程」的守门员。
    //
    // 为什么必须是逐字节而不是 contains：contains 只能证明「新内容没进来」，
    // 证明不了「老内容没被挪动」。比如把知识库判断插在题目后面时
    // 顺手多加了一个 `writeln()`，contains 全绿，实际全文多了一个换行。
    const question = '一个班级有 40 人，其中 25 人学法语，20 人学德语，8 人两种都学。问两种都不学的人有多少？';

    String independent({KnowledgeBase? kb}) => IndependentPrompt.userMessage(
          question: question,
          seatIndex: 0,
          knowledge: kb,
        ).parts.whereType<TextPart>().single.text;

    test('独立作答：不传参数 == 传 null == 传空串', () {
      final none = independent();
      final nullKb = independent(kb: null);
      final emptyKb = independent(kb: const KnowledgeBase(title: '', content: ''));

      expect(nullKb, none);
      expect(emptyKb, none, reason: '空材料必须与「没有知识库」完全等价');
      expect(none, isNot(contains('知识库')));
    });

    test('互评：空材料时全文与旧版一致', () {
      final base = ReviewPrompt.userMessage(
        question: question,
        myPreviousAnswer: '结论：3 人',
        othersAnswers: const [
          (label: 'A', content: '结论：3'),
          (label: 'B', content: '结论：4'),
        ],
        round: 1,
      );
      final withEmpty = ReviewPrompt.userMessage(
        question: question,
        myPreviousAnswer: '结论：3 人',
        othersAnswers: const [
          (label: 'A', content: '结论：3'),
          (label: 'B', content: '结论：4'),
        ],
        round: 1,
        knowledge: const KnowledgeBase(title: '', content: ' \n '),
      );

      final a = base.parts.whereType<TextPart>().single.text;
      final b = withEmpty.parts.whereType<TextPart>().single.text;
      expect(b, a);
      expect(a, isNot(contains('知识库')));
    });

    test('裁判：空材料时全文与旧版一致', () {
      const rounds = [
        RoundRecord(
          index: 0,
          answers: [
            SeatAnswer(
                label: 'A', displayName: 'X', modelKey: 'x', content: '结论：3'),
          ],
        ),
      ];

      final base = JudgePrompt.userMessage(
        question: question,
        rounds: rounds,
        unresolvedDivergences: const ['B 说 4'],
      );
      final withEmpty = JudgePrompt.userMessage(
        question: question,
        rounds: rounds,
        unresolvedDivergences: const ['B 说 4'],
        knowledge: const KnowledgeBase(title: '', content: ''),
      );

      expect(withEmpty.parts.whereType<TextPart>().single.text,
          base.parts.whereType<TextPart>().single.text);
    });
  });

  group('有知识库时：内容进去了、位置对、语义完整', () {
    test('独立作答：材料必须出现在【题目】之前', () {
      final text = IndependentPrompt.userMessage(
        question: '判断单调性',
        seatIndex: 2,
        knowledge: _kb,
      ).parts.whereType<TextPart>().single.text;

      final kbAt = text.indexOf('【知识库');
      final qAt = text.indexOf('【题目】');

      expect(kbAt, greaterThanOrEqualTo(0), reason: '知识库块必须存在');
      expect(qAt, greaterThan(kbAt),
          reason: '材料要先于题目进入视野。放后面会被当成补充说明而弱化');
      expect(text, contains('人教版必修一 第三章'));
      expect(text, contains('单调性必须在定义域区间上讨论'), reason: '材料原文要完整进入');
    });

    test('三个角色都拿到同一份材料原文', () {
      final ind = IndependentPrompt.userMessage(
        question: 'q',
        seatIndex: 0,
        knowledge: _kb,
      ).parts.whereType<TextPart>().single.text;

      final rev = ReviewPrompt.userMessage(
        question: 'q',
        myPreviousAnswer: 'a',
        othersAnswers: const [(label: 'A', content: 'b')],
        round: 1,
        knowledge: _kb,
      ).parts.whereType<TextPart>().single.text;

      final jud = JudgePrompt.userMessage(
        question: 'q',
        rounds: const [],
        unresolvedDivergences: const [],
        knowledge: _kb,
      ).parts.whereType<TextPart>().single.text;

      for (final t in [ind, rev, jud]) {
        expect(t, contains('单调性必须在定义域区间上讨论'));
      }
    });

    test('三段提示词各自都写了「以知识库为准」和「缺口用正常能力补」', () {
      // 需求原文两条：「冲突时以知识库为准」「缺内容时按正常能力回答」。
      // 两个语义在三个阶段都不能缺席——任一阶段漏了，
      // 那一阶段就会退化成「材料仅供参考」。
      final ind = KnowledgeBlock.forIndependent(_kb);
      final rev = KnowledgeBlock.forReview(_kb);
      final jud = KnowledgeBlock.forJudge(_kb);

      for (final block in [ind, rev, jud]) {
        expect(block, contains('以知识库为准'));
      }
      // 补全语义：独立作答和互评都要说明「缺的怎么办」。
      expect(ind, contains('用你正常的能力补全'));
      expect(rev, contains('仍按正常标准评价'));
      expect(jud, contains('仍按正常标准裁决'));
    });

    test('裁判段特别强调：多数一致也不能压过知识库', () {
      // 这是知识库机制存在的最强理由——四个模型可能一起记错，
      // 此时「一致」恰恰是最危险的信号。代码判收敛会误判为达成共识，
      // 裁判是唯一还能拦住它的关口。
      final jud = KnowledgeBlock.forJudge(_kb);
      expect(jud, contains('多数意见'));
      expect(jud, contains('即使四个辩手都给出同一个答案'));
      expect(jud, contains('全体存疑'));
    });

    test('材料名留空时用「参考资料」兜底，不出现空标题', () {
      const noTitle = KnowledgeBase(title: '   ', content: '某条规范：不得夜间施工。');
      final block = KnowledgeBlock.forIndependent(noTitle);
      expect(block, contains('参考资料'));
      expect(block, isNot(contains('【知识库（本次任务指定，优先级高于你的记忆）】\n\n')),
          reason: '标题行不能是空行');
    });

    test('材料原文前后有空白时先 trim，不留一堆空行', () {
      const messy = KnowledgeBase(title: 't', content: '\n\n  正文内容  \n\n');
      final block = KnowledgeBlock.forIndependent(messy);
      expect(block, contains('\n正文内容\n'));
    });

    test('席位视角标签不受知识库影响', () {
      // 四个席位靠 angles 打破同质化。加知识库时若把这段挤掉，
      // 四份答案会变得更像，辩论就失去意义。
      for (var i = 0; i < 4; i++) {
        final withKb = IndependentPrompt.userMessage(
          question: 'q',
          seatIndex: i,
          knowledge: _kb,
        ).parts.whereType<TextPart>().single.text;
        final without = IndependentPrompt.userMessage(
          question: 'q',
          seatIndex: i,
        ).parts.whereType<TextPart>().single.text;

        // 首行就是视角标签，两者必须一致。
        expect(withKb.split('\n').first, without.split('\n').first);
      }
    });
  });

  group('DebateState.copyWith 的知识库语义', () {
    DebateState base() => const DebateState(
          question: 'q',
          members: [],
          judgeKey: 'j',
          maxRounds: 2,
          modelConfigs: {},
        );

    test('不传参数时保持原值', () {
      final s = base().copyWith(knowledge: _kb);
      expect(s.knowledge, _kb);

      final s2 = s.copyWith(currentRound: 1);
      expect(s2.knowledge, _kb, reason: '哨兵模式：没传就不改');
    });

    test('显式传 null 能真正清空', () {
      // 这是哨兵存在的唯一理由。用普通 nullable 参数时
      // `knowledge: null` 会被 `??` 当成「不改」，
      // 于是用户清掉材料后状态里还留着上次那份，会拿旧材料答新题。
      final s = base().copyWith(knowledge: _kb);
      final cleared = s.copyWith(knowledge: null);
      expect(cleared.knowledge, isNull);
    });

    test('传新值能覆盖', () {
      const other = KnowledgeBase(title: 'B', content: '另一份材料');
      final s = base().copyWith(knowledge: _kb).copyWith(knowledge: other);
      expect(s.knowledge, other);
      expect(s.knowledge!.content, '另一份材料');
    });
  });

  group('持久化往返', () {
    late Directory tmp;

    setUp(() async {
      tmp = await Directory.systemTemp.createTemp('kb_test_');
      PathProviderPlatform.instance = _FakePathProvider(tmp.path);
    });

    tearDown(() async {
      if (await tmp.exists()) await tmp.delete(recursive: true);
    });

    DebateState withKnowledge(KnowledgeBase? kb) => DebateState(
          question: '判断 f(x)=x² 在 (0,+∞) 的单调性',
          members: const [],
          judgeKey: 'j',
          maxRounds: 2,
          modelConfigs: const {},
          knowledge: kb,
        );

    test('带材料写入后读回，标题和正文都在', () async {
      final store = ConversationStore();
      await store.save([
        StoredConversation(
          id: 'c1',
          createdAt: DateTime(2026, 11, 23),
          state: withKnowledge(_kb),
        ),
      ]);

      final loaded = await ConversationStore().load();
      final kb = loaded.single.state.knowledge;

      expect(kb, isNotNull);
      expect(kb!.title, '人教版必修一 第三章');
      expect(kb.content, contains('单调性必须在定义域区间上讨论'));
      // 换行不能被吃掉：材料里的分段是内容的一部分。
      expect(kb.content, contains('\n'));
    });

    test('没有材料的记录读回是 null，不写迁移也能用', () async {
      // 老记录里根本没有 knowledge 这个键。
      final store = ConversationStore();
      await store.save([
        StoredConversation(
          id: 'c1',
          createdAt: DateTime(2026, 11, 23),
          state: withKnowledge(null),
        ),
      ]);

      final loaded = await ConversationStore().load();
      expect(loaded.single.state.knowledge, isNull);
    });

    test('空材料不落盘（保持文件干净）', () async {
      final store = ConversationStore();
      await store.save([
        StoredConversation(
          id: 'c1',
          createdAt: DateTime(2026, 11, 23),
          state: withKnowledge(const KnowledgeBase(title: '', content: '   ')),
        ),
      ]);

      final f = File('${tmp.path}/conversations.json');
      final raw = await f.readAsString();
      expect(raw, contains('"knowledge":null'),
          reason: '空材料应归一为 null，不要存一个空壳对象');

      final loaded = await ConversationStore().load();
      expect(loaded.single.state.knowledge, isNull);
    });

    test('材料里有引号、反斜杠、换行也能原样回来', () async {
      // JSON 转义是最容易出问题的地方。用户粘的教材原文里
      // 常有引号和「\\frac」这类 LaTeX 反斜杠。
      const tricky = KnowledgeBase(
        title: '带"引号"的名称',
        content: r'公式 $\frac{1}{2}$ 与 "强调" 以及反斜杠 \n 字面量',
      );
      final store = ConversationStore();
      await store.save([
        StoredConversation(
          id: 'c1',
          createdAt: DateTime(2026, 11, 23),
          state: withKnowledge(tricky),
        ),
      ]);

      final kb = (await ConversationStore().load()).single.state.knowledge!;
      expect(kb.title, tricky.title);
      expect(kb.content, tricky.content);
    });
  });
}
