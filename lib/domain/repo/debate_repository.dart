/// 会话仓储。
///
/// **当前是内存实现，接口先定下来，Drift 落库时只换内部实现，上层不动。**
///
/// 为什么先做内存版：
/// 界面开发不需要数据库就能跑通。等界面稳定了再落库，
/// 避免「数据库改了三次、界面跟着改三次」的返工。
///
/// 但要遵守一条纪律：**上层只依赖这个类的接口，不依赖它的实现细节**。
/// 这样后面换 Drift 是纯替换，不是重写。
library;

import 'dart:collection';

import 'package:flutter/foundation.dart';

import '../model/debate_state.dart';
import '../orchestrator/prompts.dart';
import 'conversation_store.dart';

/// 一条会话摘要（列表页展示用）。
class ConversationSummary {
  const ConversationSummary({
    required this.id,
    required this.title,
    required this.presetKey,
    required this.createdAt,
    required this.status,
    this.seatCount = 0,
    this.roundCount = 0,
    this.confidence,
    this.isUndecided = false,
    this.hasDivergence = false,
  });

  final String id;
  final String title;
  final String presetKey;
  final DateTime createdAt;
  final DebateStatus status;
  final int seatCount;
  final int roundCount;

  /// 裁判给的置信度，0-100。没跑完为 null。
  final int? confidence;

  /// 裁判判定「全体存疑」。
  final bool isUndecided;

  /// 还有未解决的分歧。
  final bool hasDivergence;
}

/// 一条完整会话记录。
class ConversationRecord {
  ConversationRecord({
    required this.id,
    required this.state,
    required this.createdAt,
    this.tokensIn = 0,
    this.tokensOut = 0,
  });

  final String id;

  /// 可变：辩论过程中每推进一步就整体替换。
  /// 早先是 final，于是 update 只能重建整个 ConversationRecord——
  /// 那也顺便让「记账参数」看起来像是必须的，是个误导。
  DebateState state;

  final DateTime createdAt;

  /// 本地累计的 token 用量（仅统计，非计费依据）。
  int tokensIn;
  int tokensOut;

  ConversationSummary get summary => ConversationSummary(
        id: id,
        title: state.question.length > 30
            ? '${state.question.substring(0, 30)}…'
            : state.question,
        presetKey: state.presetKey,
        createdAt: createdAt,
        status: state.status,
        seatCount: state.members.length,
        roundCount: state.rounds.length,
        confidence: state.verdict?.confidence,
        isUndecided: state.verdict?.isUndecided ?? false,
        hasDivergence: state.verdict?.hasDivergence ?? false,
      );
}

/// 仓储。
///
/// **持久化策略**：内存里保留全量（列表页要同步读），每次变更后异步
/// 落盘到 JSON 文件，不阻塞 UI。写盘失败只吞掉异常并记一笔——
/// **磁盘问题不能导致用户看不到界面**。
///
/// **可监听**：继承 ChangeNotifier，任何一次变更都 notifyListeners()。
/// 首页靠它自动刷新——早先是靠「从辩论页返回后手动 setState」，
/// 结果只要回退路径没走那段代码（比如系统返回手势），
/// 首页就会一直显示旧状态（跑完了还写着「未开始」）。
class DebateRepository extends ChangeNotifier {
  DebateRepository({ConversationStore? store})
      : _store = store ?? ConversationStore();

  final ConversationStore _store;

  /// 插入顺序：最新的在最前。
  final List<ConversationRecord> _records = [];

  /// 当前打开的会话（群聊页用）。
  String? _activeId;

  /// 是否已从磁盘加载过。防止重复加载把内存里的新数据覆盖掉。
  bool _loaded = false;

  /// 是否有待写入的变更（合并短时间内的多次更新，避免频繁写盘）。
  bool _writeScheduled = false;

  /// 落盘失败次数。UI 不展示，但调试时有用。
  int writeFailures = 0;

  /// 全部会话（列表页，按时间倒序）。
  List<ConversationSummary> get all =>
      _records.map((r) => r.summary).toList();

  bool get isLoaded => _loaded;

  /// 从磁盘加载。App 启动时调一次。
  ///
  /// 已经加载过就直接返回（幂等），所以可以在多处安全调用。
  Future<void> load() async {
    if (_loaded) return;
    final items = await _store.load();
    // 磁盘上的数据比内存旧，合并时以「内存里已有的 id」优先，
    // 避免加载过程中新开的会话被覆盖。
    final existing = _records.map((r) => r.id).toSet();
    for (final it in items) {
      if (existing.contains(it.id)) continue;
      _records.add(ConversationRecord(
        id: it.id,
        state: it.state,
        createdAt: it.createdAt,
        tokensIn: it.tokensIn,
        tokensOut: it.tokensOut,
      ));
    }
    _records.sort((a, b) => b.createdAt.compareTo(a.createdAt));
    _loaded = true;
  }

  ConversationStore get store => _store;

  /// 排一次落盘。
  ///
  /// 合批的意义：辩论过程中每收一段流式文本都会 update 一次，
  /// 如果每次都写文件，一场辩论要写几千次。这里等到当前微任务结束
  /// 再写一次，代价是「极端情况下最后 0.1 秒的进度可能丢」，
  /// 但换来的是流畅度。对「答题记录」这种数据完全可接受。
  void _scheduleWrite() {
    if (_writeScheduled) return;
    _writeScheduled = true;
    Future.microtask(() async {
      _writeScheduled = false;
      await flush();
    });
  }

  /// 立即落盘（退出页面、切换会话时调）。
  Future<void> flush() async {
    try {
      await _store.save([
        for (final r in _records)
          StoredConversation(
            id: r.id,
            createdAt: r.createdAt,
            state: r.state,
            tokensIn: r.tokensIn,
            tokensOut: r.tokensOut,
          ),
      ]);
    } catch (_) {
      writeFailures++;
    }
  }

  /// 新建一条。
  String create(DebateState state, {required String presetKey}) {
    final id = DateTime.now().microsecondsSinceEpoch.toString();
    _records.insert(
      0,
      ConversationRecord(
        id: id,
        state: state.copyWith(presetKey: presetKey),
        createdAt: DateTime.now(),
      ),
    );
    _activeId = id;
    _scheduleWrite();
    notifyListeners();
    return id;
  }

  /// 按 id 取。
  ConversationRecord? byId(String id) {
    for (final r in _records) {
      if (r.id == id) return r;
    }
    return null;
  }

  /// 当前会话。
  ConversationRecord? get active {
    final id = _activeId;
    if (id == null) return null;
    return byId(id);
  }

  void setActive(String id) => _activeId = id;

  /// 更新会话状态。辩论跑的过程中每收到一批事件就调一次。
  ///
  /// **注意：这个方法不管用量统计。** 用量统一走 [addUsage]。
  void update(String id, DebateState state) {
    final i = _records.indexWhere((r) => r.id == id);
    if (i < 0) return;
    _records[i].state = state;
    _scheduleWrite();
    notifyListeners();
  }

  /// 记一笔 token 用量。
  ///
  /// **为什么单独开一个方法而不是复用 update**：
  /// `update` 要传整个 DebateState，而用量是「随时发生、与状态无关」的
  /// 事件——辩手吐完、裁判出完，各记一次。硬塞进 update 意味着
  /// 每个统计点都得先拿到最新 state，容易传错或漏传。
  void addUsage(
    String id, {
    required int tokensIn,
    required int tokensOut,
  }) {
    final i = _records.indexWhere((r) => r.id == id);
    if (i < 0) return;
    _records[i].tokensIn += tokensIn;
    _records[i].tokensOut += tokensOut;
    _scheduleWrite();
    // 注意：这里**不** notifyListeners()。
    // 一次辩论会触发十几次，每次都重建首页列表没有意义；
    // 真正需要刷新时由 debate_page 在收尾时统一 notify。
  }

  /// 手动触发一次变更通知（收尾时想让首页立刻更新时用）。
  void notifyChanged() => notifyListeners();

  /// 删除。
  void delete(String id) {
    _records.removeWhere((r) => r.id == id);
    if (_activeId == id) _activeId = null;
    _scheduleWrite();
    notifyListeners();
  }

  int get count => _records.length;

  bool get isEmpty => _records.isEmpty;

  /// 导出成纯文本（V1.5 的分享功能会用）。
  String exportText(String id) {
    final r = byId(id);
    if (r == null) return '';
    final s = StringBuffer();
    s.writeln('【题目】');
    s.writeln(r.state.question);
    s.writeln();

    final keys = r.state.rounds.keys.toList()..sort();
    for (final k in keys) {
      s.writeln(k == 0 ? '=== 独立作答 ===' : '=== 第 $k 轮互评 ===');
      for (final a in r.state.rounds[k] ?? const <SeatAnswer>[]) {
        s.writeln('--- ${a.displayName}（${a.label}）---');
        s.writeln(a.failed ? '（失败：${a.errorMessage}）' : a.content);
        s.writeln();
      }
    }

    final v = r.state.verdict;
    if (v != null) {
      s.writeln('=== 裁判裁决 ===');
      s.writeln('【裁决】${v.decision}');
      s.writeln('【最终答案】${v.finalAnswer}');
      if (v.reasoning.isNotEmpty) s.writeln('【采信理由】${v.reasoning}');
      if (v.unresolved.isNotEmpty) {
        s.writeln('【未解决的分歧】');
        for (final u in v.unresolved) {
          s.writeln('- $u');
        }
      }
      if (v.minority.isNotEmpty) {
        s.writeln('【少数派意见】');
        for (final m in v.minority) {
          s.writeln('- $m');
        }
      }
      s.writeln('【置信度】${v.confidence}');
      if (v.caution != null) s.writeln('【提醒】${v.caution}');
    }

    s.writeln();
    s.writeln('--- 本次用量：in ${r.tokensIn} / out ${r.tokensOut} tokens ---');
    return s.toString();
  }
}

/// 为了兼容旧代码里可能出现的 UnmodifiableListView 用法。
typedef ConversationList = UnmodifiableListView<ConversationSummary>;
