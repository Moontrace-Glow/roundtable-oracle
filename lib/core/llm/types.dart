/// 各协议适配层共用的请求/响应类型。
///
/// 设计原则：这里只放「所有厂商都有的概念」，不放任何一家独有的字段。
/// 厂商差异由各 ProtocolAdapter 内部消化（见 spec §9.4「适配层要抹平的 8 个坑」）。
library;

import 'dart:typed_data';

/// 消息角色。四家协议都有这三个角色，映射关系：
/// - openai   : system / user / assistant
/// - anthropic: system 单独一个字段，user / assistant
/// - gemini   : systemInstruction 单独，user / model
enum LlmRole { system, user, assistant }

/// 输入内容的一个片段。多模态输入用「片段列表」表达，
/// 这样纯文本模型和视觉模型可以走同一条代码路径。
sealed class ContentPart {
  const ContentPart();
}

/// 纯文本片段。
class TextPart extends ContentPart {
  const TextPart(this.text);
  final String text;
}

/// 图片片段。两种来源：URL 或 本地字节（转 base64 内联传）。
class ImagePart extends ContentPart {
  const ImagePart.url(this.url) : bytes = null, mimeType = null;
  const ImagePart.bytes(this.bytes, this.mimeType) : url = null;

  final String? url;
  final Uint8List? bytes;
  final String? mimeType;

  bool get isUrl => url != null;
}

/// 音频片段（仅部分模型支持）。
class AudioPart extends ContentPart {
  const AudioPart(this.bytes, this.mimeType);
  final Uint8List bytes;
  final String mimeType;
}

/// 一条对话消息。
class LlmMessage {
  const LlmMessage({required this.role, required this.parts});

  /// 便捷构造：纯文本消息。
  factory LlmMessage.text(LlmRole role, String text) =>
      LlmMessage(role: role, parts: [TextPart(text)]);

  final LlmRole role;
  final List<ContentPart> parts;

  /// 提取全部文本（给不需要多模态的场景用）。
  String get plainText => parts.whereType<TextPart>().map((p) => p.text).join('\n');

  /// 是否含非文本内容。
  bool get hasMedia => parts.any((p) => p is! TextPart);
}

/// 一次请求的完整参数。
class LlmRequest {
  const LlmRequest({
    required this.messages,
    this.temperature,
    this.maxTokens,
    this.stream = true,
    this.responseFormat,
    this.extra = const {},
  });

  final List<LlmMessage> messages;
  final double? temperature;
  final int? maxTokens;
  final bool stream;

  /// 'json_object' 之类。不需要就留 null。
  final String? responseFormat;

  /// 协议专属参数逃生口（如 reasoning_effort、enable_thinking）。
  /// 适配层会把它原样合并进请求体。
  final Map<String, dynamic> extra;
}

/// 流式返回的单个增量。
sealed class LlmChunk {
  const LlmChunk();
}

/// 正文增量。
class TextDelta extends LlmChunk {
  const TextDelta(this.text);
  final String text;
}

/// 思考过程增量（多数 OpenAI 兼容实现的 reasoning_content）。
/// UI 上通常折叠显示，不计入正文长度判断。
class ReasoningDelta extends LlmChunk {
  const ReasoningDelta(this.text);
  final String text;
}

/// 用量统计。**只在流结束时出现一次**（stream_options.include_usage）。
class UsageChunk extends LlmChunk {
  const UsageChunk({
    required this.inputTokens,
    required this.outputTokens,
    this.reasoningTokens = 0,
  });

  final int inputTokens;
  final int outputTokens;

  /// 思考 token。多数厂商把它算进 outputTokens 里，这里单列只是为了展示。
  final int reasoningTokens;

  int get totalTokens => inputTokens + outputTokens;
}

/// 流结束信号，携带终止原因。
class DoneChunk extends LlmChunk {
  const DoneChunk({this.finishReason});
  final String? finishReason;

  /// 是否因为撞到 max_tokens 被截断。
  /// **实测陷阱**：max_tokens 太小会导致正文为空 + finish_reason=length，
  /// 不报错、静默返回空白。上层必须检查这个标志并自动翻倍重试。
  bool get isTruncated => finishReason == 'length' || finishReason == 'max_tokens';
}

/// 一次非流式调用的完整结果（探测连通性时用）。
class LlmResult {
  const LlmResult({
    required this.text,
    this.reasoning,
    this.inputTokens = 0,
    this.outputTokens = 0,
    this.finishReason,
  });

  final String text;
  final String? reasoning;
  final int inputTokens;
  final int outputTokens;
  final String? finishReason;

  bool get isEmpty => text.trim().isEmpty;
}
