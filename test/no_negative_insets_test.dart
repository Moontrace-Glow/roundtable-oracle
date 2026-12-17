/// 护栏：源码里不允许出现负数 EdgeInsets。
///
/// **这个文件存在的理由**：线上崩过一次，报错是
/// `container.dart: Failed assertion: 'margin == null || margin.isNonNegative'`。
/// 根因是 `debate_page.dart` 里给渐隐条写了 `margin: EdgeInsets.only(top: -22)`，
/// 想把它「拽上去」盖住正文最后 22px。
///
/// 为什么这必然崩：`Container.margin` 不是独立的布局属性，它内部会被转成
/// `Padding`，而 `Padding` 的 padding 字段断言非负。负值不是「不推荐」，
/// 是**当帧就抛**，整页红屏。
///
/// 为什么不用 widget 测试而用源码扫描：这类错误在 widget 测试里能不能触发，
/// 取决于那个分支有没有被 pump 到——渐隐条只在「长文本 + 未展开」时才建，
/// 想覆盖就得先造一份超长答案、再驱动编排层、再等状态到位，代价远高于收益，
/// 而且换个页面又得重写一遍。扫描源码则一次覆盖全部页面、全部分支，
/// 失败信息直接给出文件行号。这不是「测实现细节」，是「测一条语言层面的红线」。
///
/// 正确的写法（当初该用的）：
///   - 要重叠 → `Stack` + `Positioned`
///   - 要平移 → `Transform.translate`
///   - 要视觉溢出 → `OverflowBox`
/// 三者都不碰 padding 的非负约束。
library;

import 'dart:io';

import 'package:flutter_test/flutter_test.dart';

/// 匹配 `EdgeInsets.xxx(...)` 或 `EdgeInsets(...)` 内部的负数。
///
/// 只抓「减号紧跟数字」的形式，也就是 `top: -22`、`-8.5`、`.0` 这类；
/// 不算 `a - b` 这种表达式——那要看运行时才知道正负，
/// 静态扫描管不了，硬猜会误报。
final _negativeInset = RegExp(
  r'EdgeInsets[a-zA-Z.]*\s*\([^)]*?[:,(]\s*-\s*\d',
  multiLine: true,
  dotAll: true,
);

/// 去掉 `//` 行注释和 `/* */` 块注释。
///
/// **必须去**：修这个 bug 时我在代码里写了注释解释「以前写成 top: -22 所以崩」，
/// 扫描器会把这段注释当代码抓出来，报一个不存在的违规。
/// 假阳性的护栏比没有护栏更糟——第一次误报就会被人加 noqa 绕过，
/// 之后真违规也拦不住了。
///
/// 注意不能粗暴地删所有 `//`：URL 里的 `://` 也会被吃掉。
/// 这里按「行首（允许缩进）的 //」判断，够用且不会误伤字符串里的 URL。
String _stripComments(String src) {
  final noBlock = src.replaceAll(RegExp(r'/\*.*?\*/', dotAll: true), '');
  return noBlock
      .split('\n')
      .map((line) {
        final t = line.trimLeft();
        // 整行注释直接丢；行尾注释切掉 ` //`，但保住 `://`。
        if (t.startsWith('//')) return '';
        final i = line.indexOf(' //');
        return i >= 0 ? line.substring(0, i) : line;
      })
      .join('\n');
}

void main() {
  test('lib 下没有负数 EdgeInsets（会触发 container.dart 的非负断言）', () {
    final lib = Directory('lib');
    expect(lib.existsSync(), isTrue, reason: '应在 app/ 目录下运行');

    final offenders = <String>[];

    for (final f in lib.listSync(recursive: true)) {
      if (f is! File || !f.path.endsWith('.dart')) continue;
      final src = _stripComments(f.readAsStringSync());
      for (final m in _negativeInset.allMatches(src)) {
        // 行号按匹配起点算，报错时能直接跳过去。
        final line = '\n'.allMatches(src.substring(0, m.start)).length + 1;
        final snippet = m.group(0)!.replaceAll(RegExp(r'\s+'), ' ');
        offenders.add('${f.path}:$line  $snippet');
      }
    }

    expect(
      offenders,
      isEmpty,
      reason:
          '发现负数 EdgeInsets：\n${offenders.join('\n')}\n'
          'padding/margin 不允许负值。要重叠用 Stack + Positioned，'
          '要平移用 Transform.translate，要溢出用 OverflowBox。',
    );
  });
}
