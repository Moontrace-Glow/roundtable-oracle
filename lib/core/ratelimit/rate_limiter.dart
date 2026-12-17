/// 密钥级令牌桶限速。
///
/// **为什么必须做这一层**：
/// 多个模型常常共用同一把密钥（同一个 keyRef）。所以限速不能按「模型」算，
/// 必须按「密钥」全局算——四路辩手同时发请求，打的是同一个配额池。
///
/// 原因有三：
/// 1. 不同网关的限流策略差异很大，随时可能变严。
/// 2. 429 之后如果不退避，会连续撞墙，把整场辩论拖到超时。
/// 3. 配额耗尽（quotaExhausted）时**绝不能再重试**，这一层要能拦住。
library;

import 'dart:async';

/// 按任意字符串 key 分桶的令牌桶。
class TokenBucket {
  TokenBucket({
    required this.capacity,
    required this.refillPerSecond,
  }) : _tokens = capacity.toDouble();

  /// 桶容量 = 允许的瞬时突发数。
  final int capacity;

  /// 每秒回填多少令牌 = 长期平均速率上限。
  final double refillPerSecond;

  double _tokens;
  DateTime _lastRefill = DateTime.now();

  void _refill() {
    final now = DateTime.now();
    final dt = now.difference(_lastRefill).inMicroseconds / 1e6;
    if (dt <= 0) return;
    _tokens = (_tokens + dt * refillPerSecond).clamp(0.0, capacity.toDouble());
    _lastRefill = now;
  }

  /// 尝试取一个令牌，取不到返回需要等待的时长。
  Duration? tryAcquire() {
    _refill();
    if (_tokens >= 1.0) {
      _tokens -= 1.0;
      return null;
    }
    final need = 1.0 - _tokens;
    return Duration(microseconds: (need / refillPerSecond * 1e6).ceil());
  }
}

/// 全局限速器：一个 keyRef 一个桶。
class KeyRateLimiter {
  KeyRateLimiter({
    this.capacity = 8,
    this.refillPerSecond = 2.0,
  });

  final int capacity;
  final double refillPerSecond;
  final Map<String, TokenBucket> _buckets = {};

  /// 记住每个 key 的封锁截止时间（429 退避用）。
  final Map<String, DateTime> _cooldownUntil = {};

  TokenBucket _bucketFor(String keyRef) =>
      _buckets.putIfAbsent(keyRef, () => TokenBucket(
            capacity: capacity,
            refillPerSecond: refillPerSecond,
          ));

  /// 等待直到可以发请求。返回实际等了多久。
  Future<Duration> acquire(String keyRef) async {
    final bucket = _bucketFor(keyRef);

    // 先看是否处在退避期。
    final until = _cooldownUntil[keyRef];
    if (until != null) {
      final remain = until.difference(DateTime.now());
      if (remain > Duration.zero) {
        await Future<void>.delayed(remain);
      }
      _cooldownUntil.remove(keyRef);
    }

    final started = DateTime.now();
    // 循环尝试，避免并发抢占时某个请求被饿死。
    while (true) {
      final wait = bucket.tryAcquire();
      if (wait == null) break;
      await Future<void>.delayed(wait);
    }
    return DateTime.now().difference(started);
  }

  /// 撞到 429 后调用，让这个 key 整体冷静一段时间。
  ///
  /// 为什么是「整体」冷静：因为配额是共享的，只让某个模型等没意义。
  void penalize(String keyRef, {Duration cooldown = const Duration(seconds: 5)}) {
    final until = DateTime.now().add(cooldown);
    final cur = _cooldownUntil[keyRef];
    if (cur == null || until.isAfter(cur)) {
      _cooldownUntil[keyRef] = until;
    }
  }

  /// 当前是否处于退避期（UI 可以显示倒计时）。
  bool isCoolingDown(String keyRef) {
    final u = _cooldownUntil[keyRef];
    return u != null && u.isAfter(DateTime.now());
  }

  void reset() {
    _buckets.clear();
    _cooldownUntil.clear();
  }
}

/// 指数退避。
///
/// 用法：`for (final d in backoff()) { if (await tryOnce()) break; await delay(d); }`
Iterable<Duration> backoff({
  Duration initial = const Duration(milliseconds: 800),
  double factor = 2.0,
  Duration max = const Duration(seconds: 20),
  int attempts = 4,
}) sync* {
  var cur = initial;
  for (var i = 0; i < attempts; i++) {
    yield cur;
    final next = Duration(
      milliseconds: (cur.inMilliseconds * factor).round(),
    );
    cur = next > max ? max : next;
  }
}
