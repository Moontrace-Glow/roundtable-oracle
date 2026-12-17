/// 把模型输出里的 LaTeX 数学习记法转成普通文本。
///
/// **为什么需要这一层**：本项目所有文本都是 `Text` / `SelectableText`
/// 纯文本渲染，没有接任何 markdown 或 LaTeX 渲染器。但模型（尤其是
/// 裁判在写「采信理由」时）会主动输出 LaTeX 定界符：
///
///   实测原文：`所有专家均使用了因式分解法 $(x-2)(x-3)=0$`
///   界面显示：`所有专家均使用了因式分解法 $(x-2)(x-3)=0$`   ← 字面的 $ 和反斜杠
///
/// 所以这不是「渲染错了」，而是**标记没被清洗**。屏幕上那两个 `$`
/// 会让用户以为是程序缺陷（确实也是），而且 `\cup` 这种命令名
/// 直接裸露出来完全不可读。
///
/// **为什么在显示时清洗而不是解析时清洗**：
/// 已经落盘的历史记录（`conversations.json`）里存的是原始文本。
/// 如果在写入时清洗，老记录永远是脏的，除非写迁移脚本。
/// 在显示时清洗，新旧数据一次性修好，且清洗逻辑改了立刻生效。
///
/// **为什么只动数学标记，不顺手删 `**`**：
/// 需求明确要求「其他裁判输出不受影响」。这个函数对不含数学标记的
/// 文本必须是**恒等变换**，测试里有一条专门断言这一点。
library;

/// 长公式转文本后的括号，用全角，和中文正文的观感一致。
const _openParen = '（';
const _closeParen = '）';

/// 单次替换里最多处理多少个数学片段。
///
/// 防的是「模型吐了 500 个 $ 但没配对」这种病态输入，
/// 避免正则回溯把界面卡住。
const _maxSegments = 200;

/// 清洗入口。幂等：对已清洗过的文本再调一次结果不变。
String cleanMathNotation(String input) {
  if (input.isEmpty) return input;
  // 快速路径：没有 $ 也没有反斜杠，一定不需要处理。
  // 这条很重要——裁判输出里绝大多数段落走这里，零开销。
  if (!input.contains(r'$') && !input.contains(r'\')) return input;

  var s = input;

  // `\$` 是「字面美元符」，先保护起来，免得被当成定界符配对。
  const dollarPlaceholder = '\u0000DOLLAR\u0000';
  s = s.replaceAll(r'\$', dollarPlaceholder);

  // 块级公式 $$...$$（允许跨行）优先处理，否则会被行内规则先吃掉一半。
  s = _replaceMath(s, RegExp(r'\$\$([\s\S]{1,2000}?)\$\$'), maxSegments: _maxSegments);
  // 行内 $...$。限制不跨行、长度有限，避免把两段无关文本之间的
  // 两个美元符误配成一个大公式。
  s = _replaceMath(
    s,
    RegExp(r'\$([^$\n]{1,500}?)\$'),
    maxSegments: _maxSegments,
  );

  return s.replaceAll(dollarPlaceholder, r'$');
}

String _replaceMath(
  String input,
  RegExp pattern, {
  required int maxSegments,
}) {
  var count = 0;
  return input.replaceAllMapped(pattern, (m) {
    if (count++ >= maxSegments) return m.group(0)!;
    final body = m.group(1) ?? '';
    // 纯空白的 $$ $$ 直接吞掉，不要产出「（）」这种噪音。
    final plain = latexToPlainText(body).trim();
    if (plain.isEmpty) return '';

    // 外面已经有括号时不要再套一层。
    // 真机原文就长这样：`容斥原理（$|A \cup B| = ...$）`——
    // 直接加括号会变成「（（...））」这种明显的界面瑕疵。
    final text = input;
    final start = m.start;
    final end = m.end;
    final before = start > 0 ? text.substring(start - 1, start) : '';
    final after = end < text.length ? text.substring(end, end + 1) : '';
    const openers = {'（', '(', '【', '['};
    const closers = {'）', ')', '】', ']'};
    if (openers.contains(before) && closers.contains(after)) {
      return plain;
    }

    return '$_openParen$plain$_closeParen';
  });
}

/// 符号类命令。**必须按长度倒序替换**，否则 `\le` 会先把 `\leq`
/// 吃掉一半，剩下一个孤零零的 `q`。
const _symbolCommands = <String, String>{
  r'\varnothing': '∅',
  r'\therefore': '∴',
  r'\Rightarrow': '⇒',
  r'\rightarrow': '→',
  r'\subseteq': '⊆',
  r'\parallel': '∥',
  r'\emptyset': '∅',
  r'\triangle': '△',
  r'\because': '∵',
  r'\approx': '≈',
  r'\equiv': '≡',
  r'\subset': '⊂',
  r'\notin': '∉',
  r'\infty': '∞',
  r'\times': '×',
  r'\cdot': '·',
  r'\quad': ' ',
  r'\qquad': ' ',
  r'\theta': 'θ',
  r'\lambda': 'λ',
  r'\Delta': 'Δ',
  r'\Omega': 'Ω',
  r'\alpha': 'α',
  r'\beta': 'β',
  r'\gamma': 'γ',
  r'\sigma': 'σ',
  r'\omega': 'ω',
  r'\angle': '∠',
  r'\perp': '⊥',
  r'\circ': '°',
  r'\leq': '≤',
  r'\geq': '≥',
  r'\neq': '≠',
  r'\div': '÷',
  r'\sum': 'Σ',
  r'\prod': 'Π',
  r'\pm': '±',
  r'\cup': '∪',
  r'\cap': '∩',
  r'\not': '¬',
  r'\in': '∈',
  r'\to': '→',
  r'\pi': 'π',
  r'\mu': 'μ',
  r'\le': '≤',
  r'\ge': '≥',
  r'\ne': '≠',
  r'\%': '%',
  r'\&': '&',
  r'\_': '_',
  r'\#': '#',
};

/// 字体/排版类命令：保留内部内容，只去掉壳。
final _wrapperCommands = RegExp(
  r'\\(?:text|textrm|textbf|textit|mathrm|mathbf|mathit|mathbb|mathcal|'
  r'operatorname|textnormal|boxed|boldsymbol)\s*\{([^{}]*)\}',
);

/// 结构类命令：需要重排参数的，单独处理。
final _fracCommand = RegExp(
  r'\\(?:d|t)?frac\s*\{([^{}]*)\}\s*\{([^{}]*)\}',
);
final _sqrtCommand = RegExp(r'\\sqrt\s*\{([^{}]*)\}');
final _sqrtNCommand = RegExp(r'\\sqrt\s*\[([^\]]*)\]\s*\{([^{}]*)\}');

/// 直接删掉的排版命令（间距、尺寸、对齐）。
final _noiseCommands = RegExp(
  r'\\(?:left|right|big|Big|bigg|Bigg|displaystyle|textstyle|limits|nolimits|'
  r'begin|end)\s*(\{[^{}]*\})?',
);

/// 一个数学片段转纯文本。
String latexToPlainText(String latex) {
  var s = latex;

  // 顺序有讲究：
  // 1. 先处理需要读参数的（frac/sqrt），否则壳被拆掉后参数就散架了。
  s = s.replaceAllMapped(_sqrtNCommand, (m) {
    return '${m.group(1)}√(${m.group(2)})';
  });
  s = s.replaceAllMapped(_sqrtCommand, (m) => '√(${m.group(1)})');
  s = s.replaceAllMapped(
    _fracCommand,
    (m) => '(${m.group(1)})/(${m.group(2)})',
  );

  // 2. 去壳命令。
  //    注意可能要嵌套多层（\text{\textbf{x}}），跑两遍足够。
  for (var i = 0; i < 2; i++) {
    s = s.replaceAllMapped(_wrapperCommands, (m) => m.group(1) ?? '');
  }

  // 3. 删排版噪音。
  s = s.replaceAll(_noiseCommands, '');

  // 4. 转义字符先处理，避免后面误删反斜杠。
  s = s.replaceAll(r'\{', '{').replaceAll(r'\}', '}');
  s = s.replaceAll(r'\\', ' ');

  // 5. 符号命令。按长度倒序，长命令优先。
  final keys = _symbolCommands.keys.toList()
    ..sort((a, b) => b.length.compareTo(a.length));
  for (final k in keys) {
    s = s.replaceAll(k, _symbolCommands[k]!);
  }

  // 6. 剩余的花括号当分组符号拆掉（此时 frac/sqrt/text 都已处理完，
  //    剩下的花括号只可能是纯分组，如 x^{2}）。
  s = s.replaceAll('{', '').replaceAll('}', '');

  // 7. 反引号包裹（`\cup` 这类漏网命令的常见写法）也拆掉。
  s = s.replaceAll('`', '');

  // 8. 收尾：压掉多余空格。
  s = s.replaceAll(RegExp(r'[ \t]+'), ' ');
  return s.trim();
}

/// 判断一段文本是否含需要清洗的数学标记。
///
/// UI 用它决定「要不要显示『已转纯文本』这类提示」，
/// 也可以用来跳过无谓的处理。
bool hasMathNotation(String text) {
  if (text.isEmpty) return false;
  if (RegExp(r'\$[^$\n]{1,500}?\$').hasMatch(text)) return true;
  return RegExp(r'\\[a-zA-Z]+').hasMatch(text);
}
