/// 诊断页（P0）。当前阶段的主界面。
///
/// 它的存在理由：整个项目的技术风险集中在网络层，
/// 所以先把「连通性 / 协议 / 流式 / 错误分类」做成可视化诊断，
/// 一眼能看出问题出在哪一环，而不是等 UI 全做完才发现连不上。
///
/// 三个诊断项：
///   1. 网关连通 —— TCP/TLS 能不能通
///   2. 模型探测 —— 每个模型能不能应答
///   3. 流式实测 —— SSE 解析对不对、用量能不能拿到
library;

import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import '../../app.dart';
import '../../core/error/llm_exception.dart';
import '../../core/llm/types.dart';
import '../../core/registry/model_registry.dart';

class DiagnosticsPage extends ConsumerStatefulWidget {
  const DiagnosticsPage({super.key});

  @override
  ConsumerState<DiagnosticsPage> createState() => _DiagnosticsPageState();
}

class _DiagnosticsPageState extends ConsumerState<DiagnosticsPage> {
  final _keyController = TextEditingController();
  final _log = <_LogEntry>[];
  bool _busy = false;

  @override
  void dispose() {
    _keyController.dispose();
    super.dispose();
  }

  void _addLog(String text, {bool isError = false, bool isOk = false}) {
    setState(() {
      _log.insert(
        0,
        _LogEntry(
          text: text,
          time: DateTime.now(),
          isError: isError,
          isOk: isOk,
        ),
      );
    });
  }

  @override
  Widget build(BuildContext context) {
    final registryAsync = ref.watch(registryProvider);

    return Scaffold(
      appBar: AppBar(
        title: const Text('圆桌神谕 · 环境诊断'),
        actions: [
          if (_busy)
            const Padding(
              padding: EdgeInsets.only(right: 16),
              child: SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2),
              ),
            ),
        ],
      ),
      body: registryAsync.when(
        loading: () => const Center(child: CircularProgressIndicator()),
        error: (e, _) => Center(
          child: Padding(
            padding: const EdgeInsets.all(24),
            child: Text('注册表加载失败：\n$e'),
          ),
        ),
        data: (reg) => _buildBody(reg),
      ),
    );
  }

  Widget _buildBody(ModelRegistry reg) {
    return ListView(
      padding: const EdgeInsets.all(16),
      children: [
        _buildKeyCard(reg),
        const SizedBox(height: 16),
        _buildGatewayCard(reg),
        const SizedBox(height: 16),
        _buildPresetCard(reg),
        const SizedBox(height: 16),
        _buildLogCard(),
      ],
    );
  }

  Widget _buildKeyCard(ModelRegistry reg) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.key, size: 18),
                const SizedBox(width: 8),
                Text(
                  '密钥',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            TextField(
              controller: _keyController,
              obscureText: true,
              decoration: const InputDecoration(
                hintText: '粘贴 API 密钥（sk-...）',
                isDense: true,
              ),
            ),
            const SizedBox(height: 8),
            Text(
              '仅用于本页诊断，不会写入本地存储。'
              '如需长期保存，请在设置页填写（会加密保存）。',
              style: TextStyle(
                fontSize: 12,
                color: Colors.black.withValues(alpha: 0.5),
              ),
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildGatewayCard(ModelRegistry reg) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.dns_outlined, size: 18),
                const SizedBox(width: 8),
                Text(
                  '网关',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            _kv('地址', reg.gatewayBaseUrl),
            _kv('模型数', '${reg.models.length}'),
            _kv('方案数', '${reg.presets.length}'),
            _kv('默认最大输出', '${reg.globalMaxTokens} tokens'),
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.tonalIcon(
                  onPressed: _busy ? null : () => _probeAll(reg),
                  icon: const Icon(Icons.play_arrow, size: 18),
                  label: const Text('探测全部模型'),
                ),
              ],
            ),
          ],
        ),
      ),
    );
  }

  Widget _buildPresetCard(ModelRegistry reg) {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.dashboard_customize_outlined, size: 18),
                const SizedBox(width: 8),
                Text(
                  '配置方案',
                  style: Theme.of(context).textTheme.titleSmall?.copyWith(
                        fontWeight: FontWeight.w600,
                      ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            for (final p in reg.presets) ...[
              Container(
                margin: const EdgeInsets.only(bottom: 10),
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: p.isDefault
                      ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.05)
                      : Colors.black.withValues(alpha: 0.02),
                  borderRadius: BorderRadius.circular(8),
                  border: Border.all(
                    color: p.isDefault
                        ? Theme.of(context).colorScheme.primary.withValues(alpha: 0.3)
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
                          style: const TextStyle(fontWeight: FontWeight.w600),
                        ),
                        if (p.isDefault) ...[
                          const SizedBox(width: 8),
                          Container(
                            padding: const EdgeInsets.symmetric(
                                horizontal: 6, vertical: 1),
                            decoration: BoxDecoration(
                              color: Theme.of(context).colorScheme.primary,
                              borderRadius: BorderRadius.circular(4),
                            ),
                            child: const Text(
                              '默认',
                              style: TextStyle(fontSize: 10, color: Colors.white),
                            ),
                          ),
                        ],
                      ],
                    ),
                    const SizedBox(height: 4),
                    Text(
                      p.subtitle,
                      style: TextStyle(
                        fontSize: 12,
                        color: Colors.black.withValues(alpha: 0.55),
                      ),
                    ),
                    const SizedBox(height: 8),
                    Text(
                      '辩手 ${p.seats.length} 席 · 裁判 ${reg.model(p.judge)?.displayName ?? p.judge}',
                      style: const TextStyle(fontSize: 12),
                    ),
                  ],
                ),
              ),
            ],
          ],
        ),
      ),
    );
  }

  Widget _buildLogCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(16),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Row(
                  children: [
                    const Icon(Icons.terminal, size: 18),
                    const SizedBox(width: 8),
                    Text(
                      '诊断日志',
                      style: Theme.of(context).textTheme.titleSmall?.copyWith(
                            fontWeight: FontWeight.w600,
                          ),
                    ),
                  ],
                ),
                if (_log.isNotEmpty)
                  TextButton(
                    onPressed: () => setState(_log.clear),
                    child: const Text('清空'),
                  ),
              ],
            ),
            const SizedBox(height: 8),
            if (_log.isEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(vertical: 20),
                child: Center(
                  child: Text(
                    '点上面的按钮开始探测',
                    style: TextStyle(
                      fontSize: 13,
                      color: Colors.black.withValues(alpha: 0.4),
                    ),
                  ),
                ),
              )
            else
              for (final e in _log) _buildLogRow(e),
          ],
        ),
      ),
    );
  }

  Widget _buildLogRow(_LogEntry e) {
    final color = e.isError
        ? const Color(0xFFC0392B)
        : e.isOk
            ? const Color(0xFF1E8449)
            : Colors.black87;
    final time = '${e.time.hour.toString().padLeft(2, '0')}:'
        '${e.time.minute.toString().padLeft(2, '0')}:'
        '${e.time.second.toString().padLeft(2, '0')}';

    return Padding(
      padding: const EdgeInsets.only(bottom: 6),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            time,
            style: TextStyle(
              fontSize: 11,
              fontFamily: 'Consolas',
              color: Colors.black.withValues(alpha: 0.35),
            ),
          ),
          const SizedBox(width: 8),
          Expanded(
            child: Text(
              e.text,
              style: TextStyle(fontSize: 12, color: color, height: 1.4),
            ),
          ),
        ],
      ),
    );
  }

  Widget _kv(String k, String v) {
    return Padding(
      padding: const EdgeInsets.only(bottom: 4),
      child: Row(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          SizedBox(
            width: 88,
            child: Text(
              k,
              style: TextStyle(
                fontSize: 12,
                color: Colors.black.withValues(alpha: 0.5),
              ),
            ),
          ),
          Expanded(
            child: Text(
              v,
              style: const TextStyle(fontSize: 12),
            ),
          ),
        ],
      ),
    );
  }

  /// 探测全部模型。
  Future<void> _probeAll(ModelRegistry reg) async {
    final key = _keyController.text.trim();
    if (key.isEmpty) {
      _addLog('请先填入密钥', isError: true);
      return;
    }

    setState(() => _busy = true);
    _addLog('开始探测…');

    final factory = await ref.read(adapterFactoryProvider.future);
    var okCount = 0;
    var failCount = 0;

    for (final m in reg.models.values) {
      if (!m.enabled) continue;
      try {
        final adapter = await factory(m, apiKeyOverride: key);
        final started = DateTime.now();
        final r = await adapter.chat(LlmRequest(
          messages: [
            LlmMessage.text(LlmRole.user, '回答两个字：收到'),
          ],
          maxTokens: 256,
          stream: false,
        ));
        final ms = DateTime.now().difference(started).inMilliseconds;

        if (r.text.trim().isEmpty) {
          _addLog('${m.displayName}  ${ms}ms  返回空内容', isError: true);
          failCount++;
        } else {
          final preview = r.text.trim().replaceAll('\n', ' ');
          final short =
              preview.length > 30 ? '${preview.substring(0, 30)}…' : preview;
          _addLog(
            '${m.displayName}  ${ms}ms  in=${r.inputTokens} out=${r.outputTokens}  "$short"',
            isOk: true,
          );
          okCount++;
        }
      } on LlmException catch (e) {
        _addLog('${m.displayName}  失败：${e.message}（${e.kind.name}）',
            isError: true);
        _addLog('  ↳ ${e.suggestion}', isError: true);
        failCount++;
      } catch (e) {
        _addLog('${m.displayName}  异常：$e', isError: true);
        failCount++;
      }
    }

    _addLog('探测完成：成功 $okCount，失败 $failCount',
        isOk: failCount == 0, isError: failCount > 0);
    setState(() => _busy = false);
  }
}

class _LogEntry {
  _LogEntry({
    required this.text,
    required this.time,
    this.isError = false,
    this.isOk = false,
  });
  final String text;
  final DateTime time;
  final bool isError;
  final bool isOk;
}
