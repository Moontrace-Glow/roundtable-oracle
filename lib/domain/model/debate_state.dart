/// 辩论状态。整场辩论的全部数据都在这里，UI 只读它。
///
/// 设计成不可变（每次变化返回新实例），这样 Riverpod 能正确检测变更，
/// 也让「中途切换配置」「重跑裁判」这类操作变得简单——换一个字段即可。
library;

import '../../core/llm/adapter.dart';
import '../orchestrator/prompts.dart';
import 'knowledge_base.dart';

/// copyWith 的「没传这个参数」哨兵。
///
/// 为什么需要它：`copyWith(knowledge: null)` 语义上应该是「清空」，
/// 但普通可选参数无法区分「没传」和「传了 null」。用一个唯一对象做哨兵
/// 是最轻的办法，不用引入 freezed 之类的代码生成。
const _unset = Object();

/// 一个参辩席位。
class DebateMember {
  const DebateMember({
    required this.modelKey,
    required this.displayName,
    required this.label,
  });

  final String modelKey;
  final String displayName;

  /// A / B / C / D。**这是给其他模型看的标签**，不是模型名。
  /// 匿名化的意义：防止模型因为「对方比我强」而放弃自己的判断。
  final String label;
}

/// 裁决结果。
class JudgeVerdict {
  const JudgeVerdict({
    required this.decision,
    required this.finalAnswer,
    required this.reasoning,
    required this.unresolved,
    required this.minority,
    required this.confidence,
    this.caution,
    required this.raw,
    this.judgeModelKey = '',
  });

  /// 采信 / 部分采信 / 全体存疑
  final String decision;

  /// 最终答案。
  final String finalAnswer;

  /// 采信理由。
  final String reasoning;

  /// 未解决的分歧。空列表表示真正收敛了。
  final List<String> unresolved;

  /// 少数派意见。**必须保留**，这是对冲群体思维的最后一道闸门。
  final List<String> minority;

  /// 0-100。
  final int confidence;

  /// 使用风险提示。
  final String? caution;

  /// 原始输出，出错时可回看。
  final String raw;

  /// 哪個模型当的裁判（用于「只换裁判重出报告」时对比）。
  final String judgeModelKey;

  bool get isUndecided => decision.contains('存疑');
  bool get hasDivergence => unresolved.isNotEmpty;

  /// 补上裁判模型 key。
  ///
  /// 为什么需要这一步：`parseVerdict` 只看得懂模型返回的文本，
  /// 不知道这次是谁当的裁判——那个信息在编排层，不在文本里。
  /// 早先两边都没填，`judgeModelKey` 一直是空串，
  /// 于是「只换裁判重出报告」功能做不了对比：两份报告都写着「未标注」。
  JudgeVerdict withJudge(String modelKey) => JudgeVerdict(
        decision: decision,
        finalAnswer: finalAnswer,
        reasoning: reasoning,
        unresolved: unresolved,
        minority: minority,
        confidence: confidence,
        caution: caution,
        raw: raw,
        judgeModelKey: modelKey,
      );
}

/// 整场辩论状态。
class DebateState {
  const DebateState({
    required this.question,
    required this.members,
    required this.judgeKey,
    required this.maxRounds,
    this.presetKey = '',
    required this.modelConfigs,
    this.knowledge,
    this.rounds = const {},
    this.currentRound = -1,
    this.verdict,
    this.startedAt,
    this.finishedAt,
    this.status = DebateStatus.idle,
    this.extraRoundsUsed = 0,
  });

  /// 题目原文。
  final String question;

  /// 知识库（可选）。
  ///
  /// null 或内容为空都表示「本场没有指定知识库」，此时提示词里
  /// 不会出现任何与知识库相关的段落——保证「不用知识库」和
  /// 「加这个功能之前」的行为完全一致。
  ///
  /// 随会话一起落盘：历史记录回看时用户要能看到当时依据什么材料，
  /// 否则同一道题第二次跑结果不同就无法解释。
  final KnowledgeBase? knowledge;

  /// 参辩席位（顺序即 A/B/C/D 顺序）。
  final List<DebateMember> members;

  /// 裁判模型 key。**裁判不在 members 里**——它不入群、不看辩手过程、
  /// 只在最后出现。这是独立裁判席位的实现。
  final String judgeKey;

  final int maxRounds;
  final String presetKey;

  /// 模型配置快照。存下来是为了「重跑裁判」时不用重新加载注册表，
  /// 也保证历史记录不受后续配置修改影响（历史不可篡改）。
  final Map<String, ModelConfig> modelConfigs;

  /// round index -> 该轮的所有答案
  final Map<int, List<SeatAnswer>> rounds;

  final int currentRound;
  final JudgeVerdict? verdict;
  final DateTime? startedAt;
  final DateTime? finishedAt;
  final DebateStatus status;

  /// 用户手动追加过几轮（「裁判存疑 → 再辩一轮」）。
  ///
  /// 为什么不拿 `rounds.length - maxRounds` 算：`maxRounds` 是方案里的
  /// 原始设定，而代码闸门提前收敛会让 `rounds.length` 小于 maxRounds，
  /// 于是减出来是负数。存一个显式计数最不容易出错，也便于在 UI 上
  /// 显示「已追加 1 次」。
  final int extraRoundsUsed;

  /// 还能不能再追加一轮。
  ///
  /// 上限由方案配置给出（见 `Preset.extraRoundsLimit`），通过
  /// [extraRoundsLimit] 传进来而不是写死在这里——不同方案的席位/轮次差异很大，
  /// 上限该跟着方案走。
  bool canAddExtraRound(int limit) => extraRoundsUsed < limit;

  /// 这场是否处于「裁判存疑、可以继续辩」的状态。
  ///
  /// 三个条件缺一不可：
  /// 1. 已跑完且有裁决（不是还在跑）；
  /// 2. 裁决是「全体存疑」——「部分采信」已经有结论了，不该再让用户追加；
  /// 3. 没到追加上限。
  bool canContinueDebate(int limit) =>
      status == DebateStatus.done &&
      (verdict?.isUndecided ?? false) &&
      canAddExtraRound(limit);

  /// 取某个模型在某轮的答案。
  SeatAnswer? answerOf(String modelKey, int round) {
    final list = rounds[round];
    if (list == null) return null;
    for (final a in list) {
      if (a.modelKey == modelKey) return a;
    }
    return null;
  }

  /// 取某轮「除我之外」的所有答案，转成匿名标签形式给互评用。
  List<({String label, String content})> otherAnswers(
    int round, {
    required String exclude,
  }) {
    final list = rounds[round] ?? const [];
    return list
        .where((a) => a.modelKey != exclude && !a.failed)
        .map((a) => (label: a.label, content: a.content))
        .toList();
  }

  /// 转成裁判要的轮次记录。
  List<RoundRecord> get roundRecords {
    final keys = rounds.keys.toList()..sort();
    return keys
        .map((k) => RoundRecord(index: k, answers: rounds[k]!))
        .toList();
  }

  /// 代码检测分歧点。
  ///
  /// 这里只做**粗筛**：比较各席位的结论行和 stance。
  /// 真正的语义判断交给裁判模型。这样分工的理由：
  /// - 代码快且免费，能过滤掉「明显已收敛」的情况（省一次裁判调用）。
  /// - 语义判断容易误判，不敢交给代码。
  List<String> detectDivergences() {
    final out = <String>[];
    final lastRound = rounds.keys.isEmpty
        ? -1
        : (rounds.keys.toList()..sort()).last;
    if (lastRound < 0) return out;

    final answers = (rounds[lastRound] ?? const [])
        .where((a) => !a.failed)
        .toList();
    if (answers.isEmpty) return out;

    // 各席位的结论行。
    final conclusions = <String, String>{};
    for (final a in answers) {
      final c = const AnswerParser().extractConclusion(a.content);
      if (c.isNotEmpty) conclusions[a.label] = c;
    }

    if (conclusions.length >= 2) {
      final distinct = conclusions.values.toSet();
      if (distinct.length > 1) {
        final detail = conclusions.entries
            .map((e) => '${e.key}: ${e.value}')
            .join(' ｜ ');
        out.add('最终结论不一致（$detail）');
      }
    }

    // 立场不一致（有人维持、有人推翻）。
    final stances = answers
        .map((a) => a.stance)
        .whereType<String>()
        .toSet();
    if (stances.length > 1) {
      out.add('立场不一致：${stances.join(" / ")}');
    }

    return out;
  }

  ModelConfig configFor(String modelKey) {
    final c = modelConfigs[modelKey];
    if (c == null) {
      throw StateError('缺少模型配置：$modelKey');
    }
    return c;
  }

  double? temperatureFor(String modelKey) {
    final t = modelConfigs[modelKey]?.params['temperature'];
    return t is num ? t.toDouble() : null;
  }

  int? maxTokensFor(String modelKey) {
    final t = modelConfigs[modelKey]?.params['maxTokens'];
    return t is num ? t.toInt() : null;
  }

  // ---- 不可变更新 ----

  DebateState copyWith({
    String? question,
    List<DebateMember>? members,
    String? judgeKey,
    int? maxRounds,
    String? presetKey,
    Map<String, ModelConfig>? modelConfigs,
    Map<int, List<SeatAnswer>>? rounds,
    int? currentRound,
    JudgeVerdict? verdict,
    DateTime? startedAt,
    DateTime? finishedAt,
    DebateStatus? status,
    int? extraRoundsUsed,
    Object? knowledge = _unset,
  }) {
    return DebateState(
      question: question ?? this.question,
      members: members ?? this.members,
      judgeKey: judgeKey ?? this.judgeKey,
      maxRounds: maxRounds ?? this.maxRounds,
      presetKey: presetKey ?? this.presetKey,
      modelConfigs: modelConfigs ?? this.modelConfigs,
      // 知识库要能「显式清空」。用普通 nullable 参数做不到——
      // 传 null 会被 `??` 当成「不改」，于是用户清掉材料后
      // 状态里还是旧的那份，会拿着上次的材料去答新题。
      // 这里用 sentinel 区分「没传这个参数」和「传了 null」。
      knowledge: identical(knowledge, _unset)
          ? this.knowledge
          : knowledge as KnowledgeBase?,
      rounds: rounds ?? this.rounds,
      currentRound: currentRound ?? this.currentRound,
      verdict: verdict ?? this.verdict,
      startedAt: startedAt ?? this.startedAt,
      finishedAt: finishedAt ?? this.finishedAt,
      status: status ?? this.status,
      extraRoundsUsed: extraRoundsUsed ?? this.extraRoundsUsed,
    );
  }

  DebateState withRoundStarted(int round) => copyWith(
        currentRound: round,
        startedAt: startedAt ?? DateTime.now(),
        status: DebateStatus.running,
      );

  DebateState withRoundAnswers(int round, List<SeatAnswer> answers) {
    final m = Map<int, List<SeatAnswer>>.from(rounds);
    m[round] = answers;
    return copyWith(rounds: m);
  }

  DebateState withVerdict(JudgeVerdict v) => copyWith(
        verdict: v,
        finishedAt: DateTime.now(),
        status: DebateStatus.done,
      );

  /// 记一次「用户追加了一轮」。
  ///
  /// 单独开一个方法而不是让调用方写 `copyWith(extraRoundsUsed: x + 1)`：
  /// 那种写法每处都得自己 `?? 0`，漏一次就是 null 崩塌，而且
  /// 「追加必然把状态拉回 running」这个副作用容易被忘掉。
  ///
  /// 注意这里**不清 finishedAt**：`copyWith` 的 `finishedAt ?? this.finishedAt`
  /// 让「传 null 表示清空」根本无法表达。强行要清就得改 copyWith 用 sentinel，
  /// 而 finishedAt 只在「已结束」的语境下被读（首页卡片状态、导出文案），
  /// 追加期间 status 已是 running，读不到它，所以留着旧值无害。
  DebateState withExtraRoundStarted() => copyWith(
        extraRoundsUsed: extraRoundsUsed + 1,
        status: DebateStatus.running,
      );
}

enum DebateStatus { idle, running, done, failed }

/// 代码闸门：判断是否已收敛。
///
/// **为什么要代码判而不是裁判判**：
/// 「所有席位结论完全一致」这种情况很常见（简单题），
/// 代码比对只需微秒，能省下一次裁判调用。
///
/// 保守策略：只要有任何一处不一致，就认为未收敛，交给裁判。
/// 宁可多调一次裁判，也不要错误地跳过裁决。
class ConvergentGate {
  const ConvergentGate();

  static GateResult check(List<SeatAnswer> answers) {
    final valid = answers.where((a) => !a.failed && a.content.trim().isNotEmpty).toList();

    // 少于两席没法判「一致」。
    if (valid.length < 2) {
      return const GateResult(converged: false, reason: '有效答案不足两席');
    }

    // 条件一：所有席位的 stance 必须都不是「修正」或「推翻」。
    // 只要有人改了口，说明还有分歧需要裁判说明。
    for (final a in valid) {
      final s = a.stance;
      if (s != null && (s.contains('修正') || s.contains('推翻'))) {
        return GateResult(converged: false, reason: '${a.label} 改变了立场');
      }
    }

    // 条件二：结论行必须一致。
    final parser = const AnswerParser();
    final conclusions = <String, String>{};
    for (final a in valid) {
      final c = parser.extractConclusion(a.content);
      // 解析不出结论就没法自动判收敛，交给裁判。
      if (c.isEmpty) {
        return GateResult(converged: false, reason: '${a.label} 的结论无法解析');
      }
      conclusions[a.label] = _normalize(c);
    }

    final distinct = conclusions.values.toSet();
    if (distinct.length == 1) {
      return GateResult(
        converged: true,
        reason: '全部 ${valid.length} 席结论一致：${conclusions.values.first}',
      );
    }

    return GateResult(
      converged: false,
      reason: '存在 ${distinct.length} 种不同结论',
    );
  }

  /// 归一化：去掉空白、标点、单位差异，只比核心内容。
  ///
  /// 为什么需要：「答案是 42」和「答案：42。」应该算一致。
  /// 但「42」和「43」绝不能被归一化成一样。
  static String _normalize(String s) {
    var t = s.trim().toLowerCase();
    // 去掉常见的前后缀
    t = t.replaceAll(RegExp(r'^(结论|答案|最终答案|答)[:：\s]*'), '');
    // 去掉所有空白
    t = t.replaceAll(RegExp(r'\s+'), '');
    // 去掉句末标点
    t = t.replaceAll(RegExp(r'[。．.！!？?；;，,]+$'), '');
    return t;
  }
}

class GateResult {
  const GateResult({required this.converged, required this.reason});
  final bool converged;
  final String reason;
}

/// 解析模型输出，抽出结构化字段。
///
/// **为什么要解析**：`stance` 和 `confidence` 是代码判收敛的依据。
/// 如果不解析，每轮都得调一次裁判，调用次数和耗时都翻倍。
///
/// 容错策略：解析失败不报错，字段留 null。
/// 因为模型偶尔不守格式是常态，不能因此让整场辩论失败。
class AnswerParser {
  const AnswerParser();

  /// 解析 R1（独立作答）或 R2（互评）的输出。
  ParsedAnswer parse(String raw, {required bool isReview}) {
    final text = raw.trim();

    String? stance;
    int? confidence;

    // 立场：维持 / 修正 / 推翻
    final stanceMatch = RegExp(
      r'立场[：:]\s*(维持|修正|推翻)',
    ).firstMatch(text);
    if (stanceMatch != null) {
      stance = stanceMatch.group(1);
    }

    // 置信度：抓「置信度：85」这类，允许前后有修饰。
    final confMatch = RegExp(
      r'置信度[^\d]{0,10}(\d{1,3})',
    ).firstMatch(text);
    if (confMatch != null) {
      final v = int.tryParse(confMatch.group(1)!);
      if (v != null && v >= 0 && v <= 100) confidence = v;
    }

    // 独立作答阶段没有 stance，但如果没有立场行，视为「维持」。
    if (isReview && stance == null) {
      // 模型没写立场行。如果它重述了答案，保守判为「修正」（需要裁判看）。
      stance = text.contains('结论') ? '修正' : null;
    }

    return ParsedAnswer(stance: stance, confidence: confidence);
  }

  /// 抽出「结论：xxx」这一行的内容。
  ///
  /// **必须兼容多种写法**。提示词里要求写「结论：」，但实测模型经常
  /// 自作主张改成「答案：」「最终答案：」「综上：」。只认一种会漏掉，
  /// 而漏掉的后果是收敛判定失效（多调一次裁判）或分歧检测失灵。
  ///
  /// 匹配顺序很重要：长标签在前。否则「最终答案：」会被「答案：」先截走一半，
  /// 结果是抽不出内容或抽出错误内容。
  String extractConclusion(String text) {
    const patterns = [
      r'结论[：:]\s*(.+)',
      r'我的最终答案[：:]\s*(.+)',
      r'最终答案[：:]\s*(.+)',
      r'综上(?:所述)?[，,]?\s*(.+)',
      r'答案[：:]\s*(.+)',
    ];
    for (final p in patterns) {
      final m = RegExp(p).firstMatch(text);
      if (m != null) {
        final line = m.group(1)!.trim();
        if (line.isNotEmpty) return line;
      }
    }
    return '';
  }

  /// 解析裁判输出。
  JudgeVerdict parseVerdict(String raw) {
    final text = raw.trim();

    String grab(String label) {
      // 匹配【标签】后面的内容，直到下一个【或结尾。
      final p = RegExp('【$label】\\s*([\\s\\S]*?)(?=【|\$)');
      final m = p.firstMatch(text);
      return m?.group(1)?.trim() ?? '';
    }

    List<String> grabList(String label) {
      final body = grab(label);
      if (body.isEmpty) return const [];
      // 按行拆，去掉「- 」前缀和空行。
      return body
          .split('\n')
          .map((l) => l.trim())
          .map((l) => l.replaceFirst(RegExp(r'^[-*•\d.、]\s*'), ''))
          .where((l) => l.isNotEmpty)
          .where((l) => l != '无')
          .toList();
    }

    final decision = grab('裁决');
    final finalAnswer = grab('最终答案');
    final reasoning = grab('采信理由');
    final unresolved = grabList('未解决的分歧');
    final minority = grabList('少数派意见');
    final caution = grab('一句话提醒');

    final cm = RegExp(r'【置信度】\s*(\d{1,3})').firstMatch(text);
    final conf = int.tryParse(cm?.group(1) ?? '') ?? 50;

    // 如果格式完全没解析出来，把原文当最终答案兜底，
    // 至少不要让用户看到空白。
    if (decision.isEmpty && finalAnswer.isEmpty) {
      return JudgeVerdict(
        decision: '未解析',
        finalAnswer: text,
        reasoning: '',
        unresolved: const [],
        minority: const [],
        confidence: conf,
        raw: raw,
      );
    }

    return JudgeVerdict(
      decision: decision.isEmpty ? '未解析' : decision,
      finalAnswer: finalAnswer,
      reasoning: reasoning,
      unresolved: unresolved,
      minority: minority,
      confidence: conf,
      caution: (caution.isEmpty || caution == '无') ? null : caution,
      raw: raw,
    );
  }
}

class ParsedAnswer {
  const ParsedAnswer({this.stance, this.confidence});
  final String? stance;
  final int? confidence;
}
