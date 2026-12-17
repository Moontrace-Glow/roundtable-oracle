/// P1 会话列表页（首页）。
///
/// 设计点：结论状态一眼可见 —— 置信度、是否有未解决分歧、是否全体存疑
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../domain/model/debate_state.dart';
import '../../domain/repo/debate_repository.dart';
import '../widgets/common.dart';
import 'debate_page.dart';
import 'new_conversation_page.dart';
import 'settings_page.dart';

class ConversationListPage extends ConsumerStatefulWidget {
  const ConversationListPage({super.key});

  @override
  ConsumerState<ConversationListPage> createState() =>
      _ConversationListPageState();
}

class _ConversationListPageState extends ConsumerState<ConversationListPage> {
  DebateRepository? _repo;

  @override
  void initState() {
    super.initState();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    // 订阅仓储变更：辩论页每推进一步都会 notify，
    // 首页不用等「从辩论页返回」这个时机就能刷新状态。
    final repo = ref.read(debateRepositoryProvider);
    if (!identical(_repo, repo)) {
      _repo?.removeListener(_onRepoChanged);
      _repo = repo..addListener(_onRepoChanged);
    }
  }

  void _onRepoChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _repo?.removeListener(_onRepoChanged);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final repo = ref.watch(debateRepositoryProvider);
    final loaded = ref.watch(repoLoadedProvider);

    // 磁盘数据读完之前显示一次 loading。
    // 否则会先画「还没有讨论」，半秒后突然冒出一堆记录，像卡了两下。
    if (loaded.isLoading) {
      return const Scaffold(
        body: Center(child: CircularProgressIndicator(strokeWidth: 2)),
      );
    }

    final list = repo.all;

    return Scaffold(
      appBar: AppBar(
        title: const Text('圆桌神谕'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined, size: 20),
            tooltip: '设置',
            onPressed: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(builder: (_) => const SettingsPage()),
              );
              setState(() {});
            },
          ),
          const SizedBox(width: 4),
        ],
      ),
      body: list.isEmpty
          ? EmptyHint(
              icon: Icons.forum_outlined,
              title: '还没有讨论',
              subtitle: '点下面的按钮开始\n一道题交给四个模型，先各自独立思考，再互相质证',
              action: FilledButton.icon(
                onPressed: _newConversation,
                icon: const Icon(Icons.add, size: 18),
                label: const Text('新建讨论'),
              ),
            )
          : ListView.builder(
              padding: const EdgeInsets.fromLTRB(12, 8, 12, 88),
              itemCount: list.length,
              itemBuilder: (context, i) => _buildCard(list[i]),
            ),
      // 空状态时中央已有大按钮，不再显示悬浮按钮——
      // 两个一模一样的「新建讨论」同时出现，会让人以为其中一个是别的东西。
      floatingActionButton: list.isEmpty
          ? null
          : FloatingActionButton.extended(
              onPressed: _newConversation,
              icon: const Icon(Icons.add, size: 20),
              label: const Text('新建讨论'),
            ),
    );
  }

  Future<void> _newConversation() async {
    await Navigator.of(context).push(
      MaterialPageRoute(builder: (_) => const NewConversationPage()),
    );
    if (mounted) setState(() {});
  }

  /// 会话卡片上「哪个方案」那个小 Chip。
  ///
  /// 原先是 `presetKey == 'A-plus' ? 'A+' : 'C'`——名字写死在代码里，
  /// 一改 models.json 的 displayName 就和卡片对不上。改为读注册表，
  /// 让方案名只有 models.json 一处真相。读不到时退回 key，不留空。
  String _presetBadge(String presetKey) {
    final reg = ref.watch(registryProvider).valueOrNull;
    final p = reg?.presetByKey(presetKey);
    return p?.badgeText ?? presetKey;
  }

  Widget _buildCard(ConversationSummary s) {
    final (statusText, statusColor) = switch (s.status) {
      DebateStatus.running => ('进行中', const Color(0xFFB7791F)),
      DebateStatus.done => ('已完成', const Color(0xFF1E8449)),
      DebateStatus.failed => ('失败', const Color(0xFFC0392B)),
      DebateStatus.idle => ('未开始', Colors.black54),
    };

    return InkWell(
      borderRadius: BorderRadius.circular(11),
      onTap: () async {
        ref.read(debateRepositoryProvider).setActive(s.id);
        await Navigator.of(context).push(
          MaterialPageRoute(
            builder: (_) => DebatePage(conversationId: s.id),
          ),
        );
        if (mounted) setState(() {});
      },
      onLongPress: () => _confirmDelete(s),
      child: Container(
        margin: const EdgeInsets.only(bottom: 9),
        padding: const EdgeInsets.all(13),
        decoration: BoxDecoration(
          color: Colors.white,
          borderRadius: BorderRadius.circular(11),
          border: Border.all(color: Colors.black.withValues(alpha: 0.07)),
        ),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Expanded(
                  child: Text(
                    s.title,
                    style: const TextStyle(
                      fontSize: 13.5,
                      height: 1.5,
                      fontWeight: FontWeight.w500,
                    ),
                    maxLines: 2,
                    overflow: TextOverflow.ellipsis,
                  ),
                ),
                const SizedBox(width: 8),
                StatusBadge(text: statusText, color: statusColor),
              ],
            ),
            const SizedBox(height: 8),
            Row(
              children: [
                _metaChip(_presetBadge(s.presetKey)),
                const SizedBox(width: 6),
                _metaChip('${s.seatCount} 席'),
                if (s.roundCount > 0) ...[
                  const SizedBox(width: 6),
                  _metaChip('${s.roundCount} 轮'),
                ],
                const Spacer(),
                if (s.confidence != null)
                  Text(
                    '置信 ${s.confidence}',
                    style: TextStyle(
                      fontSize: 11,
                      color: s.confidence! >= 70
                          ? const Color(0xFF1E8449)
                          : const Color(0xFFB7791F),
                      fontWeight: FontWeight.w500,
                    ),
                  ),
              ],
            ),
            // 分歧 / 存疑提示 —— 这是用户最该一眼看到的
            if (s.hasDivergence || s.isUndecided) ...[
              const SizedBox(height: 7),
              Row(
                children: [
                  Icon(
                    s.isUndecided
                        ? Icons.help_outline
                        : Icons.call_split,
                    size: 12,
                    color: const Color(0xFFC0392B),
                  ),
                  const SizedBox(width: 4),
                  Text(
                    s.isUndecided ? '未形成一致结论' : '有未解决的分歧',
                    style: const TextStyle(
                      fontSize: 11,
                      color: Color(0xFFC0392B),
                    ),
                  ),
                ],
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _metaChip(String text) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 5.5, vertical: 1.5),
      decoration: BoxDecoration(
        color: Colors.black.withValues(alpha: 0.04),
        borderRadius: BorderRadius.circular(4),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10,
          color: Colors.black.withValues(alpha: 0.5),
        ),
      ),
    );
  }

  Future<void> _confirmDelete(ConversationSummary s) async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (c) => AlertDialog(
        title: const Text('删除这条记录？'),
        content: Text('「${s.title}」将被永久删除，无法恢复。'),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c, false),
            child: const Text('取消'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(c, true),
            style: FilledButton.styleFrom(
              backgroundColor: const Color(0xFFC0392B),
            ),
            child: const Text('删除'),
          ),
        ],
      ),
    );
    if (ok == true) {
      ref.read(debateRepositoryProvider).delete(s.id);
      setState(() {});
    }
  }
}
