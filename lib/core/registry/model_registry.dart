/// 模型注册表：从 assets/models.json 加载全部模型与配置方案。
///
/// **这是「加模型不重新打包」的实现点**。
/// 用户以后想加一个模型，只需编辑这个 JSON（App 内可直接编辑），
/// 不需要改代码、不需要重新编译 APK。
library;

import 'dart:convert';

import 'package:flutter/services.dart';

import '../error/llm_exception.dart';
import '../llm/adapter.dart';

/// 一套预置「配置」。轻澜（澜）和深裁（渊）就是两个 Preset。
///
/// 用户手动切换的就是这个：不同场景用不同席位组合和裁判。
class Preset {
  const Preset({
    required this.key,
    required this.displayName,
    required this.subtitle,
    required this.seats,
    required this.judge,
    required this.summarizer,
    required this.maxRounds,
    this.shortName = '',
    this.allowModalities = const ['text'],
    this.blockReason,
    this.isDefault = false,
    this.extraRoundsLimit = 2,
  });

  final String key;
  final String displayName;
  final String subtitle;

  /// 徽章用的单字简称（澜 / 渊）。
  ///
  /// 为什么单独一个字段而不是从 displayName 里切一个字符：
  /// 会话页、首页卡片上只有一个小胶囊的位置，塞不下完整名字；
  /// 而 displayName 以后可能再改（比如加前缀），切字符很容易切错。
  /// 让 JSON 直接给出简称，改文案时只改一处。
  ///
  /// 留空时由 [badgeText] 回退到 displayName，保证老 JSON 不会崩。
  final String shortName;

  /// 参与辩论的模型 key 列表（顺序即发言顺序）。
  final List<String> seats;

  /// 裁判模型 key。**裁判不入群**，看不到它的思考，只出裁决。
  final String judge;

  /// 摘要官模型 key。负责压缩上下文，防止多轮辩论爆 token。
  final String summarizer;

  final int maxRounds;

  /// 该配置支持的输入模态（如裁判是纯文本模型的方案只允许 text）。
  final List<String> allowModalities;

  /// 不能用时的说明（如「带图题请切回支持多模态的方案」）。
  final String? blockReason;

  final bool isDefault;

  /// 「裁判存疑后手动再辩一轮」最多能追加几次。
  ///
  /// 为什么要封顶而不是「辩到有结论为止」：同一批模型、同一份材料，
  /// 给不出结论的题（主观题、信息不足）再辩十轮还是给不出。无上限
  /// 只会把一次讨论拖得又长又贵，耗时十几分钟。
  ///
  /// 默认 2 意味着总轮次封顶 4 轮——再长用户也不会看。
  final int extraRoundsLimit;

  /// 判断某个模态的题目能不能用这套配置跑。
  bool canHandle(Set<String> requiredModalities) =>
      requiredModalities.every(allowModalities.contains);

  /// 徽章文字。优先用 [shortName]；老 JSON 没这个字段时退回完整名，
  /// 不至于在会话页上显示成空白胶囊。
  String get badgeText => shortName.isNotEmpty ? shortName : displayName;

  factory Preset.fromJson(Map<String, dynamic> j) {
    return Preset(
      key: j['key'] as String,
      displayName: j['displayName'] as String? ?? j['key'] as String,
      subtitle: j['subtitle'] as String? ?? '',
      shortName: j['shortName'] as String? ?? '',
      seats: (j['seats'] as List?)?.cast<String>() ?? const [],
      judge: j['judge'] as String? ?? '',
      summarizer: j['summarizer'] as String? ?? '',
      maxRounds: (j['maxRounds'] as num?)?.toInt() ?? 2,
      allowModalities:
          (j['allowModalities'] as List?)?.cast<String>() ?? const ['text'],
      blockReason: j['blockReason'] as String?,
      isDefault: j['isDefault'] == true,
      // 缺省 2：老 JSON 没有这个字段时给一个保守上限，
      // 而不是 0（0 会让功能完全不可用，看起来像坏了）。
      extraRoundsLimit: (j['extraRoundsLimit'] as num?)?.toInt() ?? 2,
    );
  }
}

/// 整个注册表。
class ModelRegistry {
  ModelRegistry({
    required this.version,
    required this.models,
    required this.presets,
    required this.errorRules,
    this.gatewayBaseUrl = '',
    this.globalMaxTokens = 4096,
    this.globalTimeoutSeconds = 180,
    this.globalTemperature = 0.6,
  });

  final int version;

  /// key -> ModelConfig
  final Map<String, ModelConfig> models;
  final List<Preset> presets;
  final Map<LlmErrorKind, MatchRule> errorRules;

  final String gatewayBaseUrl;
  final int globalMaxTokens;
  final int globalTimeoutSeconds;
  final double globalTemperature;

  /// 默认方案（isDefault 为 true 的那个，否则取第一个）。
  Preset get defaultPreset =>
      presets.firstWhere((p) => p.isDefault, orElse: () => presets.first);

  Preset? presetByKey(String key) {
    for (final p in presets) {
      if (p.key == key) return p;
    }
    return null;
  }

  ModelConfig? model(String key) => models[key];

  /// 按 key 取模型，取不到抛异常（配置写错要早失败，别静默跳过）。
  ModelConfig require(String key) {
    final m = models[key];
    if (m == null) {
      throw LlmException(
        kind: LlmErrorKind.unknown,
        message: '注册表里找不到模型 "$key"，请检查 models.json',
        modelKey: key,
      );
    }
    return m;
  }

  /// 已启用的模型列表（设置页展示用）。
  List<ModelConfig> get enabledModels =>
      models.values.where((m) => m.enabled).toList()
        ..sort((a, b) => a.displayName.compareTo(b.displayName));

  /// 从 JSON 字符串解析。
  factory ModelRegistry.parse(String jsonStr) {
    final root = jsonDecode(jsonStr) as Map<String, dynamic>;

    final gateway = root['gateway'] as Map<String, dynamic>?;
    final gatewayBase = gateway?['baseUrl'] as String? ?? '';

    final defaults = root['globalDefaults'] as Map<String, dynamic>? ?? const {};

    final rawModels = (root['models'] as List?) ?? const [];
    final models = <String, ModelConfig>{};
    for (final raw in rawModels) {
      final j = raw as Map<String, dynamic>;
      final cfg = _parseModel(j, gatewayBase, defaults);
      models[cfg.key] = cfg;
    }

    final presets = ((root['presets'] as List?) ?? const [])
        .map((e) => Preset.fromJson(e as Map<String, dynamic>))
        .toList();

    final errHandling =
        root['errorHandling'] as Map<String, dynamic>? ?? const {};

    return ModelRegistry(
      version: (root['version'] as num?)?.toInt() ?? 1,
      models: models,
      presets: presets.isEmpty
          ? [
              // 极端兜底：配置坏了也要能启动，让用户进设置页修。
              Preset(
                key: 'fallback',
                displayName: '默认',
                subtitle: '未能读取 presets',
                seats: models.keys.take(3).toList(),
                judge: models.keys.firstOrNull ?? '',
                summarizer: models.keys.firstOrNull ?? '',
                maxRounds: 2,
                allowModalities: const ['text', 'image'],
                isDefault: true,
              ),
            ]
          : presets,
      errorRules: parseErrorRules(Map<String, dynamic>.from(errHandling)),
      gatewayBaseUrl: gatewayBase,
      globalMaxTokens: (defaults['maxTokens'] as num?)?.toInt() ?? 4096,
      globalTimeoutSeconds:
          (defaults['timeoutSeconds'] as num?)?.toInt() ?? 180,
      globalTemperature:
          (defaults['temperature'] as num?)?.toDouble() ?? 0.6,
    );
  }

  static ModelConfig _parseModel(
    Map<String, dynamic> j,
    String gatewayBase,
    Map<String, dynamic> defaults,
  ) {
    final authJ = j['auth'] as Map<String, dynamic>? ?? const {};
    final capJ = j['capabilities'] as Map<String, dynamic>? ?? const {};
    final thinkJ = j['thinkingControl'] as Map<String, dynamic>?;
    final customJ = j['customSpec'] as Map<String, dynamic>?;
    final paramsJ = j['params'] as Map<String, dynamic>? ?? const {};

    // 参数兜底：没写 maxTokens 就用全局的。
    // 实测教训：绝不能让它落到默认小值（如 50），否则正文会空。
    final params = Map<String, dynamic>.from(paramsJ);
    params.putIfAbsent('maxTokens', () => defaults['maxTokens'] ?? 4096);
    params.putIfAbsent('temperature', () => defaults['temperature'] ?? 0.6);

    return ModelConfig(
      key: j['key'] as String,
      displayName: j['displayName'] as String? ?? j['key'] as String,
      vendor: j['vendor'] as String? ?? '',
      protocol: j['protocol'] as String? ?? 'openai',
      baseUrl: (j['baseUrl'] as String?)?.isNotEmpty == true
          ? j['baseUrl'] as String
          : gatewayBase,
      modelName: j['modelName'] as String? ?? '',
      auth: AuthSpec(
        type: authJ['type'] as String? ?? 'bearer',
        keyRef: authJ['keyRef'] as String?,
        headerName: authJ['headerName'] as String?,
        paramName: authJ['paramName'] as String?,
        prefix: authJ['prefix'] as String? ?? 'Bearer ',
      ),
      headers: ((j['headers'] as Map?) ?? const {})
          .map((k, v) => MapEntry(k.toString(), v.toString())),
      params: params,
      thinkingControl: thinkJ == null
          ? null
          : ThinkingControl(
              method: thinkJ['method'] as String? ?? 'none',
              canDisable: thinkJ['canDisable'] == true,
              levels: (thinkJ['levels'] as List?)?.cast<String>() ?? const [],
              verified: thinkJ['verified'] == true,
            ),
      capabilities: ModelCapabilities(
        jsonMode: capJ['jsonMode'] == true,
        contextWindow: (capJ['contextWindow'] as num?)?.toInt() ?? 32000,
        modalities:
            (capJ['modalities'] as List?)?.cast<String>() ?? const ['text'],
        reasoningField:
            capJ['reasoningField'] as String? ?? 'reasoning_content',
      ),
      customSpec: customJ == null
          ? null
          : CustomSpec(
              method: customJ['method'] as String? ?? 'POST',
              bodyTemplate: customJ['bodyTemplate'] as String? ?? '{}',
              streamMode: customJ['streamMode'] as String? ?? 'sse',
              deltaPath:
                  customJ['deltaPath'] as String? ?? 'choices.0.delta.content',
              doneMarker: customJ['doneMarker'] as String? ?? '[DONE]',
              errorPath: customJ['errorPath'] as String? ?? 'error.message',
            ),
      enabled: j['enabled'] != false,
    );
  }

  /// 从 asset 加载。
  static Future<ModelRegistry> loadFromAsset([
    String path = 'assets/models.json',
  ]) async {
    final s = await rootBundle.loadString(path);
    return ModelRegistry.parse(s);
  }
}

extension _FirstOrNull<E> on Iterable<E> {
  E? get firstOrNull => isEmpty ? null : first;
}
