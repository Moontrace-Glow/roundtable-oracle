/// P6 新建群页。
///
/// 要做的事：
///   1. 输入题目（支持粘贴长题）
///   2. 选配置方案（澜 / 渊），显示该方案的席位与模态限制
///   3. 预览席位（谁参辩、谁当裁判）
///   4. 攒好后跳 P2 开跑
///
/// 关键交互设计：
/// **模态冲突要在点「开始」之前就拦住**，不能等跑到一半才报错。
/// 比如「渊」配置的裁判是纯文本模型，用户贴了张图，就应该在按钮上直接禁用
/// 并说明原因，而不是让他点了之后看报错。
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../core/llm/adapter.dart';
import '../../core/registry/model_registry.dart';
import '../../core/secret/secret_store.dart';
import '../../domain/model/debate_state.dart';
import '../../domain/model/knowledge_base.dart';
import '../widgets/common.dart';
import 'debate_page.dart';
import 'knowledge_form_controller.dart';
import 'settings_page.dart';

class NewConversationPage extends ConsumerStatefulWidget {
  const NewConversationPage({super.key});

  @override
  ConsumerState<NewConversationPage> createState() => _NewConversationPageState();
}

class _NewConversationPageState extends ConsumerState<NewConversationPage> {
  final _questionController = TextEditingController();
  final _kbController = TextEditingController();
  final _kbTitleController = TextEditingController();

  /// 知识库那块的规则全在这里。
  ///
  /// **为什么不在 State 里堆 `_kbEnabled` / `_kbUserDisabled`**：
  /// 「空内容不生效」「用户关过就不再自动打开」这几条规则很容易被
  /// 后续改动破坏，而它们只写在私有字段里时只能靠手点真机验证。
  /// 抽成 Controller 后，`test/knowledge_form_test.dart` 能直接覆盖，
  /// 页面只管画。
  final _kb = KnowledgeFormController();

  late String _presetKey = '';
  bool _inited = false;

  @override
  void initState() {
    super.initState();
    // 输入框 → controller。controller 变化 → 局部重建（见 _buildKnowledgeCard）。
    _kbController.addListener(() => _kb.setContent(_kbController.text));
    _kbTitleController.addListener(() => _kb.setTitle(_kbTitleController.text));
    // controller 的「自动启用」也要反映到输入框区域的视觉上。
    _kb.addListener(_onKbStateChanged);
  }

  void _onKbStateChanged() {
    if (mounted) setState(() {});
  }

  @override
  void dispose() {
    _questionController.dispose();
    _kb.removeListener(_onKbStateChanged);
    _kb.dispose();
    _kbController.dispose();
    _kbTitleController.dispose();
    super.dispose();
  }

  /// 当前有效的知识库。空则返回 null（提示词里不会出现任何相关段落）。
  KnowledgeBase? get _effectiveKnowledge => _kb.effective;

  @override
  Widget build(BuildContext context) {
    final registryAsync = ref.watch(registryProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('新建讨论'),
        actions: [
          IconButton(
            icon: const Icon(Icons.settings_outlined, size: 20),
            tooltip: '设置',
            onPressed: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const SettingsPage()),
            ),
          ),
        ],
      ),
      body: registryAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('注册表加载失败：$e')),
        data: (reg) {
          if (!_inited) {
            _presetKey = reg.defaultPreset.key;
            _inited = true;
          }
          return _buildBody(reg);
        },
      ),
    );
  }

  Widget _buildBody(ModelRegistry reg) {
    final preset = reg.presetByKey(_presetKey) ?? reg.defaultPreset;

    // 题目里有没有图片？当前只有文本输入框，所以必然是 false。
    // 但接口先留着：接上图片选择后这里改成真实判断，
    // 模态拦截逻辑不用动。
    final requiredModalities = <String>{'text'};

    final canRun = preset.canHandle(requiredModalities);
    final question = _questionController.text.trim();

    final ready = canRun && question.isNotEmpty;

    return Column(
      children: [
        Expanded(
          child: ListView(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 16),
            children: [
              _buildQuestionCard(),
              const SizedBox(height: 16),
              _buildKnowledgeCard(),
              const SizedBox(height: 16),
              _buildPresetCard(reg, preset),
              const SizedBox(height: 16),
              _buildSeatPreview(reg, preset),
            ],
          ),
        ),
        _buildBottomBar(reg, preset, ready, canRun, question),
      ],
    );
  }

  Widget _buildQuestionCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionTitle(text: '题目'),
            TextField(
              controller: _questionController,
              maxLines: 8,
              minLines: 4,
              style: const TextStyle(fontSize: 13.5, height: 1.6),
              decoration: const InputDecoration(
                hintText: '粘贴或输入题目…\n\n'
                    '支持多行。数学题建议把已知条件和要求分开写，'
                    '模型更容易抓住重点。',
                hintStyle: TextStyle(fontSize: 12.5, height: 1.6),
              ),
              onChanged: (_) => setState(() {}),
            ),
          ],
        ),
      ),
    );
  }

  /// 知识库卡片。
  ///
  /// 设计上面临三个具体矛盾，逐个说明：
  ///
  /// **一、要不要默认摊开**：不摊开。绝大多数场景不带材料，摊一个空的大
  /// 输入框会把「开始讨论」推得很远。收起时只占一行，并显示当前状态
  /// （未附加 / 已附加 N 字），用户不必展开就能确认材料会不会生效。
  ///
  /// **二、开关和展开是两个不同的东西**：展开只是「我在看/在填」，
  /// 启用才是「这次真的要用」。合并成一个状态会导致用户填完材料
  /// 想临时对比一下纯模型的答案时，只能把材料删掉——删了还得重贴。
  ///
  /// **三、空内容不许假装生效**：开关开着但一字未填时，`_effectiveKnowledge`
  /// 返回 null，提示词里连「知识库」三个字都不会出现。这是需求里
  /// 「未提供知识库时按模型正常能力回答」的落点。
  Widget _buildKnowledgeCard() {
    // 整张卡片跟着 controller 走，而不是靠父级 setState 驱动。
    //
    // 为什么不直接在父级 setState：每敲一个字都会重建整个 ListView
    // （题目框、方案单选、席位列表全部重来）。这一张卡只有几个 Text
    // 和一个 Container，单独重建很廉价。
    return ListenableBuilder(
      listenable: _kb,
      builder: (_, __) => _knowledgeCardInner(),
    );
  }

  Widget _knowledgeCardInner() {
    final primary = Theme.of(context).colorScheme.primary;
    final active = _kb.isActive;

    return Card(
      child: Padding(
        padding: const EdgeInsets.fromLTRB(16, 14, 16, 14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            // 整行可点：手机上点小箭头太难命中。
            InkWell(
              borderRadius: BorderRadius.circular(6),
              onTap: _kb.toggleExpanded,
              child: Padding(
                padding: const EdgeInsets.symmetric(vertical: 2),
                child: Row(
                  children: [
                    Icon(
                      Icons.menu_book_outlined,
                      size: 15,
                      color: active
                          ? primary
                          : Colors.black.withValues(alpha: 0.35),
                    ),
                    const SizedBox(width: 6),
                    Text(
                      '知识库',
                      style: TextStyle(
                        fontSize: 13.5,
                        fontWeight: FontWeight.w600,
                        color: active ? primary : null,
                      ),
                    ),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        _kb.statusText,
                        style: TextStyle(
                          fontSize: 11,
                          color: active
                              ? primary.withValues(alpha: 0.85)
                              : Colors.black.withValues(alpha: 0.4),
                        ),
                        overflow: TextOverflow.ellipsis,
                      ),
                    ),
                    // 启用开关。内容为空时也允许拨动——拨了不生效即可，
                    // 灰掉开关反而让用户以为「得先展开才能开」。
                    Transform.scale(
                      scale: 0.76,
                      child: Switch(
                        value: _kb.enabled,
                        onChanged: _kb.setEnabled,
                      ),
                    ),
                    AnimatedRotation(
                      turns: _kb.expanded ? 0.5 : 0,
                      duration: const Duration(milliseconds: 180),
                      child: Icon(
                        Icons.expand_more,
                        size: 19,
                        color: Colors.black.withValues(alpha: 0.35),
                      ),
                    ),
                  ],
                ),
              ),
            ),
            AnimatedCrossFade(
              firstChild: const SizedBox(width: double.infinity),
              secondChild: Padding(
                padding: const EdgeInsets.only(top: 10),
                child: _buildKnowledgeEditor(),
              ),
              crossFadeState: _kb.expanded
                  ? CrossFadeState.showSecond
                  : CrossFadeState.showFirst,
              duration: const Duration(milliseconds: 180),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildKnowledgeEditor() {
    return Column(
      crossAxisAlignment: CrossAxisAlignment.start,
      children: [
        TextField(
          controller: _kbTitleController,
          style: const TextStyle(fontSize: 13),
          decoration: const InputDecoration(
            isDense: true,
            labelText: '材料名称（可选）',
            hintText: '例如：人教版必修一 第三章',
            hintStyle: TextStyle(fontSize: 12.5),
          ),
        ),
        const SizedBox(height: 12),
        TextField(
          controller: _kbController,
          // 长材料场景：给足高度但不超过半屏。
          // 用 maxLines + minLines 而不是固定高度，
          // 内容少时卡片就不会空一大块。
          minLines: 6,
          maxLines: 14,
          style: const TextStyle(fontSize: 13, height: 1.55),
          decoration: const InputDecoration(
            hintText: '粘贴需要优先采信的材料原文…\n\n'
                '可以是教材段落、参考答案、公司规范、合同条款。\n'
                '这一场讨论中，材料与模型记忆冲突时以材料为准。',
            hintStyle: TextStyle(fontSize: 12.5, height: 1.6),
          ),
        ),
        const SizedBox(height: 8),
        // 说清「不填会怎样」，这是需求里「未提供知识库时按正常能力回答」
        // 的用户可见承诺。
        Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(
              Icons.info_outline,
              size: 12,
              color: Colors.black.withValues(alpha: 0.35),
            ),
            const SizedBox(width: 4),
            Expanded(
              child: Text(
                _kb.hasContent
                    ? '材料没覆盖的部分，模型会按自己的知识补全，并在依据里标明。'
                    : '留空则不加任何约束，与以前一样完全按模型能力作答。',
                style: TextStyle(
                  fontSize: 11,
                  height: 1.5,
                  color: Colors.black.withValues(alpha: 0.42),
                ),
              ),
            ),
          ],
        ),
      ],
    );
  }

  Widget _buildPresetCard(ModelRegistry reg, Preset current) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionTitle(text: '配置方案'),
            for (final p in reg.presets)
              _presetOption(p, p.key == _presetKey),
          ],
        ),
      ),
    );
  }

  Widget _presetOption(Preset p, bool selected) {
    final primary = Theme.of(context).colorScheme.primary;

    return InkWell(
      borderRadius: BorderRadius.circular(9),
      onTap: () => setState(() => _presetKey = p.key),
      child: Container(
        margin: const EdgeInsets.only(bottom: 9),
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: selected ? primary.withValues(alpha: 0.05) : Colors.transparent,
          borderRadius: BorderRadius.circular(9),
          border: Border.all(
            color: selected
                ? primary.withValues(alpha: 0.5)
                : Colors.black.withValues(alpha: 0.07),
            width: selected ? 1.5 : 1,
          ),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Padding(
              padding: const EdgeInsets.only(top: 1),
              child: Icon(
                selected
                    ? Icons.radio_button_checked
                    : Icons.radio_button_unchecked,
                size: 17,
                color: selected ? primary : Colors.black.withValues(alpha: 0.3),
              ),
            ),
            const SizedBox(width: 9),
            Expanded(
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      Text(
                        p.displayName,
                        style: TextStyle(
                          fontSize: 13,
                          fontWeight: FontWeight.w600,
                          color: selected ? primary : null,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 3),
                  Text(
                    p.subtitle,
                    style: TextStyle(
                      fontSize: 11.5,
                      color: Colors.black.withValues(alpha: 0.5),
                    ),
                  ),
                  if (p.blockReason != null) ...[
                    const SizedBox(height: 5),
                    Row(
                      children: [
                        Icon(
                          Icons.info_outline,
                          size: 11,
                          color: Colors.black.withValues(alpha: 0.4),
                        ),
                        const SizedBox(width: 3),
                        Expanded(
                          child: Text(
                            p.blockReason!,
                            style: TextStyle(
                              fontSize: 10.5,
                              color: Colors.black.withValues(alpha: 0.42),
                              height: 1.4,
                            ),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildSeatPreview(ModelRegistry reg, Preset preset) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionTitle(
              text: '本场席位（${preset.seats.length} 辩手 + 1 裁判）',
            ),
            for (var i = 0; i < preset.seats.length; i++)
              _seatRow(
                label: String.fromCharCode(65 + i),
                modelKey: preset.seats[i],
                reg: reg,
                isJudge: false,
              ),
            const Divider(height: 17),
            _seatRow(
              label: '判',
              modelKey: preset.judge,
              reg: reg,
              isJudge: true,
            ),
            const SizedBox(height: 8),
            Text(
              '裁判不入群，看不到辩手的思考过程，只在最后出一份裁决。'
              '这样它不会被任何一方的措辞带偏。',
              style: TextStyle(
                fontSize: 11,
                color: Colors.black.withValues(alpha: 0.4),
                height: 1.5,
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _seatRow({
    required String label,
    required String modelKey,
    required ModelRegistry reg,
    required bool isJudge,
  }) {
    final m = reg.model(modelKey);
    final isTextOnly = m?.isTextOnly ?? true;

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        children: [
          Container(
            width: 20,
            height: 20,
            alignment: Alignment.center,
            decoration: BoxDecoration(
              color: isJudge
                  ? const Color(0xFF7C4DFF).withValues(alpha: 0.1)
                  : Colors.black.withValues(alpha: 0.05),
              borderRadius: BorderRadius.circular(5),
            ),
            child: Text(
              label,
              style: TextStyle(
                fontSize: 10.5,
                fontWeight: FontWeight.w600,
                color: isJudge
                    ? const Color(0xFF5E35B1)
                    : Colors.black.withValues(alpha: 0.6),
              ),
            ),
          ),
          const SizedBox(width: 9),
          Expanded(
            child: Text(
              m?.displayName ?? modelKey,
              style: const TextStyle(fontSize: 12.5),
            ),
          ),
          if (isTextOnly)
            Text(
              '纯文本',
              style: TextStyle(
                fontSize: 10.5,
                color: Colors.black.withValues(alpha: 0.35),
              ),
            ),
        ],
      ),
    );
  }

  Widget _buildBottomBar(
    ModelRegistry reg,
    Preset preset,
    bool ready,
    bool canRun,
    String question,
  ) {
    return Container(
      padding: EdgeInsets.fromLTRB(
        16,
        10,
        16,
        10 + MediaQuery.of(context).padding.bottom,
      ),
      decoration: BoxDecoration(
        color: Colors.white,
        border: Border(
          top: BorderSide(color: Colors.black.withValues(alpha: 0.07)),
        ),
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          // 拦截原因：模态不支持。合成一条会让用户不知道该改哪一步。
          if (!canRun) _blockRow(preset.blockReason ?? '当前配置不支持这个题目的输入类型'),
          SizedBox(
            width: double.infinity,
            child: FilledButton.icon(
              onPressed: ready ? () => _start(reg, preset, question) : null,
              icon: const Icon(Icons.play_arrow, size: 18),
              label: Text(
                ready
                    ? '开始讨论'
                    : (!canRun ? '当前配置不可用' : '请输入题目'),
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 底部的一行红色拦截提示。
  Widget _blockRow(String text) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 8),
      child: Row(
        children: [
          const Icon(Icons.block, size: 14, color: Color(0xFFC0392B)),
          const SizedBox(width: 5),
          Expanded(
            child: Text(
              text,
              style: const TextStyle(
                fontSize: 11.5,
                color: Color(0xFFC0392B),
                height: 1.4,
              ),
            ),
          ),
        ],
      ),
    );
  }

  /// 开跑。
  Future<void> _start(
    ModelRegistry reg,
    Preset preset,
    String question,
  ) async {
    // 前置检查：密钥设置了吗？
    final hasKey = await ref.read(secretStoreProvider).has(defaultKeyRef);
    if (!hasKey) {
      if (!mounted) return;
      final go = await showDialog<bool>(
        context: context,
        builder: (c) => AlertDialog(
          title: const Text('还没设置密钥'),
          content: const Text('需要先在设置里填入 API 密钥才能调用模型。'),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(c, false),
              child: const Text('取消'),
            ),
            FilledButton(
              onPressed: () => Navigator.pop(c, true),
              child: const Text('去设置'),
            ),
          ],
        ),
      );
      if (go == true && mounted) {
        Navigator.of(context).push(
          MaterialPageRoute(builder: (_) => const SettingsPage()),
        );
      }
      return;
    }

    // 构造初始状态。
    final members = <DebateMember>[];
    final configs = <String, ModelConfig>{};

    for (var i = 0; i < preset.seats.length; i++) {
      final key = preset.seats[i];
      final cfg = reg.model(key);
      if (cfg == null) continue;
      members.add(DebateMember(
        modelKey: key,
        displayName: cfg.displayName,
        label: String.fromCharCode(65 + i),
      ));
      configs[key] = cfg;
    }

    final judgeCfg = reg.model(preset.judge);
    if (judgeCfg != null) {
      configs[preset.judge] = judgeCfg;
    }
    final sumCfg = reg.model(preset.summarizer);
    if (sumCfg != null) {
      configs[preset.summarizer] = sumCfg;
    }

    final state = DebateState(
      question: question,
      members: members,
      judgeKey: preset.judge,
      maxRounds: preset.maxRounds,
      presetKey: preset.key,
      modelConfigs: configs,
      // 空材料时这里是 null，提示词逐字节不变。
      knowledge: _effectiveKnowledge,
    );

    final repo = ref.read(debateRepositoryProvider);
    final id = repo.create(state, presetKey: preset.key);

    if (!mounted) return;
    Navigator.of(context).pushReplacement(
      MaterialPageRoute(builder: (_) => DebatePage(conversationId: id)),
    );
  }
}
