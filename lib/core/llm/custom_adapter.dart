/// 自定义协议适配层：给接不了任何标准协议的「野服务」用。
///
/// 设计思路：不写代码，写配置。
/// 用户只需在 models.json 里描述：
///   - 请求体模板（用占位符 {{system}} / {{prompt}} / {{history}}）
///   - 从响应的哪个字段取正文（deltaPath，点号路径）
///   - 流什么时候结束（doneMarker）
///
/// 这样即使遇到一个从没见过的自建服务，也不用重新打包 App。
library;

import 'dart:async';
import 'dart:convert';

import 'package:dio/dio.dart';

import '../error/llm_exception.dart';
import '../net/sse.dart';
import 'adapter.dart';
import 'types.dart';

class CustomAdapter extends LlmAdapter {
  CustomAdapter(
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

  CustomSpec get _spec => config.customSpec!;

  String get _url {
    var base = config.baseUrl;
    while (base.endsWith('/')) {
      base = base.substring(0, base.length - 1);
    }
    if (config.auth.type == 'query' && config.auth.paramName != null) {
      return '$base?${config.auth.paramName}=$apiKey';
    }
    return base;
  }

  Map<String, String> get _headers {
    final h = <String, String>{
      'Content-Type': 'application/json',
      'Accept': _spec.streamMode == 'sse' ? 'text/event-stream' : 'application/json',
    };
    switch (config.auth.type) {
      case 'bearer':
        h['Authorization'] = '${config.auth.prefix}$apiKey';
      case 'header':
        if (config.auth.headerName != null) {
          h[config.auth.headerName!] = apiKey;
        }
      default:
        break;
    }
    h.addAll(config.headers);
    return h;
  }

  /// 把模板里的占位符替换成实际内容。
  ///
  /// 注意：用 jsonEncode 处理文本，确保引号换行被正确转义。
  /// 直接字符串拼接会在题目含引号时拼出非法 JSON。
  String _render(String template, LlmRequest req) {
    final system = req.messages
        .where((m) => m.role == LlmRole.system)
        .map((m) => m.plainText)
        .join('\n\n');
    final prompt = req.messages
        .where((m) => m.role == LlmRole.user)
        .map((m) => m.plainText)
        .join('\n\n');

    // history 是数组形式：[{role, content}, ...]
    final history = req.messages
        .where((m) => m.role != LlmRole.system)
        .map((m) => {'role': m.role.name, 'content': m.plainText})
        .toList();

    return template
        .replaceAll('{{system}}', _escape(system))
        .replaceAll('{{prompt}}', _escape(prompt))
        .replaceAll('{{history}}', jsonEncode(history))
        .replaceAll('{{model}}', _escape(config.modelName));
  }

  /// 转义成可安全嵌入 JSON 字符串的形式（去掉外层引号）。
  static String _escape(String s) {
    final encoded = jsonEncode(s);
    return encoded.substring(1, encoded.length - 1);
  }

  @override
  Stream<LlmChunk> chatStream(LlmRequest request) async* {
    final rendered = _render(_spec.bodyTemplate, request);

    dynamic body;
    try {
      body = jsonDecode(rendered);
    } catch (e) {
      throw LlmException(
        kind: LlmErrorKind.unknown,
        message: '自定义请求体模板不是合法 JSON：$e',
        modelKey: key,
      );
    }

    late final Response<ResponseBody> resp;
    try {
      resp = await _dio.request<ResponseBody>(
        _url,
        data: body,
        options: Options(
          method: _spec.method,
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
    var outChars = 0;

    try {
      if (_spec.streamMode == 'none') {
        // 非流式：整体读出来取字段。
        final text = await _drain(raw);
        dynamic json;
        try {
          json = jsonDecode(text);
        } catch (_) {
          yield TextDelta(text);
          sawContent = text.trim().isNotEmpty;
          outChars = text.length;
          json = null;
        }
        if (json != null) {
          final err = jsonPath(json, _spec.errorPath);
          if (err != null) {
            throw _classifier.classify(
              status: status,
              body: err.toString(),
              modelKey: key,
            );
          }
          final v = jsonPath(json, _spec.deltaPath);
          if (v is String && v.isNotEmpty) {
            sawContent = true;
            outChars = v.length;
            yield TextDelta(v);
          }
        }
      } else {
        await for (final payload in sseLines(raw)) {
          if (isDoneMarker(payload, _spec.doneMarker)) break;

          dynamic json;
          try {
            json = jsonDecode(payload);
          } catch (_) {
            // 不是 JSON，可能对方直接吐纯文本增量。
            if (payload.trim().isNotEmpty) {
              sawContent = true;
              outChars += payload.length;
              yield TextDelta(payload);
            }
            continue;
          }

          final err = jsonPath(json, _spec.errorPath);
          if (err != null) {
            throw _classifier.classify(
              status: status,
              body: err.toString(),
              modelKey: key,
            );
          }

          final v = jsonPath(json, _spec.deltaPath);
          if (v is String && v.isNotEmpty) {
            sawContent = true;
            outChars += v.length;
            yield TextDelta(v);
          }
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

    // 自定义协议没法保证有 usage，按字符数粗估。
    final usage = UsageChunk(
      inputTokens: _estimateTokens(request.messages.map((m) => m.plainText).join()),
      outputTokens: (outChars / 1.8).ceil(),
    );
    onUsage?.call(usage);
    yield usage;

    yield DoneChunk(finishReason: sawContent ? 'stop' : null);
  }

  @override
  Future<LlmResult> chat(LlmRequest request) async {
    final rendered = _render(_spec.bodyTemplate, request);
    dynamic body;
    try {
      body = jsonDecode(rendered);
    } catch (e) {
      throw LlmException(
        kind: LlmErrorKind.unknown,
        message: '自定义请求体模板不是合法 JSON：$e',
        modelKey: key,
      );
    }

    try {
      final resp = await _dio.request<dynamic>(
        _url,
        data: body,
        options: Options(
          method: _spec.method,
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

      if (data is String) {
        // 对方返回纯文本。
        return LlmResult(text: data);
      }

      final v = jsonPath(data, _spec.deltaPath);
      return LlmResult(text: v is String ? v : '');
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
        if (buf.length > 65536) break;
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
