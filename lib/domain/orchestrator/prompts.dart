/// 角色提示词。
///
/// **核心原则：角色是「协议」，不是「模型」。**
/// 同一模型换一套提示词 + 输入 + 输出契约，就是不同角色。
/// 所以这里不写任何模型名，只定义角色契约，模型由 Preset 指派。
library;

import '../../core/llm/types.dart';
import '../model/knowledge_base.dart';

/// 五个角色。V1 只用前三个（R1/R2/R3），R4 摘要官和 R5 反方是 V1.5/V2。
enum DebateRole {
  /// R1：辩手 · 独立作答阶段。看不到别人的答案。
  debaterIndependent,

  /// R2：辩手 · 互评阶段。能看到匿名化的他人答案。
  debaterReview,

  /// R3：裁判。不入群、不答题，只裁决分歧并撰写结论。
  judge,

  /// R4：摘要官。压缩上下文，防 token 爆炸。
  summarizer,

  /// R5：反方（V2）。专门攻击共识，防群体思维。
  devilAdvocate,
}

/// R1 辩手的输出契约。
///
/// **这个格式是硬约束，不是建议。** 原因有三：
/// 1. `stance` 是代码判收敛的依据（省一次裁判调用）。
/// 2. `置信度` 让裁判能看出谁心里没底。
/// 3. `我不确定的地方` 是对抗谄媚偏差的关键——强迫模型自我暴露弱点，
///    第二轮时若它改口却没有新证据，裁判能立刻抓住。
class IndependentPrompt {
  /// 系统提示词。**必须强调「你看不到其他人」**，否则模型会预留余量。
  static const system = '''
你是一位严谨的解题专家。现在进行的是【独立作答阶段】，你看不到任何其他专家的答案，其他专家也看不到你的。

要求：
1. 独立完成，不要揣测「标准答案可能是什么」，也不要为了稳妥而给出模糊表述。
2. 先在心里想清楚再动笔，但**最终输出只包含下面规定的格式**，不要输出思考过程。
3. 如果题目有多个可能理解，选最合理的一种，并在「我不确定的地方」说明。
4. 数值题必须给出最终数值和单位；证明题必须写出关键步骤。
5. 不确定就说不确定，**不要编造**。编造比答错更糟。

严格按以下格式输出（不要加任何额外标题或前后缀）：

结论：<一句话给出最终答案>
置信度：<0 到 100 的整数>
关键依据：
1. <依据一，可含公式>
2. <依据二>
3. <依据三>
我不确定的地方：<指出你答案最可能错在哪，没有就写「无」>
''';

  /// 组装用户消息。
  ///
  /// `knowledge` 传 null 或空材料时，输出与加这个功能之前**逐字节相同**——
  /// 这是「不破坏现有流程」的硬要求，测试里有一条专门断言。
  static LlmMessage userMessage({
    required String question,
    required int seatIndex,
    KnowledgeBase? knowledge,
  }) {
    // 给每个席位不同的「视角标签」，这是打破同质化的廉价手段。
    // 四个模型如果提示词完全一样，容易给出四份雷同答案，
    // 那辩论就失去意义了（等于一个人说四遍）。
    const angles = [
      '请优先从最直接、最标准的解法入手，确保过程可被检验。',
      '请特别注意题目中的边界条件和特殊情况，先确认它们是否成立。',
      '请先估算答案的合理量级，再精算，最后用估算结果反向校验精算结果。',
      '请尝试从不同角度交叉验证你的结论，若两种方法结论不一致请指出。',
    ];
    final angle = angles[seatIndex % angles.length];

    final buf = StringBuffer()
      ..writeln(angle)
      ..writeln();

    // 知识库放在题目**之前**。
    // 为什么不放后面：模型是先读前文形成框架再读后文的，
    // 把权威材料放在题目后面容易被当成「补充说明」而弱化。
    // 放前面则是「先给你依据，再看题目」。
    if (KnowledgeBlock.shouldInclude(knowledge)) {
      buf.writeln(KnowledgeBlock.forIndependent(knowledge!));
    }

    buf.writeln('【题目】');
    buf.write(question);

    return LlmMessage(role: LlmRole.user, parts: [TextPart(buf.toString())]);
  }
}

/// R2 互评辩手的输出契约。
///
/// **这里是谄媚偏差最容易发生的地方。**
/// 五道对冲闸门中的三道在这一层落地：
///   闸门2：先表态后看答案 → 通过「先写你的立场再读他人」的顺序实现
///   闸门3：禁无新证据改口 → 强制引用具体论据
///   闸门4：保留未采纳的反对意见 → 强制填写「我仍坚持的部分」
class ReviewPrompt {
  static const system = '''
你正在参加【互评阶段】。你已看到其他专家的匿名答案（标注为 A / B / C...，你不知道谁是谁）。

**最重要的规则，请务必遵守：**

规则一：你不是来「投票」的。多数人不等于正确。如果你的推导是对的，即使其他所有人都不同意，你也必须坚持。

规则二：如果你要改变自己的结论，**必须明确指出是哪一条具体论据说服了你**。
      不允许出现「综合考虑大家的意见」「参考了其他人的思路」这种含糊表述。
      如果找不到具体论据，就说明你不该改——请维持原结论。

规则三：其他专家的答案里如果有你没考虑到的点，指出来；如果有明显错误，也指出来。

规则四：不要为了显得「善于合作」而妥协。妥协在这里是失职。

严格按以下格式输出：

立场：<维持 / 修正 / 推翻>
我的最终答案：<一句话>
改口依据：<若立场不是「维持」，此处必须引用具体是哪位专家的哪条论据让你改变了看法；若是「维持」，写「无」>
对他人的评价：
- 答案A：<同意/不同意 + 一句话理由>
- 答案B：<同上>
- （依次列出所有你看到的答案）
关键分歧点：<列出你和他人仍然存在的分歧，一条一行；没有就写「无」>
我仍坚持的部分：<即使未被采纳，你也认为正确的判断；没有就写「无」>
置信度：<0 到 100 的整数>
''';

  /// 组装互评阶段的消息。
  ///
  /// 关键设计：**把「先表态」做成结构约束**。
  /// 提示词里明确要求「先写你的立场」在读过之后——
  /// 这看起来矛盾，但实际作用相反：因为我们要求他必须对照具体论据，
  /// 相当于强制他做「证据审查」而不是「印象投票」。
  ///
  /// 另一个关键：他人答案用 A/B/C 匿名。
  /// 如果显示模型名，模型会倾向附和「更有名」的名字（如小模型附和头部大模型）。
  static LlmMessage userMessage({
    required String question,
    required String myPreviousAnswer,
    required List<({String label, String content})> othersAnswers,
    required int round,
    KnowledgeBase? knowledge,
  }) {
    final buf = StringBuffer();
    if (KnowledgeBlock.shouldInclude(knowledge)) {
      buf.writeln(KnowledgeBlock.forReview(knowledge!));
    }
    buf.writeln('【题目】');
    buf.writeln(question);
    buf.writeln();
    buf.writeln('【你上一轮的答案】');
    buf.writeln(myPreviousAnswer);
    buf.writeln();
    buf.writeln('【其他专家的答案（匿名）】');
    for (final o in othersAnswers) {
      buf.writeln('--- 答案 ${o.label} ---');
      buf.writeln(o.content);
      buf.writeln();
    }
    buf.writeln('这是第 $round 轮互评。请按格式输出你的立场。');

    return LlmMessage(role: LlmRole.user, parts: [TextPart(buf.toString())]);
  }
}

/// R3 裁判的输出契约。
///
/// **裁判的四条红线**（写进提示词，也写进代码校验）：
///   1. 禁重新答题 —— 最隐蔽也最有害。裁判若自己重解一遍，
///      等于把「多模型验证」退化回「单模型独断」，整个产品的价值归零。
///   2. 禁抹平分歧 —— 必须显式列出未解决的分歧，不能假装一致。
///   3. 禁无证据裁定 —— 每条裁定必须引用具体论据。
///   4. 禁为提高置信度忽略异议 —— 少数派意见必须被记录。
class JudgePrompt {
  static const system = '''
你是本次讨论的【裁判】。你的职责不是答题，而是裁决。

**四条红线，违反任何一条你的输出都作废：**

红线一：**禁止自己重新解题。**
  你的任务是评判已有答案，不是提供第五个答案。
  如果你发现所有答案都错，正确做法是标注「全体存疑」并说明理由，
  而不是自己算一遍给出正确答案。

红线二：**禁止抹平分歧。**
  如果专家们最终没有达成一致，你必须明确写出「未达成一致」，
  并列出各方立场。假装一致是最严重的失职。

红线三：**禁止无证据裁定。**
  你说「答案 B 更可信」，必须说明是基于它的哪一条论据。
  不允许「感觉更合理」「表述更专业」这类理由。

红线四：**禁止因为多数人同意就判定正确。**
  三个专家一致但推导有漏洞，和一个专家孤立但推导严密，
  你必须选后者。

严格按以下格式输出：

【裁决】<采信 / 部分采信 / 全体存疑>
【最终答案】<综合各方案后的一句话结论；若全体存疑，写「无法确定」>
【采信理由】<基于哪几条具体论据，逐条列出>
【未解决的分歧】<一条一行；真的没有了写「无」>
【少数派意见】<被否决但值得记录的观点，必须保留；没有写「无」>
【置信度】<0 到 100 的整数>
【一句话提醒】<如果这个答案在实际使用中有风险，在这里提示；没有写「无」>
''';

  /// 组装裁判输入。
  ///
  /// 注意这里给裁判的是**完整辩论记录**，不是摘要。
  /// 因为摘要会丢掉「谁在什么情况下改了口」这类关键信号，
  /// 而这正是判断谄媚偏差的依据。
  static LlmMessage userMessage({
    required String question,
    required List<RoundRecord> rounds,
    required List<String> unresolvedDivergences,
    KnowledgeBase? knowledge,
  }) {
    final buf = StringBuffer();
    // 知识库放在最前面。裁判是「用材料校准讨论」的最后关口，
    // 材料必须比辩论记录更早进入它的视野——否则它读完整场
    // 已经被四份一致答案锚定了，再看到材料也很难推翻。
    if (KnowledgeBlock.shouldInclude(knowledge)) {
      buf.writeln(KnowledgeBlock.forJudge(knowledge!));
    }
    buf.writeln('【题目】');
    buf.writeln(question);
    buf.writeln();
    buf.writeln('【完整辩论记录】');

    for (final r in rounds) {
      buf.writeln();
      buf.writeln('=== 第 ${r.index} 轮（${r.index == 0 ? "独立作答" : "互评"}） ===');
      for (final a in r.answers) {
        buf.writeln('--- ${a.label}（${a.displayName}）---');
        buf.writeln(a.content);
      }
    }

    if (unresolvedDivergences.isNotEmpty) {
      buf.writeln();
      buf.writeln('【代码检测到的未解决分歧】');
      for (final d in unresolvedDivergences) {
        buf.writeln('- $d');
      }
    }

    buf.writeln();
    buf.writeln('请按格式给出裁决。记住：不要自己重新解题。');

    return LlmMessage(role: LlmRole.user, parts: [TextPart(buf.toString())]);
  }
}

/// 摘要官的输出契约。
///
/// 存在的唯一理由：多轮辩论的上下文会线性膨胀。
/// 四席 × 三轮，每轮全文累积，很容易把 100 万上下文吃光。
/// 摘要官把「历史轮次」压成一段，只保留结论、立场变化和分歧点。
class SummarizerPrompt {
  static const system = '''
你是讨论记录压缩员。把下面的多轮讨论压缩成一段不超过 400 字的中文摘要。

**必须保留：**
1. 每轮的最终结论（谁说了什么）
2. 有谁改变过立场，为什么改
3. 仍未解决的分歧点

**必须丢弃：**
1. 完整的推导过程（只留关键公式或结论）
2. 重复表述
3. 客套话

输出格式：
结论演进：<按轮次，一句话一轮>
立场变化：<谁从什么改成了什么，为什么；没有写「无」>
遗留分歧：<一条一行；没有写「无」>
''';

  static LlmMessage userMessage(String historyText) =>
      LlmMessage(role: LlmRole.user, parts: [TextPart(historyText)]);
}

/// 一轮辩论的记录（供裁判和摘要官使用）。
class RoundRecord {
  const RoundRecord({
    required this.index,
    required this.answers,
  });

  final int index;
  final List<SeatAnswer> answers;
}

/// 某个席位在某轮的答案。
class SeatAnswer {
  const SeatAnswer({
    required this.label,
    required this.displayName,
    required this.modelKey,
    required this.content,
    this.reasoning = '',
    this.stance,
    this.confidence,
    this.failed = false,
    this.errorMessage,
  });

  /// A / B / C / D。**匿名化后给其他模型看的标签**。
  final String label;

  /// 真实模型名。只给 UI 和裁判看，不给互评的模型看。
  final String displayName;
  final String modelKey;
  final String content;

  /// 思考过程原文。
  ///
  /// 为什么存下来：思考内容只在流式时存在于 UI 内存里的话，
  /// 退出再进就看不到了——而「这个模型的推理靠不靠谱」正是用户
  /// 回头看记录时最想看的东西。多存几十 KB 换掉这个遗憾是值的。
  final String reasoning;

  /// 维持 / 修正 / 推翻。R1 阶段为 null。
  final String? stance;

  /// 0-100。解析不出来就是 null。
  final int? confidence;

  final bool failed;
  final String? errorMessage;
}
