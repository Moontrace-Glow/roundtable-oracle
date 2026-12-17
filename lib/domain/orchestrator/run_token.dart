/// 一次辩论运行的取消开关。
///
/// **为什么需要它**：`StreamSubscription.cancel()` 只能断开 UI 与事件流之间的
/// 订阅，而 `async*` 生成器里的 `for` 循环不会因此停下——已经排进队列的
/// 席位请求照发，钱照花。没有这个令牌，「停止」只是让界面不再刷新，
/// 后台还在发请求、消耗用量。
///
/// **它做不到什么（必须如实知道）**：
/// 已经发出的 HTTP 请求无法被打断。dio 本身支持 `CancelToken`，但适配层
/// 没有接，所以这里的语义只能是「不再发起新请求；在途的那 1–4 个请求会
/// 自己跑完，结果不再采纳」。UI 文案必须按这个说法写，不能暗示「立刻停」。
///
/// 为什么用可变 bool 而不是 Stream / Completer：
/// 编排器每轮要检查好几处，每次都 `await` 一个 Future 会把并行逻辑搞乱；
/// 同步读一个 bool 最省事，也不需要跨 isolate。
class RunToken {
  bool _cancelled = false;

  /// 是否已被要求停止。
  bool get isCancelled => _cancelled;

  /// 请求停止。可重复调用，幂等。
  void cancel() {
    _cancelled = true;
  }
}
