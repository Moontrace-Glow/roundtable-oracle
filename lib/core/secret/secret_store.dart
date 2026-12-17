/// 密钥安全存储。
///
/// **设计原则：真实密钥永不落地明文、永不出现在任何可导出的文件里。**
///
/// 存储位置：Android Keystore（通过 flutter_secure_storage）。
/// Keystore 的密钥material由系统 TEE（可信执行环境）或 StrongBox 保护，
/// 即使手机 root，应用沙盒内的加密数据也无法被直接读取。
///
/// 为什么按 keyRef 存而不是按模型存：
/// 多个模型可以共用同一把密钥（models.json 里配同一个 auth.keyRef，默认 "default"）。
/// 按 keyRef 存的好处是加模型不用重新填密钥，删模型也不会误删密钥。
///
/// 反例（不要这么做）：
/// - 存 SharedPreferences：root 后明文可读
/// - 写进 models.json：导出配置就泄露
/// - 硬编码进 Dart：反编译 APK 就能看到
library;

import 'dart:convert';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';

/// 默认密钥引用名。models.json 里未特别指定 `auth.keyRef` 时使用它；
/// 若改成别的名字，只需同步改 models.json 的 auth.keyRef（设置页会按注册表动态展示条目）。
const String defaultKeyRef = 'default';

/// 一条密钥记录。
class SecretEntry {
  const SecretEntry({
    required this.keyRef,
    required this.value,
    required this.createdAt,
    this.lastVerifiedAt,
    this.note = '',
  });

  /// 引用名，对应 models.json 里的 auth.keyRef。
  final String keyRef;

  /// 真实密钥。
  final String value;

  final DateTime createdAt;

  /// 上次验证通过的时间。null 表示从未验证。
  final DateTime? lastVerifiedAt;

  final String note;

  /// 脱敏显示：只露前 5 位和后 4 位。
  ///
  /// 为什么保留后 4 位：用户在多个密钥之间切换时，
  /// 光看前几位分不清哪个是哪个（同一批生成的密钥前缀往往相同）。
  String get masked {
    if (value.length <= 12) return '****';
    return '${value.substring(0, 5)}...${value.substring(value.length - 4)}';
  }

  /// 校验通过时返回新实例。
  SecretEntry markVerified() => SecretEntry(
        keyRef: keyRef,
        value: value,
        createdAt: createdAt,
        lastVerifiedAt: DateTime.now(),
        note: note,
      );

  Map<String, dynamic> toJson() => {
        'keyRef': keyRef,
        'value': value,
        'createdAt': createdAt.toIso8601String(),
        'lastVerifiedAt': lastVerifiedAt?.toIso8601String(),
        'note': note,
      };

  factory SecretEntry.fromJson(Map<String, dynamic> j) => SecretEntry(
        keyRef: j['keyRef'] as String,
        value: j['value'] as String,
        createdAt: DateTime.parse(j['createdAt'] as String),
        lastVerifiedAt: j['lastVerifiedAt'] == null
            ? null
            : DateTime.parse(j['lastVerifiedAt'] as String),
        note: j['note'] as String? ?? '',
      );
}

/// 密钥存储服务。
class SecretStore {
  SecretStore({FlutterSecureStorage? storage})
      : _storage = storage ??
            const FlutterSecureStorage(
              // Android 端配置：
              // encryptedSharedPreferences = true 是必须的，
              // 否则老版本插件会用可预测的文件名存明文 AES key。
              aOptions: AndroidOptions(
                encryptedSharedPreferences: true,
              ),
              // iOS 用不到（本项目只做安卓），但保留配置不影响。
              iOptions: IOSOptions(
                accessibility: KeychainAccessibility.first_unlock,
              ),
            );

  final FlutterSecureStorage _storage;

  /// 存储前缀，避免跟其他插件的 key 撞车。
  static const _prefix = 'ai_roundtable.secret.';

  String _k(String keyRef) => '$_prefix$keyRef';

  /// 读取密钥。未设置返回 null。
  Future<SecretEntry?> read(String keyRef) async {
    final raw = await _storage.read(key: _k(keyRef));
    if (raw == null || raw.isEmpty) return null;
    try {
      return SecretEntry.fromJson(jsonDecode(raw) as Map<String, dynamic>);
    } catch (_) {
      // 存的内容坏了（比如插件升级格式变化）。
      // 不要静默返回 null 让用户以为没设置过——清掉并返回 null，
      // 这样 UI 会显示「未设置」，用户重填即可。
      await _storage.delete(key: _k(keyRef));
      return null;
    }
  }

  /// 只取密钥值。给适配器用。
  Future<String?> readValue(String keyRef) async {
    final e = await read(keyRef);
    return e?.value;
  }

  /// 写入或覆盖。
  Future<void> write(
    String keyRef,
    String value, {
    String note = '',
  }) async {
    // 前后空格是最常见的误粘贴，这里统一清掉。
    // 用户从网页/聊天框复制密钥时经常带上换行和空格。
    final clean = value.trim();
    if (clean.isEmpty) {
      throw ArgumentError('密钥不能为空');
    }

    final existing = await read(keyRef);
    final entry = SecretEntry(
      keyRef: keyRef,
      value: clean,
      createdAt: existing?.createdAt ?? DateTime.now(),
      lastVerifiedAt: existing?.lastVerifiedAt,
      note: note.isEmpty ? (existing?.note ?? '') : note,
    );

    await _storage.write(key: _k(keyRef), value: jsonEncode(entry.toJson()));
  }

  /// 标记验证通过。
  Future<void> markVerified(String keyRef) async {
    final e = await read(keyRef);
    if (e == null) return;
    await _storage.write(
      key: _k(keyRef),
      value: jsonEncode(e.markVerified().toJson()),
    );
  }

  /// 删除。
  Future<void> delete(String keyRef) async {
    await _storage.delete(key: _k(keyRef));
  }

  /// 是否已设置。
  Future<bool> has(String keyRef) async {
    final v = await _storage.read(key: _k(keyRef));
    return v != null && v.isNotEmpty;
  }

  /// 列出所有已存密钥的 keyRef。
  ///
  /// 注意：flutter_secure_storage 的 readAll 返回全部键值，
  /// 需要按前缀过滤，否则会把其他插件的数据也读出来。
  Future<List<String>> listKeyRefs() async {
    final all = await _storage.readAll();
    const prefixLen = _prefix.length;
    return all.keys
        .where((k) => k.startsWith(_prefix))
        .map((k) => k.substring(prefixLen))
        .toList();
  }

  /// 全部清空（设置页的「清除所有数据」用）。
  Future<void> clear() async {
    final refs = await listKeyRefs();
    for (final r in refs) {
      await _storage.delete(key: _k(r));
    }
  }
}

/// 密钥格式的轻量校验。
///
/// **只做「看起来像不像」，不做真伪判断**。真伪只能靠实际请求验证，
/// 这一点很重要：本地校验通过不代表密钥有效，别让用户误以为过了。
class SecretValidator {
  const SecretValidator();

  /// 常见前缀。不是硬要求，只用于提示。
  static const knownPrefixes = ['sk-', 'sk_', 'Bearer ', 'gsk_', 'xai-'];

  /// 返回 null 表示通过，否则返回错误说明。
  String? validate(String input) {
    final v = input.trim();

    if (v.isEmpty) return '密钥不能为空';

    // 最常见的错误：用户复制了整行带说明的文字。
    if (v.contains(' ') && !v.startsWith('Bearer ')) {
      return '密钥中不应包含空格，请只复制密钥本身';
    }
    if (v.contains('\n')) {
      return '密钥中不应包含换行，请只复制密钥本身';
    }
    if (v.length < 8) {
      return '密钥太短（${v.length} 位），可能复制不完整';
    }
    if (v.length > 512) {
      return '密钥过长（${v.length} 位），可能多复制了内容';
    }

    // 提示性检查：没有已知前缀不拦，因为有些自建网关不用 sk- 前缀。
    return null;
  }

  /// 给出「看起来是对的」的正面反馈（用于 UI 绿勾）。
  bool looksValid(String input) {
    final v = input.trim();
    if (validate(v) != null) return false;
    return knownPrefixes.any(v.startsWith) || v.length >= 20;
  }
}
