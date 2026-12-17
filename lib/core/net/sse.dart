/// SSE（Server-Sent Events）流式解析。
///
/// 为什么手写不用现成库：现有 Dart SSE 库对「一行被 TCP 拆成两半」的处理
/// 普遍有 bug，而辩论场景一跑就是几分钟，必炸。
///
/// 实测要点（来自网关 20 项测试）：
/// 1. `stream_options: {include_usage: true}` 会额外发一个**只含 usage、
///    没有 choices 的 chunk**，再接 [DONE]。这是精确记账的唯一可靠来源。
/// 2. 有些代理会在最后发一行 `data: ` 空内容，要跳过。
/// 3. `[DONE]` 可能和上一条数据挤在同一个 TCP 包里，必须按行切。
/// 4. 思考内容在 `delta.reasoning_content`，正文在 `delta.content`，
///    两者可能同时出现。
library;

import 'dart:async';
import 'dart:convert';

/// 把字节流切成一行行，再解析成 JSON 事件。
///
/// 输入是 Dio 的原始 ResponseBody 流（`Stream<Uint8List>`），
/// 输出是每行的 payload 字符串（已剥掉 "data: " 前缀）。
///
/// **踩过的坑（务必别改回去）**：
/// 不能写 `byteStream.transform(utf8.decoder)`。Dio 给的是
/// `Stream<Uint8List>`，而 `utf8.decoder` 是 `Converter<List<int>, String>`，
/// 在 `Stream<Uint8List>` 上调用 `.transform` 会得到
/// `type 'Utf8Decoder' is not a subtype of StreamTransformer<Uint8List, String>`
/// 运行时错误——而且**编译期不报错**，只有真跑起来才炸。
///
/// 正确写法是用 `Utf8Decoder().bind()`，或者先把流转成 `Stream<List<int>>`。
/// 这里用 bind，因为它对分包的处理最正确（不会把多字节字符切断）。
Stream<String> sseLines(Stream<List<int>> byteStream) async* {
  // bind 返回 Stream<String>，内部按 UTF-8 增量解码，
  // 即使一个中文字符被 TCP 拆到两个包里也能正确还原。
  final textStream = const Utf8Decoder(allowMalformed: false).bind(byteStream);
  final lines = textStream.transform(const LineSplitter());

  await for (final line in lines) {
    if (line.isEmpty) continue;

    // SSE 注释行（心跳），忽略。
    if (line.startsWith(':')) continue;

    if (line.startsWith('data:')) {
      final payload = line.substring(5).trim();
      if (payload.isEmpty) continue; // 空 data 行跳过
      yield payload;
    }
    // event:/id:/retry: 这几类字段本场景用不到，忽略。
  }
}

/// 按点号路径取值，支持数组下标。
///
/// 例：`jsonPath({'choices': [{'delta': {'content': 'hi'}}]}, 'choices.0.delta.content')`
/// 返回 'hi'。取不到返回 null。
dynamic jsonPath(dynamic root, String path) {
  if (path.isEmpty) return root;
  dynamic cur = root;
  for (final seg in path.split('.')) {
    if (cur == null) return null;
    if (cur is List) {
      final i = int.tryParse(seg);
      if (i == null || i < 0 || i >= cur.length) return null;
      cur = cur[i];
    } else if (cur is Map) {
      cur = cur[seg];
    } else {
      return null;
    }
  }
  return cur;
}

/// 判断这一行是不是结束标记。
bool isDoneMarker(String payload, String marker) {
  return payload == marker || payload.trim() == marker;
}
