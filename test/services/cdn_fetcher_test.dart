import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/cdn_fetcher.dart';
import 'package:PiliPlus/services/cdn_source/segment_index.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_cdn.dart';

/// 模拟播放器的一次读取
class _Reader extends CdnReader {
  _Reader({this.length, this.once = false, int size = 0}) : super(size);

  /// 读够这么多字节就关闭
  final int? length;

  /// 读完一段就关闭
  final bool once;

  final _builder = BytesBuilder(copy: false);
  bool isEnded = false;

  /// 还没取走的字节数
  int get available => _builder.length;

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  void add(List<int> data) {
    _builder.add(data);
    if (length case final length? when _builder.length >= length) close();
  }

  @override
  Future<void> flush() async {
    if (once) close();
  }

  @override
  void end() => isEnded = true;
}

/// 每读完一段，等 [resume] 才继续
class _PausedReader extends _Reader {
  Completer<void> _resumed = Completer();

  void resume() {
    _resumed.complete();
    _resumed = Completer();
  }

  @override
  Future<void> flush() => _resumed.future;
}

Duration _seconds(double seconds) =>
    Duration(milliseconds: (seconds * 1000).round());

/// 网页、App 的地址要求的请求头
const _web = ('ua', 'https://www.bilibili.com');
const _app = ('app', null);

CdnTrack _track(
  List<String> urls, {
  String? file,
  int bitrate = 0,
  bool isAudio = false,
  bool race = false,
  int? indexEnd,
  (String, String?) headers = _web,
}) => CdnTrack(
  urls,
  headers: headers,
  file: file,
  bitrate: bitrate,
  isAudio: isAudio,
  race: race,
  indexEnd: indexEnd,
);

void main() {
  const timeout = Duration(milliseconds: 300);
  const headers = {
    'user-agent': 'ua',
    'referer': 'https://www.bilibili.com',
    // 压缩过的内容不能按范围拼接
    'accept-encoding': 'identity',
  };
  final data = randomBytes(3 * 1024 * 1024 + 123);

  // 整个文件不到 4.5 秒，一段就取完
  const bitrate = 8000000;
  // 开头一段 4.5 秒，之后每段 3 秒（网速有码率的 8 倍以上）
  const lowBitrate = 2000000;
  const firstEnd = 1125000;
  const secondEnd = 1875000;
  // 每 10 ms 发这么多，约为 [lowBitrate] 的八成
  const slowRate = 2 * 1024;

  late FakeCdn a;
  late FakeCdn b;
  late FakeCdn c;
  late CdnFetcher fetcher;

  /// 重新请求 playurl 的结果和次数
  late FutureOr<List<CdnTrack?>?> Function() onRenew;
  late int renewCount;

  /// 实际在用的地址
  late List<(int, int, String)> sources;

  HttpClient createClient() {
    final client = HttpClient();
    addTearDown(() => client.close(force: true));
    return client;
  }

  setUp(() async {
    a = await FakeCdn.start(data);
    b = await FakeCdn.start(data);
    c = await FakeCdn.start(data);
    onRenew = () => null;
    renewCount = 0;
    sources = [];
    fetcher = CdnFetcher(
      createClient: createClient,
      onRenew: (_) async {
        renewCount++;
        return onRenew();
      },
      onSource: (id, index, url) => sources.add((id, index, url)),
      timeout: timeout,
      renewDelays: const [
        Duration.zero,
        Duration(milliseconds: 10),
        Duration(milliseconds: 20),
      ],
    );
  });

  tearDown(() => Future.wait([a.stop(), b.stop(), c.stop()]));

  CdnServe open(
    List<String> urls, {
    int id = 0,
    String? file,
    int bitrate = bitrate,
    bool isAudio = false,
    bool race = true,
  }) {
    fetcher.open(id, [
      _track(
        urls,
        file: file,
        bitrate: bitrate,
        isAudio: isAudio,
        race: race,
      ),
    ]);
    return fetcher.openTrack(id, 0)!;
  }

  /// 读 [from, to)，没有指定 [to] 时读到文件末尾
  Future<Uint8List> play(CdnServe serve, [int from = 0, int? to]) async {
    final length = to == null ? null : to - from;
    final reader = _Reader(length: length);
    await serve(reader, from);
    expect(reader.isEnded, isTrue);
    expect(reader.size, anyOf(0, data.length));
    return Uint8List.sublistView(reader.takeBytes(), 0, length);
  }

  /// 只用 [host] 取一点数据，留下它的测速
  Future<void> warmUp(FakeCdn host, {bool isAudio = false}) async {
    await play(open([host.url], id: -1, isAudio: isAudio), 0, 256 * 1024);
    host.requests.clear();
  }

  /// 让最近用过的主机里有两台连不上：用户的网络不正常
  Future<void> breakNetwork() async {
    for (int i = 0; i < 2; i++) {
      final host = await FakeCdn.start(data);
      await warmUp(host);
      await host.stop();
    }
  }

  /// 竞速结束后，a 和 b 正在发送的响应数最多有几个
  Future<int> maxActive(Future<void> Function() body) async {
    int result = 0;
    final clock = Stopwatch()..start();
    final timer = Timer.periodic(const Duration(milliseconds: 5), (_) {
      if (clock.elapsedMilliseconds < 200) return;
      result = max(result, a.active + b.active);
    });
    await body();
    timer.cancel();
    return result;
  }

  group('读取', () {
    test('一段一段地向上游取，内容与直连一致', () async {
      expect(await play(open([a.url], bitrate: lowBitrate)), data);
      expect(a.requests, [
        (0, firstEnd),
        (firstEnd, secondEnd),
        (secondEnd, 2625000),
        (2625000, data.length),
      ]);
      expect(a.headers, headers);
    });

    test('网速相对码率低时，一段取 7 秒', () async {
      // 带宽够高，这台主机不到码率的 4 倍
      await warmUp(c);
      a.rate = 9 * 1024;
      expect(await play(open([a.url], bitrate: lowBitrate)), data);
      expect(a.requests, [
        (0, firstEnd),
        (firstEnd, firstEnd + 1750000),
        (firstEnd + 1750000, data.length),
      ]);
    });

    test('从指定的位置开始读', () async {
      final serve = open([a.url]);
      expect(await play(serve, 1000, 2000), data.sublist(1000, 2000));
      expect(await play(serve, 3000000), data.sublist(3000000));
    });

    test('知道文件大小后，从末尾开始读时不请求', () async {
      final serve = open([a.url]);
      for (final position in [data.length, data.length + 1]) {
        final reader = _Reader(size: data.length);
        await serve(reader, position);
        expect(reader.isEnded, isTrue);
        expect(reader.takeBytes(), isEmpty);
      }
      expect(a.requests, isEmpty);
      expect(renewCount, 0);
    });

    test('播放器还没读完时，不取下一段', () async {
      final reader = _PausedReader();
      final serving = open([a.url], bitrate: lowBitrate)(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, [(0, firstEnd)]);
      reader.resume();
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, [(0, firstEnd), (firstEnd, secondEnd)]);
      reader.close();
      await serving;
      expect(a.requests, hasLength(2));
    });

    test('播放器关闭后不再向上游取数据', () async {
      a.rate = 20 * 1024;
      final reader = _Reader();
      final serving = open([a.url])(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      reader.close();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);
      expect(a.requests, hasLength(1));
      expect(renewCount, 0);
    });

    test('关闭会话后，已经打开的仍能读完和 seek', () async {
      a.rate = 100 * 1024;
      final serve = open([a.url]);
      final playing = play(serve);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      fetcher.close(0);
      expect(fetcher.openTrack(0, 0), isNull);
      expect(await playing, data);
      expect(await play(serve, 3000000), data.sublist(3000000));
    });
  });

  group('竞速', () {
    test('用先响应的主机，第二个 backup 不参加', () async {
      a.latency = const Duration(milliseconds: 100);
      expect(await play(open([a.url, b.url, c.url])), data);
      expect(b.requests, [(0, data.length)]);
      expect(sources, [(0, 0, b.url)]);
      expect(c.requests, isEmpty);
    });

    test('差不多同时响应时，用历史测速更快的', () async {
      a.rate = 20 * 1024;
      await warmUp(a);
      await warmUp(b);
      a.rate = null;
      expect(await play(open([a.url, b.url])), data);
      expect(sources.last, (0, 0, b.url));
    });

    test('音频和视频的测速分开记', () async {
      a.rate = 20 * 1024;
      await warmUp(a, isAudio: true);
      await warmUp(b, isAudio: true);
      a.rate = null;
      // 视频没有记录：a 先响应就用 a
      b.latency = const Duration(milliseconds: 60);
      expect(await play(open([a.url, b.url])), data);
      expect(sources.last, (0, 0, a.url));
    });

    test('base 是 https 而 backup 不是时不竞速', () async {
      a.latency = const Duration(milliseconds: 100);
      // 假主机不支持 TLS，等它失败后才用 b
      final https = a.urlOf('/1.m4s', scheme: 'https');
      expect(await play(open([https, b.url])), data);
      expect(b.requests, [(0, data.length)]);

      // 反过来则参加
      a
        ..latency = Duration.zero
        ..requests.clear();
      expect(await play(open([a.url, https], id: 1)), data);
      expect(a.requests, [(0, data.length)]);
      expect(renewCount, 0);
    });

    test('base 在 MCDN 而 backup 不在时不竞速，失败才用', () async {
      final mcdn = a.urlOf('/v1/resource/upgcxcode/1.m4s');
      expect(await play(open([mcdn, b.url, c.url])), data);
      expect(a.requests, [(0, data.length)]);
      expect(b.requests, isEmpty);

      a
        ..requests.clear()
        ..cutAfter = 300000;
      b.latency = const Duration(milliseconds: 60);
      expect(await play(open([mcdn, b.url, c.url], id: 1)), data);
      expect(a.requests, [(0, data.length)]);
      // 剩下的一起竞速
      expect(b.requests, [(300000, data.length)]);
      expect(c.requests, [(300000, data.length)]);
      expect(renewCount, 0);
    });
  });

  group('失败切换', () {
    test('返回错误码时换下一个', () async {
      a.status = HttpStatus.forbidden;
      b.status = HttpStatus.notFound;
      expect(await play(open([a.url, b.url, c.url])), data);
      expect(c.requests, [(0, data.length)]);
      expect(renewCount, 0);
    });

    test('连接被拒绝时换下一个', () async {
      final serve = open([a.url, b.url]);
      await a.stop();
      expect(await play(serve), data);
    });

    test('复用的空闲连接失效时换新连接，不算主机失败', () async {
      a.dropReused = true;
      final serves = [
        for (int id = 0; id < 3; id++)
          open([a.url, b.url], id: id, race: false),
      ];
      // 同时请求，留下三条空闲连接
      await Future.wait(serves.map(play));
      expect(await play(serves[0]), data);
      expect(b.requests, isEmpty);
    });

    test('一直不响应时换下一个', () async {
      a.latency = const Duration(seconds: 5);
      b.latency = const Duration(seconds: 5);
      expect(await play(open([a.url, b.url, c.url])), data);
    });

    test('中途断开时从断点接着取', () async {
      a.cutAfter = 300000;
      b.latency = const Duration(milliseconds: 60);
      expect(await play(open([a.url, b.url])), data);
      expect(a.requests, [(0, data.length)]);
      expect(b.requests, [(0, data.length), (300000, data.length)]);
      expect(sources, [(0, 0, a.url), (0, 0, b.url)]);
    });

    test('中途卡住时从断点接着取', () async {
      a.hangAfter = 300000;
      b.latency = const Duration(milliseconds: 60);
      expect(await play(open([a.url, b.url])), data);
      expect(b.requests.last, (300000, data.length));
    });

    test('播放器重新打开时，从第一个地址重新开始', () async {
      a.cutAfter = 300000;
      expect(await play(open([a.url, b.url], race: false)), data);
      expect(b.requests, hasLength(1));

      a.cutAfter = null;
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(a.requests, hasLength(2));
      expect(b.requests, hasLength(1));
      expect(renewCount, 0);
    });

    test('播放器重新打开后，之前的请求超时也不换地址', () async {
      a.latency = const Duration(seconds: 5);
      final serve = open(
        [a.url, b.url],
        bitrate: lowBitrate,
        race: false,
      );
      final reader = _Reader();
      final serving = serve(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      reader.close();

      a.latency = Duration.zero;
      final reopened = _PausedReader();
      final playing = fetcher.openTrack(0, 0)!(reopened, 0);
      await serving;
      await Future<void>.delayed(timeout);
      reopened.resume();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.requests, [
        (0, firstEnd),
        (0, firstEnd),
        (firstEnd, secondEnd),
      ]);
      expect(b.requests, isEmpty);
      reopened.close();
      await playing;
    });

    test('大小不同的文件不能接着播', () async {
      final other = await FakeCdn.start(randomBytes(data.length - 1, 2));
      addTearDown(other.stop);
      a.cutAfter = 300000;
      other.latency = const Duration(milliseconds: 60);
      onRenew = () => [
        _track([c.url]),
      ];
      expect(await play(open([a.url, other.url])), data);
      expect(renewCount, 1);
    });
  });

  group('重新请求 playurl', () {
    test('候选用尽后用新地址接着播，播放器无感知', () async {
      a.cutAfter = 300000;
      onRenew = () => [
        _track([b.url, c.url]),
      ];
      expect(await play(open([a.url])), data);
      expect(renewCount, 1);
    });

    test('多路流共用同一次请求', () async {
      fetcher.open(0, [
        _track([a.url], bitrate: bitrate),
        _track([a.url], isAudio: true),
      ]);
      a.status = HttpStatus.forbidden;
      onRenew = () async {
        await Future<void>.delayed(const Duration(milliseconds: 50));
        return [
          _track([b.url]),
          _track([c.url]),
        ];
      };
      final result = await Future.wait([
        play(fetcher.openTrack(0, 0)!),
        play(fetcher.openTrack(0, 1)!),
      ]);
      expect(result, [data, data]);
      expect(b.requests, isNotEmpty);
      expect(c.requests, isNotEmpty);
      expect(renewCount, 1);
    });

    test('一直失败就一直重试，恢复后接着播', () async {
      a.status = HttpStatus.serviceUnavailable;
      final playing = play(open([a.url]));
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(renewCount, greaterThan(3));
      a.status = HttpStatus.partialContent;
      expect(await playing, data);
    });

    test('中途失败也一直重试', () async {
      a
        ..cutAfter = 300000
        ..rate = 50 * 1024;
      final playing = play(open([a.url]));
      await Future<void>.delayed(const Duration(milliseconds: 30));
      expect(a.active, 1);
      a.status = HttpStatus.serviceUnavailable;
      Timer(const Duration(milliseconds: 300), () {
        a.status = HttpStatus.partialContent;
      });
      expect(await playing, data);
      expect(renewCount, greaterThan(3));
    });

    test('一路取得到、另一路一直失败时，也逐次多等一会儿', () async {
      fetcher.open(0, [
        _track([a.url], bitrate: bitrate),
        _track([b.url], isAudio: true),
      ]);
      a.rate = 5 * 1024;
      b.status = HttpStatus.forbidden;
      final playing = [
        play(fetcher.openTrack(0, 0)!, 0, 300000),
        play(fetcher.openTrack(0, 1)!, 0, 10),
      ];
      await Future<void>.delayed(const Duration(milliseconds: 400));
      // 前两次等 0、10 毫秒，之后每次 20 毫秒
      expect(renewCount, inInclusiveRange(5, 22));
      b.status = HttpStatus.partialContent;
      expect(await Future.wait(playing), [
        data.sublist(0, 300000),
        data.sublist(0, 10),
      ]);
    });

    test('没有给出地址时，等重新请求给出', () async {
      onRenew = () => renewCount < 3
          ? null
          : [
              _track([b.url]),
            ];
      expect(await play(open([])), data);
    });

    test('播放器关闭后不再重试', () async {
      a.status = HttpStatus.serviceUnavailable;
      final reader = _Reader();
      final serving = open([a.url])(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      reader.close();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final count = renewCount;
      expect(count, greaterThan(0));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(renewCount, count);
    });

    test('换网络后先重新请求', () async {
      final serve = open([a.url]);
      await play(serve, 0, 10);
      fetcher.onNetworkChanged();
      onRenew = () => [
        _track([b.url]),
      ];
      expect(await play(serve), data);
      expect(a.requests, hasLength(1));
      expect(renewCount, 1);
    });

    /// 每次重试前都等 1 分钟
    CdnFetcher openPatient() =>
        CdnFetcher(
          createClient: createClient,
          onRenew: (_) {
            renewCount++;
            return Future.value();
          },
          onSource: (_, _, _) {},
          renewDelays: const [Duration(minutes: 1)],
        )..open(0, [
          _track([a.url], bitrate: bitrate),
        ]);

    test('播放器重新打开时，不等重试的延时', () async {
      final fetcher = openPatient();
      a.status = HttpStatus.serviceUnavailable;
      final reader = _Reader();
      final serving = fetcher.openTrack(0, 0)!(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(renewCount, 0);
      reader.close();
      await serving;

      a.status = HttpStatus.partialContent;
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(renewCount, 1);
    });

    test('断网后恢复时，不等重试的延时', () async {
      final fetcher = openPatient();
      a.status = HttpStatus.serviceUnavailable;
      final playing = play(fetcher.openTrack(0, 0)!);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(renewCount, 0);

      a.status = HttpStatus.partialContent;
      fetcher.onNetworkChanged();
      expect(await playing, data);
      expect(renewCount, 1);
    });
  });

  test('重新请求后的地址用它自己的请求头', () async {
    a.cutAfter = 300000;
    onRenew = () => [
      _track([b.url]),
    ];
    fetcher.open(0, [
      _track([a.url], headers: _app),
    ]);
    expect(await play(fetcher.openTrack(0, 0)!), data);
    expect(a.headers, {
      'user-agent': 'app',
      'referer': null,
      'accept-encoding': 'identity',
    });
    expect(b.headers, headers);
  });

  group('播放器马上要打开', () {
    const wait = Duration(milliseconds: 200);

    /// 播放器先打开视频，再打开音频
    void openBoth(List<String> video, List<String> audio, {bool race = true}) =>
        fetcher.open(0, [
          _track(video, file: 'v', bitrate: lowBitrate, race: race),
          _track(audio, file: 'a', isAudio: true, race: race),
        ]);

    test('各路流的开头一起取，打开后接着用，不重复取', () async {
      openBoth([a.url], [b.url]);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(a.requests, [(0, firstEnd)]);
      expect(b.requests, [(0, 1024 * 1024)]);

      final video = fetcher.openTrack(0, 0)!;
      expect(await play(video), data);
      expect(await play(fetcher.openTrack(0, 1)!), data);
      expect(a.requests.map((e) => e.$1), [0, firstEnd, secondEnd, 2625000]);
      expect(b.requests.map((e) => e.$1), [
        0,
        1024 * 1024,
        2 * 1024 * 1024,
        3 * 1024 * 1024,
      ]);
      expect(sources, [(0, 0, a.url), (0, 1, b.url)]);
      expect(renewCount, 0);
    });

    test('还在取时打开，收到多少交多少', () async {
      a.rate = 50 * 1024;
      openBoth([a.url], [b.url]);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final reader = _Reader();
      final serving = fetcher.openTrack(0, 0)!(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reader.size, data.length);
      expect(reader._builder.length, inExclusiveRange(100000, firstEnd));
      await serving;
      expect(reader.takeBytes(), data);
      expect(a.requests.first, (0, firstEnd));
      expect(a.requests[1].$1, firstEnd);
    });

    test('接着用选好的主机，失败的不再试', () async {
      a.status = HttpStatus.forbidden;
      openBoth([a.url, b.url], [c.url], race: false);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.map((e) => e.$1), [0, firstEnd, secondEnd, 2625000]);
      expect(renewCount, 0);
    });

    test('都取不到时，由播放器重新请求 playurl', () async {
      a.status = HttpStatus.forbidden;
      openBoth([a.url], [c.url]);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(renewCount, 0);
      onRenew = () => [
        _track([b.url]),
        _track([c.url]),
      ];
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(a.requests, hasLength(1));
      expect(renewCount, 1);
    });

    test('分段的 FLV/MP4 不提前取', () async {
      open([a.url], race: false);
      fetcher.prepare(0, const [0]);
      await Future<void>.delayed(wait);
      expect(a.requests, isEmpty);
    });

    test('提前取过的不再取', () async {
      fetcher.preload(9, [
        _track([a.url], file: 'v', bitrate: lowBitrate),
      ]);
      await Future<void>.delayed(wait);
      openBoth([b.url], [c.url]);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(b.requests, isEmpty);
      expect(c.requests, hasLength(1));
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.first.$1, firstEnd);
    });

    test('重新打开时，再一起取', () async {
      openBoth([a.url], [b.url]);
      for (int i = 0; i < 2; i++) {
        fetcher.prepare(0, const [0, 1]);
        expect(
          await play(fetcher.openTrack(0, 0)!, 0, 10),
          data.sublist(0, 10),
        );
        expect(
          await play(fetcher.openTrack(0, 1)!, 0, 10),
          data.sublist(0, 10),
        );
      }
      expect(a.requests, [(0, firstEnd), (0, firstEnd)]);
      expect(b.requests, hasLength(2));
    });

    test('没有打开就关闭时放弃；没有登记过的不理会', () async {
      a.rate = 20 * 1024;
      b.rate = 20 * 1024;
      openBoth([a.url], [b.url]);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((a.active, b.active), (1, 1));
      fetcher
        ..close(0)
        ..prepare(0, const [0, 1]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((a.active, b.active), (0, 0));
      expect(a.requests, hasLength(1));
      expect(b.requests, hasLength(1));
    });

    test('取开头时换网络，用新的地址接着取', () async {
      a.rate = 20 * 1024;
      openBoth([a.url], [b.url]);
      onRenew = () => [
        _track([c.url]),
        _track([b.url]),
      ];
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      fetcher.onNetworkChanged();
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(a.requests, hasLength(1));
      expect(c.requests.first.$1, greaterThan(0));
      expect(renewCount, 1);
    });
  });

  group('预加载', () {
    const wait = Duration(milliseconds: 200);

    /// 提前取 [host] 上的 v
    void preload(
      FakeCdn host, {
      int seconds = 0,
      bool whenIdle = false,
      int bitrate = lowBitrate,
    }) => fetcher.preload(
      9,
      [
        _track([host.url], file: 'v', bitrate: bitrate),
      ],
      length: Duration(seconds: seconds),
      whenIdle: whenIdle,
    );

    test('只取开头一段，播放器打开同一个文件时接着用', () async {
      preload(a);
      await Future<void>.delayed(wait);
      expect(a.requests, [(0, firstEnd)]);
      expect(a.headers, headers);

      final serve = open([b.url], file: 'v', bitrate: lowBitrate);
      expect(await play(serve), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.first.$1, firstEnd);
      // 只用一次，再从头读时正常取
      expect(await play(serve), data);
      expect(b.requests, contains((0, firstEnd)));
      expect(renewCount, 0);
    });

    test('指定长度时一段一段取，取够就停', () async {
      preload(a, seconds: 10);
      await Future<void>.delayed(wait);
      expect(a.requests, [
        (0, firstEnd),
        (firstEnd, secondEnd),
        (secondEnd, 2625000),
      ]);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(b.requests, [(2625000, data.length)]);
    });

    test('整个文件都取到了，播放时不再请求', () async {
      preload(a, seconds: 60);
      await Future<void>.delayed(wait);
      expect(a.requests.last.$2, data.length);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(b.requests, isEmpty);
    });

    test('还在取时打开，取完这一段接着播，不重复取', () async {
      a.rate = 50 * 1024;
      preload(a, seconds: 60);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      final reader = _Reader();
      final serving = open([b.url], file: 'v', bitrate: lowBitrate)(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 不等这一段取完，收到多少交多少
      expect(reader._builder.length, inExclusiveRange(100000, firstEnd));
      await serving;
      expect(reader.takeBytes(), data);
      expect(a.requests, [(0, firstEnd)]);
      expect(b.requests.first.$1, firstEnd);
    });

    test('取不到时放弃，播放器照常打开', () async {
      a.status = HttpStatus.forbidden;
      preload(a);
      await Future<void>.delayed(wait);
      expect(a.requests, hasLength(1));
      expect(renewCount, 0);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(b.requests.first, (0, firstEnd));
    });

    test('交给播放器后断开，从断点接着取', () async {
      a
        ..rate = 50 * 1024
        ..cutAfter = 600 * 1024;
      preload(a);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(a.requests, hasLength(1));
      expect(b.requests.first.$1, 600 * 1024);
      expect(renewCount, 0);
    });

    test('打开别的文件时放弃', () async {
      a.rate = 20 * 1024;
      preload(a);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      expect(await play(open([b.url], file: 'w')), data);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);
      expect(await play(open([b.url], id: 1, file: 'v')), data);
      expect(a.requests, hasLength(1));
      expect(b.requests, [(0, data.length), (0, data.length)]);
    });

    test('只留最近一次的', () async {
      a.rate = 20 * 1024;
      preload(a);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      preload(b);
      await Future<void>.delayed(wait);
      expect(a.active, 0);
      expect(b.requests, [(0, firstEnd)]);
    });

    test('关闭后放弃；已经交出去的不受影响', () async {
      a.rate = 20 * 1024;
      preload(a);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      fetcher.close(9);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);

      a.rate = 50 * 1024;
      preload(a);
      final playing = play(open([b.url], file: 'v', bitrate: lowBitrate));
      fetcher.close(9);
      expect(await playing, data);
      expect(b.requests.first.$1, firstEnd);
    });

    test('登记了却没有打开，关闭时放弃', () async {
      a.rate = 20 * 1024;
      preload(a);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      open([b.url], file: 'v');
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      fetcher.close(0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);
    });

    test('播放器 seek 走后不再取', () async {
      a.rate = 20 * 1024;
      preload(a);
      final reader = _Reader();
      final serving = open([b.url], file: 'v')(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      reader.close();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);
      expect(b.requests, isEmpty);
    });

    test('换网络后放弃', () async {
      preload(a);
      await Future<void>.delayed(wait);
      fetcher.onNetworkChanged();
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(b.requests.first, (0, firstEnd));
    });

    test('等播放器都取完才开始，它又要取时让它先取', () async {
      final serve = open([b.url], id: 1, bitrate: lowBitrate);
      final reader = _PausedReader();
      final serving = serve(reader, secondEnd);
      preload(a, seconds: 10, whenIdle: true);
      a.rate = 50 * 1024;
      await Future<void>.delayed(wait);
      expect(b.requests, hasLength(1));
      expect(a.requests, isEmpty);

      // 取到最后一段就算取完，不必等播放器读完
      reader.resume();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.requests, [(0, firstEnd)]);

      // 播放器 seek 回去
      final other = _PausedReader();
      final seeking = serve(other, 0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, hasLength(1));
      other.close();
      await seeking;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.requests, [(0, firstEnd), (firstEnd, secondEnd)]);
    });

    test('还在等时就打开，由播放器自己取', () async {
      final reader = _PausedReader();
      final serving = open([c.url], id: 1, bitrate: lowBitrate)(reader, 0);
      preload(a, seconds: 10, whenIdle: true);
      await Future<void>.delayed(wait);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(a.requests, isEmpty);
      reader.close();
      await serving;
      await Future<void>.delayed(wait);
      expect(a.requests, isEmpty);
    });

    test('大小与播放的文件不同时，不接受后面的', () async {
      final other = await FakeCdn.start(randomBytes(data.length - 1, 2));
      addTearDown(other.stop);
      preload(a);
      await Future<void>.delayed(wait);
      onRenew = () => [
        _track([b.url]),
      ];
      expect(
        await play(open([other.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(renewCount, 1);
    });

    test('视频和音频各取各的', () async {
      CdnTrack audio(FakeCdn host) =>
          _track([host.url], file: 'a', isAudio: true);
      fetcher.preload(9, [
        _track([a.url], file: 'v', bitrate: lowBitrate),
        audio(b),
      ]);
      await Future<void>.delayed(wait);
      expect(a.requests, [(0, firstEnd)]);
      expect(b.requests, [(0, 1024 * 1024)]);

      // 只播放音频
      fetcher.open(0, [audio(c)]);
      expect(await play(fetcher.openTrack(0, 0)!), data);
      expect(c.requests.first.$1, 1024 * 1024);
    });
  });

  group('播放中换画质', () {
    const videoSegment = 100000;
    const audioSegment = 60000;
    final video = dashFile(segments: 20, segmentSize: videoSegment, seed: 2);
    final audio = dashFile(
      segments: 20,
      segmentSize: audioSegment,
      seconds: 5.013,
      seed: 3,
    );
    const head = (0, 64 * 1024);

    /// 从第 [from] 段的开头到 [to] 秒
    (int, int) range(Uint8List data, int from, double to) {
      final index = SegmentIndex.parse(data)!;
      return (index.offsets[from], index.offsetAt(_seconds(to)));
    }

    (int, int) videoRange(int from, double to) => range(video.data, from, to);
    (int, int) audioRange(int from, double to) => range(audio.data, from, to);

    late FakeCdn v;
    late FakeCdn s;

    // 正在播 a 的画面和 s 的声音，要换成 v
    setUp(() async {
      v = await FakeCdn.start(video.data);
      s = await FakeCdn.start(audio.data);
      addTearDown(() {
        // 不再取，否则会一直重试
        fetcher
          ..close(0)
          ..close(1);
        return Future.wait([v.stop(), s.stop()]);
      });
      await warmUp(a);
      fetcher
        ..open(0, [
          _track([a.url]),
          _track([s.url], isAudio: true),
        ])
        ..add(0, _track([v.url]));
    });

    /// 返回毫秒
    Future<int?> prepareSwitch(
      double position, {
      int index = 2,
      double rate = 1,
      double taken = 0,
      bool atOnce = false,
    }) async => (await fetcher.prepareSwitch(
      0,
      index,
      audio: 1,
      position: _seconds(position),
      rate: rate,
      taken: _seconds(taken),
      atOnce: atOnce,
    ))?.inMilliseconds;

    Future<void> until(bool Function() isTrue) async {
      while (!isTrue()) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    /// 等要用的部分都取好：画面和声音各请求了两次，都发完、收完了
    Future<void> untilLoaded() async {
      await until(() => v.requests.length == 2 && s.requests.length == 2);
      await until(() => v.active == 0 && s.active == 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }

    /// 读 [from, to)
    Future<Uint8List> read(int index, int from, int to) async {
      final reader = _Reader(length: to - from);
      await fetcher.openTrack(0, index)!(reader, from);
      return Uint8List.sublistView(reader.takeBytes(), 0, to - from);
    }

    test('在一秒以后的下一段的开头换，先取那一段和那时的声音', () async {
      expect(await prepareSwitch(3), 5000);
      await untilLoaded();
      expect(v.requests, [head, videoRange(1, 10)]);
      expect(s.requests, [head, audioRange(0, 10)]);
      expect(a.requests, isEmpty);
    });

    test('不到一秒就是下一段时，在再下一段换', () async {
      expect(await prepareSwitch(4.5), 10000);
      await untilLoaded();
      expect(v.requests, [head, videoRange(2, 15)]);
      expect(s.requests, [head, audioRange(1, 15)]);
    });

    test('解码器、滤镜提前读得多时，多取一段', () async {
      expect(await prepareSwitch(3, taken: 2.5), 5000);
      await untilLoaded();
      expect(v.requests, [head, videoRange(1, 15)]);
      expect(s.requests, [head, audioRange(0, 15)]);
    });

    test('取索引的时间也算在内', () async {
      v.latency = const Duration(milliseconds: 200);
      expect(await prepareSwitch(3.85), 10000);
    });

    test('倍速越高，一秒里播过的越多，够播几秒的也越多', () async {
      expect(await prepareSwitch(8.5), 10000);
      v.requests.clear();
      s.requests.clear();
      expect(await prepareSwitch(8.5, rate: 2), 15000);
      await until(() => v.requests.isNotEmpty && s.requests.isNotEmpty);
      expect(v.requests, [videoRange(3, 25)]);
      expect(s.requests.last.$2, audioRange(0, 25).$2);
    });

    test('播到那里才换时，给播放器的文件从那一段开始', () async {
      final start = await prepareSwitch(3);
      fetcher.onSwitch(0, 2, start: Duration(milliseconds: start!));
      await untilLoaded();
      v.requests.clear();
      final (from, to) = videoRange(1, 10);
      final file = [
        ...SegmentIndex.parse(video.data)!.headFrom(1),
        ...video.data.sublist(from),
      ];
      final serve = fetcher.openTrack(0, 2)!;
      final reader = _Reader();
      await serve(reader, 0);
      expect(reader.takeBytes(), file);
      expect(reader.size, file.length);
      // 开头和取好的不用再请求
      expect(v.requests.first.$1, to);

      // 播放器在里面跳转
      for (final position in [10, 100, 1000, 500000, file.length - 10]) {
        final to = min(position + 1000, file.length);
        final reader = _Reader(length: to - position, size: file.length);
        await serve(reader, position);
        expect(
          reader.takeBytes().sublist(0, to - position),
          file.sublist(position, to),
        );
        expect(reader.size, file.length);
      }

      // 重新打开时是完整的
      expect(await read(2, 0, 1000), video.data.sublist(0, 1000));
    });

    test('还没播到那里就要马上换时，给播放器的文件是完整的', () async {
      expect(await prepareSwitch(3), 5000);
      final preparing = prepareSwitch(4.5, atOnce: true);
      fetcher.onSwitch(0, 2);
      expect(await read(2, 0, 1000), video.data.sublist(0, 1000));
      await preparing;
    });

    test('到了那里还没取完时，播放器边取边读，不重复取', () async {
      // 要取的约需 1 秒，声音更慢
      v
        ..rate = 1000
        ..rateFrom = video.start + videoSegment;
      s
        ..rate = 1000
        ..rateFrom = 64 * 1024;
      expect(await prepareSwitch(3), 5000);
      fetcher.onSwitch(0, 2, start: const Duration(seconds: 5));
      final (from, to) = videoRange(1, 10);
      final headLength = video.start - 12;
      final serve = fetcher.openTrack(0, 2)!;
      final reader = _Reader(length: headLength + to - from);
      final serving = serve(reader, 0);
      await until(() => reader.available > headLength + 10000);
      expect(v.active, 1);
      expect(reader.available, lessThan(headLength + to - from));
      final (audioFrom, audioTo) = audioRange(0, 10);
      expect(
        await read(1, audioFrom, audioTo),
        audio.data.sublist(audioFrom, audioTo),
      );
      await serving;
      expect(
        Uint8List.sublistView(reader.takeBytes(), headLength),
        video.data.sublist(from, to),
      );
      expect(v.requests, [head, (from, to)]);
      expect(s.requests, [head, (audioFrom, audioTo)]);
    });

    test('播完之前来不及换时不取', () async {
      expect(await prepareSwitch(97), 100000);
      expect(v.requests, [head]);
    });

    test('换过去时不用再请求，读完取好的才接着取', () async {
      await prepareSwitch(3);
      await untilLoaded();
      v.requests.clear();
      s.requests.clear();
      expect(await read(2, 0, 1000), video.data.sublist(0, 1000));
      final (from, to) = videoRange(1, 10);
      expect(await read(2, from, to), video.data.sublist(from, to));
      final (audioFrom, audioTo) = audioRange(0, 10);
      expect(
        await read(1, audioFrom + 100, audioTo),
        audio.data.sublist(audioFrom + 100, audioTo),
      );
      expect(v.requests, isEmpty);
      expect(s.requests, isEmpty);

      expect(
        await read(2, to - 10, to + 10),
        video.data.sublist(to - 10, to + 10),
      );
      expect(v.requests.single.$1, to);
    });

    test('一次读取里接连用上取好的几段', () async {
      await prepareSwitch(0.5, atOnce: true);
      v.requests.clear();
      expect(await read(2, 0, 200000), video.data.sublist(0, 200000));
      expect(v.requests.single.$1, videoRange(0, 5).$2);
    });

    test('没读完就跳转时，再读还用取好的', () async {
      await prepareSwitch(3);
      await untilLoaded();
      v.requests.clear();
      final (from, _) = videoRange(1, 10);
      final reader = _PausedReader();
      final serving = fetcher.openTrack(0, 2)!(reader, from);
      await Future<void>.delayed(const Duration(milliseconds: 20));
      reader.close();
      await serving;
      for (int i = 0; i < 2; i++) {
        expect(
          await read(2, from, from + 1000),
          video.data.sublist(from, from + 1000),
        );
      }
      expect(v.requests, isEmpty);
    });

    test('换之前正在读的声音不受影响', () async {
      final reader = _PausedReader();
      fetcher.openTrack(0, 1)!(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      s.requests.clear();
      await prepareSwitch(3);
      reader.resume();
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(reader.takeBytes(), audio.data);
      expect(
        s.requests,
        unorderedEquals([
          head,
          audioRange(0, 10),
          (1024 * 1024, audio.data.length),
        ]),
      );

      // 取好的留着给换的时候用
      s.requests.clear();
      final (from, to) = audioRange(0, 10);
      expect(await read(1, from, to), audio.data.sublist(from, to));
      expect(s.requests, isEmpty);
    });

    test('还在取时换了音轨，不影响画面', () async {
      fetcher.add(0, _track([s.url], isAudio: true));
      final start = prepareSwitch(3);
      expect(await read(3, 0, 1000), audio.data.sublist(0, 1000));
      fetcher.onSwitched(0, 3);
      expect(await start, 5000);
      await until(() => v.requests.length == 2);
      v.requests.clear();
      final (from, to) = videoRange(1, 10);
      expect(await read(2, from, to), video.data.sublist(from, to));
      expect(v.requests, isEmpty);
    });

    /// 正在播的画面也是分段的，每段 200 KB，取一段约 0.5 秒。从第 [from] 段开始读
    Future<(FakeCdn, Uint8List, _Reader, int)> playOld(int from) async {
      final file = dashFile(segments: 20, segmentSize: 200000, seed: 4);
      final old = await FakeCdn.start(file.data);
      addTearDown(old.stop);
      old.rate = 4 * 1024;
      fetcher.add(0, _track([old.url]));
      final reader = _Reader();
      final position = file.start + from * 200000;
      unawaited(fetcher.openTrack(0, 3)!(reader, position));
      addTearDown(reader.close);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      return (old, file.data, reader, position);
    }

    test('正在播的画面已经取过了换的位置时，不再往后取，不换了才从断点接着取', () async {
      final (old, data, reader, position) = await playOld(4);
      expect(await prepareSwitch(3), 5000);
      await until(() => old.active == 0);
      final read = reader.takeBytes();
      expect(read, data.sublist(position, position + read.length));
      expect(old.requests, [(position, position + 1024 * 1024), head]);
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect(old.active, 0);
      expect(reader.takeBytes(), isEmpty);

      final cancelled = prepareSwitch(3, index: 0, atOnce: true);
      final next = position + read.length;
      await until(() => reader.available > 0);
      expect(old.requests.last.$1, next);
      final more = reader.takeBytes();
      expect(more, data.sublist(next, next + more.length));
      await cancelled;
    });

    test('正在播的画面还没取到换的位置时，取完那时读到的一段才停', () async {
      final (old, data, reader, position) = await playOld(0);
      expect(await prepareSwitch(3), 5000);
      expect(old.active, greaterThan(0));
      await until(() => old.active == 0);
      final read = reader.takeBytes();
      // 到 10 秒是 400 KB。每 100 毫秒看一次取到了哪里
      expect(read.length, inInclusiveRange(400000, 520000));
      expect(read, data.sublist(position, position + read.length));
    });

    for (final fails in [false, true]) {
      test('正在播的画面由两台主机分着取时，换的位置以后的那一片不再取'
          '${fails ? '，空出来的主机接着取前面失败的' : ''}', () async {
        // 每段 1 MB
        const size = 1000000;
        final file = dashFile(segments: 20, segmentSize: size, seed: 4);
        final hosts = [
          for (int i = 0; i < 2; i++) await FakeCdn.start(file.data),
        ];
        addTearDown(() => Future.wait(hosts.map((e) => e.stop())));
        int active() => hosts[0].active + hosts[1].active;
        void limit(int rate) {
          for (final host in hosts) {
            host.rate = rate;
          }
        }

        // 从 3.25 秒开始读，开头的 4.5 秒由一台取，速度约为码率的 6 倍
        limit(14 * 1024);
        fetcher.add(
          0,
          _track(
            [for (final host in hosts) host.url],
            bitrate: size * 8 ~/ 5,
            race: true,
            indexEnd: file.start,
          ),
        );
        final reader = _Reader();
        final position = file.start + size * 13 ~/ 20;
        unawaited(fetcher.openTrack(0, 3)!(reader, position));
        addTearDown(reader.close);
        await until(() => reader.available >= size * 9 ~/ 10);
        // 慢于码率后分成两片，后一片从 10 秒开始
        limit(1024);
        final end = file.start + size * 2;
        bool isLater(FakeCdn host) => host.requests.last.$1 >= end;
        await until(() => active() == 2 && hosts.any(isLater));
        if (fails) {
          hosts.firstWhere((e) => !isLater(e))
            ..status = HttpStatus.internalServerError
            ..disconnect();
          await until(() => active() == 1);
          await Future<void>.delayed(const Duration(milliseconds: 50));
        }

        expect(await prepareSwitch(3), 5000);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(active(), 1);
        limit(12 * 1024);
        await until(() => active() == 0);
        final read = reader.takeBytes();
        expect(position + read.length, inInclusiveRange(end, end + 200000));
        expect(read, file.data.sublist(position, position + read.length));
        List<(int, int)> requests() => [
          for (final host in hosts) ...host.requests,
        ];
        final sent = requests();
        await Future<void>.delayed(const Duration(milliseconds: 200));
        expect(requests(), sent);

        final cancelled = prepareSwitch(3, index: 0, atOnce: true);
        final next = position + read.length;
        await until(() => reader.available > 0);
        expect(requests().map((e) => e.$1), contains(next));
        final more = reader.takeBytes();
        expect(more, file.data.sublist(next, next + more.length));
        await cancelled;
      });
    }

    test('正在换时，之前的画面不再取，等着；换好后才结束。声音照常', () async {
      a.rate = 10 * 1024;
      final reader = _Reader();
      final serving = fetcher.openTrack(0, 0)!(reader, 0);
      await prepareSwitch(3);
      expect(a.active, greaterThan(0));
      expect(reader.isEnded, isFalse);
      fetcher.onSwitch(0, 2);
      await until(() => a.active == 0);
      reader.takeBytes();
      // 播放器为了清理，可能还会选回之前的
      final other = _Reader();
      final servingOther = fetcher.openTrack(0, 0)!(other, 100);
      expect(await read(1, 0, 10), audio.data.sublist(0, 10));
      expect(await read(2, 0, 10), video.data.sublist(0, 10));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(reader.available + other.available, 0);
      expect(reader.isEnded || other.isEnded, isFalse);
      reader.close();
      await serving;

      fetcher.onSwitched(0, 2);
      await servingOther;
      expect(other.isEnded, isTrue);
      final last = _Reader();
      await fetcher.openTrack(0, 0)!(last, 0);
      expect(last.isEnded, isTrue);
      expect(a.requests, [(0, 1024 * 1024), head]);
      expect(await read(1, 0, 10), audio.data.sublist(0, 10));
      expect(await read(2, 0, 10), video.data.sublist(0, 10));
    });

    test('还没换好就又要换成别的时，后来的不受影响', () async {
      final reader = _Reader();
      final serving = fetcher.openTrack(0, 0)!(reader, 0);
      await prepareSwitch(3);
      fetcher
        ..onSwitch(0, 2)
        ..add(0, _track([v.url]));
      expect(await prepareSwitch(3, index: 3), 5000);
      fetcher.onSwitched(0, 2);
      await serving;
      expect(reader.isEnded, isTrue);
      expect(await read(3, 0, 10), video.data.sublist(0, 10));

      fetcher
        ..onSwitch(0, 3)
        ..onSwitched(0, 3);
      final other = _Reader();
      await fetcher.openTrack(0, 2)!(other, 0);
      expect(other.isEnded, isTrue);
      expect(other.available, 0);
      expect(await read(3, 0, 10), video.data.sublist(0, 10));
    });

    test('又换成别的、关闭时放弃', () async {
      final cancels = <String, void Function()>{
        '又换成别的': () => fetcher
          ..add(0, _track([a.url]))
          ..prepareSwitch(0, 3, position: Duration.zero, rate: 1),
        '关闭': () => fetcher.close(0),
      };
      for (final MapEntry(key: name, value: cancel) in cancels.entries) {
        // 开头还没取到
        v
          ..latency = const Duration(milliseconds: 200)
          ..requests.clear();
        final preparing = prepareSwitch(3);
        await until(() => v.requests.isNotEmpty);
        cancel();
        expect(await preparing, isNull, reason: name);
        await Future<void>.delayed(const Duration(milliseconds: 250));
        expect(v.active, 0, reason: name);
        expect(v.requests, [head], reason: name);
      }
    });

    test('知道在哪里换以后也能放弃', () async {
      v
        ..rate = 1024
        ..rateFrom = 64 * 1024;
      expect(await prepareSwitch(3), 5000);
      await until(() => v.requests.length == 2 && v.active == 1);
      fetcher.close(0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(v.active, 0);
      expect(v.requests, hasLength(2));
    });

    test('马上就换时只取画面，播放器边取边读，不重复取', () async {
      v
        ..latency = const Duration(milliseconds: 100)
        // 取一段约 100 毫秒
        ..rate = 10 * 1024;
      final clock = Stopwatch()..start();
      unawaited(prepareSwitch(8, atOnce: true));
      fetcher.onSwitch(0, 2);
      expect(await read(2, 0, 1000), video.data.sublist(0, 1000));
      final (from, to) = videoRange(1, 15);
      expect(
        await read(2, from, from + 1000),
        video.data.sublist(from, from + 1000),
      );
      expect(clock.elapsedMilliseconds, lessThan(350));
      expect(v.requests, [head, (from, to)]);
      expect(s.requests, isEmpty);
      expect(await read(2, from, to), video.data.sublist(from, to));
    });

    test('还在取时跳走，剩下的不再取', () async {
      v.rate = 1024;
      unawaited(prepareSwitch(8, atOnce: true));
      final reader = _Reader();
      final serving = fetcher.openTrack(0, 2)!(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(v.active, 1);
      expect(reader.takeBytes(), isNotEmpty);
      reader.close();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 接着取那一段画面
      final (from, to) = videoRange(1, 15);
      expect(v.requests, [head, (from, to)]);
      expect(
        await read(2, from, from + 1000),
        video.data.sublist(from, from + 1000),
      );
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(v.active, 0);
    });

    test('还没取好就要马上换时，取过的接着用', () async {
      // 要取的约需 500 毫秒
      v
        ..rate = 2 * 1024
        ..rateFrom = 64 * 1024;
      expect(await prepareSwitch(3), 5000);
      await until(() => v.requests.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      unawaited(prepareSwitch(7.5, atOnce: true));
      expect(await read(2, 0, 1000), video.data.sublist(0, 1000));
      final (from, to) = videoRange(1, 15);
      expect(await read(2, from, to), video.data.sublist(from, to));
      expect(v.requests, hasLength(3));
      expect(v.requests.take(2), [head, videoRange(1, 10)]);
      final (next, end) = v.requests.last;
      expect(next, inExclusiveRange(from + 5000, videoRange(1, 10).$2));
      expect(end, to);
      expect(s.requests.where((e) => e == head), hasLength(1));
    });

    test('知道索引多长时，文件开头只取那么多，之后不用再取', () async {
      fetcher
        ..add(0, _track([v.url], indexEnd: video.start))
        ..add(0, _track([v.url], indexEnd: video.start));
      expect(await prepareSwitch(3, index: 3), 5000);
      await untilLoaded();
      expect(v.requests, [(0, video.start + 8 * 1024), videoRange(1, 10)]);
      expect(s.requests, [head, audioRange(0, 10)]);
      s.requests.clear();
      expect(await prepareSwitch(8, index: 4), 10000);
      // 上一次取好的接着用
      await until(() => s.requests.isNotEmpty);
      expect(s.requests, [(audioRange(0, 10).$2, audioRange(0, 15).$2)]);
    });

    test('没有索引时马上换，取到的开头也用上', () async {
      fetcher.add(0, _track([b.url]));
      expect(await prepareSwitch(3, index: 3), 0);
      expect(b.requests, [head]);
      expect(await read(3, 0, 1000), data.sublist(0, 1000));
      expect(b.requests, [head]);
    });

    test('声音没有索引时只提前取画面，声音的开头也只取一次', () async {
      fetcher
        ..open(1, [
          _track([a.url]),
          _track([b.url], isAudio: true),
        ])
        ..add(1, _track([v.url]));
      final start = await fetcher.prepareSwitch(
        1,
        2,
        audio: 1,
        position: _seconds(3),
        rate: 1,
      );
      expect(start, _seconds(5));
      await until(() => v.requests.length == 2);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(v.requests, [head, videoRange(1, 10)]);
      expect(b.requests, [head]);
    });

    test('地址过期时重新请求 playurl，没有给出的几路不变', () async {
      v.status = HttpStatus.forbidden;
      final other = await FakeCdn.start(video.data);
      addTearDown(other.stop);
      onRenew = () => [
        null,
        null,
        _track([other.url]),
      ];
      expect(await prepareSwitch(3), 5000);
      expect(renewCount, 1);
      await until(
        () => other.requests.length == 2 && s.requests.length == 2,
      );
      expect(other.requests, [head, videoRange(1, 10)]);
      expect(s.requests, [head, audioRange(0, 10)]);
    });
  });

  group('主机调度', () {
    test('够快时只有一台在取；没测过的先试一段，之后用更快的', () async {
      // 约为码率的 5 倍；b 不限速
      a.rate = 13 * 1024;
      b.latency = const Duration(milliseconds: 60);
      final serve = open([a.url, b.url], bitrate: lowBitrate);
      expect(await maxActive(() async => expect(await play(serve), data)), 1);
      expect(a.requests, [(0, firstEnd)]);
      expect(b.requests, hasLength(greaterThan(2)));
      expect(b.requests[1].$1, firstEnd);
      expect(renewCount, 0);
    });

    test('慢于码率时，由没测过的主机接着取剩下的', () async {
      await warmUp(c);
      // 约 4 Mbps
      a.rate = 5 * 1024;
      b.latency = const Duration(milliseconds: 60);
      final clock = Stopwatch()..start();
      expect(await play(open([a.url, b.url])), data);
      expect(clock.elapsed, lessThan(const Duration(seconds: 1)));
      expect(a.requests, hasLength(1));
      final (from, to) = b.requests.last;
      // 300 毫秒后才算慢
      expect(from, inExclusiveRange(100 * 1024, 256 * 1024));
      expect(to, data.length);
      expect(renewCount, 0);
    });

    test('竞速时比过谁先响应，等响应的时间不算慢', () async {
      await warmUp(c);
      // 响应后约为码率的 2 倍
      a
        ..rate = 20 * 1024
        ..latency = const Duration(milliseconds: 240);
      b.latency = const Duration(milliseconds: 280);
      expect(await play(open([a.url, b.url])), data);
      expect(a.requests, [(0, data.length)]);
      expect(b.requests, [(0, data.length)]);
      expect(renewCount, 0);
    });

    test('还不知道带宽时等 1 秒才算慢', () async {
      // 用户的网络不正常：不会因为低速放弃
      await breakNetwork();
      fetcher.onNetworkChanged();
      a.rate = 5 * 1024;
      b.latency = const Duration(milliseconds: 60);
      expect(await play(open([a.url, b.url])), data);
      expect(b.requests.last.$1, inExclusiveRange(350 * 1024, 600 * 1024));
    });

    test('被接手的主机同时去取下一片', () async {
      // a 约为码率的 6 倍，b 不到码率
      a.rate = 16 * 1024;
      b
        ..rate = slowRate
        ..latency = const Duration(milliseconds: 60);
      final serve = open([a.url, b.url], bitrate: lowBitrate);
      const end = 2250000;
      expect(
        await maxActive(() async {
          expect(await play(serve, 0, end), data.sublist(0, end));
        }),
        2,
      );
      // 第二段分成两片：b 先试第一片，慢了由 a 接手，b 去取第二片；a 取完又来接手第二片
      const middle = (firstEnd + end) ~/ 2;
      expect(b.requests, [
        (0, firstEnd),
        (firstEnd, middle),
        (middle, end),
      ]);
      expect(a.requests.map((e) => e.$2), [firstEnd, middle, end]);
      expect(a.requests[1].$1, greaterThan(firstEnd));
      expect(a.requests[2].$1, greaterThan(middle));
      expect(renewCount, 0);
    });
  });

  group('两台主机同时取', () {
    // 网速低时开头一段 7 秒。后面一段 3 秒，分成两片
    const start = 1750000;
    const middle = 2125000;
    const end = 2500000;

    /// 从 [start] 开始，两台都只有码率的八成，差不多快
    Future<CdnServe> prepare() async {
      await breakNetwork();
      final serve = open([a.url, b.url], bitrate: lowBitrate);
      a.rate = slowRate;
      // 约为码率的 4 倍
      b
        ..rate = 10 * 1024
        ..latency = const Duration(milliseconds: 60);
      // a 慢于码率，由 b 接手，两台就都测过了
      await serve(_Reader(once: true), 0);
      b
        ..rate = slowRate
        ..latency = Duration.zero;
      a.rateFrom = b.rateFrom = start;
      a.requests.clear();
      b.requests.clear();
      return serve;
    }

    test('差不多快时各取一片，没有重复取的', () async {
      final serve = await prepare();
      expect(
        await maxActive(() async {
          expect(await play(serve, 0, end), data.sublist(0, end));
        }),
        2,
      );
      expect(
        [...a.requests, ...b.requests],
        unorderedEquals([(0, start), (start, middle), (middle, end)]),
      );
      expect(a.requests, isNotEmpty);
      expect(b.requests, isNotEmpty);
    });

    test('一台断开时，另一台取完自己的再从断点补上', () async {
      final serve = await prepare();
      Timer(const Duration(milliseconds: 700), () {
        expect((a.active, b.active), (1, 1));
        b
          ..disconnect()
          ..status = HttpStatus.forbidden;
        a.rate = null;
      });
      expect(await play(serve, 0, end), data.sublist(0, end));
      expect(a.requests.length + b.requests.length, 4);
      expect(a.requests.last.$1, greaterThan(start));
      expect(renewCount, 0);
    });

    test('播放器关闭后两台都停', () async {
      final serve = await prepare();
      final reader = _Reader();
      final serving = serve(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect((a.active, b.active), (1, 1));
      reader.close();
      await serving;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((a.active, b.active), (0, 0));
      expect(a.requests.length + b.requests.length, 3);
      expect(renewCount, 0);
    });

    test('播放中换网络，从断点接着取', () async {
      onRenew = () => [
        _track([c.url]),
      ];
      final serve = await prepare();
      Timer(const Duration(milliseconds: 700), () {
        expect((a.active, b.active), (1, 1));
        fetcher.onNetworkChanged();
      });
      expect(await play(serve), data);
      expect(c.requests.first.$1, greaterThan(start));
      expect(renewCount, 1);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect((a.active, b.active), (0, 0));
    });
  });

  group('低速当作失败', () {
    test('一秒内没跑到码率，用户的网络正常时放弃；10 秒内不再放弃', () async {
      await warmUp(c);
      a.rate = 5 * 1024;
      b.rate = 5 * 1024;
      onRenew = () => [
        _track([b.url]),
      ];
      expect(
        await play(open([a.url]), 0, 1300000),
        data.sublist(0, 1300000),
      );
      expect(a.requests, [(0, data.length)]);
      final (from, _) = b.requests.single;
      expect(from, inExclusiveRange(300 * 1024, 600 * 1024));
      expect(renewCount, 1);
    });

    test('用户的网络不正常时不放弃', () async {
      await breakNetwork();
      a.rate = 5 * 1024;
      expect(
        await play(open([a.url]), 0, 800000),
        data.sublist(0, 800000),
      );
      expect(a.requests, [(0, data.length)]);
      expect(renewCount, 0);
    });
  });

  group('FLV/MP4', () {
    test('只用 base，再慢也不换', () async {
      await warmUp(c);
      // 约 4 Mbps，低于码率
      a.rate = 5 * 1024;
      final serve = open([a.url, b.url], race: false);
      expect(await play(serve, 0, 800000), data.sublist(0, 800000));
      expect(a.requests, [(0, data.length)]);
      expect(b.requests, isEmpty);
    });

    test('失败时按顺序从断点换下一个，用尽后重新请求', () async {
      a.cutAfter = 200000;
      b.cutAfter = 300000;
      onRenew = () => [
        _track([c.url]),
      ];
      expect(await play(open([a.url, b.url], race: false)), data);
      expect(a.requests, [(0, data.length)]);
      expect(b.requests, [(200000, data.length)]);
      expect(c.requests, [(500000, data.length)]);
      expect(renewCount, 1);
    });
  });
}
