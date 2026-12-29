import 'dart:async';
import 'dart:math';

import 'package:PiliPlus/pages/live_room/live_retry.dart';
import 'package:flutter_test/flutter_test.dart';

/// 固定返回最小值或最大值，对应等待时间的 50% 和 100%
class _EdgeRandom implements Random {
  const _EdgeRandom({required this.isMax});

  final bool isMax;

  @override
  int nextInt(int max) => isMax ? max - 1 : 0;

  @override
  bool nextBool() => throw UnimplementedError();

  @override
  double nextDouble() => throw UnimplementedError();
}

class _Room {
  _Room(this.tester, {int lines = 1, bool maxWait = true}) {
    retry = LiveRetry(
      openNextLine: () {
        if (line + 1 >= lines) return false;
        line++;
        log.add('line$line');
        return true;
      },
      renew: () {
        log.add('renew');
        renewedAt.add(now);
        return (renew ?? () async => .success)();
      },
      open: () {
        line = 0;
        log.add('open');
        onOpen?.call();
      },
      onStop: ({required isEnded}) => log.add(isEnded ? 'ended' : 'gaveUp'),
      random: _EdgeRandom(isMax: maxWait),
    );
  }

  final WidgetTester tester;
  late final LiveRetry retry;
  final log = <String>[];
  final renewedAt = <int>[];
  int line = 0;
  int now = 0;

  Future<LiveRenewResult> Function()? renew;
  void Function()? onOpen;

  /// 推进 [ms] 毫秒
  Future<void> pump(int ms, {int step = 1}) async {
    for (int i = 0; i < ms; i += step) {
      now += step;
      await tester.pump(Duration(milliseconds: step));
    }
  }

  /// 相邻两次请求的间隔
  List<int> get waits => [
    for (int i = 0; i < renewedAt.length; i++)
      renewedAt[i] - (i == 0 ? 0 : renewedAt[i - 1]),
  ];
}

void main() {
  testWidgets('打不开时立即依次换线路，都打不开才重新获取', (tester) async {
    final room = _Room(tester, lines: 3);
    room.retry.onOpenFailed();
    expect(room.log, ['line1']);
    room.retry.onOpenFailed();
    expect(room.log, ['line1', 'line2']);
    room.retry.onOpenFailed();
    expect(room.log, ['line1', 'line2']);
    expect(room.retry.isActive, isTrue);
    await room.pump(300);
    expect(room.log, ['line1', 'line2', 'renew', 'open']);
    expect(room.retry.isActive, isFalse);

    // 新地址又从第一条线路开始
    room.retry.onOpenFailed();
    expect(room.log.last, 'line1');
  });

  testWidgets('播放中断开时不换线路，直接重新获取，重复的事件只算一次', (tester) async {
    final room = _Room(tester, lines: 3);
    room.retry
      ..onInterrupted()
      ..onInterrupted()
      ..onOpenFailed();
    await room.pump(100);
    room.retry.onInterrupted();
    await room.pump(1000);
    expect(room.log, ['renew', 'open']);
  });

  testWidgets('等待时间为 300ms、600ms、1.2s…的 50%~100%', (tester) async {
    for (final maxWait in const [true, false]) {
      final room = _Room(tester, maxWait: maxWait)
        ..renew = () async => .failure;
      room.retry.onInterrupted();
      await room.pump(10000);
      expect(
        room.waits.take(5),
        maxWait ? [300, 600, 1200, 2400, 4800] : [150, 300, 600, 1200, 2400],
      );
      room.retry.cancel();
    }
  });

  testWidgets('打开后马上又断开，等待时间继续增长，恢复播放后重新计算', (tester) async {
    final room = _Room(tester);
    room.onOpen = room.retry.onInterrupted;
    room.retry.onInterrupted();
    await room.pump(2200);
    expect(room.waits, [300, 600, 1200]);

    room.onOpen = null;
    await room.pump(2400);
    expect(room.waits, [300, 600, 1200, 2400]);
    room.retry.onPlaying();
    final from = room.now;
    room.retry.onInterrupted();
    await room.pump(1000);
    expect(room.renewedAt.last - from, 300);
  });

  testWidgets('等待期间旧缓冲仍在播放，不算恢复', (tester) async {
    final room = _Room(tester)..renew = () async => .failure;
    room.retry.onInterrupted();
    for (int i = 0; i < 40; i++) {
      await room.pump(50);
      room.retry.onPlaying();
    }
    expect(room.waits, [300, 600]);
    await room.pump(100);
    expect(room.waits, [300, 600, 1200]);
    room.retry.cancel();
  });

  testWidgets('连续 3 次返回未开播才算结束', (tester) async {
    final results = <LiveRenewResult>[
      .notLive, .notLive, .success, // 中间有一次开播，重新计数
      .notLive, .failure, .notLive, .notLive, // 请求失败不影响计数
    ];
    final room = _Room(tester);
    room
      ..renew = (() async => results.removeAt(0))
      ..onOpen = room.retry.onInterrupted;
    room.retry.onInterrupted();
    await room.pump(60000, step: 10);
    expect(room.log, [
      ...['renew', 'renew', 'renew', 'open'],
      ...['renew', 'renew', 'renew', 'renew', 'ended'],
    ]);
    expect(room.retry.isActive, isFalse);
  });

  testWidgets('累计等待超过 10 分钟就停止，之后仍可重新开始', (tester) async {
    final room = _Room(tester)..renew = () async => .failure;
    room.retry.onInterrupted();
    await room.pump(30 * 60 * 1000, step: 100);
    // 300ms × (2ⁿ - 1) 首次超过 10 分钟时 n = 11
    expect(room.log, [...List.filled(11, 'renew'), 'gaveUp']);
    expect(room.retry.isActive, isFalse);

    room
      ..log.clear()
      ..renew = null;
    room.retry.restart();
    await room.pump(300);
    expect(room.log, ['renew', 'open']);
  });

  testWidgets('取消后不再请求，正在进行的请求返回后也不打开', (tester) async {
    final room = _Room(tester);
    room.retry
      ..onInterrupted()
      ..cancel();
    await room.pump(1000);
    expect(room.log, isEmpty);

    final result = Completer<LiveRenewResult>();
    room.renew = () => result.future;
    room.retry.onInterrupted();
    await room.pump(300);
    room.retry.cancel();
    result.complete(.success);
    await room.pump(1000);
    expect(room.log, ['renew']);
  });

  testWidgets('网络切换时丢弃旧网络上的请求，重新计算等待时间', (tester) async {
    final old = Completer<LiveRenewResult>();
    final room = _Room(tester)..renew = () => old.future;
    room.retry.onInterrupted();
    await room.pump(300);
    room.renew = null;
    room.retry.restart();
    await room.pump(299);
    expect(room.log, ['renew']);
    await room.pump(1);
    old.complete(.success);
    await room.pump(1000);
    expect(room.log, ['renew', 'renew', 'open']);
  });

  testWidgets('按指定的延迟重新获取', (tester) async {
    final room = _Room(tester);
    room.retry.restart(const Duration(milliseconds: 700));
    await room.pump(1000);
    expect(room.renewedAt, [700]);
    room.retry.restart(.zero);
    await room.pump(1);
    expect(room.log, ['renew', 'open', 'renew', 'open']);
  });

  testWidgets('请求抛出异常按失败处理，页面已关闭则停止', (tester) async {
    int count = 0;
    final room = _Room(tester)
      ..renew = () async => switch (count++) {
        0 => throw StateError('No element'),
        1 => .failure,
        _ => .canceled,
      };
    room.retry.onInterrupted();
    await room.pump(60000, step: 10);
    expect(room.log, ['renew', 'renew', 'renew']);
    expect(room.retry.isActive, isFalse);
  });
}
