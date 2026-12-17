/// 知识库输入区状态机的测试。
///
/// **这个文件测的是真代码**（`KnowledgeFormController`），不是复刻的副本。
/// 上一版我差点写成一个「把实现抄一遍再测抄件」的假测试：抄件永远和
/// 自己一致，页面逻辑改坏了它照样全绿。所以规则被抽进 controller，
/// 页面只负责画，测试才有意义。
///
/// 覆盖需求点名的三个边界：
///   - 空知识库：不生效、提示词里不留痕
///   - 长文本：折叠只管视觉，不影响是否生效
///   - 多次切换状态：反复开关、关掉保留内容、关过就不再自动打开
library;

import 'package:ai_roundtable/ui/pages/knowledge_form_controller.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  group('空知识库：一个字都不许进提示词', () {
    test('全新 controller 的 effective 是 null', () {
      final c = KnowledgeFormController();
      expect(c.effective, isNull);
      expect(c.enabled, isFalse);
      expect(c.statusText, '未附加 · 可选');
    });

    test('只输入一个字符不生效', () {
      // 「一个标点也算有内容」是很容易写错的边界。
      final c = KnowledgeFormController()..setContent('，');
      expect(c.effective, isNull);
      expect(c.enabled, isFalse, reason: '单字符不该触发自动启用');
    });

    test('只输入空白不触发自动启用', () {
      final c = KnowledgeFormController()..setContent('    \n\n  ');
      expect(c.enabled, isFalse);
      expect(c.effective, isNull);
    });

    test('内容被删空后，之前启用过的也不再生效', () {
      // 真实流程：填了材料 → 又全删了 → 点开始。
      // 若 enabled 还是 true 而 effective 不过滤空内容，
      // 空材料会被当成「有材料」传下去，提示词里出现一个空洞的知识库块。
      final c = KnowledgeFormController()
        ..setContent('某条规范：不得夜间施工。');
      expect(c.enabled, isTrue);

      c.setContent('');
      expect(c.effective, isNull);
      expect(c.statusText, '未附加 · 可选');
    });

    test('构造时传空内容不自动启用', () {
      final c = KnowledgeFormController(content: '  ');
      expect(c.enabled, isFalse);
      expect(c.effective, isNull);
    });
  });

  group('长文本：折叠只管视觉，不影响是否生效', () {
    test('几万字材料照常生效，不因收起被忽略', () {
      final c = KnowledgeFormController();
      final long = '这是一份很长的教材原文。' * 3000; // 约 3.6 万字
      c.setContent(long);

      expect(c.effective, isNotNull);
      expect(c.effective!.content.length, long.length);
      // 默认收起，但内容照样生效——这两件事必须解耦。
      expect(c.expanded, isFalse);
    });

    test('字数用 runes，emoji 算 1 个', () {
      final c = KnowledgeFormController()..setContent('📘📘📘');
      expect(c.charCount, 3);
      expect(c.statusText, contains('3 字'));
    });

    test('展开/收起不改变 effective', () {
      final c = KnowledgeFormController()..setContent('有效材料内容');
      final before = c.effective!.content;

      c.toggleExpanded();
      expect(c.expanded, isTrue);
      c.toggleExpanded();
      expect(c.expanded, isFalse);

      expect(c.effective!.content, before);
    });

    test('展开状态与启用状态互不干扰', () {
      final c = KnowledgeFormController()..setContent('材料');
      c.toggleExpanded(); // 只是看
      expect(c.enabled, isTrue);
      expect(c.effective, isNotNull);
    });
  });

  group('多次切换状态', () {
    test('填了材料后被自动启用', () {
      final c = KnowledgeFormController()..setContent('材料内容在这里');
      expect(c.enabled, isTrue, reason: '填完不自动开，用户会以为功能坏了');
    });

    test('用户手动关掉后，改内容不会被自动打开（关键回归点）', () {
      // 没有 userDisabled 标记时的真实坏体验：
      // 关掉 → 改个错别字 → 开关自己跳回来 → 用户以为界面在乱动。
      final c = KnowledgeFormController()..setContent('材料内容在这里');
      expect(c.enabled, isTrue);

      c.setEnabled(false);
      expect(c.enabled, isFalse);
      expect(c.userDisabled, isTrue);

      c.setContent('材料内容在这里！'); // 改了一个字
      expect(c.enabled, isFalse, reason: '用户明确关过，就不该再自动打开');
    });

    test('关掉再打开，材料还在（不是被删掉）', () {
      final c = KnowledgeFormController()..setContent('要保留的材料');
      c.setEnabled(false);
      expect(c.effective, isNull);

      c.setEnabled(true);
      expect(c.effective, isNotNull);
      expect(c.effective!.content, '要保留的材料',
          reason: '重新打开应沿用原内容，不该让用户重贴');
    });

    test('反复开关二十次，状态始终自洽', () {
      final c = KnowledgeFormController()..setContent('稳定材料');

      for (var i = 0; i < 20; i++) {
        c.setEnabled(false);
        expect(c.effective, isNull);
        expect(c.expanded, isFalse, reason: '关掉时应收起，避免大框占屏却不生效');

        c.setEnabled(true);
        expect(c.effective, isNotNull);
        expect(c.expanded, isFalse, reason: '有内容时打开不该强行展开');
        expect(c.charCount, 4);
      }
    });

    test('空内容时打开开关会自动展开，引导用户去填', () {
      final c = KnowledgeFormController()..setEnabled(true);
      expect(c.expanded, isTrue, reason: '否则用户困惑「我开了，材料在哪填」');
      expect(c.effective, isNull, reason: '开了但空的，依然不生效');
    });

    test('空内容打开后再填内容，开关保持打开且立即生效', () {
      final c = KnowledgeFormController()..setEnabled(true);
      c.setContent('填进来的材料');
      expect(c.enabled, isTrue);
      expect(c.effective, isNotNull);
    });

    test('关过之后清空再重填，仍不会自动打开', () {
      // 有意为之：用户刚表达过「不要」，不该因为重新输入就反悔。
      // 他想要就自己拨一下。
      final c = KnowledgeFormController()..setContent('第一份材料');
      c.setEnabled(false);
      c.setContent('');
      c.setContent('第二份材料');

      expect(c.enabled, isFalse);
      expect(c.effective, isNull);

      c.setEnabled(true);
      expect(c.effective!.content, '第二份材料');
    });

    test('setEnabled 传相同值不重复通知（避免无谓重建）', () {
      final c = KnowledgeFormController()..setContent('材料');
      var notifications = 0;
      c.addListener(() => notifications++);

      c.setEnabled(true); // 已经是 true
      expect(notifications, 0);

      c.setEnabled(false);
      expect(notifications, 1);
    });
  });

  group('状态文案与标题', () {
    test('三类文案各自对应正确状态', () {
      final c = KnowledgeFormController();
      expect(c.statusText, '未附加 · 可选');

      c.setContent('材料');
      expect(c.statusText, '已附加 2 字 · 优先于模型记忆');

      c.setEnabled(false);
      expect(c.statusText, '已填写 2 字 · 本次未启用',
          reason: '关掉时不能只说「已附加」，否则用户以为生效了');
    });

    test('材料名留空不影响生效（标题只用于展示）', () {
      final c = KnowledgeFormController()
        ..setTitle('   ')
        ..setContent('有正文但没标题');
      expect(c.effective, isNotNull);
      expect(c.effective!.title, '');
    });

    test('材料名会被 trim，不留前导空格', () {
      final c = KnowledgeFormController()
        ..setTitle('  人教版 第三章  ')
        ..setContent('正文');
      expect(c.effective!.title, '人教版 第三章');
    });
  });

  group('参数复用：从草稿恢复', () {
    test('构造时带内容会按同样规则启用', () {
      final c = KnowledgeFormController(title: 'T', content: '已有材料内容');
      expect(c.enabled, isTrue);
      expect(c.effective!.title, 'T');
    });

    test('构造时只有一个字符不启用', () {
      final c = KnowledgeFormController(content: '，');
      expect(c.enabled, isFalse);
    });
  });
}
