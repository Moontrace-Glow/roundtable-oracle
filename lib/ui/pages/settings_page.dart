/// P4 设置页。
///
/// 四件事：
///   1. 密钥管理 —— 填写 / 验证 / 删除，存进 Android Keystore
///   2. 模型列表 —— 每个模型的启用状态、思考方式、模态、连通性测试
///   3. 配置方案 —— 各方案的席位、裁判与模态限制
///   4. 诊断入口 —— 跳到诊断页做深度排查
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../core/llm/adapter.dart';
import '../../core/llm/types.dart';
import '../../core/registry/model_registry.dart';
import '../../core/secret/secret_store.dart';
import '../widgets/common.dart';
import 'diagnostics_page.dart';

class SettingsPage extends ConsumerStatefulWidget {
  const SettingsPage({super.key});

  @override
  ConsumerState<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends ConsumerState<SettingsPage> {
  final _keyController = TextEditingController();
  final _validator = const SecretValidator();

  String? _keyError;
  bool _busy = false;
  String? _testMessage;
  bool _testOk = false;

  /// 每个模型的连通性测试结果：modelKey -> (ok, 说明)
  final _probeResults = <String, ({bool ok, String detail})>{};

  @override
  void initState() {
    super.initState();
    _loadExistingKey();
  }

  /// 注册表里主密钥引用名：默认用 [defaultKeyRef]；
  /// 若使用者在 models.json 里全改成了别的名字，则退回第一个 keyRef。
  String _primaryKeyRef(ModelRegistry reg) {
    final refs = reg.models.values
        .map((m) => m.auth.keyRef)
        .whereType<String>()
        .toSet();
    if (refs.contains(defaultKeyRef)) return defaultKeyRef;
    return refs.isNotEmpty ? refs.first : defaultKeyRef;
  }

  Future<void> _loadExistingKey() async {
    final store = ref.read(secretStoreProvider);
    final entry = await store.read(defaultKeyRef);
    if (entry != null && mounted) {
      setState(() {
        // 不回填明文。这是刻意的：密钥一旦写进输入框，
        // 就可能被截图、被输入法记录、被无障碍服务读到。
        // 只显示脱敏形式，要改就整条重填。
        _testMessage = '已保存：${entry.masked}';
        _testOk = true;
      });
    }
  }

  @override
  void dispose() {
    _keyController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final registryAsync = ref.watch(registryProvider);

    return Scaffold(
      appBar: AppBar(title: const Text('设置')),
      body: registryAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(child: Text('注册表加载失败：$e')),
        data: (reg) => ListView(
          padding: const EdgeInsets.fromLTRB(16, 12, 16, 32),
          children: [
            _buildKeySection(reg),
            const SizedBox(height: 18),
            _buildPresetSection(reg),
            const SizedBox(height: 18),
            _buildModelSection(reg),
            const SizedBox(height: 18),
            _buildMiscSection(),
          ],
        ),
      ),
    );
  }

  // ---------------- 密钥 ----------------

  Widget _buildKeySection(ModelRegistry reg) {
    // 从注册表里取所有用到的 keyRef（去重）。
    final refs = reg.models.values
        .map((m) => m.auth.keyRef)
        .whereType<String>()
        .toSet()
        .toList();

    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionTitle(text: '密钥'),
            Text(
              '密钥加密保存在 Android Keystore，不会写进任何配置文件。'
              '导出 models.json 时也不会带出来。',
              style: TextStyle(
                fontSize: 11.5,
                color: Colors.black.withValues(alpha: 0.45),
                height: 1.5,
              ),
            ),
            const SizedBox(height: 12),
            for (final r in refs) _keyRow(r, reg),
            const SizedBox(height: 6),
            TextField(
              controller: _keyController,
              obscureText: true,
              autocorrect: false,
              enableSuggestions: false,
              style: const TextStyle(fontFamily: 'Consolas', fontSize: 13),
              decoration: InputDecoration(
                hintText: '粘贴新密钥（sk-...）',
                errorText: _keyError,
                isDense: true,
                suffixIcon: IconButton(
                  icon: const Icon(Icons.content_paste, size: 18),
                  tooltip: '从剪贴板粘贴',
                  onPressed: () async {
                    // 剪贴板读取不引入第三方包，用 TextField 自带的粘贴行为即可。
                    // 这里只是给个焦点提示。
                    ScaffoldMessenger.of(context).showSnackBar(
                      const SnackBar(
                        content: Text('长按输入框选择「粘贴」'),
                        duration: Duration(seconds: 2),
                      ),
                    );
                  },
                ),
              ),
              onChanged: (_) {
                if (_keyError != null) setState(() => _keyError = null);
              },
            ),
            const SizedBox(height: 10),
            Row(
              children: [
                FilledButton(
                  onPressed: _busy ? null : () => _saveAndVerify(reg),
                  child: Text(_busy ? '验证中…' : '保存并验证'),
                ),
                const SizedBox(width: 10),
                if (_testMessage != null)
                  Expanded(
                    child: Row(
                      children: [
                        Icon(
                          _testOk ? Icons.check_circle : Icons.error,
                          size: 15,
                          color: _testOk
                              ? const Color(0xFF1E8449)
                              : const Color(0xFFC0392B),
                        ),
                        const SizedBox(width: 5),
                        Expanded(
                          child: Text(
                            _testMessage!,
                            style: TextStyle(
                              fontSize: 11.5,
                              color: _testOk
                                  ? const Color(0xFF1E8449)
                                  : const Color(0xFFC0392B),
                            ),
                          ),
                        ),
                      ],
                    ),
                  ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _keyRow(String keyRef, ModelRegistry reg) {
    final count = reg.models.values
        .where((m) => m.auth.keyRef == keyRef)
        .length;

    return FutureBuilder<SecretEntry?>(
      future: ref.read(secretStoreProvider).read(keyRef),
      builder: (context, snap) {
        final e = snap.data;
        final has = e != null;

        return Container(
          margin: const EdgeInsets.only(bottom: 8),
          padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
          decoration: BoxDecoration(
            color: has
                ? const Color(0xFF1E8449).withValues(alpha: 0.05)
                : Colors.black.withValues(alpha: 0.02),
            borderRadius: BorderRadius.circular(8),
            border: Border.all(
              color: has
                  ? const Color(0xFF1E8449).withValues(alpha: 0.2)
                  : Colors.black.withValues(alpha: 0.07),
            ),
          ),
          child: Row(
            children: [
              Icon(
                has ? Icons.lock : Icons.lock_open,
                size: 15,
                color: has
                    ? const Color(0xFF1E8449)
                    : Colors.black.withValues(alpha: 0.3),
              ),
              const SizedBox(width: 8),
              Expanded(
                child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Row(
                      children: [
                        Text(
                          keyRef,
                          style: const TextStyle(
                            fontSize: 12.5,
                            fontWeight: FontWeight.w600,
                          ),
                        ),
                        const SizedBox(width: 6),
                        Text(
                          '$count 个模型共用',
                          style: TextStyle(
                            fontSize: 11,
                            color: Colors.black.withValues(alpha: 0.45),
                          ),
                        ),
                      ],
                    ),
                    const SizedBox(height: 2),
                    Text(
                      has ? e.masked : '未设置',
                      style: TextStyle(
                        fontSize: 11.5,
                        fontFamily: 'Consolas',
                        color: Colors.black.withValues(alpha: 0.55),
                      ),
                    ),
                  ],
                ),
              ),
              if (has)
                TextButton(
                  onPressed: () async {
                    final ok = await showDialog<bool>(
                      context: context,
                      builder: (c) => AlertDialog(
                        title: const Text('删除密钥？'),
                        content: const Text(
                          '删除后所有模型都无法调用，直到你重新填写。',
                        ),
                        actions: [
                          TextButton(
                            onPressed: () => Navigator.pop(c, false),
                            child: const Text('取消'),
                          ),
                          FilledButton(
                            onPressed: () => Navigator.pop(c, true),
                            child: const Text('删除'),
                          ),
                        ],
                      ),
                    );
                    if (ok == true) {
                      await ref
                          .read(secretCacheProvider.notifier)
                          .remove(keyRef);
                      setState(() {
                        _testMessage = null;
                        _probeResults.clear();
                      });
                    }
                  },
                  style: TextButton.styleFrom(
                    foregroundColor: const Color(0xFFC0392B),
                    minimumSize: Size.zero,
                    padding: const EdgeInsets.symmetric(
                        horizontal: 8, vertical: 4),
                    tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                  ),
                  child: const Text('删除', style: TextStyle(fontSize: 11.5)),
                ),
            ],
          ),
        );
      },
    );
  }

  /// 保存并真实验证。
  ///
  /// **为什么必须真验证**：本地只看格式，永远不知道密钥对不对。
  /// 而 401 有两种含义（密钥错 / 模型无权限），必须真发一次请求
  /// 看 message 才能确定。
  Future<void> _saveAndVerify(ModelRegistry reg) async {
    final input = _keyController.text.trim();

    // 输入框空着 = 用户想验证已保存的那把。
    if (input.isEmpty) {
      final saved = await ref
          .read(secretStoreProvider)
          .read(_primaryKeyRef(reg));
      if (saved == null) {
        setState(() => _keyError = '请先填写密钥');
        return;
      }
      await _doVerify(reg, saved.value, alreadySaved: true);
      return;
    }

    final err = _validator.validate(input);
    if (err != null) {
      setState(() => _keyError = err);
      return;
    }

    await _doVerify(reg, input, alreadySaved: false);
  }

  Future<void> _doVerify(
    ModelRegistry reg,
    String key, {
    required bool alreadySaved,
  }) async {
    setState(() {
      _busy = true;
      _testMessage = '正在验证…';
      _testOk = false;
    });

    try {
      final factory = await ref.read(adapterFactoryProvider.future);

      // 挑一个已启用的模型试（优先注册表里排在前面的启用模型）。
      final probeKey = reg.enabledModels.isNotEmpty
          ? reg.enabledModels.first.key
          : reg.models.keys.first;

      final adapter = await factory(reg.require(probeKey), apiKeyOverride: key);
      final started = DateTime.now();
      final r = await adapter.chat(LlmRequest(
        messages: [LlmMessage.text(LlmRole.user, '回复两个字：收到')],
        maxTokens: 256,
        stream: false,
      ));
      final ms = DateTime.now().difference(started).inMilliseconds;

      if (r.text.trim().isEmpty) {
        setState(() {
          _busy = false;
          _testOk = false;
          _testMessage = '密钥能连上，但模型返回空内容。请到诊断页细查。';
        });
        return;
      }

      // 验证通过才真正落盘。
      if (!alreadySaved) {
        final refName = _primaryKeyRef(reg);
        await ref.read(secretCacheProvider.notifier).put(refName, key);
        await ref.read(secretCacheProvider.notifier).markVerified(refName);
        _keyController.clear();
      }

      setState(() {
        _busy = false;
        _testOk = true;
        _testMessage = '验证通过（${ms}ms，模型 $probeKey）';
      });
    } catch (e) {
      setState(() {
        _busy = false;
        _testOk = false;
        // 这里要把「密钥错」和「模型无权限」说清楚，否则用户会
        // 一直重贴一把其实正确的密钥。
        _testMessage = _describeError(e);
      });
    }
  }

  String _describeError(Object e) {
    final s = e.toString();
    if (s.contains('modelNotAllowed') || s.contains('未对当前密钥开放')) {
      return '密钥有效，但这个模型没对你的账号开放。换一个模型试试。';
    }
    if (s.contains('authInvalid') || s.contains('密钥无效')) {
      return '密钥无效。请检查是否复制完整（前后不要带空格或换行）。';
    }
    if (s.contains('quotaExhausted')) {
      return '服务端配额已用尽。';
    }
    return '验证失败：$s';
  }

  // ---------------- 配置方案 ----------------

  Widget _buildPresetSection(ModelRegistry reg) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const SectionTitle(text: '配置方案'),
            for (final p in reg.presets) _presetTile(p, reg),
            const SizedBox(height: 4),
            Text(
              '切换在新建群时进行。各方案的席位、裁判与输入模态限制'
              '以 assets/models.json 的配置为准。',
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

  Widget _presetTile(Preset p, ModelRegistry reg) {
    final judge = reg.model(p.judge);
    return Container(
      margin: const EdgeInsets.only(bottom: 9),
      padding: const EdgeInsets.all(12),
      decoration: BoxDecoration(
        color: p.isDefault
            ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.04)
            : Colors.black.withValues(alpha: 0.02),
        borderRadius: BorderRadius.circular(9),
        border: Border.all(
          color: p.isDefault
              ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.25)
              : Colors.black.withValues(alpha: 0.06),
        ),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Text(
                p.displayName,
                style: const TextStyle(
                  fontSize: 13,
                  fontWeight: FontWeight.w600,
                ),
              ),
              if (p.isDefault) ...[
                const SizedBox(width: 6),
                StatusBadge(
                  text: '默认',
                  color: Theme.of(context).colorScheme.primary,
                ),
              ],
            ],
          ),
          const SizedBox(height: 4),
          Text(
            p.subtitle,
            style: TextStyle(
              fontSize: 11.5,
              color: Colors.black.withValues(alpha: 0.5),
            ),
          ),
          const SizedBox(height: 7),
          Wrap(
            spacing: 5,
            runSpacing: 5,
            children: [
              for (final s in p.seats)
                _chip(reg.model(s)?.displayName ?? s),
            ],
          ),
          const SizedBox(height: 6),
          Row(
            children: [
              _chip('裁判 ${judge?.displayName ?? p.judge}',
                  highlight: true),
              const SizedBox(width: 5),
              _chip('${p.maxRounds} 轮'),
            ],
          ),
        ],
      ),
    );
  }

  Widget _chip(String text, {bool highlight = false}) {
    return Container(
      padding: const EdgeInsets.symmetric(horizontal: 7, vertical: 2.5),
      decoration: BoxDecoration(
        color: highlight
            ? const Color(0xFF7C4DFF).withValues(alpha: 0.08)
            : Colors.white,
        borderRadius: BorderRadius.circular(4),
        border: Border.all(
          color: highlight
              ? const Color(0xFF7C4DFF).withValues(alpha: 0.25)
              : Colors.black.withValues(alpha: 0.08),
        ),
      ),
      child: Text(
        text,
        style: TextStyle(
          fontSize: 10.5,
          color: highlight
              ? const Color(0xFF5E35B1)
              : Colors.black.withValues(alpha: 0.65),
        ),
      ),
    );
  }

  // ---------------- 模型列表 ----------------

  Widget _buildModelSection(ModelRegistry reg) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            SectionTitle(
              text: '模型（${reg.models.length}）',
              trailing: TextButton(
                onPressed: () => _probeAll(reg),
                style: TextButton.styleFrom(
                  minimumSize: Size.zero,
                  padding: const EdgeInsets.symmetric(horizontal: 8),
                  tapTargetSize: MaterialTapTargetSize.shrinkWrap,
                ),
                child: const Text('全部测速', style: TextStyle(fontSize: 11.5)),
              ),
            ),
            for (final m in reg.models.values) _modelTile(m, reg),
            const SizedBox(height: 6),
            Text(
              '加模型只需编辑 assets/models.json，不用重新打包。'
              '字段说明见 README。',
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

  Widget _modelTile(ModelConfig m, ModelRegistry reg) {
    final probe = _probeResults[m.key];
    final tc = m.thinkingControl;

    // 思考控制方式的中文说明。
    final thinkText = switch (tc?.method) {
      'enable_thinking' when tc!.canDisable => '可关思考',
      'enable_thinking' => '强制思考',
      'reasoning_effort' => '档位 ${tc!.levels.join("/")}',
      _ => '未配置',
    };

    final modalities = m.capabilities.modalities;
    final modalText = modalities.length == 1 && modalities.first == 'text'
        ? '纯文本'
        : modalities.map(_modalLabel).join('·');

    return Container(
      margin: const EdgeInsets.only(bottom: 8),
      padding: const EdgeInsets.symmetric(horizontal: 11, vertical: 9),
      decoration: BoxDecoration(
        borderRadius: BorderRadius.circular(8),
        border: Border.all(color: Colors.black.withValues(alpha: 0.06)),
        color: Colors.black.withValues(alpha: 0.012),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Row(
            children: [
              Expanded(
                child: Text(
                  m.displayName,
                  style: const TextStyle(
                    fontSize: 12.5,
                    fontWeight: FontWeight.w600,
                  ),
                ),
              ),
              if (probe != null)
                StatusBadge(
                  text: probe.ok ? '可用' : '失败',
                  color: probe.ok
                      ? const Color(0xFF1E8449)
                      : const Color(0xFFC0392B),
                )
              else
                StatusBadge(
                  text: m.enabled ? '已启用' : '未启用',
                  color: m.enabled
                      ? Colors.black.withValues(alpha: 0.4)
                      : Colors.black.withValues(alpha: 0.25),
                ),
            ],
          ),
          const SizedBox(height: 4),
          Wrap(
            spacing: 8,
            runSpacing: 2,
            children: [
              Text(
                modalText,
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.black.withValues(alpha: 0.5),
                ),
              ),
              Text(
                thinkText,
                style: TextStyle(
                  fontSize: 11,
                  color: Colors.black.withValues(alpha: 0.5),
                ),
              ),
            ],
          ),
          if (probe != null && !probe.ok)
            Padding(
              padding: const EdgeInsets.only(top: 4),
              child: Text(
                probe.detail,
                style: const TextStyle(
                  fontSize: 11,
                  color: Color(0xFFC0392B),
                  height: 1.4,
                ),
              ),
            ),
        ],
      ),
    );
  }

  String _modalLabel(String m) => switch (m) {
        'text' => '文',
        'image' => '图',
        'video' => '视频',
        'audio' => '音',
        _ => m,
      };

  /// 全部测速。
  ///
  /// 串行而非并行：并行的意义是省时间，但这里用户在看结果，
  /// 串行能看到逐个出结果的过程，体验更好。
  /// 而且并行会让限速器全速工作，可能触发 429。
  Future<void> _probeAll(ModelRegistry reg) async {
    final key = await ref
        .read(secretStoreProvider)
        .readValue(_primaryKeyRef(reg));
    if (!mounted) return;
    if (key == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('请先设置密钥')),
      );
      return;
    }

    final factory = await ref.read(adapterFactoryProvider.future);
    if (!mounted) return;

    for (final m in reg.models.values) {
      setState(() {
        _probeResults[m.key] = (ok: false, detail: '测试中…');
      });

      try {
        final adapter = await factory(m, apiKeyOverride: key);
        final started = DateTime.now();
        final r = await adapter.chat(LlmRequest(
          messages: [LlmMessage.text(LlmRole.user, '回复两个字：收到')],
          maxTokens: 256,
          stream: false,
        ));
        final ms = DateTime.now().difference(started).inMilliseconds;

        if (!mounted) return;
        setState(() {
          _probeResults[m.key] = r.text.trim().isEmpty
              ? (ok: false, detail: '返回空内容')
              : (ok: true, detail: '${ms}ms · in ${r.inputTokens} / out ${r.outputTokens}');
        });
      } catch (e) {
        if (!mounted) return;
        setState(() {
          _probeResults[m.key] = (ok: false, detail: _shortError(e));
        });
      }
    }
  }

  String _shortError(Object e) {
    final s = e.toString();
    if (s.contains('modelNotAllowed')) return '该模型未对密钥开放';
    if (s.contains('authInvalid')) return '密钥无效';
    if (s.contains('quotaExhausted')) return '配额用尽';
    if (s.contains('rateLimited')) return '被限速';
    if (s.contains('network')) return '网络不通';
    return s.length > 60 ? '${s.substring(0, 60)}…' : s;
  }

  // ---------------- 其他 ----------------

  Widget _buildMiscSection() {
    return Card(
      child: Column(
        children: [
          ListTile(
            dense: true,
            leading: const Icon(Icons.monitor_heart_outlined, size: 19),
            title: const Text('环境诊断', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '深度测试连通性 / 流式 / 错误分类',
              style: TextStyle(fontSize: 11),
            ),
            trailing: const Icon(Icons.chevron_right, size: 19),
            onTap: () => Navigator.of(context).push(
              MaterialPageRoute(builder: (_) => const DiagnosticsPage()),
            ),
          ),
          const Divider(height: 1),
          ListTile(
            dense: true,
            leading: const Icon(Icons.info_outline, size: 19),
            title: const Text('关于', style: TextStyle(fontSize: 13)),
            subtitle: const Text(
              '圆桌神谕 v0.2 · 开源版',
              style: TextStyle(fontSize: 11),
            ),
          ),
        ],
      ),
    );
  }
}
