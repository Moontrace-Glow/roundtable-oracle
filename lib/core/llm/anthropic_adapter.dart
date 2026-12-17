/// Anthropic Messages API 适配层。
///
/// 与 OpenAI 协议的关键差异（适配层要抹平的）：
/// 1. system 消息**不在 messages 数组里**，是顶层独立字段 `system`。
/// 2. 认证头是 `x-api-key`，不是 `Authorization: Bearer`。
/// 3. 必须显式传 `anthropic-version` 头。
/// 4. `max_tokens` 是**必填项**，不传直接 400。
/// 5. 流式事件是具名事件（message_start / content_block_delta / message_delta），
///    不是单纯的 delta 累加。思考内容走 `thinking_delta`。
/// 6. 图片格式是 `{type:image, source:{type:base64,...}}`，不是 image_url。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../error/llm_exception.dart';
import '../net/sse.dart';
import 'adapter.dart';
import 'types.dart';

class AnthropicAdapter extends LlmAdapter {
  AnthropicAdapter(
    super.config,
    super.apiKey, {
    required Dio dio,
    required ErrorClassifier classifier,
    this.apiVersion = '2023-06-01',
    this.onUsage,
  })  : _dio = dio,
        _classifier = classifier;

  final Dio _dio;
  final ErrorClassifier _classifier;
  final String apiVersion;
  final void Function(UsageChunk)? onUsage;

  String get _url {
    var base = config.baseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (base.endsWith('/messages')) return base;
    return '$base/v1/messages';
  }

  Map<String, String> get _headers {
    final h = <String, String>{
      'Content-Type': 'application/json',
      'anthropic-version': apiVersion,
      'x-api-key': apiKey,
    };
    h.addAll(config.headers);
    return h;
  }

  /// Anthropic 把 system 单独拎出来，多条 system 用 \n\n 合并。
  String? _system(List<LlmMessage> msgs) {
    final sys = msgs
        .where((m) => m.role == LlmRole.system)
        .map((m) => m.plainText)
        .where((t) => t.trim().isNotEmpty)
        .toList();
    return sys.isEmpty ? null : sys.join('\n\n');
  }

  dynamic _encodeContent(LlmMessage m) {
    if (!m.hasMedia) return m.plainText;

    final out = <Map<String, dynamic>>[];
    for (final p in m.parts) {
      switch (p) {
        case TextPart():
          out.add({'type': 'text', 'text': p.text});
        case ImagePart():
          if (p.isUrl) {
            out.add({
              'type': 'image',
              'source': {'type': 'url', 'url': p.url},
            });
          } else {
            out.add({
              'type': 'image',
              'source': {
                'type': 'base64',
                'media_type': p.mimeType ?? 'image/jpeg',
                'data': base64Encode(p.bytes!),
              },
            });
          }
        case AudioPart():
          // Anthropic 目前不支持音频输入，忽略并留给上层拦截。
          break;
      }
    }
    return out;
  }

  Map<String, dynamic> _body(LlmRequest req, {required bool stream}) {
    final params = Map<String, dynamic>.from(config.params);

    // Anthropic 不接受 messages 里有 system role，必须过滤。
    final msgs = req.messages.where((m) => m.role != LlmRole.system).map((m) {
      return {
        'role': m.role == LlmRole.assistant ? 'assistant' : 'user',
        'content': _encodeContent(m),
      };
    }).toList();

    final body = <String, dynamic>{
      'model': config.modelName,
      'messages': msgs,
      // max_tokens 必填。给足空间，理由同 OpenAI（思考 token 共用配额）。
      'max_tokens': req.maxTokens ??
          (params['maxTokens'] as num?)?.toInt() ??
          4096,
      'stream': stream,
    };

    final sys = _system(req.messages);
    if (sys != null) body['system'] = sys;

    final temp = req.temperature ?? params['temperature'];
    if (temp is num) body['temperature'] = temp;

    // 思考控制：Anthropic 用 thinking: {type: enabled, budget_tokens: N}
    final thinking = req.extra['thinking'] as bool?;
    if (thinking == true) {
      body['thinking'] = {
        'type': 'enabled',
        'budget_tokens': ((body['max_tokens'] as int) * 0.6).round(),
      };
    }

    // 其余透传（去重）。
    const skip = {'temperature', 'maxTokens', 'max_tokens', 'stream'};
    for (final e in params.entries) {
      if (skip.contains(e.key)) continue;
      body.putIfAbsent(e.key, () => e.value);
    }
    for (final e in req.extra.entries) {
      if (e.key == 'thinking') continue;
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
        _url,
        data: body,
        options: Options(
          headers: _headers,
          responseType: ResponseType.stream,
          validateStatus: (_) => true,
          receiveTimeout: const Duration(seconds: 300),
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
    final raw = resp.data?.stream;

    if (status != 200) {
      final eb = raw == null ? '' : await _drain(raw);
      throw _classifier.classify(status: status, body: eb, modelKey: key);
    }
    if (raw == null) {
      throw LlmException(
        kind: LlmErrorKind.unknown,
        message: '响应体为空',
        modelKey: key,
      );
    }

    var sawContent = false;
    var inputTok = 0;
    var outputTok = 0;
    var reasoningTok = 0;
    String? stopReason;

    try {
      await for (final payload in sseLines(raw)) {
        // Anthropic 的 SSE 是 data: {json}，但 event 类型在 JSON 的 type 字段里。
        dynamic json;
        try {
          json = jsonDecode(payload);
        } catch (_) {
          continue;
        }

        final type = jsonPath(json, 'type') as String?;

        // 错误事件
        if (type == 'error') {
          final msg = jsonPath(json, 'error.message')?.toString() ?? '未知错误';
          throw _classifier.classify(status: status, body: msg, modelKey: key);
        }

        switch (type) {
          case 'message_start':
            // 输入 token 在这里给出。
            final usage = jsonPath(json, 'message.usage');
            inputTok = (jsonPath(usage, 'input_tokens') as num?)?.toInt() ?? 0;

          case 'content_block_delta':
            final delta = jsonPath(json, 'delta');
            final dt = jsonPath(delta, 'type') as String?;

            if (dt == 'text_delta') {
              final t = jsonPath(delta, 'text');
              if (t is String && t.isNotEmpty) {
                sawContent = true;
                yield TextDelta(t);
              }
            } else if (dt == 'thinking_delta') {
              // 思考内容。Anthropic 叫 thinking，OpenAI 叫 reasoning_content。
              final t = jsonPath(delta, 'thinking');
              if (t is String && t.isNotEmpty) {
                yield ReasoningDelta(t);
                reasoningTok += (t.length / 3).ceil();
              }
            }

          case 'message_delta':
            // 输出 token 和停止原因在最后一个 delta 里。
            final usage = jsonPath(json, 'usage');
            final o = (jsonPath(usage, 'output_tokens') as num?)?.toInt();
            if (o != null) outputTok = o;
            stopReason = jsonPath(json, 'delta.stop_reason') as String?;

          case 'message_stop':
            break;
        }
      }
    } on LlmException {
      rethrow;
    } catch (e) {
      throw LlmException(
        kind: LlmErrorKind.network,
        message: '流式连接中断：$e',
        modelKey: key,
      );
    }

    if (inputTok == 0 && outputTok == 0) {
      inputTok = _estimateTokens(request.messages.map((m) => m.plainText).join());
      outputTok = sawContent ? 200 : 0;
    }
    final usage = UsageChunk(
      inputTokens: inputTok,
      outputTokens: outputTok,
      reasoningTokens: reasoningTok,
    );
    onUsage?.call(usage);
    yield usage;

    if (!sawContent && stopReason == 'max_tokens') {
      throw LlmException(
        kind: LlmErrorKind.emptyContent,
        message: '输出被截断且正文为空',
        modelKey: key,
      );
    }

    // Anthropic 的 stop_reason 映射到 OpenAI 习惯。
    final fr = switch (stopReason) {
      'max_tokens' => 'length',
      'end_turn' || 'stop_sequence' => 'stop',
      _ => stopReason,
    };
    yield DoneChunk(finishReason: fr);
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    final body = _body(request, stream: false);
    try {
      final resp = await _dio.post<dynamic>(
        _url,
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

      // Anthropic 的 content 是 block 数组，文本要拼起来。
      final blocks = jsonPath(data, 'content');
      final buf = StringBuffer();
      final rbuf = StringBuffer();
      if (blocks is List) {
        for (final b in blocks) {
          final t = jsonPath(b, 'type');
          if (t == 'text') buf.write(jsonPath(b, 'text') ?? '');
          if (t == 'thinking') rbuf.write(jsonPath(b, 'thinking') ?? '');
        }
      }

      final usage = jsonPath(data, 'usage');
      final i = (jsonPath(usage, 'input_tokens') as num?)?.toInt() ?? 0;
      final o = (jsonPath(usage, 'output_tokens') as num?)?.toInt() ?? 0;
      if (i > 0 || o > 0) {
        onUsage?.call(UsageChunk(inputTokens: i, outputTokens: o));
      }

      return LlmResult(
        text: buf.toString(),
        reasoning: rbuf.isEmpty ? null : rbuf.toString(),
        inputTokens: i,
        outputTokens: o,
        finishReason: jsonPath(data, 'stop_reason') as String?,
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

  Future<String> _drain(Stream<List<int>> s) async {
    final buf = StringBuffer();
    try {
      await for (final c in const Utf8Decoder(allowMalformed: true).bind(s)) {
        buf.write(c);
        if (buf.length > 8192) break;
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
    return (cjk / 1.5 + (text.length - cjk) / 4.0).ceil();
  }
}
