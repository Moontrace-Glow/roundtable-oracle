/// Google Gemini generateContent 适配层。
///
/// 与 OpenAI 协议的关键差异（适配层要抹平的）：
/// 1. 路径带模型名：`/v1beta/models/{model}:streamGenerateContent?alt=sse`。
/// 2. 认证用 URL 参数 `?key=xxx`（也可用 x-goog-api-key 头）。
/// 3. 角色名是 `user` / `model`，不是 `assistant`。
/// 4. system 走顶层 `systemInstruction`。
/// 5. 正文路径是 `candidates[0].content.parts[*].text`（**多 part，要拼**）。
/// 6. 思考内容在 `parts[*].thought == true` 的 part 里。
/// 7. 参数名是 camelCase：maxOutputTokens / topP / topK。
/// 8. 图片是 `inlineData: {mimeType, data}`（base64）。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../error/llm_exception.dart';
import '../net/sse.dart';
import 'adapter.dart';
import 'types.dart';

class GeminiAdapter extends LlmAdapter {
  GeminiAdapter(
    super.config,
    super.apiKey, {
    required Dio dio,
    required ErrorClassifier classifier,
    this.onUsage,
  })  : _dio = dio,
        _classifier = classifier;

  final Dio _dio;
  final ErrorClassifier _classifier;
  final void Function(UsageChunk)? onUsage;

  String _url({required bool stream}) {
    var base = config.baseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    // baseUrl 可能已带 /v1beta，也可能没带。
    if (!base.contains('/v1beta') && !base.contains('/v1')) {
      base = '$base/v1beta';
    }
    final action = stream ? 'streamGenerateContent' : 'generateContent';
    final q = stream ? '?alt=sse' : '';
    final auth = config.auth.type == 'query'
        ? (stream ? '&key=$apiKey' : '?key=$apiKey')
        : '';
    return '$base/models/${config.modelName}:$action$q$auth';
  }

  Map<String, String> get _headers {
    final h = <String, String>{'Content-Type': 'application/json'};
    if (config.auth.type == 'header') {
      h['x-goog-api-key'] = apiKey;
    }
    h.addAll(config.headers);
    return h;
  }

  Map<String, dynamic> _encodeParts(LlmMessage m) {
    final parts = <Map<String, dynamic>>[];
    for (final p in m.parts) {
      switch (p) {
        case TextPart():
          if (p.text.isNotEmpty) parts.add({'text': p.text});
        case ImagePart():
          if (p.isUrl) {
            // Gemini 对 URL 图片支持有限，走 fileData。
            parts.add({
              'fileData': {'mimeType': p.mimeType ?? 'image/jpeg', 'fileUri': p.url},
            });
          } else {
            parts.add({
              'inlineData': {
                'mimeType': p.mimeType ?? 'image/jpeg',
                'data': base64Encode(p.bytes!),
              },
            });
          }
        case AudioPart():
          parts.add({
            'inlineData': {
              'mimeType': p.mimeType,
              'data': base64Encode(p.bytes),
            },
          });
      }
    }
    return {'role': m.role == LlmRole.assistant ? 'model' : 'user', 'parts': parts};
  }

  Map<String, dynamic> _body(LlmRequest req) {
    final params = Map<String, dynamic>.from(config.params);

    final contents = req.messages
        .where((m) => m.role != LlmRole.system)
        .map(_encodeParts)
        .toList();

    final sysText = req.messages
        .where((m) => m.role == LlmRole.system)
        .map((m) => m.plainText)
        .where((t) => t.trim().isNotEmpty)
        .join('\n\n');

    final gen = <String, dynamic>{};
    // Gemini 用 camelCase：maxOutputTokens。
    final mt = req.maxTokens ??
        (params['maxOutputTokens'] as num?)?.toInt() ??
        (params['maxTokens'] as num?)?.toInt() ??
        4096;
    gen['maxOutputTokens'] = mt;

    final temp = req.temperature ?? params['temperature'];
    if (temp is num) gen['temperature'] = temp;

    if (params['topP'] != null) gen['topP'] = params['topP'];
    if (params['topK'] != null) gen['topK'] = params['topK'];
    if (req.responseFormat != null) {
      gen['responseMimeType'] = 'application/json';
    }

    // Gemini 2.5+ 的思考控制：thinkingConfig.thinkingBudget（0 = 关闭）。
    final think = req.extra['thinking'] as bool?;
    final tc = config.thinkingControl;
    if (think != null && tc?.method == 'thinking_budget') {
      gen['thinkingConfig'] = {'thinkingBudget': think ? -1 : 0};
    }
    if (params['thinkingBudget'] != null) {
      gen['thinkingConfig'] = {'thinkingBudget': params['thinkingBudget']};
    }

    final body = <String, dynamic>{
      'contents': contents,
      'generationConfig': gen,
    };
    if (sysText.isNotEmpty) {
      body['systemInstruction'] = {
        'parts': [
          {'text': sysText},
        ],
      };
    }

    for (final e in req.extra.entries) {
      if (e.key == 'thinking') continue;
      body[e.key] = e.value;
    }
    return body;
  }

  @override
  Stream<LlmChunk> chatStream(LlmRequest request) async* {
    final body = _body(request);

    late final Response<ResponseBody> resp;
    try {
      resp = await _dio.post<ResponseBody>(
        _url(stream: true),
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
    String? finishReason;

    try {
      await for (final payload in sseLines(raw)) {
        dynamic json;
        try {
          json = jsonDecode(payload);
        } catch (_) {
          continue;
        }

        final err = jsonPath(json, 'error.message');
        if (err != null) {
          throw _classifier.classify(
            status: status,
            body: err.toString(),
            modelKey: key,
          );
        }

        // parts 是数组，可能多段。逐个吐。
        final parts = jsonPath(json, 'candidates.0.content.parts');
        if (parts is List) {
          for (final p in parts) {
            final isThought = jsonPath(p, 'thought') == true;
            final t = jsonPath(p, 'text');
            if (t is! String || t.isEmpty) continue;
            if (isThought) {
              yield ReasoningDelta(t);
              reasoningTok += (t.length / 3).ceil();
            } else {
              sawContent = true;
              yield TextDelta(t);
            }
          }
        }

        final fr = jsonPath(json, 'candidates.0.finishReason');
        if (fr is String) finishReason = fr;

        final usage = jsonPath(json, 'usageMetadata');
        if (usage is Map) {
          inputTok = (usage['promptTokenCount'] as num?)?.toInt() ?? inputTok;
          outputTok = (usage['candidatesTokenCount'] as num?)?.toInt() ?? outputTok;
          reasoningTok =
              (usage['thoughtsTokenCount'] as num?)?.toInt() ?? reasoningTok;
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

    // Gemini 的 finishReason: STOP / MAX_TOKENS / SAFETY ...
    final mapped = switch (finishReason) {
      'MAX_TOKENS' => 'length',
      'STOP' => 'stop',
      _ => finishReason,
    };
    if (!sawContent && mapped == 'length') {
      throw LlmException(
        kind: LlmErrorKind.emptyContent,
        message: '输出被截断且正文为空',
        modelKey: key,
      );
    }
    yield DoneChunk(finishReason: mapped);
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    final body = _body(request);
    try {
      final resp = await _dio.post<dynamic>(
        _url(stream: false),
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

      final buf = StringBuffer();
      final rbuf = StringBuffer();
      final parts = jsonPath(data, 'candidates.0.content.parts');
      if (parts is List) {
        for (final p in parts) {
          final t = jsonPath(p, 'text');
          if (t is! String) continue;
          if (jsonPath(p, 'thought') == true) {
            rbuf.write(t);
          } else {
            buf.write(t);
          }
        }
      }

      final usage = jsonPath(data, 'usageMetadata');
      final i = (jsonPath(usage, 'promptTokenCount') as num?)?.toInt() ?? 0;
      final o = (jsonPath(usage, 'candidatesTokenCount') as num?)?.toInt() ?? 0;
      if (i > 0 || o > 0) {
        onUsage?.call(UsageChunk(inputTokens: i, outputTokens: o));
      }

      return LlmResult(
        text: buf.toString(),
        reasoning: rbuf.isEmpty ? null : rbuf.toString(),
        inputTokens: i,
        outputTokens: o,
        finishReason: jsonPath(data, 'candidates.0.finishReason') as String?,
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
