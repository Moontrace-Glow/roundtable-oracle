/// 应用根组件 + 全局 Provider 装配。
///
/// **这是唯一知道「所有零件怎么接起来」的地方。**
/// 想加页面、加 Provider、换依赖实现，都改这里。
/// 其他地方不应该出现 `new XxxAdapter(...)` 这类构造。
library;

import 'package:dio/dio.dart';
import 'package:flutter/material.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';

import 'core/error/llm_exception.dart';
import 'core/llm/adapter.dart';
import 'core/llm/anthropic_adapter.dart';
import 'core/llm/custom_adapter.dart';
import 'core/llm/gemini_adapter.dart';
import 'core/llm/openai_adapter.dart';
import 'core/ratelimit/rate_limiter.dart';
import 'core/registry/model_registry.dart';
import 'core/secret/secret_store.dart';
import 'domain/orchestrator/debate_orchestrator.dart';
import 'domain/repo/debate_repository.dart';
import 'ui/pages/conversation_list_page.dart';
import 'ui/theme/theme.dart';

/// 全局 Dio 实例。
///
/// 单例的理由：连接复用。四席并行时如果每个都新建 Dio，
/// TLS 握手要做四次，慢且浪费。
final dioProvider = Provider<Dio>((ref) {
  final dio = Dio(BaseOptions(
    connectTimeout: const Duration(seconds: 20),
    // 辩论一轮可能跑很久，特别是思考模型。给足 5 分钟。
    receiveTimeout: const Duration(seconds: 300),
    sendTimeout: const Duration(seconds: 30),
    // 不自动抛异常，我们自己按 body 分类错误。
    // 原因：401 有「密钥错」和「模型无权限」两种含义，必须看 body。
    validateStatus: (_) => true,
  ));

  ref.onDispose(dio.close);
  return dio;
});

/// 密钥安全存储。Android Keystore 支撑。
final secretStoreProvider = Provider<SecretStore>((ref) => SecretStore());

/// 密钥内存缓存。
///
/// 作用：避免每次发请求都去 Keystore 读一遍（那是跨平台通道调用，有开销）。
/// 缓存的是解密后的明文，只活在内存里，App 退出即失。
final secretCacheProvider =
    StateNotifierProvider<SecretCache, Map<String, String>>((ref) {
  return SecretCache(ref.watch(secretStoreProvider));
});

class SecretCache extends StateNotifier<Map<String, String>> {
  SecretCache(this._store) : super(const {});

  final SecretStore _store;

  /// 取密钥，内存优先，没有就读存储。
  Future<String?> get(String keyRef) async {
    if (keyRef.isEmpty) return null;
    final cached = state[keyRef];
    if (cached != null) return cached;

    final v = await _store.readValue(keyRef);
    if (v != null) {
      state = {...state, keyRef: v};
    }
    return v;
  }

  /// 写入后同步缓存。
  Future<void> put(String keyRef, String value) async {
    await _store.write(keyRef, value);
    state = {...state, keyRef: value.trim()};
  }

  /// 标记已验证。
  Future<void> markVerified(String keyRef) async {
    await _store.markVerified(keyRef);
  }

  /// 删除后清缓存。
  Future<void> remove(String keyRef) async {
    await _store.delete(keyRef);
    final next = Map<String, String>.from(state)..remove(keyRef);
    state = next;
  }

  /// 清空内存缓存（App 进后台时调，减少密钥在内存停留时间）。
  void evict() => state = const {};
}

/// 密钥级限速器。全局单例，因为多数情况下多个模型共用同一个 keyRef。
final rateLimiterProvider = Provider<KeyRateLimiter>((ref) {
  final limiter = KeyRateLimiter(capacity: 8, refillPerSecond: 2.0);
  ref.onDispose(limiter.reset);
  return limiter;
});

/// 注册表。异步加载 assets/models.json。
final registryProvider = FutureProvider<ModelRegistry>((ref) async {
  return ModelRegistry.loadFromAsset();
});

/// 错误分类器。依赖注册表里的 errorHandling 规则。
final errorClassifierProvider = FutureProvider<ErrorClassifier>((ref) async {
  final reg = await ref.watch(registryProvider.future);
  return ErrorClassifier(reg.errorRules);
});

/// 适配器工厂。把「模型配置」变成「可用的 adapter」。
///
/// **这里是「加模型只改 JSON」的最后一块拼图**：
/// 上层拿到 ModelConfig 后调这个工厂，就能得到对应协议的 adapter，
/// 完全不需要知道背后是 OpenAI 还是 Gemini。
///
/// 密钥获取顺序：
/// 1. apiKeyOverride 参数（设置页首次填密钥、还没存进 Keystore 时用）
/// 2. secretCache（内存 / Keystore）
/// 3. 都没有 → 空串，请求会得到 401。
///    **这是故意的**：宁可明确失败，也不要静默用错密钥。
final adapterFactoryProvider = FutureProvider<AdapterFactory>((ref) async {
  final dio = ref.watch(dioProvider);
  final classifier = await ref.watch(errorClassifierProvider.future);
  final secrets = ref.watch(secretCacheProvider.notifier);

  return (ModelConfig config, {String? apiKeyOverride}) async {
    final apiKey =
        apiKeyOverride ?? await secrets.get(config.auth.keyRef ?? '') ?? '';

    return switch (config.protocol) {
      'anthropic' => AnthropicAdapter(
          config,
          apiKey,
          dio: dio,
          classifier: classifier,
        ),
      'gemini' => GeminiAdapter(
          config,
          apiKey,
          dio: dio,
          classifier: classifier,
        ),
      'custom' => CustomAdapter(
          config,
          apiKey,
          dio: dio,
          classifier: classifier,
        ),
      // 默认走 OpenAI 兼容。
      _ => OpenAiAdapter(
          config,
          apiKey,
          dio: dio,
          classifier: classifier,
        ),
    };
  };
});

/// 辩论记录仓储。
///
/// 构造时就开始异步加载磁盘数据。UI 用 `repoLoadedProvider` 等它就绪，
/// 避免「先画空列表、半秒后突然冒出记录」的闪烁。
final debateRepositoryProvider = Provider<DebateRepository>((ref) {
  final repo = DebateRepository();
  // 立刻发起加载，不等调用方。加载完调用 notify 由下面的 provider 转发。
  return repo;
});

/// 等仓储把磁盘数据读完。
///
/// 首页用它做首帧：读完之前显示一次 loading，
/// 而不是先显示「还没有讨论」再突然变出一堆记录。
final repoLoadedProvider = FutureProvider<void>((ref) async {
  final repo = ref.watch(debateRepositoryProvider);
  await repo.load();
});

/// 应用根组件。
class AiRoundtableApp extends ConsumerWidget {
  const AiRoundtableApp({super.key});

  @override
  Widget build(BuildContext context, WidgetRef ref) {
    return MaterialApp(
      title: '圆桌神谕',
      debugShowCheckedModeBanner: false,
      theme: buildAppTheme(),
      home: const ConversationListPage(),
    );
  }
}
