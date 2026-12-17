/// 知识库输入区状态机。
///
/// **为什么从页面里抽出来**：这四个字段（内容、标题、是否启用、是否展开）
/// 看似简单，但规矩不少——空内容不许生效、用户手动关过就不再自动打开、
/// 关掉但保留内容。这些规则如果只写在 `State` 的私有字段里，
/// 就只能靠点真机来验证，而「关掉后又改了个错别字，开关自己跳回来」
/// 这类 bug 恰恰是手点很难复现的。
///
/// 抽成 Controller 后，规则可以被纯单元测试覆盖，页面只管画。
library;

import 'package:flutter/foundation.dart';

import '../../domain/model/knowledge_base.dart';

class KnowledgeFormController extends ChangeNotifier {
  KnowledgeFormController({String title = '', String content = ''})
      : _title = title,
        _content = content {
    // 构造时若已有内容（例如从草稿恢复），按同样的规则启用。
    if (content.trim().length >= 2) {
      _enabled = true;
    }
  }

  String _title;
  String _content;
  bool _enabled = false;
  bool _expanded = false;

  /// 用户是否**主动**关掉过。
  ///
  /// 存在的唯一理由：自动启用会跟手动关闭打架。
  /// 没有这个标记时的真实流程是——用户填了材料（自动开）→ 想对比纯模型
  /// 怎么答，手动关掉 → 又改了一个错别字（自动启用逻辑再次判定
  /// 「有内容但没启用」→ 又自动开）→ 材料又用上了，而且开关自己跳回来，
  /// 用户会以为界面在乱动。
  bool _userDisabled = false;

  String get title => _title;
  String get content => _content;

  /// 是否启用。与 [expanded]（仅视觉展开）严格分开。
  bool get enabled => _enabled;

  /// 折叠区是否展开。
  bool get expanded => _expanded;

  bool get userDisabled => _userDisabled;

  /// 内容是否算「有东西」。
  bool get hasContent => _content.trim().length >= 2;

  /// 字符数，用 runes 统计（emoji 算 1 个）。
  int get charCount => _content.trim().runes.length;

  /// 有内容且已启用，才是「本次真的会生效」。
  bool get isActive => hasContent && _enabled;

  /// 内容变化。对应页面里 `TextField` 的 `onChanged`。
  void setContent(String v) {
    if (v == _content) return;
    _content = v;
    // 有内容但开关没开时自动打开。
    // 否则用户填完材料点开始，结果材料没用上，他会以为功能坏了。
    // 但用户明确关过就不再自作主张。
    if (_content.trim().length >= 2 && !_enabled && !_userDisabled) {
      _enabled = true;
    }
    notifyListeners();
  }

  /// 标题变化。
  ///
  /// 标题不影响是否生效（它只用于提示词里的展示和弹层标题），
  /// 所以只负责通知刷新，不参与任何判定。
  void setTitle(String v) {
    if (v == _title) return;
    _title = v;
    notifyListeners();
  }

  /// 拨动启用开关。
  void setEnabled(bool v) {
    if (v == _enabled) return;
    _enabled = v;
    _userDisabled = !v;

    // 打开时如果是空的，顺手展开引导他填——否则用户会困惑
    // 「我开了，材料在哪填」。
    if (v && !hasContent) {
      _expanded = true;
    }
    // 关掉时收起，免得一个填满材料的大框占屏却明确不生效。
    if (!v) {
      _expanded = false;
    }
    notifyListeners();
  }

  /// 展开/收起折叠区。纯视觉操作。
  void setExpanded(bool v) {
    if (v == _expanded) return;
    _expanded = v;
    notifyListeners();
  }

  void toggleExpanded() => setExpanded(!_expanded);

  /// 最终交给 `DebateState` 的东西。
  ///
  /// **这是整个类唯一影响回答的出口。** 返回 null 意味着提示词里
  /// 连「知识库」三个字都不会出现，与加这个功能之前完全一致。
  KnowledgeBase? get effective {
    if (!_enabled) return null;
    final kb = KnowledgeBase(title: _title.trim(), content: _content);
    return kb.isUsable ? kb : null;
  }

  /// 卡片副标题文案。三类状态各自说清，避免用户在「开着但不生效」时误解。
  String get statusText {
    if (!hasContent) return '未附加 · 可选';
    return _enabled
        ? '已附加 $charCount 字 · 优先于模型记忆'
        : '已填写 $charCount 字 · 本次未启用';
  }
}
