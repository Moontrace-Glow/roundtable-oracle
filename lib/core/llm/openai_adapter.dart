/// OpenAI 兼容协议适配层。
///
/// 这是覆盖面最广的协议：绝大多数模型服务商和聚合网关
/// 都提供 OpenAI 兼容接口（`/chat/completions`）。
///
/// 适配层要处理的常见差异：
/// 1. 思考内容字段：多数实现放在 `choices[0].delta.reasoning_content`。
/// 2. 思考开关/档位参数支持度差异极大（见 ThinkingControl）。
/// 3. `max_tokens` 太小 → 正文空 + finish_reason=length，静默失败。
/// 4. usage 出现在独立的、无 choices 的 chunk 里。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../error/llm_exception.dart';
import '../net/sse.dart';
import 'adapter.dart';
import 'types.dart';

class OpenAiAdapter extends LlmAdapter {
  OpenAiAdapter(
    super.config,
    super.apiKey, {
    required Dio dio,
    required ErrorClassifier classifier,
    this.onUsage,
  })  : _dio = dio,
        _classifier = classifier;

  final Dio _dio;
  final ErrorClassifier _classifier;

  /// 用量回调（记账用）。也可以从流的 UsageChunk 拿，这里额外提供是为了
  /// 非流式调用时也能统计。
  final void Function(UsageChunk)? onUsage;

  /// 拼完整 URL。防重复 /v1：
  /// 用户可能填 `https://host:4000` 也可能填 `https://host:4000/v1`，
  /// 两种都要能跑。
  String get _chatUrl {
    var base = config.baseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/v1')) return '$base/chat/completions';
    return '$base/v1/chat/completions';
  }

  /// 组装请求头。认证方式由 auth.type 决定。
  Map<String, String> get _headers {
    final h = <String, String>{
      'Content-Type': 'application/json',
      'Accept': 'text/event-stream',
    };
    switch (config.auth.type) {
      case 'bearer':
        h['Authorization'] = '${config.auth.prefix}$apiKey';
      case 'header':
        if (config.auth.headerName != null) {
          h[config.auth.headerName!] = apiKey;
        }
      case 'query':
        break; // query 方式在 URL 上拼
      default:
        break;
    }
    h.addAll(config.headers);
    return h;
  }

  /// 把消息转成 OpenAI 格式。
  ///
  /// 多模态：content 用数组 [{type:text,...},{type:image_url,...}]。
  /// 纯文本时用字符串（更省 token，且兼容性最好）。
  dynamic _encodeMessage(LlmMessage m) {
    final role = switch (m.role) {
      LlmRole.system => 'system',
      LlmRole.user => 'user',
      LlmRole.assistant => 'assistant',
    };

    if (!m.hasMedia) {
      return {'role': role, 'content': m.plainText};
    }

    final parts = <Map<String, dynamic>>[];
    for (final p in m.parts) {
      switch (p) {
        case TextPart():
          parts.add({'type': 'text', 'text': p.text});
        case ImagePart():
          final url = p.isUrl
              ? p.url!
              : 'data:${p.mimeType ?? 'image/jpeg'};base64,'
                  '${base64Encode(p.bytes!)}';
          parts.add({
            'type': 'image_url',
            'image_url': {'url': url},
          });
        case AudioPart():
          // OpenAI 兼容层的音频输入用 input_audio。
          // 仅部分模型支持；不支持的服务会返回 400。
          parts.add({
            'type': 'input_audio',
            'input_audio': {
              'data': base64Encode(p.bytes),
              'format': p.mimeType.split('/').last,
            },
          });
      }
    }
    return {'role': role, 'content': parts};
  }

  /// 组装请求体。
  Map<String, dynamic> _body(LlmRequest req, {required bool stream}) {
    final params = Map<String, dynamic>.from(config.params);

    final body = <String, dynamic>{
      'model': config.modelName,
      'messages': req.messages.map(_encodeMessage).toList(),
      'stream': stream,
    };

    // temperature：请求优先，否则用配置。
    // 注意判断 0 值——裁判席可能真设 temperature=0。
    final temp = req.temperature ?? params['temperature'];
    if (temp is num) body['temperature'] = temp;

    // max_tokens：请求优先，否则配置，否则全局 4096。
    // 建议不要低于 2048，否则思考 token 可能吃光输出导致正文为空。
    final mt = req.maxTokens ??
        (params['maxTokens'] as num?)?.toInt() ??
        (params['max_tokens'] as num?)?.toInt() ??
        4096;
    body['max_tokens'] = mt;

    if (req.responseFormat != null) {
      body['response_format'] = {'type': req.responseFormat};
    }

    // 流式时要求返回 usage。这是精确统计 token 用量的来源。
    if (stream) {
      body['stream_options'] = {'include_usage': true};
    }

    // 思考控制参数。reasoningEffort 这类驼峰写法要转成蛇形。
    final thinking = req.extra['thinking'] as bool?;
    if (thinking != null) {
      body.addAll(thinkingParams(wantThinking: thinking));
    }
    final level = req.extra['thinkingLevel'] as String?;
    if (level != null) {
      body.addAll(thinkingParams(wantThinking: true, level: level));
    }

    // reasoning_effort 也可能直接写在 params 里（部分模型要求这样传）。
    if (params['reasoningEffort'] != null) {
      body['reasoning_effort'] = params['reasoningEffort'];
    }

    // 其余配置项透传（去掉已经处理过的和驼峰重复项）。
    for (final e in params.entries) {
      const skip = {
        'temperature', 'maxTokens', 'max_tokens', 'stream',
        'reasoningEffort', 'enable_thinking',
      };
      if (skip.contains(e.key)) continue;
      body.putIfAbsent(e.key, () => e.value);
    }

    // 请求级逃生口：原样合并，优先级最高。
    for (final e in req.extra.entries) {
      if (e.key == 'thinking' || e.key == 'thinkingLevel') continue;
      body[e.key] = e.value;
    }

    return body;
  }

  @override
  Stream<LlmChunk> chatStream(LlmRequest request) async* {
    final body = _body(request, stream: true);

    late final Response<ResponseBody> resp;
    try {
      resp = await _dio.post<ResponseBody>(
        _chatUrl,
        data: body,
        options: Options(
          headers: _headers,
          responseType: ResponseType.stream,
          // 不用 Dio 的 validateStatus，全部自己判，
          // 因为 401 有两种含义必须看 body。
          validateStatus: (_) => true,
          receiveTimeout: const Duration(seconds: 300),
          sendTimeout: const Duration(seconds: 30),
        ),
      );
    } on DioException catch (e) {
      throw _classifier.classify(
        status: e.response?.statusCode,
        body: e.message,
        modelKey: key,
      );
    }

    final status = resp.statusCode ?? 0;
    final rawStream = resp.data?.stream;

    // 非 200：把 body 读完再分类。这一步不能省——
    // 401 到底是「密钥错」还是「模型没权限」，全看 body。
    if (status != 200) {
      final errBody = rawStream == null
          ? (resp.data?.toString() ?? '')
          : await _drain(rawStream);
      throw _classifier.classify(
        status: status,
        body: errBody,
        modelKey: key,
      );
    }

    if (rawStream == null) {
      throw LlmException(
        kind: LlmErrorKind.unknown,
        message: '响应体为空',
        modelKey: key,
      );
    }

    var sawContent = false;
    var sawDone = false;
    String? finishReason;
    var inputTok = 0;
    var outputTok = 0;
    var reasoningTok = 0;

    try {
      await for (final payload in sseLines(rawStream)) {
        if (isDoneMarker(payload, '[DONE]')) {
          sawDone = true;
          break;
        }

        dynamic json;
        try {
          json = jsonDecode(payload);
        } catch (_) {
          continue; // 坏行跳过，不要因此中断整场
        }

        // 上游直接吐 error（有的代理这么干）。
        final errMsg = jsonPath(json, 'error.message') ??
            jsonPath(json, 'error.msg') ??
            (json is Map && json['error'] is String ? json['error'] : null);
        if (errMsg != null) {
          throw _classifier.classify(
            status: status,
            body: errMsg.toString(),
            modelKey: key,
          );
        }

        // 思考内容（先于正文，通常也在同一 chunk）。
        //
        // ⚠️ 这里踩过一个只在真机才暴露的坑：`reasoningField` 在 models.json
        // 里通常写成裸字段名 `reasoning_content`，但它在响应体里的真实位置是
        // `choices[0].delta.reasoning_content`。早先直接把裸名传给 jsonPath，
        // 等于在 JSON 顶层找这个键，永远返回 null ——
        // 表现是「思考内容一个字都不显示」，而 curl 明明能抓到 reasoning。
        // 所以这里要先把裸名补成完整路径，同时兼容有人直接写完整路径。
        final rField = config.capabilities.reasoningField;
        final rPath = rField.contains('.')
            ? rField
            : 'choices.0.delta.$rField';
        final reasoning = jsonPath(json, rPath);
        if (reasoning is String && reasoning.isNotEmpty) {
          yield ReasoningDelta(reasoning);
        }

        // 正文增量。
        final delta = jsonPath(json, 'choices.0.delta.content');
        if (delta is String && delta.isNotEmpty) {
          sawContent = true;
          yield TextDelta(delta);
        }

        // finish_reason 可能在 delta 或 message 里。
        final fr = jsonPath(json, 'choices.0.finish_reason');
        if (fr is String) finishReason = fr;

        // usage chunk：没有 choices，只有 usage。
        // **必须单独处理**，否则会漏掉记账。
        final usage = jsonPath(json, 'usage');
        if (usage is Map) {
          final i = (usage['prompt_tokens'] as num?)?.toInt() ?? 0;
          final o = (usage['completion_tokens'] as num?)?.toInt() ?? 0;
          final r = (jsonPath(usage, 'completion_tokens_details.reasoning_tokens')
                      as num?)
                  ?.toInt() ??
              0;
          if (i > 0 || o > 0) {
            inputTok = i;
            outputTok = o;
            reasoningTok = r;
          }
        }
      }
    } on LlmException {
      rethrow;
    } catch (e) {
      // 流中途断了（网络抖动）。已吐出的内容不回收，让上层决定是否续跑。
      throw LlmException(
        kind: LlmErrorKind.network,
        message: '流式连接中断：$e',
        modelKey: key,
      );
    }

    // 记账。usage 优先用上游的，没有就用粗略估算。
    if (inputTok == 0 && outputTok == 0) {
      // 估算：中文约 1.5 字/token，英文约 4 字符/token。
      inputTok = _estimateTokens(request.messages.map((m) => m.plainText).join());
      outputTok = sawContent ? 200 : 0;
    }
    final usageChunk = UsageChunk(
      inputTokens: inputTok,
      outputTokens: outputTok,
      reasoningTokens: reasoningTok,
    );
    onUsage?.call(usageChunk);
    yield usageChunk;

    // 空正文检测：这是最隐蔽的失败。
    // max_tokens 被思考吃光时，不报错、finish_reason=length、正文为空。
    if (!sawContent && (finishReason == 'length' || finishReason == 'max_tokens')) {
      throw LlmException(
        kind: LlmErrorKind.emptyContent,
        message: '输出被截断且正文为空（max_tokens=$outputTok 可能被思考占用）',
        modelKey: key,
      );
    }

    yield DoneChunk(finishReason: finishReason ?? (sawDone ? 'stop' : null));
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    final body = _body(request, stream: false);
    body.remove('stream_options');
    body['stream'] = false;

    try {
      final resp = await _dio.post<dynamic>(
        _chatUrl,
        data: body,
        options: Options(
          headers: _headers,
          validateStatus: (_) => true,
          receiveTimeout: const Duration(seconds: 300),
        ),
      );

      final status = resp.statusCode ?? 0;
      final data = resp.data;

      if (status != 200) {
        throw _classifier.classify(
          status: status,
          body: data is String ? data : jsonEncode(data),
          modelKey: key,
        );
      }

      final content = jsonPath(data, 'choices.0.message.content') as String? ?? '';
      final reasoning =
          jsonPath(data, 'choices.0.message.reasoning_content') as String?;
      final usage = jsonPath(data, 'usage');
      final i = (jsonPath(usage, 'prompt_tokens') as num?)?.toInt() ?? 0;
      final o = (jsonPath(usage, 'completion_tokens') as num?)?.toInt() ?? 0;

      if (i > 0 || o > 0) {
        onUsage?.call(UsageChunk(inputTokens: i, outputTokens: o));
      }

      return LlmResult(
        text: content,
        reasoning: reasoning,
        inputTokens: i,
        outputTokens: o,
        finishReason: jsonPath(data, 'choices.0.finish_reason') as String?,
      );
    } on LlmException {
      rethrow;
    } on DioException catch (e) {
      throw _classifier.classify(
        status: e.response?.statusCode,
        body: e.message,
        modelKey: key,
      );
    }
  }

  /// 把流读干净，返回文本。用于错误响应体。
  Future<String> _drain(Stream<List<int>> s) async {
    final buf = StringBuffer();
    try {
      await for (final chunk in const Utf8Decoder(allowMalformed: true).bind(s)) {
        buf.write(chunk);
        if (buf.length > 8192) break; // 错误信息不会太长，防爆内存
      }
    } catch (_) {}
    return buf.toString();
  }

  static int _estimateTokens(String text) {
    if (text.isEmpty) return 0;
    var cjk = 0;
    for (final r in text.runes) {
      if (r >= 0x4E00 && r <= 0x9FFF) cjk++;
    }
    final other = text.length - cjk;
    return (cjk / 1.5 + other / 4.0).ceil();
  }
}
