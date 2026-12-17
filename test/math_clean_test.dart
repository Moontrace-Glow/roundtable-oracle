/// LaTeX 数学标记清洗的测试。
///
/// **测试数据全部来自真机抓的原文**（`conversations.json` 里裁判的
/// 采信理由字段），不是我编的例子。这一点很重要：如果我只测自己想的
/// `$x^2$`，很可能放过真实数据里的 `$|A \cup B| = |A| + |B| - |A \cap B|$`。
library;

import 'package:ai_roundtable/core/text/math_clean.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('真实裁判输出（真机原文）', () {
    test(r'用户报告的那一句：$25 + 20 - 8 = 37$', () {
      // 这是用户明确指出要修的那一条。
      const input = '计算出至少学习一种语言的人数为 \$25 + 20 - 8 = 37\$ 人。';
      final out = cleanMathNotation(input);

      expect(out, isNot(contains(r'$')));
      expect(out, contains('（25 + 20 - 8 = 37）'));
      expect(out, contains('计算出至少学习一种语言的人数为'));
      expect(out, contains('人。'));
    });

    test('带 LaTeX 集合符号的公式', () {
      const input = '四位专家均正确应用了容斥原理'
          r'（$|A \cup B| = |A| + |B| - |A \cap B|$）';
      final out = cleanMathNotation(input);

      expect(out, isNot(contains(r'\cup')));
      expect(out, isNot(contains(r'\cap')));
      expect(out, contains('∪'));
      expect(out, contains('∩'));
      // 已经用中文括号包着的，会被转成全角括号，不能出现双括号
      expect(out, isNot(contains('（（')));
    });

    test('因式分解式', () {
      const input = '所有专家均使用了标准的因式分解法 \$(x-2)(x-3)=0\$';
      final out = cleanMathNotation(input);

      expect(out, isNot(contains(r'$')));
      expect(out, contains('（(x-2)(x-3)=0）'));
    });

    test('带反斜杠变量的公式（Δ=1）', () {
      const input = r'专家 D 提供了求根公式法（$\Delta=1$）和韦达定理的双重验证';
      final out = cleanMathNotation(input);

      expect(out, isNot(contains(r'\Delta')));
      expect(out, contains('Δ=1'));
      expect(out, contains('专家 D 提供了求根公式法'));
    });

    test('分隔符与不等式', () {
      const input = r'交集 $8 \le 25$ 且 $8 \le 20$，确保数据合法';
      final out = cleanMathNotation(input);

      expect(out, isNot(contains(r'\le')));
      expect(out, contains('8 ≤ 25'));
      expect(out, contains('8 ≤ 20'));
    });

    test('括号里套括号的分区求和', () {
      const input = r'反向校验（分区求和：$17+12+8+3=40$），证明各子集互斥';
      final out = cleanMathNotation(input);

      expect(out, contains('17+12+8+3=40'));
      expect(out, isNot(contains(r'$')));
    });
  });

  group('「其他裁判输出不受影响」（需求明确要求）', () {
    test('纯中文正文必须原样返回', () {
      const input = '四位专家均得出相同结论 x=2 或 x=3，且置信度均为 100。'
          '推导链条完整，从已知条件到最终结论的每一步运算均无误。';
      expect(cleanMathNotation(input), input);
    });

    test('含普通标点、括号、百分号的中文不受影响', () {
      const input = '【裁决】采信（部分）；正确率 95%，误差 ±0.5。';
      expect(cleanMathNotation(input), input);
    });

    test('已经用中文括号写的算式不被动手脚', () {
      const input = '（25 + 20 - 8 = 37）';
      expect(cleanMathNotation(input), input);
    });

    test('空字符串与纯空白', () {
      expect(cleanMathNotation(''), '');
      expect(cleanMathNotation('   '), '   ');
    });
  });

  group('边界情况', () {
    test('幂等：清洗过的不再变', () {
      const input = r'参见 $|A \cup B|$ 与 $\Delta=1$';
      final once = cleanMathNotation(input);
      final twice = cleanMathNotation(once);
      expect(twice, once);
    });

    test(r'单个孤立 $ 不当定界符，原样保留', () {
      // 只有一对才配对。单独一个 $ 可能是「价格 $5」这类正常文本。
      const input = '这个服务要 \$5';
      expect(cleanMathNotation(input), input);
    });

    test(r'转义的 \$ 要还原成字面美元符，且不参与配对', () {
      const input = r'价格 \$25 到 \$30 之间';
      final out = cleanMathNotation(input);
      expect(out, contains(r'$'));
      expect(out, isNot(contains(r'\$')));
    });

    test(r'未配对的 $$ 不吞掉整段文本', () {
      const input = '开头 \$\$ x = 1 中间没有闭合';
      final out = cleanMathNotation(input);
      // 关键：后面的正文必须还在，不能整段消失
      expect(out, contains('开头'));
      expect(out, contains('中间没有闭合'));
    });

    test(r'空的 $$ $$ 直接吞掉，不产出空括号', () {
      const input = '前文 \$\$  \$\$ 后文';
      final out = cleanMathNotation(input);
      expect(out, isNot(contains('（）')));
      expect(out, contains('前文'));
      expect(out, contains('后文'));
    });

    test('分数与根号', () {
      expect(cleanMathNotation(r'$\frac{1}{2}$'), '（(1)/(2)）');
      expect(cleanMathNotation(r'$\sqrt{x+1}$'), '（√(x+1)）');
    });

    test('公式跨行不配对（避免误吞两段无关文本）', () {
      const input = '第一段有 \$ 符号\n第二段也有 \$ 符号';
      final out = cleanMathNotation(input);
      // 不跨行配对，所以两段都保持原样
      expect(out, contains('第一段'));
      expect(out, contains('第二段'));
    });

    test(r'大量未闭合 $ 不卡死（性能护栏）', () {
      final input = '收入 \$' * 500;
      final sw = Stopwatch()..start();
      cleanMathNotation(input);
      sw.stop();
      // 只是护栏，不是精确性能断言；卡住的话会超时。
      expect(sw.elapsedMilliseconds, lessThan(3000));
    });

    test('\\text 包裹的中文要保留内容', () {
      const input = r'$\text{人数} = 37$';
      final out = cleanMathNotation(input);
      expect(out, contains('人数'));
      expect(out, contains('37'));
      expect(out, isNot(contains(r'\text')));
    });
  });

  group('hasMathNotation', () {
    test('识别行内公式', () {
      expect(hasMathNotation(r'结果 $x=1$'), isTrue);
    });

    test('识别裸露的 LaTeX 命令', () {
      expect(hasMathNotation(r'集合 \cup 运算'), isTrue);
    });

    test('纯中文为 false', () {
      expect(hasMathNotation('四位专家结论一致，置信度 100。'), isFalse);
    });

    test('空串为 false', () {
      expect(hasMathNotation(''), isFalse);
    });
  });
}
