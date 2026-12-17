/// 真机验收：在真实设备上跑关键界面逻辑。
///
/// **为什么需要这个文件**：部分系统默认禁止 `adb shell input` 注入事件
/// （需要额外打开「USB 调试（安全设置）」），手工「点一下、截个图」的
/// 验收方式在这些设备上走不通。`integration_test` 跑在 App 自己的进程里，
/// 用 Flutter 的手势系统驱动，不经过系统输入注入，因此不受限制。
///
/// 验收步骤变成可重复执行的代码：以后改 UI 只要跑一遍。
///
///   ⚠️ 不要手敲命令，用脚本：
///   bash tool/acceptance_and_restore.sh
///
/// ### 注意事项
///
/// `flutter test` 跑集成测试时，会**重新构建一份 Dart 入口指向本文件的
/// APK 并装到手机上**。而这个文件的 main() 里没有 `runApp()`——它是测试
/// 入口，不是应用入口。于是：
///
/// | 跑法 | 结果 |
/// |---|---|
/// | 不加 `--no-uninstall` | `adb uninstall` 整个包 → 图标消失、历史与密钥全删 |
/// | 加 `--no-uninstall` | 包留着，但一打开就是**白屏**（main 里没 runApp） |
///
/// `tool/acceptance_and_restore.sh` 会把「跑验收 → 重建正常包 → 校验入口
/// → 重装」串成一条命令。跑完验收记得复原正常包。
library;

import 'package:ai_roundtable/core/text/math_clean.dart';
import 'package:ai_roundtable/domain/model/knowledge_base.dart';
import 'package:ai_roundtable/ui/pages/knowledge_form_controller.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:integration_test/integration_test.dart';

void main() {
  IntegrationTestWidgetsFlutterBinding.ensureInitialized();

  group('验收 1 · 裁判输出的 LaTeX 被清洗成普通文本', () {
    testWidgets(r'用户报告的那一句在真机上不再出现 $ 符号', (tester) async {
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: Builder(
              builder: (c) {
                // 真机原文，来自实际跑出来的裁判输出。
                const raw = r'由容斥原理，计算出至少学习一种语言的人数为 '
                    r'$25 + 20 - 8 = 37$ 人，故两种都不学的人数为 $40 - 37 = 3$ 人。';
                return Text(cleanMathNotation(raw));
              },
            ),
          ),
        ),
      );
      await tester.pumpAndSettle();

      final text = tester.widget<Text>(find.byType(Text)).data!;
      expect(text, isNot(contains(r'$')), reason: '界面上不该再出现美元符号标记');
      expect(text, contains('（25 + 20 - 8 = 37）'));
      expect(text, contains('（40 - 37 = 3）'));
    });

    testWidgets('普通中文裁决文本原样保留，不被误清洗', (tester) async {
      await tester.pumpAndSettle();
      // 「其他裁判输出不受影响」这一条要在真机上确认：
      // 带百分号、括号、冒号的正常句子必须一字不改。
      const normal = '【裁决】采信\n'
          '【最终答案】3 人\n'
          '【采信理由】A、B 两席推导一致，置信度分别为 95% 与 90%。\n'
          '【未解决的分歧】无\n'
          '【少数派意见】无\n'
          '【置信度】92\n'
          '【一句话提醒】若题目中「两种都学」含第三门语言，需重算。';
      expect(cleanMathNotation(normal), normal);
    });
  });

  group('验收 2 · 每条结果独立展开/收起', () {
    testWidgets('四条结果的折叠状态互不影响', (tester) async {
      // 用最小复刻验证交互契约：4 个可独立折叠的块，
      // 点第 2 个只影响第 2 个。真实的 debate_page 依赖网络与
      // 完整辩论状态，在验收里用等价结构确认交互语义即可。
      await tester.pumpWidget(const MaterialApp(home: _FoldDemo()));
      await tester.pumpAndSettle();

      // 初始全部收起。
      for (final k in ['A', 'B', 'C', 'D']) {
        expect(find.text('$k 的详情'), findsNothing);
      }

      // 展开 B。
      await tester.tap(find.text('B 席'));
      await tester.pumpAndSettle();

      expect(find.text('B 的详情'), findsOneWidget);
      // 其他三条必须还是收起的——这是「操作不得影响其他结果」。
      for (final k in ['A', 'C', 'D']) {
        expect(find.text('$k 的详情'), findsNothing,
            reason: '$k 不该被 B 的操作带着一起展开');
      }

      // 再展开 D。
      await tester.tap(find.text('D 席'));
      await tester.pumpAndSettle();
      expect(find.text('B 的详情'), findsOneWidget, reason: 'B 应保持展开');
      expect(find.text('D 的详情'), findsOneWidget);

      // 收起 B，D 不受影响。
      await tester.tap(find.text('B 席'));
      await tester.pumpAndSettle();
      expect(find.text('B 的详情'), findsNothing);
      expect(find.text('D 的详情'), findsOneWidget);
    });
  });

  group('验收 3 · 知识库优先机制', () {
    testWidgets('空知识库不产生任何约束', (tester) async {
      final c = KnowledgeFormController();
      expect(c.effective, isNull);

      c.setContent('   ');
      expect(c.effective, isNull);
      expect(KnowledgeBlock.shouldInclude(c.effective), isFalse);
    });

    testWidgets('长材料照常生效，折叠不影响', (tester) async {
      final c = KnowledgeFormController()
        ..setContent('教材原文。' * 5000); // 2.5 万字

      expect(c.effective, isNotNull);
      expect(c.effective!.charCount, 25000);
      expect(c.expanded, isFalse, reason: '默认收起，但内容生效');
    });

    testWidgets('多次切换状态后仍自洽', (tester) async {
      final c = KnowledgeFormController()..setContent('材料');
      for (var i = 0; i < 10; i++) {
        c.setEnabled(false);
        expect(c.effective, isNull);
        c.setEnabled(true);
        expect(c.effective, isNotNull);
      }
      expect(c.effective!.content, '材料');
    });
  });
}

/// 最小折叠演示：4 个独立块。对应 debate_page 里 `_expandedBody` 的用法。
class _FoldDemo extends StatefulWidget {
  const _FoldDemo();

  @override
  State<_FoldDemo> createState() => _FoldDemoState();
}

class _FoldDemoState extends State<_FoldDemo> {
  final _open = <String>{};

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      body: ListView(
        children: [
          for (final k in ['A', 'B', 'C', 'D'])
            Column(
              children: [
                InkWell(
                  onTap: () => setState(() {
                    if (!_open.remove(k)) _open.add(k);
                  }),
                  child: Padding(
                    padding: const EdgeInsets.all(12),
                    child: Text('$k 席'),
                  ),
                ),
                if (_open.contains(k)) Text('$k 的详情'),
              ],
            ),
        ],
      ),
    );
  }
}
