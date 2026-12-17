/// 会话的磁盘持久化（JSON 文件）。
///
/// **为什么不直接用 Drift**：Drift 要先写表结构、跑 build_runner 代码生成、
/// 再做迁移。当前阶段的数据量是「几场到几十场讨论」，一个 JSON 文件足够。
/// 用 JSON 能在一个小时内把「杀掉 App 历史不丢」这件事做成。
/// 接口与 `DebateRepository` 解耦，将来换 Drift 只替换这个文件的实现。
///
/// **为什么放应用私有目录**：`getApplicationSupportDirectory()` 在
/// Android 上对应 `/data/data/<pkg>/files/`，其他 App 读不到，
/// 卸载即清除。不要用外部存储，那份 JSON 里有完整的题目和答案。
///
/// **为什么不存密钥**：密钥只走 `SecretStore`（Android Keystore）。
/// 这里存的是会话内容，和密钥完全隔离。
library;

import 'dart:convert';
import 'dart:io';

import 'package:path_provider/path_provider.dart';

import '../model/debate_state.dart';
import '../model/knowledge_base.dart';
import '../orchestrator/prompts.dart';

/// 一个会话的完整可存储形态。
class StoredConversation {
  const StoredConversation({
    required this.id,
    required this.createdAt,
    required this.state,
    this.tokensIn = 0,
    this.tokensOut = 0,
  });

  final String id;
  final DateTime createdAt;
  final DebateState state;
  final int tokensIn;
  final int tokensOut;
}

/// JSON 文件存储。
class ConversationStore {
  ConversationStore();

  static const _fileName = 'conversations.json';

  /// 当前格式版本。以后改结构时靠它做迁移。
  static const _schemaVersion = 1;

  File? _cached;
  Future<File> _file() async {
    final cached = _cached;
    if (cached != null) return cached;
    final dir = await getApplicationSupportDirectory();
    final f = File('${dir.path}/$_fileName');
    _cached = f;
    return f;
  }

  /// 读全部。文件不存在或损坏都返回空列表，不抛异常——
  /// **存储层坏了不能导致 App 打不开**，这是原则。
  Future<List<StoredConversation>> load() async {
    try {
      final f = await _file();
      if (!await f.exists()) return const [];
      final text = await f.readAsString();
      if (text.trim().isEmpty) return const [];

      final root = jsonDecode(text);
      if (root is! Map) return const [];
      final list = root['conversations'];
      if (list is! List) return const [];

      final out = <StoredConversation>[];
      for (final e in list) {
        if (e is! Map) continue;
        try {
          out.add(_decodeOne(e.cast<String, dynamic>()));
        } catch (_) {
          // 单条坏了就跳过它，不要连累其他场次。
          continue;
        }
      }
      return out;
    } catch (_) {
      return const [];
    }
  }

  /// 写全部（全量覆盖）。先写临时文件再 rename，避免写一半断电留下半截 JSON。
  Future<void> save(List<StoredConversation> items) async {
    final f = await _file();
    final payload = {
      'schemaVersion': _schemaVersion,
      'savedAt': DateTime.now().toIso8601String(),
      'conversations': items.map(_encodeOne).toList(),
    };

    final tmp = File('${f.path}.tmp');
    await tmp.writeAsString(
      jsonEncode(payload),
      flush: true,
    );
    await tmp.rename(f.path);
  }

  Future<void> clear() async {
    final f = await _file();
    if (await f.exists()) await f.delete();
  }

  // ── 序列化 ────────────────────────────────────────────────

  Map<String, dynamic> _encodeOne(StoredConversation c) {
    final s = c.state;
    return {
      'id': c.id,
      'createdAt': c.createdAt.toIso8601String(),
      'tokensIn': c.tokensIn,
      'tokensOut': c.tokensOut,
      'state': {
        'question': s.question,
        'presetKey': s.presetKey,
        'judgeKey': s.judgeKey,
        'maxRounds': s.maxRounds,
        'currentRound': s.currentRound,
        // 追加轮计数。老文件里没这个字段，读回来按 0 处理，
        // 所以历史会话不会因为新增字段而解析失败。
        'extraRoundsUsed': s.extraRoundsUsed,
        'status': s.status.name,
        'startedAt': s.startedAt?.toIso8601String(),
        'finishedAt': s.finishedAt?.toIso8601String(),
        'members': s.members
            .map((m) => {
                  'modelKey': m.modelKey,
                  'displayName': m.displayName,
                  'label': m.label,
                })
            .toList(),
        // modelConfigs 不存：它是「当时用的什么配置」，重新加载注册表即可，
        // 且里面的字段比会话本身更易变。历史只保留「谁说了什么」。
        'rounds': s.rounds.map(
          (k, v) => MapEntry(
            k.toString(),
            v.map(_encodeAnswer).toList(),
          ),
        ),
        'verdict': s.verdict == null ? null : _encodeVerdict(s.verdict!),
        // 知识库随会话落盘。
        // 理由：同一道题，带材料和没带材料跑出来的结果可能不一样。
        // 回看历史时不显示当时依据什么，用户就没法解释这个差异。
        'knowledge': s.knowledge == null || !s.knowledge!.isUsable
            ? null
            : {
                'title': s.knowledge!.title,
                'content': s.knowledge!.content,
              },
      },
    };
  }

  Map<String, dynamic> _encodeAnswer(SeatAnswer a) => {
        'label': a.label,
        'displayName': a.displayName,
        'modelKey': a.modelKey,
        'content': a.content,
        'reasoning': a.reasoning,
        'stance': a.stance,
        'confidence': a.confidence,
        'failed': a.failed,
        'errorMessage': a.errorMessage,
      };

  Map<String, dynamic> _encodeVerdict(JudgeVerdict v) => {
        'decision': v.decision,
        'finalAnswer': v.finalAnswer,
        'reasoning': v.reasoning,
        'unresolved': v.unresolved,
        'minority': v.minority,
        'confidence': v.confidence,
        'caution': v.caution,
        'raw': v.raw,
        'judgeModelKey': v.judgeModelKey,
      };

  StoredConversation _decodeOne(Map<String, dynamic> m) {
    final st = (m['state'] as Map).cast<String, dynamic>();

    final members = <DebateMember>[];
    for (final x in (st['members'] as List? ?? const [])) {
      if (x is! Map) continue;
      members.add(DebateMember(
        modelKey: x['modelKey'] as String? ?? '',
        displayName: x['displayName'] as String? ?? '',
        label: x['label'] as String? ?? '',
      ));
    }

    final rounds = <int, List<SeatAnswer>>{};
    final rawRounds = st['rounds'];
    if (rawRounds is Map) {
      rawRounds.forEach((k, v) {
        final round = int.tryParse(k.toString());
        if (round == null || v is! List) return;
        rounds[round] = [
          for (final a in v)
            if (a is Map) _decodeAnswer(a.cast<String, dynamic>()),
        ];
      });
    }

    final rawVerdict = st['verdict'];
    final verdict = rawVerdict is Map
        ? _decodeVerdict(rawVerdict.cast<String, dynamic>())
        : null;

    // 知识库：老记录里没有这个键，读出来就是 null，
    // 行为与「没有知识库」一致，不需要写迁移。
    final rawKb = st['knowledge'];
    final knowledge = rawKb is Map
        ? KnowledgeBase(
            title: rawKb['title'] as String? ?? '',
            content: rawKb['content'] as String? ?? '',
          )
        : null;

    final statusName = st['status'] as String? ?? 'idle';
    final status = DebateStatus.values.firstWhere(
      (e) => e.name == statusName,
      orElse: () => DebateStatus.idle,
    );

    final state = DebateState(
      question: st['question'] as String? ?? '',
      members: members,
      judgeKey: st['judgeKey'] as String? ?? '',
      maxRounds: (st['maxRounds'] as num?)?.toInt() ?? 2,
      presetKey: st['presetKey'] as String? ?? '',
      // 配置快照不落盘，读回来是空 Map。运行时不依赖它
      // （只有「换裁判重出报告」需要，那条路径会重新查注册表）。
      modelConfigs: const {},
      knowledge: knowledge,
      rounds: rounds,
      currentRound: (st['currentRound'] as num?)?.toInt() ?? -1,
      // 默认 0：这份字段是后加的，老 conversations.json 里没有。
      // 用 `?? 0` 而不是 required，是为了让升级 App 后老记录照常打开。
      extraRoundsUsed: (st['extraRoundsUsed'] as num?)?.toInt() ?? 0,
      verdict: verdict,
      startedAt: _parseDate(st['startedAt']),
      finishedAt: _parseDate(st['finishedAt']),
      status: status,
    );

    return StoredConversation(
      id: m['id'] as String? ?? '',
      createdAt: _parseDate(m['createdAt']) ?? DateTime.now(),
      state: state,
      tokensIn: (m['tokensIn'] as num?)?.toInt() ?? 0,
      tokensOut: (m['tokensOut'] as num?)?.toInt() ?? 0,
    );
  }

  SeatAnswer _decodeAnswer(Map<String, dynamic> m) => SeatAnswer(
        label: m['label'] as String? ?? '',
        displayName: m['displayName'] as String? ?? '',
        modelKey: m['modelKey'] as String? ?? '',
        content: m['content'] as String? ?? '',
        reasoning: m['reasoning'] as String? ?? '',
        stance: m['stance'] as String?,
        confidence: (m['confidence'] as num?)?.toInt(),
        failed: m['failed'] as bool? ?? false,
        errorMessage: m['errorMessage'] as String?,
      );

  JudgeVerdict _decodeVerdict(Map<String, dynamic> m) => JudgeVerdict(
        decision: m['decision'] as String? ?? '',
        finalAnswer: m['finalAnswer'] as String? ?? '',
        reasoning: m['reasoning'] as String? ?? '',
        unresolved: _strList(m['unresolved']),
        minority: _strList(m['minority']),
        confidence: (m['confidence'] as num?)?.toInt() ?? 0,
        caution: m['caution'] as String?,
        raw: m['raw'] as String? ?? '',
        judgeModelKey: m['judgeModelKey'] as String? ?? '',
      );

  static List<String> _strList(dynamic v) =>
      v is List ? v.map((e) => e.toString()).toList() : const [];

  static DateTime? _parseDate(dynamic v) {
    if (v is! String || v.isEmpty) return null;
    return DateTime.tryParse(v);
  }
}
