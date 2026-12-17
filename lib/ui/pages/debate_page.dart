/// P2 群聊页（核心界面）。
///
/// 这是用户看的最多的页面。三件事：
///   1. 实时显示四个席位边想边说（流式）
///   2. 轮次切换（独立作答 / 第 1 轮互评 / 第 2 轮互评）
///   3. 裁判结论区（裁决 / 最终答案 / 分歧 / 少数派意见 / 置信度）
///
/// 界面设计上的两个关键决定：
///
/// **① 思考内容默认折叠。**
/// 思考模型的 reasoning 动辄几千字，全展开会把正文挤到屏幕外，
/// 用户反而看不到答案。折叠后只显示「思考中… 1,234 字」，
/// 点开才看细节。
///
/// **② 单席失败不阻断全场。**
/// 某席挂了就在它的卡片上显示错误，其他三席照常跑完。
/// 这比「一席失败整场中止」有用得多——三席的结论依然有价值。
library;

import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../core/error/llm_exception.dart';
import '../../core/text/math_clean.dart';
import '../../domain/model/debate_state.dart';
import '../../domain/model/knowledge_base.dart';
import '../../domain/orchestrator/debate_orchestrator.dart';
import '../../domain/orchestrator/prompts.dart';
import '../../domain/orchestrator/run_token.dart';
import '../../domain/repo/debate_repository.dart';
import '../widgets/common.dart';

class DebatePage extends ConsumerStatefulWidget {
  const DebatePage({super.key, required this.conversationId});

  final String conversationId;

  @override
  ConsumerState<DebatePage> createState() => _DebatePageState();
}

class _DebatePageState extends ConsumerState<DebatePage> {
  /// 流式累积的文本：modelKey -> 当前轮的内容。
  final _liveText = <String, String>{};
  final _liveReasoning = <String, String>{};

  /// 失败信息：modelKey -> 错误。
  final _failures = <String, LlmException>{};

  /// 重试提示：modelKey -> 原因（如「请求太密集，第 2 次尝试…」）。
  ///
  /// 为什么单独放一份而不是塞进 _failures：
  /// 失败是终态（这一席不干了），重试是过程（这一席还在努力）。
  /// 混在一起会让 UI 上刚显示出「失败」下一秒又变成内容，
  /// 用户会以为界面在抽风。
  final _retryNotes = <String, String>{};

  DebateState? _state;
  StreamSubscription<DebateEvent>? _sub;

  int _viewRound = 0;
  bool _running = false;
  String? _phaseText;
  JudgeVerdict? _verdict;

  /// 本次运行的取消令牌。每次开跑（含追加轮）都换一个新的。
  ///
  /// 为什么每次新建而不是复用：上一场已经 `cancel()` 过的令牌是「脏」的，
  /// 复用会让新一场刚开始就被判为已取消。
  RunToken? _token;

  /// 是否显示「停止」按钮。
  ///
  /// 与 `_running` 分开：`_running` 还包含「裁判裁决中」这种
  /// 不该给停止按钮的阶段（裁判只需一次调用，停了毫无意义）。
  bool _canStop = false;

  /// 展开的思考区：'轮次/席位' 的集合。
  ///
  /// **为什么键要带轮次**：早先只用 modelKey，结果是第 1 轮把 A 席的
  /// 思考区展开后切到第 2 轮，A 席还是展开的——用户会觉得「我明明没点」。
  /// 反过来在第 2 轮收起，切回第 1 轮也跟着收起了。
  /// 思考内容是逐轮的，状态就必须逐轮记。
  final _expandedThinking = <String>{};

  /// 展开的正文：'轮次/席位' 的集合。
  ///
  /// 与 `_expandedThinking` 分开维护，因为这是两个独立的开关：
  /// 有人只想看思考过程、有人只想看结论，合成一个开关就做不到。
  ///
  /// 默认全部收起（`Set` 里没有就是收起）。
  /// 为什么默认收起：四席 × 2 轮的正文叠加起来有几屏，
  /// 用户第一眼想看的是「四个人结论一样吗」，不是某一个人的完整推导。
  final _expandedBody = <String>{};

  /// 仓库引用，缓存在字段里。
  ///
  /// **为什么不在 dispose 里直接 `ref.read(...)`**：Riverpod 的
  /// `ConsumerStatefulElement` 在 unmount 阶段会先把 ref 置为不可用，
  /// 之后任何 `ref.read` 都抛
  /// `Bad state: Cannot use "ref" after the widget was disposed`。
  /// 而 `dispose()` 正好运行在这个阶段——于是「退出会话页」每次都会抛一次。
  ///
  /// 这个异常不会红屏（发生在卸载期），所以很容易被忽略；但它会打断
  /// dispose 的后续逻辑，且日志里每次退出都刷一条。缓存引用是正确做法：
  /// Provider 的生命周期比页面长，握着一个引用是安全的。
  late final DebateRepository _repo;

  /// 折叠判定用的键。轮次 + 席位，两者都必须有。
  String _foldKey(String modelKey) => '$_viewRound/$modelKey';

  @override
  void initState() {
    super.initState();
    final repo = ref.read(debateRepositoryProvider);
    _repo = repo;
    repo.setActive(widget.conversationId);
    _state = repo.byId(widget.conversationId)?.state;

    // ⚠️ 不能无条件 _start()。
    // 早先这里直接调 _start()，结果是：跑完一场、退回首页、再点进来看结果，
    // 会**把整场重跑一遍**——重新调用一遍模型，而且用户以为在看历史记录。
    // 只有「没跑过」或「上次异常中断」才该自动开跑；
    // 已经 done 的直接渲染历史结果就行。
    final st = _state;
    final alreadyDone = st != null &&
        st.status == DebateStatus.done &&
        st.rounds.isNotEmpty;

    if (alreadyDone) {
      _verdict = st.verdict;
      _viewRound = st.rounds.keys.reduce((a, b) => a > b ? a : b);
      // 把已落定的答案灌进 _liveText/_liveReasoning，
      // 这样卡片走的是同一套渲染路径，不用为「历史态」写第二份 UI。
      for (final a in st.rounds[_viewRound] ?? const <SeatAnswer>[]) {
        _liveText[a.modelKey] = a.content;
        if (a.reasoning.isNotEmpty) _liveReasoning[a.modelKey] = a.reasoning;
        if (a.failed) {
          _failures[a.modelKey] = LlmException(
            kind: LlmErrorKind.unknown,
            message: a.errorMessage ?? '上次未返回内容',
          );
        }
      }
      _running = false;
    } else {
      WidgetsBinding.instance.addPostFrameCallback((_) => _start());
    }
  }

  @override
  void dispose() {
    _sub?.cancel();
    // 退出页面时立刻落盘。不能只靠 _scheduleWrite 的微任务——
    // 用户按返回键后进程可能很快被系统回收，最后一段进度会丢。
    //
    // 用缓存的 _repo 而不是 ref.read：此时 ref 已不可用，会抛
    // 「Cannot use "ref" after the widget was disposed」（见字段处说明）。
    _repo.flush();
    super.dispose();
  }

  /// 开始跑辩论。
  Future<void> _start() async {
    final state = _state;
    if (state == null || _running) return;

    setState(() {
      _running = true;
      _canStop = true;
      _phaseText = '准备中…';
    });

    final reg = await ref.read(registryProvider.future);
    final factory = await ref.read(adapterFactoryProvider.future);

    // 限速器必须用全局单例：
    // 四席并行打的是同一把钥匙的配额池，各给各的限速器等于没限速。
    final limiter = ref.read(rateLimiterProvider);

    final token = RunToken();
    _token = token;

    final orchestrator = DebateOrchestrator(
      adapterFactory: factory,
      maxRounds: state.maxRounds,
      limiter: limiter,
      token: token,
    );

    _sub = orchestrator.run(state).listen(
      _onEvent,
      onError: (Object e) {
        setState(() {
          _running = false;
          _canStop = false;
          _phaseText = '出错：$e';
        });
      },
      onDone: () {
        setState(() {
          _running = false;
          _canStop = false;
          _phaseText = null;
        });
        // 收尾时统一刷一次首页：整场跑完，状态与用量落在最新。
        ref.read(debateRepositoryProvider).notifyChanged();
      },
    );

    // 让编译器知道 reg 已读取（后续接摘要官时会用到）。
    assert(reg.models.isNotEmpty);
  }

  /// 在裁判判「全体存疑」之后，手动再追加一轮。
  ///
  /// 与 [_start] 的区别只有两点：走 `continueOneRound`（从最大轮次接上）、
  /// 先给状态记一次 `extraRoundsUsed`。其余（令牌、限速器、事件处理、落盘）
  /// 完全一样——**共用 `_onEvent` 是关键**，追加轮不需要第二套 UI 更新逻辑。
  Future<void> _addOneRound() async {
    final s = _state;
    if (s == null || _running) return;

    final reg = await ref.read(registryProvider.future);
    final limit = reg.presetByKey(s.presetKey)?.extraRoundsLimit ?? 2;

    // 双保险：按钮已按这个条件置灰，但状态可能在点击瞬间变了。
    if (!s.canContinueDebate(limit)) return;

    final token = RunToken();
    final next = s.withExtraRoundStarted();

    setState(() {
      _state = next;
      _running = true;
      _canStop = true;
      _phaseText = '正在追加第 ${next.rounds.length + 1} 轮…';
      _token = token;
    });
    _repo.update(widget.conversationId, next);

    final factory = await ref.read(adapterFactoryProvider.future);
    final limiter = ref.read(rateLimiterProvider);

    final orchestrator = DebateOrchestrator(
      adapterFactory: factory,
      maxRounds: next.maxRounds,
      limiter: limiter,
      token: token,
    );

    _sub = orchestrator.continueOneRound(next).listen(
      _onEvent,
      onError: (Object e) {
        setState(() {
          _running = false;
          _canStop = false;
          _phaseText = '出错：$e';
        });
      },
      onDone: () {
        setState(() {
          _running = false;
          _canStop = false;
          _phaseText = null;
        });
        _repo.notifyChanged();
      },
    );
  }

  /// 用户点「停止」。
  ///
  /// 只是置一个标志，真正的退出发生在编排器的下一个检查点。
  /// 在途的 HTTP 请求打不断（见 RunToken 的说明），所以文案是「正在停止」
  /// 而不是「已停止」——差别在于用户会不会以为点了没生效。
  void _stop() {
    _token?.cancel();
    setState(() {
      _canStop = false;
      _phaseText = '正在停止（在途请求会自行结束）…';
    });
  }

  void _onEvent(DebateEvent e) {
    final repo = ref.read(debateRepositoryProvider);

    switch (e) {
      case RoundStarted():
        setState(() {
          _viewRound = e.round;
          _liveText.clear();
          _liveReasoning.clear();
          _failures.clear();
          _retryNotes.clear();
          _phaseText = e.kind == 'independent'
              ? '第 ${e.round + 1} 步：独立作答（互不可见）'
              : '第 ${e.round + 1} 步：互评（已匿名）';
        });
        // 把「进行中」写回仓库。
        // 不写的话，首页卡片在整个跑的过程中一直显示「未开始」，
        // 用户返回首页看一眼会以为根本没跑起来。
        final running = _state?.withRoundStarted(e.round);
        if (running != null) {
          _state = running;
          repo.update(widget.conversationId, running);
        }

      case SeatStarted():
        // 引擎在重试时会再发一次 SeatStarted，用来清空半截内容。
        setState(() {
          _liveText[e.modelKey] = '';
          _liveReasoning[e.modelKey] = '';
          _failures.remove(e.modelKey);
        });

      case SeatDelta():
        setState(() {
          final target = e.isReasoning ? _liveReasoning : _liveText;
          target[e.modelKey] = (target[e.modelKey] ?? '') + e.text;
          // 真有内容进来了，说明重试已经成功，提示该撤了。
          // 挂在 SeatStarted 上清不行——那会连「正在排队」的提示一起抹掉，
          // 因为限速提示发生在发起请求之前、SeatStarted 之后。
          _retryNotes.remove(e.modelKey);
        });

      case SeatFinished():
        // 用最终解析结果覆盖流式累积（因为 SeatAnswer.content 是完整的）。
        setState(() {
          _liveText[e.modelKey] = e.answer.content;
          if (e.answer.failed) {
            _failures[e.modelKey] = LlmException(
              kind: LlmErrorKind.unknown,
              message: e.answer.errorMessage ?? '未返回内容',
            );
          }
          _state = _state?.withRoundAnswers(
            e.round,
            _mergeAnswer(_state, e.round, e.answer),
          );
        });
        final s = _state;
        if (s != null) repo.update(widget.conversationId, s);

      case SeatFailed():
        setState(() => _failures[e.modelKey] = e.exception);

      case SeatRetrying():
        // 重试提示走 _retryNotes 而不是 _phaseText。
        // 理由：_phaseText 是「整场在做什么」，一席重试不该改掉它；
        // 而重试原因是**那一席**的事，就该显示在那一席的卡片上。
        setState(() => _retryNotes[e.modelKey] = e.reason);

      case UsageReported():
        // 统计 token 用量（只累计，不驱动 UI）。
        repo.addUsage(
          widget.conversationId,
          tokensIn: e.inputTokens,
          tokensOut: e.outputTokens,
        );

      case ConvergedEarly():
        setState(() {
          _phaseText = '已收敛：${e.reason}';
        });

      case JudgeStarted():
        setState(() => _phaseText = '裁判正在裁决…');

      case JudgeFinished():
        setState(() {
          _verdict = e.verdict;
          _phaseText = null;
        });
        final s = _state?.withVerdict(e.verdict);
        _state = s;
        if (s != null) repo.update(widget.conversationId, s);

      case DebateCompleted():
        setState(() {
          _state = e.state;
          _running = false;
          _phaseText = null;
          _canStop = false;
        });
        repo.update(widget.conversationId, e.state);

      case RunCancelled():
        // 停止不是失败。会话保持在「上一轮跑完」的状态，
        // 用户仍能看到全部已有内容，只是后续轮次不跑了。
        setState(() {
          _running = false;
          _canStop = false;
          _phaseText = '已停止：${e.reason}';
        });
        _sub?.cancel();
        final s = _state;
        if (s != null) repo.update(widget.conversationId, s);

      case DebateFailed():
        setState(() {
          _running = false;
          _phaseText = '讨论失败：${e.exception.message}';
        });
    }
  }

  /// 把单席结果合并进该轮列表（替换同 label 的项）。
  List<SeatAnswer> _mergeAnswer(DebateState? s, int round, SeatAnswer a) {
    final list = List<SeatAnswer>.from(s?.rounds[round] ?? const []);
    final i = list.indexWhere((x) => x.label == a.label);
    if (i >= 0) {
      list[i] = a;
    } else {
      list.add(a);
    }
    return list;
  }

  /// 顶部那个小胶囊上显示哪个方案。
  ///
  /// 以前这里是 `presetKey == 'A-plus' ? 'A+' : 'C'`，把名字写死在代码里，
  /// 于是改 assets/models.json 的 displayName 时这里会对不上——UI 上出现
  /// 「澜 轻澜」的卡片，角标却还是 A+。改成从注册表读，名字只有一处真相。
  /// 取不到（老会话 + 方案被删）时退回 key 本身，至少不至于空着。
  String _presetBadge(String presetKey) {
    final reg = ref.watch(registryProvider).valueOrNull;
    final p = reg?.presetByKey(presetKey);
    return p?.badgeText ?? presetKey;
  }

  @override
  Widget build(BuildContext context) {
    final state = _state;
    if (state == null) {
      return const Scaffold(body: Center(child: Text('会话不存在')));
    }

    return Scaffold(
      appBar: AppBar(
        title: Text(
          state.question.length > 20
              ? '${state.question.substring(0, 20)}…'
              : state.question,
          style: const TextStyle(fontSize: 16),
        ),
        actions: [
          if (state.presetKey.isNotEmpty)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Center(
                child: StatusBadge(
                  text: _presetBadge(state.presetKey),
                  color: Theme.of(context).colorScheme.primary,
                ),
              ),
            ),
          // 停止按钮。只在「正在跑」且「此刻停下有意义」时出现。
          // 放在这里而不是页面里：跑长任务时用户视线在顶部进度上，
          // 停止按钮就得在同一个视线里。
          if (_canStop)
            Padding(
              padding: const EdgeInsets.only(right: 12),
              child: Center(
                child: TextButton.icon(
                  onPressed: _stop,
                  style: TextButton.styleFrom(
                    minimumSize: const Size(0, 30),
                    padding: const EdgeInsets.symmetric(horizontal: 8),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                    foregroundColor: const Color(0xFFC0392B),
                    textStyle: const TextStyle(fontSize: 12),
                  ),
                  icon: const Icon(Icons.stop_circle_outlined, size: 15),
                  label: const Text('停止'),
                ),
              ),
            ),
        ],
      ),
      body: Column(
        children: [
          _buildQuestionBar(state),
          if (_phaseText != null) _buildPhaseBar(),
          Expanded(
            child: ListView(
              padding: const EdgeInsets.fromLTRB(12, 10, 12, 20),
              children: [
                _buildMemberCards(state),
                if (_verdict != null) ...[
                  const SizedBox(height: 18),
                  _buildVerdictCard(_verdict!),
                ],
              ],
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildQuestionBar(DebateState state) {
    final kb = state.knowledge;
    final hasKb = kb != null && kb.isUsable;

    return Container(
      width: double.infinity,
      padding: const EdgeInsets.fromLTRB(16, 10, 16, 12),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(
          bottom: BorderSide(color: Colors.black.withValues(alpha: 0.06)),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                '题目',
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.black.withValues(alpha: 0.4),
                ),
              ),
              // 知识库标识。
              //
              // **为什么必须在页面上留痕**：同一道题带材料和没带材料
              // 跑出来的结果可能不同。回看历史时看不到「当时依据什么」，
              // 用户就没法解释这个差异，只会觉得结果不稳定。
              if (hasKb) ...[
                const SizedBox(width: 8),
                GestureDetector(
                  onTap: () => _showKnowledgeSheet(kb),
                  child: Container(
                    padding:
                        const EdgeInsets.symmetric(horizontal: 6, vertical: 1.5),
                    decoration: BoxDecoration(
                      color: const Color(0xFF1E8449).withValues(alpha: 0.08),
                      borderRadius: BorderRadius.circular(4),
                      border: Border.all(
                        color: const Color(0xFF1E8449).withValues(alpha: 0.25),
                      ),
                    ),
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        const Icon(
                          Icons.menu_book_outlined,
                          size: 10,
                          color: Color(0xFF1E8449),
                        ),
                        const SizedBox(width: 3),
                        Text(
                          '知识库 ${kb.charCount} 字',
                          style: const TextStyle(
                            fontSize: 10,
                            color: Color(0xFF1E8449),
                            height: 1.3,
                          ),
                        ),
                      ],
                    ),
                  ),
                ),
              ],
              const Spacer(),
              Text(
                '${state.members.length} 席 · 最多 ${state.maxRounds} 轮',
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.black.withValues(alpha: 0.4),
                ),
              ),
            ],
          ),
          const SizedBox(height: 4),
          ConstrainedBox(
            constraints: const BoxConstraints(maxHeight: 96),
            child: SingleChildScrollView(
              child: SelectableText(
                state.question,
                style: const TextStyle(fontSize: 13, height: 1.55),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 看一眼这场讨论依据的材料。
  ///
  /// 用底部弹层而不是新页面：材料可能有几万字，用户多数时候只想
  /// 扫一眼开头确认「是不是这份」，不该为此离开当前上下文。
  void _showKnowledgeSheet(KnowledgeBase kb) {
    showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.white,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.vertical(top: Radius.circular(14)),
      ),
      builder: (c) => DraggableScrollableSheet(
        expand: false,
        initialChildSize: 0.6,
        maxChildSize: 0.92,
        minChildSize: 0.3,
        builder: (_, scroll) => Column(
          children: [
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 14, 16, 10),
              child: Row(
                children: [
                  Expanded(
                    child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        Text(
                          kb.title.trim().isEmpty ? '参考资料' : kb.title.trim(),
                          style: const TextStyle(
                            fontSize: 14,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(height: 2),
                        Text(
                          '本场讨论以此为准 · ${kb.charCount} 字',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.black.withValues(alpha: 0.45),
                          ),
                        ),
                      ],
                    ),
                  ),
                  IconButton(
                    icon: const Icon(Icons.close, size: 19),
                    onPressed: () => Navigator.pop(c),
                  ),
                ],
              ),
            ),
            const Divider(height: 1),
            Expanded(
              child: SingleChildScrollView(
                controller: scroll,
                padding: const EdgeInsets.fromLTRB(16, 12, 16, 24),
                child: SelectableText(
                  kb.content.trim(),
                  style: const TextStyle(fontSize: 12.5, height: 1.65),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPhaseBar() {
    final isError = _phaseText!.startsWith('出错') ||
        _phaseText!.startsWith('讨论失败');
    return Container(
      width: double.infinity,
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      color: isError
          ? const Color(0xFFC0392B).withValues(alpha: 0.07)
          : Theme.of(context).colorScheme.primary.withValues(alpha: 0.06),
      child: Row(
        children: [
          if (_running)
            const SizedBox(
              width: 11,
              height: 11,
              child: CircularProgressIndicator(strokeWidth: 1.6),
            )
          else
            Icon(
              isError ? Icons.error_outline : Icons.check_circle_outline,
              size: 13,
              color: isError
                  ? const Color(0xFFC0392B)
                  : const Color(0xFF1E8449),
            ),
          const SizedBox(width: 7),
          Expanded(
            child: Text(
              _phaseText!,
              style: TextStyle(
                fontSize: 11.5,
                color: isError
                    ? const Color(0xFFC0392B)
                    : Colors.black.withValues(alpha: 0.65),
              ),
            ),
          ),
        ],
      ),
    );
  }

  Widget _buildMemberCards(DebateState state) {
    // 优先显示流式中的实时内容；没有则显示已落定的答案。
    return Column(
      children: [
        for (final m in state.members)
          _memberCard(
            state: state,
            member: m,
            live: _liveText[m.modelKey],
            reasoning: _liveReasoning[m.modelKey] ?? '',
            failure: _failures[m.modelKey],
            retryNote: _retryNotes[m.modelKey],
          ),
      ],
    );
  }

  Widget _memberCard({
    required DebateState state,
    required DebateMember member,
    required String? live,
    required String reasoning,
    required LlmException? failure,
    String? retryNote,
  }) {
    final settled = state.answerOf(member.modelKey, _viewRound);
    final body = (live != null && live.isNotEmpty)
        ? live
        : (settled?.content ?? '');
    final isWaiting = body.isEmpty && failure == null;
    final isThinking = reasoning.isNotEmpty && body.isEmpty;
    final isRetrying = retryNote != null && failure == null;

    final conf = settled?.confidence;
    final stance = settled?.stance;

    return Container(
      margin: const EdgeInsets.only(bottom: 10),
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(11),
        border: Border.all(
          color: failure != null
              ? const Color(0xFFC0392B).withValues(alpha: 0.3)
              : Colors.black.withValues(alpha: 0.07),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 头部：标签 + 模型名 + 状态
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 10, 12, 0),
            child: Row(
              children: [
                Container(
                  width: 21,
                  height: 21,
                  alignment: Alignment.center,
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.055),
                    borderRadius: BorderRadius.circular(5),
                  ),
                  child: Text(
                    member.label,
                    style: TextStyle(
                      fontSize: 10.5,
                      fontWeight: FontWeight.w700,
                      color: Colors.black.withValues(alpha: 0.6),
                    ),
                  ),
                ),
                const SizedBox(width: 8),
                Expanded(
                  child: Text(
                    member.displayName,
                    style: const TextStyle(
                      fontSize: 12.5,
                      fontWeight: FontWeight.w600,
                    ),
                  ),
                ),
                if (stance != null)
                  Padding(
                    padding: const EdgeInsets.only(right: 6),
                    child: StatusBadge(
                      text: stance,
                      color: stance == '维持'
                          ? const Color(0xFF1E8449)
                          : stance == '修正'
                              ? const Color(0xFFB7791F)
                              : const Color(0xFFC0392B),
                    ),
                  ),
                if (failure != null)
                  const StatusBadge(
                    text: '失败',
                    color: Color(0xFFC0392B),
                  )
                else if (isRetrying)
                  StatusBadge(
                    text: '重试中',
                    color: const Color(0xFFB7791F),
                  )
                else if (isWaiting)
                  StatusBadge(
                    text: isThinking ? '思考中' : '等待',
                    color: Colors.black.withValues(alpha: 0.35),
                  ),
              ],
            ),
          ),

          // 思考区（折叠）
          if (reasoning.isNotEmpty) _thinkingBlock(member.modelKey, reasoning),

          // 正文
          Padding(
            padding: const EdgeInsets.fromLTRB(12, 8, 12, 11),
            child: failure != null
                ? Text(
                    '${failure.message}\n${failure.suggestion}',
                    style: const TextStyle(
                      fontSize: 11.5,
                      color: Color(0xFFC0392B),
                      height: 1.5,
                    ),
                  )
                : isWaiting
                    ? Text(
                        isThinking
                            ? '正在推演…'
                            : (retryNote ?? '排队中…'),
                        style: TextStyle(
                          fontSize: 12,
                          color: retryNote != null
                              ? const Color(0xFFB7791F)
                              : Colors.black.withValues(alpha: 0.3),
                          fontStyle: FontStyle.italic,
                        ),
                      )
                    : _bodyBlock(member.modelKey, body),
          ),

          // 置信度
          if (conf != null && failure == null)
            Padding(
              padding: const EdgeInsets.fromLTRB(12, 0, 12, 11),
              child: ConfidenceBar(value: conf, compact: true),
            ),
        ],
      ),
    );
  }

  /// 正文块：折叠时显示前几行 + 「展开全文」，展开后完整显示并可滚动。
  ///
  /// 三个设计约束：
  /// 1. **每条独立**。键是「轮次/席位」，切轮次不会串状态。
  /// 2. **短文本不做折叠**。少于阈值就完整显示——给一段两行的答案
  ///    挂个「展开」是纯噪音。
  /// 3. **折叠时必须给出「为什么值得展开」的信息**，所以显示开头几行
  ///    而不是只显示「已折叠」。
  Widget _bodyBlock(String modelKey, String body) {
    final key = _foldKey(modelKey);
    final expanded = _expandedBody.contains(key);
    final cleaned = cleanMathNotation(body);

    // 以「行」和「字数」两个维度判断长短。
    // 只看字数不够：一段 300 字但只有 3 行的公式不会被折，
    // 而 300 字 20 行的列表反而应该折。
    final lines = '\n'.allMatches(cleaned).length + 1;
    final isLong = cleaned.characters.length > _collapseThreshold || lines > 8;

    if (!isLong) {
      return SelectableText(
        cleaned,
        style: const TextStyle(fontSize: 13, height: 1.65),
      );
    }

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        // 折叠态用一个限高容器把内容裁掉。不能用 maxLines，
        // 因为 SelectableText 的 maxLines 在部分平台上会丢掉「可选中」
        // 之外的光标行为；限高 + clip 最稳，且展开时不用换 widget。
        //
        // 渐隐条要和正文**重叠**——它盖在最后 22px 上，而不是排在下面。
        // 早期写法是给渐隐条加 `margin: EdgeInsets.only(top: -22)` 把它
        // 拽上去，这在 Flutter 里必然崩：Container.margin 会转成 Padding，
        // 而 padding 不允许负值，直接触发
        // `container.dart: 'margin == null || margin.isNonNegative'` 断言。
        // 正确做法是用 Stack 叠放：Stack 的尺寸由非 positioned 的正文决定，
        // 渐隐条 Positioned 在底部贴边，视觉一致且不占额外高度。
        Stack(
          children: [
            ConstrainedBox(
              constraints: BoxConstraints(
                maxHeight: expanded ? double.infinity : 118,
                // 展开后限高，避免一条几千字的答案把整页撑到无限长，
                // 用户滚不到下一条。滚动条只作用于这一段。
                minHeight: 0,
              ),
              child: expanded
                  ? ConstrainedBox(
                      constraints: const BoxConstraints(maxHeight: 420),
                      child: SingleChildScrollView(
                        child: SelectableText(
                          cleaned,
                          style: const TextStyle(fontSize: 13, height: 1.65),
                        ),
                      ),
                    )
                  : ClipRect(
                      child: Align(
                        alignment: Alignment.topCenter,
                        heightFactor: 1,
                        child: SelectableText(
                          cleaned,
                          style: const TextStyle(fontSize: 13, height: 1.65),
                        ),
                      ),
                    ),
            ),

            // 折叠时的渐隐提示，让「下面还有」变得明显。
            if (!expanded)
              Positioned(
                left: 0,
                right: 0,
                bottom: 0,
                height: 22,
                child: IgnorePointer(
                  child: DecoratedBox(
                    decoration: const BoxDecoration(
                      gradient: LinearGradient(
                        begin: Alignment.topCenter,
                        end: Alignment.bottomCenter,
                        colors: [Color(0x00FFFFFF), Color(0xFFFFFFFF)],
                      ),
                    ),
                  ),
                ),
              ),
          ],
        ),

        // 控制条。放在正文下方右对齐，不抢标题行的视觉重心。
        Padding(
          padding: const EdgeInsets.only(top: 2),
          child: Align(
            alignment: Alignment.centerRight,
            child: TextButton.icon(
              onPressed: () {
                setState(() {
                  if (expanded) {
                    _expandedBody.remove(key);
                  } else {
                    _expandedBody.add(key);
                  }
                });
              },
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 30),
                padding: const EdgeInsets.symmetric(horizontal: 6),
                tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                foregroundColor: Colors.black.withValues(alpha: 0.55),
              ),
              icon: Icon(
                expanded ? Icons.unfold_less : Icons.unfold_more,
                size: 14,
              ),
              label: Text(
                expanded
                    ? '收起'
                    : '展开全文 · ${cleaned.characters.length} 字',
                style: const TextStyle(fontSize: 11),
              ),
            ),
          ),
        ),
      ],
    );
  }

  /// 正文折叠阈值（字符数）。超过就折。
  ///
  /// 为什么是 260：手机上一屏正文区大约能放 12–14 行中文，
  /// 按每行 18–20 字算约 240 字。取 260 让「一屏能看完」的内容
  /// 保持完整显示，越过这条线的才折。
  static const _collapseThreshold = 260;

  Widget _thinkingBlock(String modelKey, String reasoning) {
    // 键带轮次，切轮次不串状态。
    final key = _foldKey(modelKey);
    final expanded = _expandedThinking.contains(key);
    final chars = reasoning.characters.length;

    return Padding(
      padding: const EdgeInsets.fromLTRB(12, 8, 12, 0),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          InkWell(
            onTap: () => setState(() {
              if (expanded) {
                _expandedThinking.remove(key);
              } else {
                _expandedThinking.add(key);
              }
            }),
            child: Row(
              children: [
                Icon(
                  expanded ? Icons.expand_less : Icons.expand_more,
                  size: 14,
                  color: Colors.black.withValues(alpha: 0.35),
                ),
                const SizedBox(width: 3),
                Text(
                  '思考过程 $chars 字',
                  style: TextStyle(
                    fontSize: 11,
                    color: Colors.black.withValues(alpha: 0.4),
                  ),
                ),
              ],
            ),
          ),
          if (expanded)
            Container(
              margin: const EdgeInsets.only(top: 5),
              padding: const EdgeInsets.all(9),
              width: double.infinity,
              decoration: BoxDecoration(
                color: Colors.black.withValues(alpha: 0.025),
                borderRadius: BorderRadius.circular(7),
              ),
              child: ConstrutedThinking(
                // 裁判/辩手的思考里 LaTeX 出现得比正文还多
                // （真机数据里全是 $\Delta=1$、$|A \cup B|$ 这类），
                // 不洗的话折叠区一展开就是一屏反斜杠。
                text: cleanMathNotation(reasoning),
                expanded: true,
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildVerdictCard(JudgeVerdict v) {
    final decisionColor = v.isUndecided
        ? const Color(0xFFC0392B)
        : v.decision.contains('部分')
            ? const Color(0xFFB7791F)
            : const Color(0xFF1E8449);

    return Container(
      decoration: BoxDecoration(
        color: Colors.white,
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: decisionColor.withValues(alpha: 0.3), width: 1.4),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          // 标题条
          Container(
            width: double.infinity,
            padding: const EdgeInsets.symmetric(horizontal: 14, vertical: 11),
            decoration: BoxDecoration(
              color: decisionColor.withValues(alpha: 0.07),
              borderRadius: const BorderRadius.vertical(top: Radius.circular(10)),
            ),
            child: Row(
              children: [
                Icon(Icons.gavel, size: 16, color: decisionColor),
                const SizedBox(width: 7),
                const Text(
                  '裁判裁决',
                  style: TextStyle(fontSize: 13, fontWeight: FontWeight.w600),
                ),
                const SizedBox(width: 8),
                StatusBadge(text: v.decision, color: decisionColor),
              ],
            ),
          ),

          Padding(
            padding: const EdgeInsets.all(14),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                // 最终答案
                Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(11),
                  decoration: BoxDecoration(
                    color: Colors.black.withValues(alpha: 0.022),
                    borderRadius: BorderRadius.circular(8),
                  ),
                  child: SelectableText(
                    // 裁判会输出 LaTeX（如 `$25 + 20 - 8 = 37$`），
                    // 本项目是纯文本渲染，不清洗就原样显示那两个 $。
                    // 在渲染层清洗，历史记录也一并修好。
                    cleanMathNotation(v.finalAnswer),
                    style: const TextStyle(
                      fontSize: 13.5,
                      height: 1.6,
                      fontWeight: FontWeight.w500,
                    ),
                  ),
                ),

                if (v.reasoning.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _miniLabel('采信理由'),
                  const SizedBox(height: 4),
                  SelectableText(
                    cleanMathNotation(v.reasoning),
                    style: const TextStyle(fontSize: 12.5, height: 1.6),
                  ),
                ],

                // 未解决的分歧 —— 必须显眼，这是产品的核心价值
                if (v.unresolved.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _miniLabel('未解决的分歧', color: const Color(0xFFB7791F)),
                  const SizedBox(height: 4),
                  for (final u in v.unresolved)
                    _bullet(u, const Color(0xFFB7791F)),
                  const SizedBox(height: 2),
                  Text(
                    '这些是仍需你自己核实的地方。',
                    style: TextStyle(
                      fontSize: 10.5,
                      color: Colors.black.withValues(alpha: 0.4),
                    ),
                  ),
                ],

                // 少数派意见 —— 对冲群体思维的最后一道
                if (v.minority.isNotEmpty) ...[
                  const SizedBox(height: 12),
                  _miniLabel('少数派意见', color: const Color(0xFF7C4DFF)),
                  const SizedBox(height: 4),
                  for (final m in v.minority)
                    _bullet(m, const Color(0xFF5E35B1)),
                ],

                // 提醒
                if (v.caution != null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(10),
                    decoration: BoxDecoration(
                      color: const Color(0xFFC0392B).withValues(alpha: 0.05),
                      borderRadius: BorderRadius.circular(7),
                      border: Border.all(
                        color: const Color(0xFFC0392B).withValues(alpha: 0.18),
                      ),
                    ),
                    child: Row(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const Icon(
                          Icons.warning_amber_rounded,
                          size: 14,
                          color: Color(0xFFC0392B),
                        ),
                        const SizedBox(width: 6),
                        Expanded(
                          child: Text(
                            cleanMathNotation(v.caution!),
                            style: const TextStyle(
                              fontSize: 11.5,
                              color: Color(0xFFC0392B),
                              height: 1.5,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
                ],

                const SizedBox(height: 12),
                ConfidenceBar(value: v.confidence),

                // 裁判存疑时的操作区。
                //
                // 只在「全体存疑」出现，不出现在「部分采信」——后者已经有
                // 可用结论了，再让用户追加轮次是过度索取。
                if (!_running && v.isUndecided) _buildContinueRow(v),
              ],
            ),
          ),
        ],
      ),
    );
  }

  /// 「裁判存疑」下方的操作区：再辩一轮 / 就这样。
  Widget _buildContinueRow(JudgeVerdict v) {
    final reg = ref.watch(registryProvider).valueOrNull;
    final preset = reg?.presetByKey(_state?.presetKey ?? '');
    final limit = preset?.extraRoundsLimit ?? 2;
    final used = _state?.extraRoundsUsed ?? 0;
    final canAdd = used < limit;

    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        const SizedBox(height: 14),
        const Divider(height: 1),
        const SizedBox(height: 11),
        Text(
          canAdd
              ? '已经辩了 ${_state?.rounds.length ?? 0} 轮，裁判仍无法定论。'
                  '可以让它们再互相驳一轮，也可能还是同样的结果。'
              : '已追加 $used 次，达到上限。这类题往往缺材料或缺条件，'
                  '建议补充材料后重新开一场。',
          style: TextStyle(
            fontSize: 11.5,
            height: 1.5,
            color: Colors.black.withValues(alpha: 0.55),
          ),
        ),
        const SizedBox(height: 9),
        Row(
          children: [
            if (canAdd)
              FilledButton.icon(
                onPressed: _addOneRound,
                icon: const Icon(Icons.refresh, size: 16),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
                label: const Text('再辩一轮'),
              )
            else
              // 达上限时保留按钮形状但禁用，避免布局跳动，
              // 也让用户明确看到「这个功能存在，只是用完了」。
              FilledButton.icon(
                onPressed: null,
                icon: const Icon(Icons.refresh, size: 16),
                style: FilledButton.styleFrom(
                  minimumSize: const Size(0, 34),
                  padding: const EdgeInsets.symmetric(horizontal: 14),
                  textStyle: const TextStyle(fontSize: 12.5),
                ),
                label: const Text('已达追加上限'),
              ),
            const SizedBox(width: 8),
            TextButton(
              onPressed: null,
              style: TextButton.styleFrom(
                minimumSize: const Size(0, 34),
                padding: const EdgeInsets.symmetric(horizontal: 10),
                textStyle: const TextStyle(fontSize: 12.5),
              ),
              child: const Text('就这样'),
            ),
          ],
        ),
      ],
    );
  }

  Widget _miniLabel(String text, {Color? color}) {
    return Text(
      text,
      style: TextStyle(
        fontSize: 11,
        fontWeight: FontWeight.w600,
        color: color ?? Colors.black.withValues(alpha: 0.55),
      ),
    );
  }

  Widget _bullet(String text, Color color) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 3),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Container(
              width: 3.5,
              height: 3.5,
              decoration: BoxDecoration(
                color: color.withValues(alpha: 0.6),
                shape: BoxShape.circle,
              ),
            ),
          ),
          const SizedBox(width: 7),
          Expanded(
            child: SelectableText(
              // 分歧和少数派意见同样是裁判写的，同样可能带 LaTeX。
              // 放在这里清洗而不是每个调用点各写一遍，
              // 以后新增一类「裁判写的条目」自动就被覆盖到了。
              cleanMathNotation(text),
              style: const TextStyle(fontSize: 12.5, height: 1.55),
            ),
          ),
        ],
      ),
    );
  }
}

/// 思考文本显示（限制高度 + 可滚动）。
class ConstrutedThinking extends StatelessWidget {
  const ConstrutedThinking({
    super.key,
    required this.text,
    this.expanded = false,
  });

  final String text;
  final bool expanded;

  @override
  Widget build(BuildContext context) {
    // 展开时给足高度。原来固定 240，思考模型动辄几千字，
    // 展开后只能看到开头一小段又得在里面滚，很不像"展开了"。
    // 现在按内容估算：每行约 20 字、行高 1.55、字号 11.5，
    // 30 行以内完整铺开，超过再内部滚动。
    final estLines = (text.characters.length / 20).ceil();
    final estHeight = (estLines * 11.5 * 1.55).clamp(0.0, 540.0);

    return ConstrainedBox(
      constraints: BoxConstraints(maxHeight: expanded ? estHeight : 0),
      child: SingleChildScrollView(
        child: Text(
          text,
          style: TextStyle(
            fontSize: 11.5,
            height: 1.55,
            color: Colors.black.withValues(alpha: 0.5),
          ),
        ),
      ),
    );
  }
}
