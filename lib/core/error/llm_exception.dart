/// 统一异常与错误分类。
///
/// **这是实测算出来的最大坑**：部分网关/代理下，
/// 「密钥无效」和「模型无权限」**都返回 HTTP 401**。
/// 只看状态码会把「这个模型没开通」误判成「密钥坏了」，
/// 让用户反复重新粘贴一个其实完全正确的 Key。
///
/// 唯一可靠的区分方式是匹配 message 正文。
library;

/// 错误大类。UI 文案和「要不要重试」由此决定。
enum LlmErrorKind {
  /// 密钥本身无效（token 不对）。**不要重试**，直接让用户改配置。
  authInvalid,

  /// 密钥有效，但该模型未对这把钥匙开放。**不要重试**，让用户换模型。
  modelNotAllowed,

  /// 该模型强制思考，不接受 enable_thinking=false。
  /// 可以自动降级为 reasoning_effort 重试一次。
  thinkingNotSupported,

  /// 音频格式不认。让用户转码。
  badAudio,

  /// 撞限速。**要退避重试**。
  rateLimited,

  /// 配额/额度耗尽（如服务端账户额度用完）。**绝对不要重试**，重试只会白白消耗时间。
  quotaExhausted,

  /// 上下文超长。需要裁剪后重试。
  contextTooLong,

  /// 服务端 5xx。退避重试。
  serverError,

  /// 网络/超时。退避重试。
  network,

  /// 返回了空正文但没报错（max_tokens 太小的典型表现）。
  /// 处理方式：翻倍 max_tokens 重试。
  emptyContent,

  /// 其他没归类的。原样展示 message。
  unknown,
}

/// 带分类信息的异常。
class LlmException implements Exception {
  LlmException({
    required this.kind,
    required this.message,
    this.httpStatus,
    this.modelKey,
    this.rawBody,
    this.retryable,
  });

  final LlmErrorKind kind;

  /// 面向用户的说明（中文，可直接展示）。
  final String message;

  final int? httpStatus;

  /// 哪个模型出的错，用于「失败隔离」时标记具体席位。
  final String? modelKey;

  /// 原始响应体，排查用，不展示给用户。
  final String? rawBody;

  /// 覆盖默认的重试判断。
  final bool? retryable;

  /// 这一条错误该不该重试。
  bool get isRetryable =>
      retryable ??
      switch (kind) {
        LlmErrorKind.rateLimited ||
        LlmErrorKind.serverError ||
        LlmErrorKind.network ||
        LlmErrorKind.emptyContent ||
        LlmErrorKind.thinkingNotSupported => true,
        // 明确不该重试的：认证、权限、配额、音频格式。
        // 重试它们除了浪费时间没有任何意义。
        LlmErrorKind.authInvalid ||
        LlmErrorKind.modelNotAllowed ||
        LlmErrorKind.quotaExhausted ||
        LlmErrorKind.badAudio ||
        LlmErrorKind.contextTooLong ||
        LlmErrorKind.unknown => false,
      };

  /// 建议给用户看的操作。
  String get suggestion => switch (kind) {
        LlmErrorKind.authInvalid => '检查密钥是否复制完整（前后不要带空格）',
        LlmErrorKind.modelNotAllowed => '该模型未对你的密钥开放，请在设置里换一个',
        LlmErrorKind.thinkingNotSupported => '该模型强制思考，已自动改用档位控制',
        LlmErrorKind.badAudio => '请把音频转成 wav 或 mp3 再试',
        LlmErrorKind.rateLimited => '请求太密集，稍等几秒',
        LlmErrorKind.quotaExhausted => '服务端配额已用尽，请稍后重试或检查账户余额',
        LlmErrorKind.contextTooLong => '题目太长，请精简或开启分段摘要',
        LlmErrorKind.serverError => '网关临时故障，稍后重试',
        LlmErrorKind.network => '检查网络连接',
        LlmErrorKind.emptyContent => '正在用更大的 max_tokens 重试',
        LlmErrorKind.unknown => '请看原始错误信息',
      };

  @override
  String toString() => '[$kind] $message';
}

/// 把 HTTP 响应翻译成分类异常。
///
/// 匹配顺序很重要：先匹配具体的 message，再退到状态码。
class ErrorClassifier {
  ErrorClassifier(this.rules);

  /// 从 models.json 的 errorHandling 段解析而来，用户可自行增补。
  /// 结构：kind -> (http, match)
  final Map<LlmErrorKind, MatchRule> rules;

  LlmException classify({
    required int? status,
    required String? body,
    String? modelKey,
  }) {
    final text = body ?? '';

    // 第一优先：按 message 内容匹配。这一步能救回 90% 的误判。
    for (final entry in rules.entries) {
      final rule = entry.value;
      if (rule.http != null && status != null && rule.http != status) continue;
      if (rule.match != null && rule.match!.isNotEmpty && !_ciContains(text, rule.match!)) {
        continue;
      }
      return LlmException(
        kind: entry.key,
        message: _userMessage(entry.key),
        httpStatus: status,
        modelKey: modelKey,
        rawBody: body,
      );
    }

    // 第二优先：状态码兜底。
    // status 可能是 null（连响应都没拿到，纯网络错误）。
    if (status == null) {
      return LlmException(
        kind: LlmErrorKind.network,
        message: _userMessage(LlmErrorKind.network),
        modelKey: modelKey,
        rawBody: body,
      );
    }

    final kind = switch (status) {
      401 || 403 => LlmErrorKind.authInvalid,
      429 => LlmErrorKind.rateLimited,
      408 || 504 => LlmErrorKind.network,
      final s when s >= 500 => LlmErrorKind.serverError,
      400 when _ciContains(text, 'context') || _ciContains(text, 'too long') =>
        LlmErrorKind.contextTooLong,
      _ => LlmErrorKind.unknown,
    };

    return LlmException(
      kind: kind,
      message: _userMessage(kind),
      httpStatus: status,
      modelKey: modelKey,
      rawBody: body,
    );
  }

  static bool _ciContains(String haystack, String needle) =>
      haystack.toLowerCase().contains(needle.toLowerCase());

  static String _userMessage(LlmErrorKind k) => switch (k) {
        LlmErrorKind.authInvalid => '密钥无效',
        LlmErrorKind.modelNotAllowed => '该模型未对当前密钥开放',
        LlmErrorKind.thinkingNotSupported => '该模型不支持关闭思考',
        LlmErrorKind.badAudio => '音频格式不支持',
        LlmErrorKind.rateLimited => '请求过于频繁',
        LlmErrorKind.quotaExhausted => '配额已用尽',
        LlmErrorKind.contextTooLong => '输入超出上下文长度',
        LlmErrorKind.serverError => '网关服务异常',
        LlmErrorKind.network => '网络连接失败',
        LlmErrorKind.emptyContent => '返回内容为空',
        LlmErrorKind.unknown => '未知错误',
      };
}

/// 一条匹配规则。
class MatchRule {
  const MatchRule({this.http, this.match});
  final int? http;
  final String? match;

  /// 从 models.json 的一条规则解析。
  factory MatchRule.fromJson(Map<String, dynamic> j) => MatchRule(
        http: j['http'] as int?,
        match: j['match'] as String?,
      );
}

/// 解析 models.json 的 errorHandling 段。
///
/// 每条规则的字段：`http`（可选状态码）、`match`（可选，响应体包含的子串）。
/// 以下为常见形态示例（实际文案以你的服务为准，可在 models.json 里自行增补）：
///   authInvalid         : 401 "invalid api key"
///   modelNotAllowed     : 403 "model not found" / "access denied"
///   thinkingNotSupported: 400 "thinking cannot be disabled"
///   badAudio            : 400 "unsupported audio format"
Map<LlmErrorKind, MatchRule> parseErrorRules(Map<String, dynamic> errorHandling) {
  const mapping = {
    'authInvalid': LlmErrorKind.authInvalid,
    'modelNotAllowed': LlmErrorKind.modelNotAllowed,
    'thinkingNotSupported': LlmErrorKind.thinkingNotSupported,
    'badAudio': LlmErrorKind.badAudio,
    'rateLimited': LlmErrorKind.rateLimited,
    'quotaExhausted': LlmErrorKind.quotaExhausted,
    'contextTooLong': LlmErrorKind.contextTooLong,
  };

  final out = <LlmErrorKind, MatchRule>{};
  for (final entry in mapping.entries) {
    final raw = errorHandling[entry.key];
    if (raw is Map<String, dynamic>) {
      out[entry.value] = MatchRule.fromJson(raw);
    }
  }
  return out;
}
