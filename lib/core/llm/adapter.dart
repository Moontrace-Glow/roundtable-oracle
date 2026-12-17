/// LLM 协议适配层抽象接口。
///
/// 架构位置：
///   编排引擎 / UI
///        ↓  只依赖这个接口
///   LlmAdapter（抽象）
///        ↓  protocol 字段决定用哪个实现
///   OpenAiAdapter / AnthropicAdapter / GeminiAdapter / CustomAdapter
///
/// 关键约束：**上层代码不允许出现任何厂商名**。
/// 加模型只改 assets/models.json，不改这里，更不重新打包（除新增协议外）。
library;

import 'types.dart';

/// 模型在注册表里的静态配置。从 models.json 解析而来。
class ModelConfig {
  const ModelConfig({
    required this.key,
    required this.displayName,
    required this.protocol,
    required this.baseUrl,
    required this.modelName,
    required this.auth,
    this.headers = const {},
    this.params = const {},
    this.thinkingControl,
    this.capabilities = const ModelCapabilities(),
    this.customSpec,
    this.enabled = true,
    this.vendor = '',
  });

  /// 内部唯一编号，如 'example-a'。数据库里存的是它。
  final String key;
  final String displayName;
  final String vendor;

  /// 'openai' | 'anthropic' | 'gemini' | 'custom'
  final String protocol;
  final String baseUrl;
  final String modelName;

  /// 认证方式。真实 Key 不在这里，在安全存储里按 keyRef 取。
  final AuthSpec auth;

  /// 额外请求头（少数代理需要）。
  final Map<String, String> headers;

  /// 采样参数：temperature / maxTokens / stream / reasoningEffort ...
  final Map<String, dynamic> params;

  /// 思考档位控制方式。各家差异极大，见 ThinkingControl。
  final ThinkingControl? thinkingControl;

  final ModelCapabilities capabilities;

  /// 仅 protocol == 'custom' 时使用。
  final CustomSpec? customSpec;

  final bool enabled;

  /// 该模型的上下文窗口（token），用于超长裁剪。
  int get contextWindow => capabilities.contextWindow;

  /// 是否支持指定模态输入。
  bool supportsModality(String m) => capabilities.modalities.contains(m);

  /// 只有一个纯文本模型时，带图题必须跳过它（否则 400）。
  bool get isTextOnly => capabilities.modalities.length == 1 &&
      capabilities.modalities.first == 'text';
}

/// 认证方式。
///
/// 为什么不直接把 Key 写进 JSON：导出/分享配置文件时不会泄露密钥。
/// keyRef 只是「保险箱的钥匙编号」，真钥匙在 flutter_secure_storage 里。
class AuthSpec {
  const AuthSpec({
    required this.type,
    this.keyRef,
    this.headerName,
    this.paramName,
    this.prefix = 'Bearer ',
  });

  /// 'bearer' | 'header' | 'query' | 'none'
  final String type;
  final String? keyRef;
  final String? headerName;
  final String? paramName;

  /// bearer 类型时的前缀。有些自建服务不要 "Bearer "。
  final String prefix;
}

/// 思考档位控制。**这是实测踩坑最多的地方**。
///
/// 三种已知方式：
/// 1. enable_thinking: true/false —— 能彻底关掉思考的模型。
/// 2. reasoning_effort: low/high/max —— 强制思考、只能调档的模型；
///    这类模型传 enable_thinking=false 可能直接 400「该模型始终思考」。
/// 3. 不支持关闭 —— 忽略 enable_thinking=false，照样思考。
///
/// 具体某个模型属于哪种、怎么写，以服务商文档和你自己的实测为准。
class ThinkingControl {
  const ThinkingControl({
    required this.method,
    required this.canDisable,
    this.levels = const [],
    this.verified = false,
  });

  /// 'enable_thinking' | 'reasoning_effort' | 'none'
  final String method;

  /// 能否完全关闭思考。false 表示只能调档或无法控制。
  final bool canDisable;

  /// method == 'reasoning_effort' 时可选档位。
  final List<String> levels;

  /// 是否经过实测验证（没验证的配置不要写 verified: true）。
  final bool verified;

  /// 生成要合并进请求体的参数。
  Map<String, dynamic> buildParams({required bool wantThinking, String? level}) {
    switch (method) {
      case 'enable_thinking':
        // 注意：即使 canDisable == false，也照传 false。
        // 有的模型会静默忽略（无害），有的会报错（由错误处理层捕获后降级）。
        return {'enable_thinking': wantThinking && !canDisable ? true : wantThinking};
      case 'reasoning_effort':
        final effective = level ?? (levels.isNotEmpty ? levels.first : 'low');
        return {'reasoning_effort': effective};
      default:
        return const {};
    }
  }
}

/// 模型能力声明。编排引擎靠它做「模态冲突拦截」和「长上下文裁剪」。
class ModelCapabilities {
  const ModelCapabilities({
    this.jsonMode = false,
    this.contextWindow = 32000,
    this.modalities = const ['text'],
    this.reasoningField = 'reasoning_content',
  });

  final bool jsonMode;
  final int contextWindow;

  /// 'text' / 'image' / 'video' / 'audio' 的子集。
  final List<String> modalities;

  /// 思考内容从响应体的哪个字段取。多数 OpenAI 兼容实现用 reasoning_content。
  final String reasoningField;
}

/// 自定义协议规格（只给接不了标准协议的野服务用）。
class CustomSpec {
  const CustomSpec({
    required this.method,
    required this.bodyTemplate,
    this.streamMode = 'sse',
    this.deltaPath = 'choices.0.delta.content',
    this.doneMarker = '[DONE]',
    this.errorPath = 'error.message',
  });

  final String method;

  /// 请求体模板，占位符 {{prompt}} / {{history}} / {{system}}。
  final String bodyTemplate;

  /// 'sse' | 'ndjson' | 'none'
  final String streamMode;

  /// 从哪个路径取正文增量，用点号分隔，数字表示数组下标。
  final String deltaPath;

  final String doneMarker;
  final String errorPath;
}

/// 适配层统一接口。
///
/// 所有方法都可能抛 LlmException（见 error/llm_exception.dart），
/// 上层必须 try/catch 做「单席失败隔离」——一个模型挂了不能让整场辩论崩掉。
abstract class LlmAdapter {
  LlmAdapter(this.config, this.apiKey);

  final ModelConfig config;

  /// 已解密的真实 Key。构造时由上层从安全存储取出注入。
  final String apiKey;

  String get key => config.key;

  /// 流式对话。这是主路径，辩论全程走这里。
  ///
  /// 返回的 Stream 必须：
  /// - 先吐出若干 TextDelta / ReasoningDelta
  /// - 最后吐一个 UsageChunk（若上游支持）
  /// - 再吐一个 DoneChunk
  /// 中途出错则抛出 LlmException，Stream 关闭。
  Stream<LlmChunk> chatStream(LlmRequest request);

  /// 非流式对话。用于「探测模型是否可用」和「裁判出报告」这类短调用。
  Future<LlmResult> chat(LlmRequest request);

  /// 连通性探测：发一个极短请求，返回耗时和是否可用。
  /// 设置页「测试」按钮调它。
  Future<ProbeResult> probe() async {
    final started = DateTime.now();
    try {
      final r = await chat(LlmRequest(
        messages: [LlmMessage.text(LlmRole.user, '回复"ok"两个字，不要其他内容')],
        maxTokens: 64, // 探测给足空间，避免 thinking 吃光配额
        stream: false,
      ));
      return ProbeResult(
        ok: !r.isEmpty,
        latency: DateTime.now().difference(started),
        detail: r.isEmpty ? '返回空内容' : null,
      );
    } catch (e) {
      return ProbeResult(
        ok: false,
        latency: DateTime.now().difference(started),
        detail: e.toString(),
      );
    }
  }

  /// 按配置的档位调整思考强度。辩论场景各角色需求不同：
  /// 辩手要思考（深度解题），摘要官和裁判可以关掉以缩短耗时。
  Map<String, dynamic> thinkingParams({required bool wantThinking, String? level}) {
    final tc = config.thinkingControl;
    if (tc == null) return const {};
    return tc.buildParams(wantThinking: wantThinking, level: level);
  }
}

/// 探测结果。
class ProbeResult {
  const ProbeResult({required this.ok, required this.latency, this.detail});
  final bool ok;
  final Duration latency;
  final String? detail;
}
