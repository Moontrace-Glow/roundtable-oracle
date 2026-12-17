/// 辩论编排引擎。
///
/// **这是整个 App 的心脏。** 它不关心「哪个模型」，只关心「哪个角色」。
///
/// 一次完整辩论的流程：
///
///   ┌─────────────────────────────────────────┐
///   │ Round 0：独立作答（并行，互不可见）      │
///   │   席位A ─┐                               │
///   │   席位B ─┼─ 同时发，谁也不看谁          │
///   │   席位C ─┤                               │
///   │   席位D ─┘                               │
///   └───────────────┬─────────────────────────┘
///                   ↓ 全部完成才进入下一阶段（这是硬约束）
///   ┌───────────────▼─────────────────────────┐
///   │ codeGate：代码先判一次收敛               │
///   │   若所有 stance 一致且答案相同 → 跳过裁判│
///   └───────────────┬─────────────────────────┘
///                   ↓ 未收敛
///   ┌───────────────▼─────────────────────────┐
///   │ Round 1..N：互评（并行，匿名化）        │
///   │   每个席位拿到「题目 + 自己上轮 + 匿名他人」│
///   └───────────────┬─────────────────────────┘
///                   ↓
///   ┌───────────────▼─────────────────────────┐
///   │ 裁判裁决（不重跑辩论，只出报告）        │
///   └─────────────────────────────────────────┘
///
/// 关键设计决策：
/// 1. **并行而非串行**：四席串行要 4 倍时间，还容易撞超时。
/// 2. **失败隔离**：某席挂了不影响其他席，也不中断整场。
/// 3. **代码优先判收敛**：能省一次裁判调用。
/// 4. **用量在引擎层结算**：只有这里同时握着 adapter 和 UsageChunk。
///    放到 UI 层汇总，等于让每个调用点各写一遍统计逻辑。
library;

import 'dart:async';

import '../../core/error/llm_exception.dart';
import '../../core/llm/adapter.dart';
import '../../core/llm/types.dart';
import '../../core/ratelimit/rate_limiter.dart';
import '../model/debate_state.dart';
import 'prompts.dart';
import 'run_token.dart';

/// 事件流：UI 靠它实时更新界面。
sealed class DebateEvent {
  const DebateEvent();
}

/// 某席位开始生成。
class SeatStarted extends DebateEvent {
  const SeatStarted(this.modelKey, this.round);
  final String modelKey;
  final int round;
}

/// 某席位吐出一段内容。
class SeatDelta extends DebateEvent {
  const SeatDelta(this.modelKey, this.round, this.text, {this.isReasoning = false});
  final String modelKey;
  final int round;
  final String text;

  /// 是思考过程还是正文。UI 上思考折叠显示。
  final bool isReasoning;
}

/// 某席位完成。
class SeatFinished extends DebateEvent {
  const SeatFinished(this.modelKey, this.round, this.answer);
  final String modelKey;
  final int round;
  final SeatAnswer answer;
}

/// 某席位失败（不影响其他席位）。
class SeatFailed extends DebateEvent {
  const SeatFailed(this.modelKey, this.round, this.exception);
  final String modelKey;
  final int round;
  final LlmException exception;
}

/// 某席位在重试前告知原因。
///
/// 为什么要把「重试」暴露出来：如果悄悄重来一遍，用户只会看到
/// 某张卡片的内容突然清空、又开始重写，会以为 App 出了问题。
/// 写清楚「撞限速了，2 秒后重试」比装作没发生有用得多。
class SeatRetrying extends DebateEvent {
  const SeatRetrying(this.modelKey, this.round, this.reason);
  final String modelKey;
  final int round;
  final String reason;
}

/// 一次调用的用量结算（token 数）。
///
/// **这是用量的唯一来源。** 早先 `UsageChunk` 在适配层算出来后
/// 被直接丢掉了，导致会话的 token 统计恒为 0。
class UsageReported extends DebateEvent {
  const UsageReported({
    required this.modelKey,
    required this.inputTokens,
    required this.outputTokens,
  });

  final String modelKey;
  final int inputTokens;
  final int outputTokens;
}

/// 进入新一轮。
class RoundStarted extends DebateEvent {
  const RoundStarted(this.round, this.kind);
  final int round;
  final String kind; // 'independent' | 'review'
}

/// 代码判定收敛，跳过后续轮次。
class ConvergedEarly extends DebateEvent {
  const ConvergedEarly(this.reason);
  final String reason;
}

/// 用户点了「停止」，编排器在下一个检查点退出了。
///
/// 为什么不直接用 DebateFailed 表达：停止不是失败。
/// 混用会让会话被标成红色「失败」，而用户其实拿到了前两轮的完整结果，
/// 只是不想要后面几轮了。两者在首页卡片上的显示必须不同。
class RunCancelled extends DebateEvent {
  const RunCancelled(this.reason);
  final String reason;
}

/// 裁判开始 / 完成。
class JudgeStarted extends DebateEvent {
  const JudgeStarted();
}

class JudgeFinished extends DebateEvent {
  const JudgeFinished(this.verdict);
  final JudgeVerdict verdict;
}

/// 整场结束。
class DebateCompleted extends DebateEvent {
  const DebateCompleted(this.state);
  final DebateState state;
}

/// 整场失败（无法恢复的错误，如密钥无效）。
class DebateFailed extends DebateEvent {
  const DebateFailed(this.exception);
  final LlmException exception;
}

/// 适配器工厂：由上层注入，把「模型配置 + 密钥」变成可用的 adapter。
///
/// 为什么返回 Future：密钥存在 Android Keystore 里，读取是异步的
/// （跨平台通道调用）。底层还做了一层内存缓存，所以实际只有第一次
/// 读盘，后续都是同步返回。
///
/// 为什么密钥要参数化而不是写死在工厂里：
/// 密钥是运行时从安全存储取的，不能编译进代码；
/// 而且「只换裁判重出报告」可能需要用不同的 keyRef。
typedef AdapterFactory = Future<LlmAdapter> Function(
  ModelConfig config, {
  String? apiKeyOverride,
});

/// 编排引擎。
class DebateOrchestrator {
  DebateOrchestrator({
    required this.adapterFactory,
    required this.maxRounds,
    this.parser = const AnswerParser(),
    this.limiter,
    this.maxAttempts = 3,
    this.token,
  });

  final AdapterFactory adapterFactory;
  final int maxRounds;
  final AnswerParser parser;

  /// 取消开关。为 null 表示不可取消（测试与「跑完为止」的场景）。
  ///
  /// 为什么允许为 null 而不是要求必传：很多测试只想验证编排逻辑，
  /// 强迫它们构造一个永远不取消的令牌纯属噪音。
  final RunToken? token;

  /// 全局限速器。所有模型共用一把钥匙，所以必须按 keyRef 全局排。
  ///
  /// 允许为 null 是为了让测试能跑纯逻辑（不需要限速）。
  /// App 里永远传真的进来（见 debate_page）。
  final KeyRateLimiter? limiter;

  /// 单个席位最多尝试几次（含首次）。
  ///
  /// 3 次是个折中：429 和网络抖动通常在 2 次内恢复，
  /// 再多就是在浪费用户等的时间——反正退避到后面也是几十秒。
  final int maxAttempts;

  /// maxTokens 翻倍重试的上限。
  ///
  /// 为什么不无限翻：翻到 32k 还是空，说明问题不在 max_tokens 上限，
  /// 继续翻只是把一次失败拖成几次失败，用户的等待时间全浪费了。
  static const _maxTokensCap = 16384;

  /// 跑一整场辩论。
  ///
  /// 返回事件流。调用方通过监听流来更新 UI 和落库。
  /// **流会在整场结束后关闭**，中途出错会发 DebateFailed 然后关闭。
  Stream<DebateEvent> run(DebateState initialState) async* {
    var state = initialState;

    try {
      for (var round = 0; round < maxRounds; round++) {
        // 取消检查点之一：每轮开始前。
        // 放在这里而不是只在席位循环里，是因为「轮与轮之间」正是用户
        // 最可能按停止的时刻（刚看完一轮结果、还没开始下一轮）。
        if (_isCancelled) {
          yield const RunCancelled('已在下轮开始前停止');
          return;
        }

        final isIndependent = round == 0;
        state = state.withRoundStarted(round);

        final results = <String, SeatAnswer>{};
        final errors = <String, LlmException>{};

        // 发出 RoundStarted + 本轮全部席位事件。
        await for (final ev
            in _roundFlow(state, round, isIndependent, results, errors)) {
          yield ev;
        }

        final seatAnswers = _collectSeats(state, results, errors);
        state = state.withRoundAnswers(round, seatAnswers);

        // 全军覆没：直接失败，别浪费时间跑裁判。
        //
        // 但「全军覆没」有两种，必须分开：用户按了停止时，各席位是
        // 主动提前返回的，一席结果都没有——此时报 DebateFailed 会让
        // 卡片变红并写「所有模型都失败」，而用户明明是自己按停的。
        // 所以先看取没取消，取消就只能报停止。
        final successCount = seatAnswers.where((a) => !a.failed).length;
        if (successCount == 0) {
          if (_isCancelled) {
            yield const RunCancelled('已停止');
            return;
          }
          final firstErr = errors.values.firstOrNull;
          yield DebateFailed(firstErr ??
              LlmException(
                kind: LlmErrorKind.unknown,
                message: '本轮所有模型都失败了',
              ));
          return;
        }

        // ---- 代码闸门：先判一次收敛 ----
        // 只要能确定收敛，就省掉后面所有轮次和一次裁判调用。
        if (!isIndependent) {
          final gate = ConvergentGate.check(seatAnswers);
          if (gate.converged) {
            yield ConvergedEarly(gate.reason);
            break;
          }
        }
      }

      // ---- 裁判裁决 ----
      if (_isCancelled) {
        yield const RunCancelled('已在裁决前停止');
        return;
      }
      yield const JudgeStarted();
      final judged = await _judge(state);
      // 裁判也有用量，一并上报，否则总 token 统计会偏小。
      if (judged.usage != null) yield judged.usage!;
      final verdict = judged.verdict;
      state = state.withVerdict(verdict);
      yield JudgeFinished(verdict);

      yield DebateCompleted(state);
    } on LlmException catch (e) {
      yield DebateFailed(e);
    } catch (e) {
      yield DebateFailed(LlmException(
        kind: LlmErrorKind.unknown,
        message: '编排异常：$e',
      ));
    }
  }

  /// 在已有会话上**追加一轮**互评，然后重新裁决。
  ///
  /// 用途：裁判判了「全体存疑」，用户点了「再辩一轮」。
  ///
  /// 为什么不复用 [run]：`run` 固定从 round 0 开始，且把 round 0 当作
  /// 「独立作答（互不可见）」。追加轮必须从已有最大轮次 +1 接上，并且
  /// **一定**是互评——此时各席位已经看过彼此的上一轮，再让它们「独立」
  /// 毫无意义。硬塞进 run 会让这个判断失效。
  ///
  /// 与 run 的两处差异：
  /// 1. 不重跑历史轮次，只跑新的一轮；
  /// 2. 新轮若被代码闸门判为收敛，会发一个 [ConvergedEarly] 给界面看，
  ///    但**仍然叫裁判**——用户点「再辩一轮」要的是裁决，不是技术信号。
  Stream<DebateEvent> continueOneRound(DebateState state) async* {
    try {
      final nextRound = state.rounds.isEmpty
          ? 0
          : state.rounds.keys.reduce((a, b) => a > b ? a : b) + 1;

      if (_isCancelled) {
        yield const RunCancelled('已停止');
        return;
      }

      var s = state.withRoundStarted(nextRound);
      final results = <String, SeatAnswer>{};
      final errors = <String, LlmException>{};

      // kind 固定 'review'：追加轮没有「独立作答」这种形态。
      await for (final ev in _roundFlow(s, nextRound, false, results, errors)) {
        yield ev;
      }

      final seatAnswers = _collectSeats(s, results, errors);
      s = s.withRoundAnswers(nextRound, seatAnswers);

      final successCount = seatAnswers.where((a) => !a.failed).length;
      if (successCount == 0) {
        // 同 run 里的分支：用户按了停止就别报「所有模型都失败」。
        if (_isCancelled) {
          yield const RunCancelled('已停止');
          return;
        }
        final firstErr = errors.values.firstOrNull;
        yield DebateFailed(firstErr ??
            LlmException(
              kind: LlmErrorKind.unknown,
              message: '本轮所有模型都失败了',
            ));
        return;
      }

      // 追加轮里检测到收敛，仍然要叫裁判——用户点「再辩一轮」是为了要一个
      // 裁决，不是为了要一个「他们自己吵完了」的技术信号。这里发
      // ConvergedEarly 只是把这个信号留给 UI 显示，并不跳过裁判调用
      // （想让裁判缺席时也能拼出裁决，那是另一件事）。
      final gate = ConvergentGate.check(seatAnswers);
      if (gate.converged) {
        yield ConvergedEarly(gate.reason);
      }

      if (_isCancelled) {
        yield const RunCancelled('已在裁决前停止');
        return;
      }
      yield const JudgeStarted();
      final judged = await _judge(s);
      if (judged.usage != null) yield judged.usage!;
      s = s.withVerdict(judged.verdict);
      yield JudgeFinished(judged.verdict);

      yield DebateCompleted(s);
    } on LlmException catch (e) {
      yield DebateFailed(e);
    } catch (e) {
      yield DebateFailed(LlmException(
        kind: LlmErrorKind.unknown,
        message: '编排异常：$e',
      ));
    }
  }

  /// 跑一轮的全部席位事件（含开场的 RoundStarted）。
  ///
  /// 抽出来是为了让 [run] 与 [continueOneRound] 共用同一份收集逻辑。
  /// 早先两处各写一遍的话，任何一边改了「怎么合并结果」都会悄悄不一致，
  /// 而这种差异只在追加轮里出现，平时根本测不到。
  ///
  /// 结果通过 [results]/[errors] 这两个可变容器带回去——
  /// `async*` 不能有返回值，这是唯一干净的传法。
  Stream<DebateEvent> _roundFlow(
    DebateState state,
    int round,
    bool isIndependent,
    Map<String, SeatAnswer> results,
    Map<String, LlmException> errors,
  ) async* {
    yield RoundStarted(round, isIndependent ? 'independent' : 'review');

    await for (final ev in _runRoundParallel(state, round, isIndependent)) {
      yield ev;
      if (ev is SeatFinished) {
        results[ev.modelKey] = ev.answer;
      } else if (ev is SeatFailed) {
        errors[ev.modelKey] = ev.exception;
      }
    }
  }

  /// 把本轮收集到的结果补成完整席位列表（失败的用占位符，保持结构完整）。
  List<SeatAnswer> _collectSeats(
    DebateState state,
    Map<String, SeatAnswer> results,
    Map<String, LlmException> errors,
  ) {
    final out = <SeatAnswer>[];
    for (final member in state.members) {
      final ok = results[member.modelKey];
      if (ok != null) {
        out.add(ok);
      } else {
        final err = errors[member.modelKey];
        out.add(SeatAnswer(
          label: member.label,
          displayName: member.displayName,
          modelKey: member.modelKey,
          content: '',
          failed: true,
          errorMessage: err?.message ?? '未返回结果',
        ));
      }
    }
    return out;
  }

  /// 是否已被要求停止。
  bool get _isCancelled => token?.isCancelled ?? false;

  /// 并行跑一轮的所有席位。
  Stream<DebateEvent> _runRoundParallel(
    DebateState state,
    int round,
    bool isIndependent,
  ) async* {
    final controller = StreamController<DebateEvent>();
    var pending = state.members.length;

    for (final member in state.members) {
      // 每个席位独立跑，互不等待。
      unawaited(_runSeat(
        state: state,
        member: member,
        round: round,
        isIndependent: isIndependent,
        emit: controller.add,
      ).then((_) {
        pending--;
        if (pending == 0 && !controller.isClosed) {
          controller.close();
        }
      }));
    }

    if (pending == 0 && !controller.isClosed) controller.close();

    yield* controller.stream;
  }

  /// 跑单个席位。
  Future<void> _runSeat({
    required DebateState state,
    required DebateMember member,
    required int round,
    required bool isIndependent,
    required void Function(DebateEvent) emit,
  }) async {
    try {
      final cfg = state.configFor(member.modelKey);
      final keyRef = cfg.auth.keyRef ?? cfg.key;
      final adapter = await adapterFactory(cfg);

      // 组装输入。
      final LlmMessage userMsg;
      if (isIndependent) {
        userMsg = IndependentPrompt.userMessage(
          question: state.question,
          seatIndex: state.members.indexOf(member),
          knowledge: state.knowledge,
        );
      } else {
        // 互评：给「自己上轮答案 + 匿名化的他人答案」。
        final prev = state.answerOf(member.modelKey, round - 1);
        final others = state.otherAnswers(round - 1, exclude: member.modelKey);
        userMsg = ReviewPrompt.userMessage(
          question: state.question,
          myPreviousAnswer: prev?.content ?? '',
          othersAnswers: others,
          round: round,
          knowledge: state.knowledge,
        );
      }

      final systemMsg = LlmMessage.text(
        LlmRole.system,
        isIndependent ? IndependentPrompt.system : ReviewPrompt.system,
      );

      emit(SeatStarted(member.modelKey, round));

      final buf = StringBuffer();
      final rbuf = StringBuffer();

      // 空正文重试时会把它翻倍，所以要是可变的。
      var maxTokens = state.maxTokensFor(member.modelKey) ?? 4096;

      var inTok = 0;
      var outTok = 0;
      LlmException? lastError;

      // 重试循环：限速等待、429 退避、空正文翻倍，收在同一处。
      //
      // 为什么合并而不是各写一遍：这几种失败的处理骨架完全一样——
      // 等一会儿、把请求放大一点、再发一次。分散写会互相覆盖，
      // 而且每加一种失败类型就要复制一遍缓冲区清理逻辑。
      final delays = backoff(attempts: maxAttempts).toList();
      var attempt = 0;

      while (true) {
        attempt++;

        // 取消检查点之二：每一次真正发请求之前。
        // 这是最要紧的一处——重试循环会连发好几次，若这里不查，
        // 用户按下停止后重试链还会把同一席再打两三遍。
        if (_isCancelled) return;

        final request = LlmRequest(
          messages: [systemMsg, userMsg],
          temperature: state.temperatureFor(member.modelKey),
          maxTokens: maxTokens,
          stream: true,
          extra: const {
            // 辩手要思考：解题需要推理，这一步不能省。
            // 但摘要官和裁判可以关掉（由各自的调用处指定）。
            'thinking': true,
          },
        );

        try {
          // 限速闸门。等超过 2 秒才提示，否则每次都要闪一下反而吵。
          final waited = await limiter?.acquire(keyRef);
          if (waited != null && waited > const Duration(seconds: 2)) {
            emit(SeatRetrying(
              member.modelKey,
              round,
              '限速排队 ${waited.inSeconds} 秒…',
            ));
          }

          await _streamAttempt(
            adapter: adapter,
            request: request,
            modelKey: member.modelKey,
            round: round,
            buf: buf,
            rbuf: rbuf,
            emit: emit,
            onUsage: (i, o) {
              inTok = i;
              outTok = o;
            },
          );

          lastError = null;
          break; // 成功
        } on LlmException catch (e) {
          lastError = e;

          // 撞 429：让整把钥匙冷静一下。
          // 配额是共享的，只让这一席等没意义——其他三席照样会撞上。
          if (e.kind == LlmErrorKind.rateLimited) {
            limiter?.penalize(keyRef);
          }

          if (!e.isRetryable || attempt >= maxAttempts) break;

          // 空正文 → 翻倍 maxTokens 再试。
          // 实测：思考 token 吃光配额时上游不报错、静默返回空白，
          // 只有 finish_reason=length。翻倍是唯一有效的补救。
          if (e.kind == LlmErrorKind.emptyContent &&
              maxTokens < _maxTokensCap) {
            maxTokens = maxTokens * 2 > _maxTokensCap
                ? _maxTokensCap
                : maxTokens * 2;
          }

          // 撤回已吐出的内容。
          // 不撤的话重试会让同一段文字在界面上出现两遍：
          // 重发 SeatStarted，UI 收到它就清空该席位的实时缓冲。
          buf.clear();
          rbuf.clear();
          inTok = 0;
          outTok = 0;
          emit(SeatStarted(member.modelKey, round));
          emit(SeatRetrying(
            member.modelKey,
            round,
            '${_reasonText(e)}，第 ${attempt + 1} 次尝试…',
          ));

          await Future<void>.delayed(delays[attempt - 1]);
        }
      }

      if (lastError != null) {
        emit(SeatFailed(member.modelKey, round, lastError));
        emit(SeatFinished(
          member.modelKey,
          round,
          SeatAnswer(
            label: member.label,
            displayName: member.displayName,
            modelKey: member.modelKey,
            content: '',
            failed: true,
            errorMessage: lastError.message,
          ),
        ));
        return;
      }

      // ---- 上报用量 ----
      // 这里上报而不是在 UI 层猜：只有引擎直接握着流式返回的 UsageChunk。
      if (inTok > 0 || outTok > 0) {
        emit(UsageReported(
          modelKey: member.modelKey,
          inputTokens: inTok,
          outputTokens: outTok,
        ));
      }

      // 解析结构化输出。
      final parsed = parser.parse(
        buf.toString(),
        isReview: !isIndependent,
      );

      emit(SeatFinished(
        member.modelKey,
        round,
        SeatAnswer(
          label: member.label,
          displayName: member.displayName,
          modelKey: member.modelKey,
          content: buf.toString(),
          reasoning: rbuf.toString(),
          stance: parsed.stance,
          confidence: parsed.confidence,
        ),
      ));
    } on LlmException catch (e) {
      emit(SeatFailed(member.modelKey, round, e));
      emit(SeatFinished(
        member.modelKey,
        round,
        SeatAnswer(
          label: member.label,
          displayName: member.displayName,
          modelKey: member.modelKey,
          content: '',
          failed: true,
          errorMessage: e.message,
        ),
      ));
    } catch (e) {
      final ex = LlmException(
        kind: LlmErrorKind.unknown,
        message: e.toString(),
        modelKey: member.modelKey,
      );
      emit(SeatFailed(member.modelKey, round, ex));
      emit(SeatFinished(
        member.modelKey,
        round,
        SeatAnswer(
          label: member.label,
          displayName: member.displayName,
          modelKey: member.modelKey,
          content: '',
          failed: true,
          errorMessage: ex.message,
        ),
      ));
    }
  }

  /// 一次流式尝试。
  ///
  /// 缓冲区由调用方持有（不在这里新建）：重试时要由调用方决定
  /// 是保留已收内容还是清空重来，这个判断不属于单次尝试。
  Future<void> _streamAttempt({
    required LlmAdapter adapter,
    required LlmRequest request,
    required String modelKey,
    required int round,
    required StringBuffer buf,
    required StringBuffer rbuf,
    required void Function(DebateEvent) emit,
    required void Function(int inTok, int outTok) onUsage,
  }) async {
    await for (final chunk in adapter.chatStream(request)) {
      if (chunk is TextDelta) {
        buf.write(chunk.text);
        emit(SeatDelta(modelKey, round, chunk.text));
      } else if (chunk is ReasoningDelta) {
        rbuf.write(chunk.text);
        emit(SeatDelta(modelKey, round, chunk.text, isReasoning: true));
      } else if (chunk is UsageChunk) {
        onUsage(chunk.inputTokens, chunk.outputTokens);
      } else if (chunk is DoneChunk) {
        break;
      }
    }
  }

  /// 裁判裁决。
  ///
  /// **注意：这里不重跑辩论。** 所以「只换裁判重出报告」只需改 state.judgeKey
  /// 再调一次这个方法，只需一次非流式调用的开销。
  ///
  /// 返回裁决 + 用量。为什么返回记录而不是直接 emit：
  /// 这是异步生成器之外的方法，拿不到 yield。让它把结果交回去，
  /// 由 run() 决定先发哪条事件。
  Future<({JudgeVerdict verdict, UsageReported? usage})> _judge(
    DebateState state,
  ) async {
    final cfg = state.configFor(state.judgeKey);
    final keyRef = cfg.auth.keyRef ?? cfg.key;
    final adapter = await adapterFactory(cfg);

    final divergences = state.detectDivergences();
    final msg = JudgePrompt.userMessage(
      question: state.question,
      rounds: _condenseRounds(state.roundRecords),
      unresolvedDivergences: divergences,
      knowledge: state.knowledge,
    );

    final request = LlmRequest(
      messages: [
        LlmMessage.text(LlmRole.system, JudgePrompt.system),
        msg,
      ],
      temperature: 0.2, // 裁判要稳定，不要发挥
      maxTokens: 4096,
      stream: false,
      extra: const {
        // 裁判可以关思考以缩短耗时（实测总 token 从 ~1000 降到个位数）。
        // 若模型强制思考，该参数会被忽略，无害。
        'thinking': false,
      },
    );

    // 裁判同样会撞 429 和 5xx，必须一起退避。
    // 区别在于裁判不流式、不往界面吐字，所以重试比辩手安全得多：
    // 没有「已经显示出去的文字要撤回」这个问题。
    final delays = backoff(attempts: maxAttempts).toList();
    var attempt = 0;
    LlmException? lastError;
    LlmResult? result;

    while (true) {
      attempt++;
      try {
        await limiter?.acquire(keyRef);
        result = await adapter.chat(request);
        lastError = null;
        break;
      } on LlmException catch (e) {
        lastError = e;
        if (e.kind == LlmErrorKind.rateLimited) {
          limiter?.penalize(keyRef);
        }
        if (!e.isRetryable || attempt >= maxAttempts) break;
        await Future<void>.delayed(delays[attempt - 1]);
      }
    }

    if (result == null) {
      throw lastError ??
          LlmException(
            kind: LlmErrorKind.unknown,
            message: '裁判未返回结果',
          );
    }

    // 补上裁判模型 key。之前这里没填，导致「只换裁判重出报告」时
    // 无法对比「这份报告是谁出的」。
    final verdict = parser.parseVerdict(result.text).withJudge(state.judgeKey);

    final usage = (result.inputTokens > 0 || result.outputTokens > 0)
        ? UsageReported(
            modelKey: state.judgeKey,
            inputTokens: result.inputTokens,
            outputTokens: result.outputTokens,
          )
        : null;

    return (verdict: verdict, usage: usage);
  }

  /// 给裁判看的轮次记录：**最近两轮全文，更早的只留结论行**。
  ///
  /// 为什么必须收口：裁判的 `maxTokens` 只有 4096，而输入是按轮次线性增长的。
  /// 2 轮时 8 份答案约 6k tokens；4 轮变 16 份约 12k，加上知识库很容易顶到
  /// 上下文上限。**输入越长，裁决质量越差**——这正好和「多辩一轮求更好结论」
  /// 的初衷相反。所以轮次一多就必须压缩，否则第 3、4 轮的裁决可能比第 2 轮还糟。
  ///
  /// 为什么保留「最近两轮」而不是「最后一轮」：
  /// 分歧通常发生在相邻两轮之间（谁被谁说服、谁改了口）。只看最后一轮，
  /// 裁判看不到「上一轮 A 说 42、这一轮改说 43」这个关键变化。
  ///
  /// 为什么更早的轮次不是全丢：早期轮次常含最初的推导路径，全丢可能让裁判
  /// 无法判断某个结论是怎么来的。保留每席的结论行（一行）代价极低。
  List<RoundRecord> _condenseRounds(List<RoundRecord> all) {
    // 两轮及以内：原样给，别做任何裁剪——常规场景不该有任何行为变化。
    if (all.length <= 2) return all;

    final recent = all.sublist(all.length - 2);
    final earlier = all.sublist(0, all.length - 2);

    // 早期轮次压成「轮号 + 每席结论行」的伪记录，混在序列最前面。
    // 用 displayName 前缀标注「已压缩」，避免裁判误以为这就是全文。
    final condensed = <SeatAnswer>[];
    for (final r in earlier) {
      for (final a in r.answers) {
        if (a.failed) continue;
        final conclusion = parser.extractConclusion(a.content);
        condensed.add(SeatAnswer(
          label: a.label,
          displayName: '${a.displayName} · 第${r.index}轮摘要',
          modelKey: a.modelKey,
          content: conclusion.isEmpty
              // 解析不出结论时给一句实话，而不是塞全文——
              // 塞全文就白压缩了，而这个席位在本轮的价值也就仅此而已。
              ? '（该轮结论无法解析，仅记录其存在）'
              : conclusion,
        ));
      }
    }

    return [
      RoundRecord(index: -1, answers: condensed),
      ...recent,
    ];
  }

  /// 把错误翻译成一句人话，用在「重试中」提示里。
  static String _reasonText(LlmException e) => switch (e.kind) {
        LlmErrorKind.rateLimited => '请求太密集',
        LlmErrorKind.serverError => '网关临时异常',
        LlmErrorKind.network => '网络抖动',
        LlmErrorKind.emptyContent => '输出被思考占满（max_tokens 不足）',
        LlmErrorKind.thinkingNotSupported => '该模型不支持关思考',
        _ => e.message,
      };
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull => isEmpty ? null : first;
}
