import 'dart:async' show Timer;
import 'dart:math' show Random, min;

import 'package:PiliPlus/utils/utils.dart';

/// 重新获取直播地址的结果，[canceled] 为页面已关闭或已有新的请求
enum LiveRenewResult { success, notLive, failure, canceled }

/// 直播打不开或断流后的恢复：
/// - 打不开：立即换同一格式的下一条线路，各条线路都打不开才重新获取地址；
/// - 播放中断开：直接重新获取地址；
/// - 每次重新获取前等 300ms、600ms、1.2s…的 50%~100%，累计超过 10 分钟就停止，
///   恢复播放后重新计算；
/// - 连续 3 次返回未开播：直播已结束。
class LiveRetry {
  LiveRetry({
    required this._openNextLine,
    required this._renew,
    required this._open,
    required this._onStop,
    Random? random,
  }) : _random = random ?? Random();

  static const _firstWait = 300;
  static const _maxWait = 10 * 60 * 1000;
  static const _maxNotLive = 3;

  /// 打开下一条线路，没有了返回 false
  final bool Function() _openNextLine;

  /// 重新获取地址，不打开
  final Future<LiveRenewResult> Function() _renew;

  /// 打开重新获取到的地址
  final void Function() _open;

  /// 不再重试：直播已结束，或累计等待超过上限
  final void Function({required bool isEnded}) _onStop;

  final Random _random;

  Timer? _timer;
  bool _renewing = false;
  int _id = 0;

  /// 恢复播放前重新获取的次数，以及累计等待的毫秒数
  int _count = 0;
  int _waited = 0;

  /// 连续返回未开播的次数
  int _notLive = 0;

  /// 正在等待或重新获取
  bool get isActive => _renewing || _timer != null;

  void onOpenFailed() {
    if (!isActive && !_openNextLine()) _schedule();
  }

  void onInterrupted() {
    if (!isActive) _schedule();
  }

  void onPlaying() {
    if (!isActive) _count = _waited = _notLive = 0;
  }

  /// 不管当前状态，[delay] 后重新获取，未指定则同断流
  void restart([Duration? delay]) {
    cancel();
    if (delay == null) {
      _schedule();
    } else {
      _timer = Timer(delay, _run);
    }
  }

  void cancel() {
    _timer?.cancel();
    _timer = null;
    _renewing = false;
    _id++;
    _count = _waited = _notLive = 0;
  }

  void _schedule() {
    if (_waited > _maxWait) {
      cancel();
      _onStop(isEnded: false);
      return;
    }
    final half = min(_firstWait << _count, _maxWait) ~/ 2;
    final wait = half + _random.nextInt(half + 1);
    _waited += wait;
    _timer = Timer(Duration(milliseconds: wait), _run);
  }

  Future<void> _run() async {
    _timer = null;
    _renewing = true;
    final id = ++_id;
    LiveRenewResult result;
    try {
      result = await _renew();
    } catch (e, s) {
      Utils.reportError(e, s);
      result = .failure;
    }
    if (id != _id) return;
    _renewing = false;
    _count++;
    switch (result) {
      case .success:
        _notLive = 0;
        _open();
      case .notLive when ++_notLive >= _maxNotLive:
        cancel();
        _onStop(isEnded: true);
      case .notLive || .failure:
        _schedule();
      case .canceled:
        cancel();
    }
  }
}
