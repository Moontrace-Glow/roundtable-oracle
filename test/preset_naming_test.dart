/// 校验「真实」assets/models.json 里的两个方案名。
///
/// **为什么不并进 new_conversation_page_test.dart**：那个文件刻意用一份
/// 最小固定 JSON，理由是「不让测试因为别人改价格而红」。它的取舍是对的，
/// 但也意味着它证明不了「线上真正用的那份 models.json 有没有改对」。
///
/// 这个文件的职责正相反：直接读真实的 assets/models.json，断言方案名是
/// 「澜 / 渊」。改文案的人如果只改了一处、或者误改了 key，这里会立刻红。
///
/// 断言只用 `contains`（而不是全等）：文案以后微调措辞不该让测试红，
/// 但「换了个名字」这种结构性改动必须被拦住。
library;

import 'package:ai_roundtable/core/registry/model_registry.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  test('真实 models.json：两个方案显示为「澜 / 渊」', () async {
    final reg = await ModelRegistry.loadFromAsset();

    expect(reg.presets.length, greaterThanOrEqualTo(2),
        reason: '至少要有两个配置方案');

    final light = reg.presetByKey('A-plus');
    final deep = reg.presetByKey('C-heavy');

    // key 必须保持原样：已有会话的 presetKey 存的就是这两个字符串，
    // 改 key 会让全部历史会话找不到方案。
    expect(light, isNotNull,
        reason: 'A-plus 这个 key 不能改，否则历史会话的 presetKey 对不上');
    expect(deep, isNotNull,
        reason: 'C-heavy 这个 key 不能改，否则历史会话的 presetKey 对不上');

    expect(light!.displayName, contains('澜'));
    expect(light.shortName, '澜');
    expect(light.subtitle, contains('均衡速议'));

    expect(deep!.displayName, contains('渊'));
    expect(deep.shortName, '渊');
    expect(deep.subtitle, contains('深裁终审'));

    // 徽章文字走 shortName，会话列表/会话页用这个。
    expect(light.badgeText, '澜');
    expect(deep.badgeText, '渊');

    // 默认方案仍应是「澜」，否则新用户第一眼看到的配置会变。
    expect(reg.defaultPreset.key, 'A-plus');
  });
}
