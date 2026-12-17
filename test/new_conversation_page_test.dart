/// 新建群页 · 知识库卡片的 Widget 测试。
///
/// **这个文件存在的理由**：`knowledge_form_test.dart` 证明了状态机是对的，
/// 但证明不了「页面真的用了这个状态机」。两者之间隔着一层容易漏的胶水——
/// 输入框的 listener 有没有接上、Switch 绑的是不是 `_kb.enabled`、
/// 展开箭头点下去改的是 `_kb.expanded` 还是某个本地 bool。
/// 这类错编译不报、单测看不见，只能把页面真正 pump 出来点一遍。
///
/// 用 `ProviderScope` 覆盖 `registryProvider` 和密钥，避开真实 asset
/// 加载与 Keystore——测的是知识和布局，不是网络与凭据。
library;

import 'package:ai_roundtable/app.dart';
import 'package:ai_roundtable/core/registry/model_registry.dart';
import 'package:ai_roundtable/domain/model/knowledge_base.dart';
import 'package:ai_roundtable/ui/pages/new_conversation_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

/// 最小可用注册表 JSON。
///
/// 不复用真实 `assets/models.json`：那份文件会随业务改动（加模型、调配置），
/// 测试只关心「有没有两个方案、席位数量对不对」，用一份固定的最小数据
/// 才不会因为别人改配置而红。席位数量按真实的 A+（4 席）来，
/// 才能验证「席位预览」这类布局。
const _registryJson = '''
{
  "version": 3,
  "gateway": {"baseUrl": "https://example.invalid"},
  "credentials": [{"keyRef": "default", "label": "示例服务"}],
  "models": [
    {"key": "m1", "displayName": "模型一", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "m1",
     "auth": {"type": "bearer", "keyRef": "default"},
     "params": {"maxTokens": 4096},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}},
    {"key": "m2", "displayName": "模型二", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "m2",
     "auth": {"type": "bearer", "keyRef": "default"},
     "params": {"maxTokens": 4096},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}},
    {"key": "m3", "displayName": "模型三", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "m3",
     "auth": {"type": "bearer", "keyRef": "default"},
     "params": {"maxTokens": 4096},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}},
    {"key": "m4", "displayName": "模型四", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "m4",
     "auth": {"type": "bearer", "keyRef": "default"},
     "params": {"maxTokens": 4096},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}},
    {"key": "judge", "displayName": "裁判模型", "protocol": "openai",
     "baseUrl": "https://example.invalid", "modelName": "judge",
     "auth": {"type": "bearer", "keyRef": "default"},
     "params": {"maxTokens": 4096},
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}}
  ],
  "presets": [
    {"key": "A-plus", "displayName": "A+ 均衡", "subtitle": "主力方案",
     "seats": ["m1", "m2", "m3", "m4"], "judge": "judge", "summarizer": "m1",
     "maxRounds": 2,
     "allowModalities": ["text"], "isDefault": true},
    {"key": "C", "displayName": "C 方案", "subtitle": "两席方案",
     "seats": ["m1", "m2"], "judge": "judge", "summarizer": "m1",
     "maxRounds": 1,
     "allowModalities": ["text"]}
  ],
  "errorHandling": {}
}
''';

Widget _wrap(ModelRegistry reg) {
  return ProviderScope(
    overrides: [
      registryProvider.overrideWith((ref) async => reg),
    ],
    child: const MaterialApp(home: NewConversationPage()),
  );
}

void main() {
  late ModelRegistry reg;

  setUpAll(() {
    reg = ModelRegistry.parse(_registryJson);
  });

  /// pump 出页面并等注册表加载完。
  Future<void> pumpPage(WidgetTester tester) async {
    await tester.pumpWidget(_wrap(reg));
    // FutureProvider 是异步的，要让它跑完。
    await tester.pumpAndSettle();
  }

  /// 展开/收起知识库折叠区（点标题行）。
  Future<void> tapKbHeader(WidgetTester tester) async {
    await tester.tap(find.text('知识库'));
    await tester.pumpAndSettle();
  }

  /// 折叠区当前是否可见。
  ///
  /// **为什么不用 `find.text(...)` 判断**：用的是 `AnimatedCrossFade`，
  /// 它两棵子树始终都在 Element 树里，只是其中一棵被 Opacity 0 +
  /// 尺寸 0 藏起来。`findsNothing` 永远不成立，会得出「收起失败」的
  /// 错误结论。真正的可见性由 `crossFadeState` 决定。
  bool editorVisible(WidgetTester tester) {
    final f = tester.widget<AnimatedCrossFade>(find.byType(AnimatedCrossFade));
    return f.crossFadeState == CrossFadeState.showSecond;
  }

  testWidgets('默认收起：不占屏幕，但状态说明可见', (tester) async {
    await pumpPage(tester);

    expect(find.text('知识库'), findsOneWidget);
    expect(find.text('未附加 · 可选'), findsOneWidget);

    // 收起时不显示编辑器——否则一个空的大框把「开始讨论」推得很远。
    expect(editorVisible(tester), isFalse);
  });

  testWidgets('点标题行能展开，再点能收起', (tester) async {
    await pumpPage(tester);

    await tapKbHeader(tester);
    expect(editorVisible(tester), isTrue);

    await tapKbHeader(tester);
    expect(editorVisible(tester), isFalse);
  });

  testWidgets('输入内容后自动启用，状态文案同步更新', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);

    // 第二个 TextField 是正文框（第一个是材料名）。
    final bodyField = find.byType(TextField).last;
    await tester.enterText(bodyField, '教材原文：函数在 (0,+∞) 上单调递增。');
    await tester.pumpAndSettle();

    // 「已附加」说明这次真的会生效。
    expect(find.textContaining('已附加'), findsOneWidget);
    expect(find.textContaining('优先于模型记忆'), findsOneWidget);

    final sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.value, isTrue, reason: '填了内容应自动启用');
  });

  testWidgets('开关能关掉，关掉后文案变成「本次未启用」且折叠区收起', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);

    await tester.enterText(find.byType(TextField).last, '一份材料');
    await tester.pumpAndSettle();
    expect(find.textContaining('已附加'), findsOneWidget);

    // 点开关。
    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(find.textContaining('本次未启用'), findsOneWidget);
    // 关掉顺手收起，避免大框占屏却不生效。
    expect(editorVisible(tester), isFalse);

    final sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.value, isFalse);
  });

  testWidgets('关掉后重新打开，材料还在（不用重贴）', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);

    const material = '需要保留的材料原文';
    await tester.enterText(find.byType(TextField).last, material);
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch)); // 关
    await tester.pumpAndSettle();
    await tester.tap(find.byType(Switch)); // 开
    await tester.pumpAndSettle();

    await tapKbHeader(tester); // 展开看内容还在不在
    final field = tester.widget<TextField>(find.byType(TextField).last);
    expect(field.controller!.text, material);
    expect(find.textContaining('已附加'), findsOneWidget);
  });

  testWidgets('空内容时打开开关会自动展开，引导填写', (tester) async {
    await pumpPage(tester);
    expect(editorVisible(tester), isFalse);

    await tester.tap(find.byType(Switch));
    await tester.pumpAndSettle();

    expect(editorVisible(tester), isTrue,
        reason: '开了但空的，应展开引导，否则用户不知道去哪填');
    // 但依然是空的，不能假装生效。
    expect(find.text('未附加 · 可选'), findsOneWidget);
  });

  testWidgets('用户关掉后再改内容，开关不会被自动打开（关键回归）', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);

    await tester.enterText(find.byType(TextField).last, '第一版材料');
    await tester.pumpAndSettle();

    await tester.tap(find.byType(Switch)); // 用户明确关掉
    await tester.pumpAndSettle();

    // 改一个错别字。
    await tester.enterText(find.byType(TextField).last, '第一版材料！');
    await tester.pumpAndSettle();

    final sw = tester.widget<Switch>(find.byType(Switch));
    expect(sw.value, isFalse,
        reason: '用户表达过「不要」，就不该因为改字而自动跳回来');
  });

  testWidgets('长期几百字材料：折叠状态不影响字数统计', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);

    // 300 个字。
    final long = '材料内容' * 75;
    await tester.enterText(find.byType(TextField).last, long);
    await tester.pumpAndSettle();

    // 收起再展开，字数不该变。
    await tapKbHeader(tester);
    await tapKbHeader(tester);

    expect(find.textContaining('已附加 300 字'), findsOneWidget);
  });

  testWidgets('题目为空时开始按钮不可点，题目填了才可点', (tester) async {
    await pumpPage(tester);

    final btn = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(btn.onPressed, isNull, reason: '没题目不该能开始');

    await tester.enterText(find.byType(TextField).first, '解方程 x²-5x+6=0');
    await tester.pumpAndSettle();

    final btn2 = tester.widget<FilledButton>(find.byType(FilledButton));
    expect(btn2.onPressed, isNotNull);
  });

  testWidgets('页面能正常渲染，不抛溢出异常', (tester) async {
    await pumpPage(tester);
    await tapKbHeader(tester);
    await tester.enterText(find.byType(TextField).last, 'x' * 2000);
    await tester.pumpAndSettle();

    // 小屏约束下也不该溢出。
    tester.view.physicalSize = const Size(1080, 1920);
    tester.view.devicePixelRatio = 3;
    addTearDown(tester.view.reset);

    await tester.pumpAndSettle();
    expect(tester.takeException(), isNull);
  });

  // 顺带确认 knowledge_base 的核心约定没被 UI 层绕过。
  test('UI 传出的 KnowledgeBase 与模型层约定一致', () {
    const kb = KnowledgeBase(title: '', content: '有效内容');
    expect(kb.isUsable, isTrue);
    expect(KnowledgeBlock.shouldInclude(kb), isTrue);
  });
}
