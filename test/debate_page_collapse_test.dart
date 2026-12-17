/// 回归测试：长答案折叠态的渐隐条（曾经必崩的那条分支）。
///
/// **这个文件存在的理由**：线上红屏过，报错
/// `container.dart: Failed assertion: 'margin == null || margin.isNonNegative'`。
/// 根因是渐隐条用了 `margin: EdgeInsets.only(top: -22)` 想上移盖住正文。
///
/// 为什么 `no_negative_insets_test.dart` 已经扫过源码，这里还要再测一遍：
/// 那个测试守的是「别写负值」这条红线（语法层），
/// 这个测试守的是「长答案折叠后确实不崩、且渐隐条真的建出来了」（行为层）。
/// 前者能被奇怪的写法绕过，后者是用户真正会遇到的场景。
///
/// 关键在于**必须造一份超长回答**：渐隐条只在
/// `isLong && !expanded` 时构建（>260 字或 >8 行），
/// 用短文本 pump 出来的页面根本不走那条分支——这正是它躲过前几轮验收的原因。
///
/// 还有个坑（第一版就踩了）：`DebatePage.initState` 只从仓库读一次状态。
/// 所以必须**先把数据塞进仓库、再 pump 页面**。反过来做的话页面拿到的是
/// 空状态，测试会「通过」但根本没渲染长答案——一个永远绿的假测试。
library;

import 'package:ai_roundtable/app.dart';
import 'package:ai_roundtable/core/registry/model_registry.dart';
import 'package:ai_roundtable/domain/model/debate_state.dart';
import 'package:ai_roundtable/domain/orchestrator/prompts.dart';
import 'package:ai_roundtable/domain/repo/debate_repository.dart';
import 'package:ai_roundtable/ui/pages/debate_page.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';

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
     "capabilities": {"modalities": ["text"], "contextWindow": 32000}}
  ],
  "presets": [
    {"key": "A-plus", "displayName": "澜  轻澜", "shortName": "澜",
     "subtitle": "均衡速议 · 全模态",
     "seats": ["m1"], "judge": "m1", "summarizer": "m1",
     "maxRounds": 1,
     "allowModalities": ["text"], "isDefault": true}
  ],
  "errorHandling": {}
}
''';

/// 造一条足够长的回答：30 行，远超「8 行」的折叠阈值。
String _longBody() {
  final b = StringBuffer();
  for (var i = 1; i <= 30; i++) {
    b.writeln('第 $i 行：这是一段用于触发折叠的正文，目的是让字数与行数都越过阈值。');
  }
  return b.toString();
}

void main() {
  testWidgets('超长答案在折叠态渲染：不抛断言，且渐隐条已建出', (tester) async {
    final reg = ModelRegistry.parse(_registryJson);

    // 1. 先造一个「已跑完、带长答案」的会话。
    //    状态给 done + 有 rounds，这样 initState 不会自动重跑（不会发网络请求）。
    final longBody = _longBody();
    final state = DebateState(
      question: '一个用于验证折叠态的测试题目',
      members: const [
        DebateMember(label: 'A', displayName: '模型一', modelKey: 'm1'),
      ],
      judgeKey: 'm1',
      maxRounds: 1,
      presetKey: 'A-plus',
      modelConfigs: const {},
    ).withRoundAnswers(1, [
      SeatAnswer(
        label: 'A',
        displayName: '模型一',
        modelKey: 'm1',
        content: longBody,
        stance: '维持',
        confidence: 90,
      ),
    ]).copyWith(status: DebateStatus.done);

    // 2. 预先填好仓库。用 override 注入，避免碰真实磁盘。
    final repo = DebateRepository();
    final id = repo.create(state, presetKey: 'A-plus');
    repo.update(id, state);

    // 3. 再 pump 页面 —— 顺序不能反（见文件头的说明）。
    await tester.pumpWidget(
      ProviderScope(
        overrides: [
          registryProvider.overrideWith((ref) async => reg),
          debateRepositoryProvider.overrideWithValue(repo),
        ],
        child: MaterialApp(home: DebatePage(conversationId: id)),
      ),
    );
    await tester.pumpAndSettle();

    // 走到这里说明没有触发 margin.isNonNegative 断言。
    // 再确认「确实是长答案 + 折叠」这条分支被执行了——否则这个测试是空转。
    expect(
      find.textContaining('展开全文'),
      findsWidgets,
      reason: '长答案应处于折叠态并出现「展开全文」按钮；'
          '找不到说明没走到崩溃分支，测试是空转的',
    );

    // 渐隐条用 DecoratedBox + 透明→白色竖向渐变，按此特征确认它真的建出来了。
    final hasFade = tester
        .widgetList<DecoratedBox>(find.byType(DecoratedBox))
        .any((d) {
      final deco = d.decoration;
      if (deco is! BoxDecoration) return false;
      final g = deco.gradient;
      return g is LinearGradient && g.colors.last == const Color(0xFFFFFFFF);
    });
    expect(hasFade, isTrue, reason: '折叠态应有一条透明→白色的渐隐条');

    // 4. 点「展开全文」，确认展开态也不崩（另一条分支）。
    await tester.tap(find.textContaining('展开全文').first);
    await tester.pumpAndSettle();

    expect(
      find.textContaining('收起'),
      findsWidgets,
      reason: '展开后按钮文案应变为「收起」',
    );
  });
}
