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
  _Reader({this.length});

  /// 读够这么多字节就关闭
  final int? length;

  final _builder = BytesBuilder(copy: false);
  bool isEnded = false;

  /// 还没取走的字节数
  int get available => _builder.length;

  Uint8List takeBytes() => _builder.takeBytes();

  @override
  void add(Uint8List data) {
    expect(data, isNotEmpty);
    expect(size, greaterThan(0));
    _builder.add(data);
    if (length case final length? when _builder.length >= length) close();
  }

  @override
  Future<void> flush() => Future.value();

  @override
  void end() => isEnded = true;
}

/// 读到一点就停着，等 [resume]
class _PausedReader extends _Reader {
  int _limit = 0;
  Completer<void> _resumed = Completer();

  /// 接着读，一共读够 [limit] 字节再停
  void resume([int limit = 1 << 30]) {
    _limit = limit;
    _resumed.complete();
    _resumed = Completer();
  }

  @override
  Future<void> flush() async {
    while (available >= _limit) {
      await _resumed.future;
    }
  }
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

  /// 通知过的取到了第几秒
  late List<int> buffered;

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
    buffered = [];
    fetcher = CdnFetcher(
      createClient: createClient,
      onRenew: (_) async {
        renewCount++;
        return onRenew();
      },
      onSource: (id, index, url) => sources.add((id, index, url)),
      onBuffered: (_, seconds) => buffered.add(seconds),
      timeout: timeout,
      renewDelays: const [
        Duration.zero,
        Duration(milliseconds: 10),
        Duration(milliseconds: 20),
      ],
    );
  });

  tearDown(() {
    // 不再取，否则会一直重试
    const [-1, 0, 1, 2, 9].forEach(fetcher.close);
    return Future.wait([a.stop(), b.stop(), c.stop()]);
  });

  /// 播放器打开的文件，测试结束时关闭，不然会一直重试
  CdnFile openTrack(int id, int index) {
    final file = fetcher.openTrack(id, index)!;
    addTearDown(file.close);
    return file;
  }

  CdnFile open(
    List<String> urls, {
    int id = 0,
    String? file,
    int bitrate = bitrate,
    bool isAudio = false,
    bool race = true,
    CdnAhead? ahead,
  }) {
    fetcher.open(id, [
      _track(
        urls,
        file: file,
        bitrate: bitrate,
        isAudio: isAudio,
        race: race,
      ),
    ], ahead: ahead);
    return openTrack(id, 0);
  }

  /// 读 [from, to)，没有指定 [to] 时读到文件末尾
  Future<Uint8List> play(CdnFile file, [int from = 0, int? to]) async {
    final length = to == null ? null : to - from;
    final reader = _Reader(length: length);
    await file.read(reader, from);
    expect(reader.isEnded, to == null);
    expect(reader.size, data.length);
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
      final file = open([a.url]);
      expect(await play(file, 1000, 2000), data.sublist(1000, 2000));
      expect(await play(file, 3000000), data.sublist(3000000));
    });

    test('知道文件大小后，从末尾开始读时不请求', () async {
      final file = open([a.url]);
      await play(file, 0, 10);
      a.requests.clear();
      for (final position in [data.length, data.length + 1]) {
        final reader = _Reader();
        await file.read(reader, position);
        expect(reader.isEnded, isTrue);
        expect(reader.takeBytes(), isEmpty);
      }
      expect(a.requests, isEmpty);
      expect(renewCount, 0);
    });

    test('不知道文件大小时，从末尾开始读也能结束', () async {
      final reader = _Reader();
      await open([a.url]).read(reader, data.length);
      expect(reader.isEnded, isTrue);
      expect(reader.available, 0);
    });

    test('播放器还没读完时，不取下一段', () async {
      final reader = _PausedReader();
      final reading = open([a.url], bitrate: lowBitrate).read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, [(0, firstEnd)]);
      reader.resume(firstEnd + 1);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, [(0, firstEnd), (firstEnd, secondEnd)]);
      reader.close();
      await reading;
      expect(a.requests, hasLength(2));
    });

    test('播放器关闭后不再向上游取数据', () async {
      a.rate = 20 * 1024;
      final reader = _Reader();
      final file = open([a.url]);
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      reader.close();
      file.close();
      await reading;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 0);
      expect(a.requests, hasLength(1));
      expect(renewCount, 0);
    });

    test('关闭会话后，已经打开的仍能读完和 seek', () async {
      a.rate = 100 * 1024;
      final file = open([a.url]);
      final playing = play(file);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      fetcher.close(0);
      expect(fetcher.openTrack(0, 0), isNull);
      expect(await playing, data);
      expect(await play(file, 3000000), data.sublist(3000000));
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
      final file = open([a.url, b.url]);
      await a.stop();
      expect(await play(file), data);
    });

    test('复用的空闲连接失效时换新连接，不算主机失败', () async {
      a.dropReused = true;
      final files = [
        for (int id = 0; id < 3; id++)
          open([a.url, b.url], id: id, race: false),
      ];
      // 同时请求，留下三条空闲连接
      await Future.wait(files.map(play));
      expect(await play(files[0]), data);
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
      expect(await play(openTrack(0, 0)), data);
      expect(a.requests, hasLength(2));
      expect(b.requests, hasLength(1));
      expect(renewCount, 0);
    });

    test('播放器重新打开后，之前的请求超时也不换地址', () async {
      a.latency = const Duration(seconds: 5);
      final file = open(
        [a.url, b.url],
        bitrate: lowBitrate,
        race: false,
      );
      final reader = _Reader();
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      reader.close();
      file.close();

      a.latency = Duration.zero;
      final reopened = _PausedReader();
      final playing = openTrack(0, 0).read(reopened, 0);
      await reading;
      await Future<void>.delayed(timeout);
      reopened.resume(firstEnd + 1);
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
        play(openTrack(0, 0)),
        play(openTrack(0, 1)),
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
        play(openTrack(0, 0), 0, 300000),
        play(openTrack(0, 1), 0, 10),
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
      final file = open([a.url]);
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      reader.close();
      file.close();
      await reading;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      final count = renewCount;
      expect(count, greaterThan(0));
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(renewCount, count);
    });

    test('换网络后先重新请求', () async {
      final file = open([a.url]);
      await play(file, 0, 10);
      fetcher.onNetworkChanged();
      onRenew = () => [
        _track([b.url]),
      ];
      expect(await play(file), data);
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
          onBuffered: (_, _) {},
          renewDelays: const [Duration(minutes: 1)],
        )..open(0, [
          _track([a.url], bitrate: bitrate),
        ]);

    test('播放器重新打开时，不等重试的延时', () async {
      fetcher = openPatient();
      a.status = HttpStatus.serviceUnavailable;
      final reader = _Reader();
      final file = openTrack(0, 0);
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(renewCount, 0);
      reader.close();
      file.close();
      await reading;

      a.status = HttpStatus.partialContent;
      expect(await play(openTrack(0, 0)), data);
      expect(renewCount, 1);
    });

    test('断网后恢复时，不等重试的延时', () async {
      fetcher = openPatient();
      a.status = HttpStatus.serviceUnavailable;
      final playing = play(openTrack(0, 0));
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
    expect(await play(openTrack(0, 0)), data);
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

      final video = openTrack(0, 0);
      expect(await play(video), data);
      expect(await play(openTrack(0, 1)), data);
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
      final reading = openTrack(0, 0).read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(reader.size, data.length);
      expect(reader._builder.length, inExclusiveRange(100000, firstEnd));
      await reading;
      expect(reader.takeBytes(), data);
      expect(a.requests.first, (0, firstEnd));
      expect(a.requests[1].$1, firstEnd);
    });

    test('接着用选好的主机，失败的不再试', () async {
      a.status = HttpStatus.forbidden;
      openBoth([a.url, b.url], [c.url], race: false);
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(await play(openTrack(0, 0)), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.map((e) => e.$1), [0, firstEnd, secondEnd, 2625000]);
      expect(renewCount, 0);
    });

    test('都取不到时，不等打开就重新请求 playurl', () async {
      a.status = HttpStatus.forbidden;
      openBoth([a.url], [c.url]);
      onRenew = () => [
        _track([b.url]),
        _track([c.url]),
      ];
      fetcher.prepare(0, const [0, 1]);
      await Future<void>.delayed(wait);
      expect(renewCount, 1);
      expect(await play(openTrack(0, 0)), data);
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
      expect(await play(openTrack(0, 0)), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.first.$1, firstEnd);
    });

    test('重新打开时，再一起取', () async {
      openBoth([a.url], [b.url]);
      for (int i = 0; i < 2; i++) {
        fetcher.prepare(0, const [0, 1]);
        expect(
          await play(openTrack(0, 0), 0, 10),
          data.sublist(0, 10),
        );
        expect(
          await play(openTrack(0, 1), 0, 10),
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
      expect(await play(openTrack(0, 0)), data);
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
      ahead: seconds == 0
          ? null
          : (time: Duration(seconds: seconds), bytes: data.length),
      whenIdle: whenIdle,
    );

    test('只取开头一段，播放器打开同一个文件时接着用', () async {
      preload(a);
      await Future<void>.delayed(wait);
      expect(a.requests, [(0, firstEnd)]);
      expect(a.headers, headers);

      final file = open([b.url], file: 'v', bitrate: lowBitrate);
      expect(await play(file), data);
      expect(a.requests, hasLength(1));
      expect(b.requests.first.$1, firstEnd);
      // 只用一次，再从头读时正常取
      expect(await play(file), data);
      expect(b.requests.map((e) => e.$1), contains(0));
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
      final reading = open(
        [b.url],
        file: 'v',
        bitrate: lowBitrate,
      ).read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 50));
      // 不等这一段取完，收到多少交多少
      expect(reader._builder.length, inExclusiveRange(100000, firstEnd));
      await reading;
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
      expect(b.requests.where((e) => e.$1 == 0), hasLength(2));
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

    test('播放器跳走后不再取', () async {
      a.rate = 20 * 1024;
      preload(a);
      final reader = _Reader();
      final file = open([b.url], file: 'v');
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.active, 1);
      reader.close();
      await reading;
      expect(b.requests, isEmpty);
      expect(await play(file, 2000000), data.sublist(2000000));
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.active, 0);
      expect(b.requests.single.$1, 2000000);
    });

    test('换网络后放弃', () async {
      preload(a);
      await Future<void>.delayed(wait);
      fetcher.onNetworkChanged();
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(b.requests.first.$1, 0);
    });

    test('等播放器都取完才开始，它又要取时让它先取', () async {
      final file = open([b.url], id: 1, bitrate: lowBitrate);
      final reader = _PausedReader();
      final reading = file.read(reader, secondEnd);
      await null;
      preload(a, seconds: 10, whenIdle: true);
      a.rate = 50 * 1024;
      await Future<void>.delayed(wait);
      expect(b.requests, hasLength(1));
      expect(a.requests, isEmpty);

      // 取到最后一段就算取完，不必等播放器读完
      reader.resume();
      await reading;
      await Future<void>.delayed(const Duration(milliseconds: 100));
      expect(a.requests, [(0, firstEnd)]);

      // 播放器 seek 回去
      final other = _PausedReader();
      final seeking = file.read(other, 0);
      await Future<void>.delayed(const Duration(milliseconds: 300));
      expect(a.requests, hasLength(1));
      other.close();
      file.close();
      await seeking;
      await Future<void>.delayed(const Duration(milliseconds: 50));
      expect(a.requests, [(0, firstEnd), (firstEnd, secondEnd)]);
    });

    test('还在等时就打开，由播放器自己取', () async {
      final reader = _PausedReader();
      final reading = open([c.url], id: 1, bitrate: lowBitrate).read(reader, 0);
      await null;
      preload(a, seconds: 10, whenIdle: true);
      await Future<void>.delayed(wait);
      expect(
        await play(open([b.url], file: 'v', bitrate: lowBitrate)),
        data,
      );
      expect(a.requests, isEmpty);
      reader.close();
      await reading;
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
      expect(await play(openTrack(0, 0)), data);
      expect(c.requests.first.$1, 1024 * 1024);
    });
  });

  group('播放中换画质', () {
    const size = 100000;
    const piece = 1024 * 1024;

    /// 20 段，每段 5 秒
    ({Uint8List data, int start}) build(
      int seed, {
      String codec = 'hev1',
      (int, int) picture = (1920, 1080),
      int depth = 8,
      double seconds = 5,
    }) => dashFile(
      segments: 20,
      segmentSize: size,
      seconds: seconds,
      seed: seed,
      codec: codec,
      size: picture,
      depth: depth,
    );

    final old = build(1, picture: (640, 360));
    final next = build(2);
    final avc = build(3, codec: 'avc1');
    final audio = build(4, codec: 'mp4a', seconds: 5.013);
    const head = (0, 64 * 1024);

    /// 文件里第 [segment] 段的开头
    int offsetOf(({Uint8List data, int start}) file, int segment) =>
        file.start + segment * size;

    late FakeCdn v1;
    late FakeCdn v2;
    late FakeCdn s;

    Future<FakeCdn> start(({Uint8List data, int start}) file) async {
      final host = await FakeCdn.start(file.data);
      addTearDown(host.stop);
      return host;
    }

    // 正在播 v1 的画面和 s 的声音，要换成第 2 路 v2
    setUp(() async {
      v1 = await start(old);
      v2 = await start(next);
      s = await start(audio);
      fetcher
        ..open(
          0,
          [
            _track([v1.url], file: 'v1'),
            _track([s.url], file: 's', isAudio: true),
          ],
          ahead: (time: const Duration(seconds: 30), bytes: data.length),
          size: (1920, 1080),
        )
        ..add(0, _track([v2.url], file: 'v2'));
    });

    /// 返回毫秒，和是不是接在同一个文件里
    Future<(int, bool)?> prepareSwitch(
      double position, {
      int index = 2,
      double rate = 1,
      bool atOnce = false,
    }) async {
      final result = await fetcher.prepareSwitch(
        0,
        index,
        position: _seconds(position),
        rate: rate,
        atOnce: atOnce,
      );
      return result == null
          ? null
          : (result.start.inMilliseconds, result.isMixed);
    }

    Future<void> until(bool Function() isTrue) async {
      while (!isTrue()) {
        await Future<void>.delayed(const Duration(milliseconds: 5));
      }
    }

    Future<void> wait([int milliseconds = 100]) =>
        Future<void>.delayed(Duration(milliseconds: milliseconds));

    /// 像播放器那样读第 [segment] 段。[layout] 是打开的那一路，给它的从第 [first] 段开始
    Future<Uint8List> readSegment(
      CdnFile file,
      int segment, {
      ({Uint8List data, int start})? layout,
      int first = 0,
    }) async {
      final reader = _Reader();
      final length = (layout ?? old).start - first * 12;
      await file.read(reader, length + (segment - first) * SegmentIndex.slot);
      expect(reader.isEnded, isTrue);
      expect(reader.size, length + (20 - first) * SegmentIndex.slot);
      return reader.takeBytes();
    }

    /// [bytes] 是 [source] 的第 [segment] 段，除了各帧的说明都一样
    void expectSegment(
      Uint8List bytes,
      ({Uint8List data, int start}) source,
      int segment,
    ) {
      final from = offsetOf(source, segment);
      final original = source.data.sublist(from, from + size);
      expect(
        bytes.sublist(SegmentIndex.dataOf(bytes)!),
        original.sublist(SegmentIndex.dataOf(original)!),
        reason: '第 $segment 段',
      );
    }

    /// 第 [from] 到 [to] 段都是 [source] 的
    Future<void> expectSegments(
      CdnFile file,
      ({Uint8List data, int start}) source,
      int from,
      int to,
    ) async {
      for (int i = from; i <= to; i++) {
        expectSegment(await readSegment(file, i), source, i);
      }
    }

    /// 读声音的 [from, to)
    Future<void> expectAudio(CdnFile file, int from, int to) async {
      final reader = _Reader(length: to - from);
      await file.read(reader, from);
      expect(reader.size, audio.data.length);
      expect(
        Uint8List.sublistView(reader.takeBytes(), 0, to - from),
        audio.data.sublist(from, to),
      );
    }

    group('文件按段重排：', () {
      test('一次读一段，内容不变；声音是原来的文件', () async {
        final file = openTrack(0, 0);
        final reader = _Reader();
        await file.read(reader, 0);
        // 开头后面接着第一段
        final bytes = reader.takeBytes();
        expect(
          bytes.sublist(0, old.start),
          SegmentIndex.parse(old.data)!.headFrom(0, size: (1920, 1080)),
        );
        expectSegment(bytes.sublist(old.start), old, 0);
        await expectSegments(file, old, 1, 19);
        await expectSegments(file, old, 3, 4);
        final last = _Reader();
        await file.read(last, old.start + 20 * SegmentIndex.slot);
        expect(last.isEnded, isTrue);
        expect(last.takeBytes(), isEmpty);
        await expectAudio(openTrack(0, 1), 0, audio.data.length);
      });

      test('从一段的中间读', () async {
        final file = openTrack(0, 0);
        final segment = await readSegment(file, 5);
        for (final from in [1, 100, 1000, segment.length - 1, segment.length]) {
          final reader = _Reader();
          await file.read(reader, old.start + 5 * SegmentIndex.slot + from);
          expect(reader.isEnded, isTrue);
          expect(reader.takeBytes(), segment.sublist(from));
        }
      });

      group('取到的停在一段的说明中间时，接着取：', () {
        // 第 1 段的说明里，前 50 字节在文件的开头 64 KB 里
        final segmentSize = head.$2 - old.start - 50;
        final file = dashFile(segments: 20, segmentSize: segmentSize);
        late FakeCdn host;
        setUp(() async => host = await start(file));

        Future<void> expectSecondSegment(CdnFile opened) async {
          final reader = _Reader();
          await opened.read(reader, file.start + SegmentIndex.slot);
          final bytes = reader.takeBytes();
          final from = file.start + segmentSize;
          final original = file.data.sublist(from, from + segmentSize);
          expect(
            bytes.sublist(SegmentIndex.dataOf(bytes)!),
            original.sublist(SegmentIndex.dataOf(original)!),
          );
        }

        test('由播放器缓冲，这里取完了一段', () async {
          fetcher
            ..open(1, [
              // 4.5 秒正好 64 KB
              _track([host.url], file: 'v3', bitrate: head.$2 * 16 ~/ 9),
            ])
            ..prepare(1, const [0]);
          await until(() => host.requests.isNotEmpty && host.active == 0);
          expect(host.requests, [head]);
          await expectSecondSegment(openTrack(1, 0));
        });

        test('开头只取那么多，因为要从后面开始播', () async {
          fetcher
            ..open(
              1,
              [
                _track([host.url], file: 'v3'),
              ],
              ahead: (time: const Duration(seconds: 30), bytes: data.length),
            )
            ..prepare(1, const [0], const Duration(seconds: 50));
          await until(() => host.requests.length == 2 && host.active == 0);
          expect(host.requests.first, head);
          await expectSecondSegment(openTrack(1, 0));
        });
      });

      test('解码器不能中途改变大小时，开头里的宽高不变', () async {
        fetcher.open(1, [
          _track([v1.url], file: 'v1'),
        ]);
        final reader = _Reader(length: old.start);
        await openTrack(1, 0).read(reader, 0);
        expect(
          reader.takeBytes().sublist(0, old.start),
          SegmentIndex.parse(old.data)!.headFrom(0),
        );
      });
    });

    group('接在正在读的文件里：', () {
      test('从一秒以后还没读的一段起是新的，读到那里才返回', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 1);
        (int, bool)? result;
        unawaited(prepareSwitch(3).then((e) => result = e));
        await wait();
        final from = offsetOf(next, 2);
        expect(v2.requests, [head, (from, from + piece)]);
        expect(result, isNull);
        await expectSegments(file, next, 2, 2);
        expect(result, (10000, true));
        await expectSegments(file, next, 3, 19);
        // 读过的不变
        await expectSegments(file, old, 1, 1);
        await expectSegments(file, next, 2, 2);
      });

      test('接连换几次', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        final sources = [next, old, next];
        for (final (i, source) in sources.indexed) {
          final host = source == old ? v1 : v2;
          if (i > 0) fetcher.add(0, _track([host.url], file: 'v$i'));
          final switching = prepareSwitch(i * 10 + 3, index: i + 2);
          await wait(20);
          final first = i * 2 + 1;
          await expectSegments(file, source, first, first + 1);
          expect(await switching, (first * 5000, true));
        }
      });

      test('还没读到时又换成别的，之前的放弃', () async {
        final other = build(5, picture: (1280, 720));
        final v3 = await start(other);
        fetcher.add(0, _track([v3.url], file: 'v3'));
        v2
          ..rate = 1000
          ..rateFrom = 64 * 1024;
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        final first = prepareSwitch(3);
        await until(() => v2.requests.length == 2);
        final second = prepareSwitch(3, index: 3);
        expect(await first, isNull);
        await wait();
        expect(v2.active, 0);
        await expectSegments(file, other, 1, 2);
        expect(await second, (5000, true));
        expect(v2.requests, hasLength(2));
      });

      test('正在播的只取到换的那一段为止；换得更晚时从断点接着取', () async {
        v1.rate = 4000;
        fetcher.prepare(0, const [0]);
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        final first = prepareSwitch(3);
        await until(() => v2.requests.length == 2);
        await wait(50);
        expect(v1.active, 0);
        expect(v1.requests, [(0, piece)]);

        // 5 秒的一段来不及了
        fetcher.add(0, _track([v2.url], file: 'v2'));
        final second = prepareSwitch(4.5, index: 3);
        expect(await first, isNull);
        await expectSegments(file, old, 1, 1);
        await expectSegments(file, next, 2, 3);
        expect(await second, (10000, true));
        expect(v1.requests, hasLength(2));
        // 换的位置以后的，取到的不到一次收到的
        expect(
          v1.requests.last.$1,
          inInclusiveRange(offsetOf(old, 1), offsetOf(old, 1) + 8000),
        );
      });

      test('读到了还没取完时，边取边给', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        // 一段约 0.25 秒
        v2
          ..rate = 4000
          ..rateFrom = offsetOf(next, 1);
        final switching = prepareSwitch(3);
        await until(() => v2.requests.length == 2);
        final reader = _Reader();
        final reading = file.read(reader, old.start + SegmentIndex.slot);
        // 数据从哪里开始知道了，就定下来
        expect(await switching, (5000, true));
        await until(() => reader.available > 10000);
        expect(reader.available, lessThan(size));
        await reading;
        expectSegment(reader.takeBytes(), next, 1);
      });

      test('改成马上换时，之前的返回 null，播放器打开它读', () async {
        v2.latency = const Duration(milliseconds: 100);
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        final switching = prepareSwitch(3);
        await until(() => v2.requests.length == 2);
        final preparing = prepareSwitch(23, atOnce: true);
        expect(await switching, isNull);
        fetcher.onSwitch(0, 2);
        final switched = openTrack(0, 2);
        expect(await preparing, isNull);
        for (final i in [4, 5]) {
          expectSegment(await readSegment(switched, i), next, i);
        }
        // 再换时接在新的文件里
        fetcher
          ..onSwitched(0, 2)
          ..add(0, _track([v1.url], file: 'v1'));
        final back = prepareSwitch(23, index: 3);
        await wait(20);
        expectSegment(await readSegment(switched, 6), old, 6);
        expect(await back, (30000, true));
      });

      test('播放器读过那里以后又跳转回来时，不能接在里面', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 4);
        await expectSegments(file, old, 0, 0);
        expect(await prepareSwitch(3), (5000, false));
        // 后面的还是原来的
        await expectSegments(file, old, 1, 1);
      });

      test('播完之前来不及换时不取', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 18, 18);
        expect(await prepareSwitch(94), (100000, false));
        expect(v2.requests, [head]);
        await expectSegments(file, old, 19, 19);
      });

      test('最后一段也可以换', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 18, 18);
        final switching = prepareSwitch(91);
        await wait();
        await expectSegments(file, next, 19, 19);
        expect(await switching, (95000, true));
      });

      test('解码参数不同、比准备的大时，不能接在里面', () async {
        final others = [
          build(5, depth: 10),
          build(6, picture: (2560, 1440)),
          build(7, seconds: 5.1),
          avc,
        ];
        openTrack(0, 0);
        for (final (i, other) in others.indexed) {
          final host = await start(other);
          fetcher.add(0, _track([host.url], file: 'other$i'));
          final time = i == 2 ? 5100 : 5000;
          expect(await prepareSwitch(3, index: i + 3), (time, false));
        }
        // 解码器不能中途改变大小
        fetcher.open(
          1,
          [
            _track([v1.url], file: 'v1'),
            _track([v2.url], file: 'v2'),
          ],
          ahead: (time: const Duration(seconds: 30), bytes: data.length),
        );
        openTrack(1, 0);
        final result = await fetcher.prepareSwitch(
          1,
          1,
          position: _seconds(3),
          rate: 1,
        );
        expect(result, (start: _seconds(5), isMixed: false));
      });

      test('关闭会话时放弃，已经打开的仍能读完', () async {
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        v2.rate = 1000;
        final switching = prepareSwitch(3);
        await until(() => v2.requests.isNotEmpty);
        fetcher.close(0);
        expect(await switching, isNull);
        await wait(50);
        expect(v2.active, 0);
        await expectSegments(file, old, 1, 19);
      });

      test('新的主机失败时换下一台，都不行时重新请求', () async {
        final other = await start(next);
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        v2.cutAfter = 80 * 1024;
        onRenew = () => [
          null,
          null,
          _track([other.url]),
        ];
        final switching = prepareSwitch(3);
        await wait();
        await expectSegments(file, next, 1, 5);
        expect(await switching, (5000, true));
        expect(renewCount, 1);
        expect(v2.requests, hasLength(2));
        expect(other.requests, isNotEmpty);
      });

      test('等着读到的时候换网络，重新请求后接着取', () async {
        final others = [
          await start(old),
          await start(audio),
          await start(next),
        ];
        v2.rate = 2000;
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        final switching = prepareSwitch(3);
        await until(() => v2.requests.length == 2);
        await wait(50);
        final renewed = [
          for (final host in others) _track([host.url]),
        ];
        onRenew = () => renewed;
        fetcher.onNetworkChanged();
        await expectSegments(file, next, 1, 3);
        expect(await switching, (5000, true));
        expect(renewCount, 1);
        expect(v2.requests, hasLength(2));
        expect(
          others[2].requests.map((e) => e.$1),
          contains(greaterThan(offsetOf(next, 1))),
        );
      });

      for (final fails in [false, true]) {
        test('正在播的由两台主机分着取时，换的位置以后的那一片不再取'
            '${fails ? '，空出来的主机接着取前面失败的' : ''}', () async {
          // 每段 1 MB
          const size = 1000000;
          final file = dashFile(segments: 6, segmentSize: size, seed: 5);
          final hosts = [await start(file), await start(file)];
          final other = await start(
            dashFile(segments: 6, segmentSize: size, seed: 6),
          );
          int active() => hosts[0].active + hosts[1].active;
          void limit(int rate) {
            for (final host in hosts) {
              host.rate = rate;
            }
          }

          // 用户的网络不正常：不会因为低速放弃
          await breakNetwork();
          // 开头的 4.5 秒由一台取，速度约为码率的 6 倍
          limit(14 * 1024);
          fetcher
            ..open(
              0,
              [
                _track(
                  [for (final host in hosts) host.url],
                  file: 'v1',
                  bitrate: size * 8 ~/ 5,
                  race: true,
                  indexEnd: file.start,
                ),
                _track([other.url], file: 'v2', indexEnd: file.start),
              ],
              ahead: (time: const Duration(seconds: 30), bytes: 1 << 30),
              size: (1920, 1080),
            )
            ..prepare(0, const [0]);
          final opened = openTrack(0, 0);
          final reader = _Reader();
          unawaited(opened.read(reader, 0));
          await until(() => reader.available >= size * 9 ~/ 10 + file.start);
          // 慢于码率后分成两片，后一片从 5 秒以后开始
          limit(1024);
          final end = file.start + size;
          bool isLater(FakeCdn host) => host.requests.last.$1 >= end;
          await until(() => active() == 2 && hosts.any(isLater));
          if (fails) {
            hosts.firstWhere((e) => !isLater(e))
              ..status = HttpStatus.internalServerError
              ..disconnect();
            await until(() => active() == 1);
            await wait(50);
          }

          final switching = prepareSwitch(0, index: 1);
          await until(() => other.requests.length >= 2);
          await wait(50);
          expect(active(), 1);
          limit(12 * 1024);
          await until(() => active() == 0);
          await until(() => reader.isEnded);
          final bytes = reader.takeBytes().sublist(file.start);
          final original = file.data.sublist(file.start, end);
          expect(
            bytes.sublist(SegmentIndex.dataOf(bytes)!),
            original.sublist(SegmentIndex.dataOf(original)!),
          );
          List<(int, int)> requests() => [
            for (final host in hosts) ...host.requests,
          ];
          final sent = requests();
          await wait(200);
          expect(requests(), sent);
          await opened.read(_Reader(), file.start + SegmentIndex.slot);
          expect(await switching, (5000, true));
          expect(requests(), sent);
        });
      }
    });

    group('由播放器换过去：', () {
      late FakeCdn v3;

      // 第 3 路是 AVC
      setUp(() async {
        v3 = await start(avc);
        fetcher.add(0, _track([v3.url], file: 'v3'));
      });

      Future<(int, bool)?> prepareAvc(double position, {double rate = 1}) =>
          prepareSwitch(position, index: 3, rate: rate);

      test('在一秒以后的下一段的开头换，先取那一段，正在播的取到那时为止', () async {
        v1.rate = 4000;
        fetcher.prepare(0, const [0]);
        final file = openTrack(0, 0);
        await expectSegments(file, old, 0, 0);
        expect(await prepareAvc(3), (5000, false));
        await wait();
        final from = offsetOf(avc, 1);
        expect(v3.requests, [head, (from, from + piece)]);
        // 换的时候画面要动到新的解出来为止
        await expectSegments(file, old, 1, 1);
        await wait(50);
        expect(v1.active, 0);
        expect(v1.requests, hasLength(1));
        // 播放器还要，就给
        await expectSegments(file, old, 2, 2);
      });

      test('不到一秒就是下一段时，在再下一段换', () async {
        openTrack(0, 0);
        expect(await prepareAvc(4.5), (10000, false));
        expect(await prepareAvc(8.5), (10000, false));
        // 倍速越高，一秒里播过的越多
        expect(await prepareAvc(8.5, rate: 2), (15000, false));
      });

      test('取索引的时间也算在内', () async {
        openTrack(0, 0);
        v3.latency = const Duration(milliseconds: 200);
        expect(await prepareAvc(3.85), (10000, false));
      });

      test('播到那里才换时，给播放器的文件从那一段开始', () async {
        await expectSegments(openTrack(0, 0), old, 0, 0);
        expect(await prepareAvc(3), (5000, false));
        fetcher.onSwitch(0, 3, start: _seconds(5));
        await wait();
        v3.requests.clear();
        final file = openTrack(0, 3);
        final reader = _Reader(length: avc.start - 12);
        await file.read(reader, 0);
        expect(
          reader.takeBytes().sublist(0, avc.start - 12),
          SegmentIndex.parse(avc.data)!.headFrom(1),
        );
        for (final i in [1, 2, 19, 1]) {
          final bytes = await readSegment(file, i, layout: avc, first: 1);
          expectSegment(bytes, avc, i);
        }
        fetcher.onSwitched(0, 3);
        expect(v3.requests.map((e) => e.$1), isNot(contains(0)));

        // 重新打开时要完整的
        fetcher.onSwitch(0, 3);
        final reopened = openTrack(0, 3);
        for (final i in [0, 1]) {
          expectSegment(await readSegment(reopened, i, layout: avc), avc, i);
        }
      });

      test('还没播到那里就要马上换时，给播放器的文件是完整的', () async {
        openTrack(0, 0);
        expect(await prepareAvc(3), (5000, false));
        final preparing = prepareSwitch(4.5, index: 3, atOnce: true);
        fetcher.onSwitch(0, 3);
        final file = openTrack(0, 3);
        for (final i in [0, 1]) {
          expectSegment(await readSegment(file, i, layout: avc), avc, i);
        }
        await preparing;
      });

      test('没有索引时马上换，取到的开头也用上', () async {
        openTrack(0, 0);
        fetcher.add(0, _track([b.url], file: 'b'));
        expect(await prepareSwitch(3, index: 4), (0, false));
        expect(b.requests, [head]);
        final reader = _Reader(length: 1000);
        await openTrack(0, 4).read(reader, 0);
        expect(reader.takeBytes().sublist(0, 1000), data.sublist(0, 1000));
        expect(b.requests, [head]);
      });

      test('正在换时，之前的画面不再取，等着；换好后才结束。声音照常', () async {
        final sound = openTrack(0, 1);
        await expectAudio(sound, 0, 1000);
        v1.rate = 1000;
        final file = openTrack(0, 0);
        final reader = _Reader();
        final reading = file.read(reader, 0);
        await prepareAvc(3);
        await until(() => reader.available > 0);
        expect(v1.active, 1);
        fetcher.onSwitch(0, 3);
        await until(() => v1.active == 0);
        reader.takeBytes();
        // 播放器为了清理，可能还会选回之前的
        final other = _Reader();
        final readingOther = openTrack(0, 0).read(other, 100);
        await expectAudio(sound, 0, 1000);
        final switched = openTrack(0, 3);
        await readSegment(switched, 0, layout: avc);
        await wait();
        expect(reader.available + other.available, 0);
        expect(reader.isEnded || other.isEnded, isFalse);
        reader.close();
        await reading;

        fetcher.onSwitched(0, 3);
        await readingOther;
        expect(other.isEnded, isTrue);
        final last = _Reader();
        await openTrack(0, 0).read(last, 0);
        expect(last.isEnded, isTrue);
        expect(last.available, 0);
        await expectAudio(sound, 0, 1000);
        final segment = await readSegment(switched, 1, layout: avc);
        expectSegment(segment, avc, 1);
      });

      test('还没换好就又要换成别的时，后来的不受影响', () async {
        final reader = _Reader();
        final reading = openTrack(0, 0).read(reader, 0);
        await prepareAvc(3);
        fetcher
          ..onSwitch(0, 3)
          ..add(0, _track([v2.url], file: 'v2'));
        expect(await prepareSwitch(3, index: 4), (5000, false));
        fetcher.onSwitched(0, 3);
        await reading;
        expect(reader.isEnded, isTrue);
        fetcher
          ..onSwitch(0, 4)
          ..onSwitched(0, 4);
        final other = _Reader();
        await openTrack(0, 3).read(other, 0);
        expect(other.isEnded, isTrue);
        expect(other.available, 0);
        final segment = await readSegment(openTrack(0, 4), 0);
        expectSegment(segment, next, 0);
      });

      test('还不知道在哪里换时，又换成别的、关闭，都放弃', () async {
        openTrack(0, 0);
        final cancels = <String, void Function()>{
          '又换成别的': () => prepareSwitch(0),
          '关闭': () => fetcher.close(0),
        };
        for (final MapEntry(key: name, value: cancel) in cancels.entries) {
          // 开头还没取到
          v3
            ..latency = const Duration(milliseconds: 200)
            ..requests.clear();
          final preparing = prepareAvc(3);
          await until(() => v3.requests.isNotEmpty);
          cancel();
          expect(await preparing, isNull, reason: name);
          await wait(250);
          expect(v3.active, 0, reason: name);
          expect(v3.requests, [head], reason: name);
        }
      });

      test('知道在哪里换以后也能放弃', () async {
        openTrack(0, 0);
        v3
          ..rate = 1024
          ..rateFrom = 64 * 1024;
        expect(await prepareAvc(3), (5000, false));
        await until(() => v3.requests.length == 2 && v3.active == 1);
        fetcher.close(0);
        await wait();
        expect(v3.active, 0);
        expect(v3.requests, hasLength(2));
      });

      test('地址过期时重新请求 playurl，没有给出的几路不变', () async {
        openTrack(0, 0);
        v3.status = HttpStatus.forbidden;
        final other = await start(avc);
        onRenew = () => [
          null,
          null,
          null,
          _track([other.url]),
        ];
        expect(await prepareAvc(3), (5000, false));
        expect(renewCount, 1);
        await until(() => other.requests.length == 2);
        final from = offsetOf(avc, 1);
        expect(other.requests, [head, (from, from + piece)]);
      });
    });

    group('马上要播：', () {
      test('文件开头和播放位置所在的一段一起取，打开后不用再请求', () async {
        fetcher.prepare(0, const [0, 1], _seconds(12));
        await wait();
        for (final (host, file) in [(v1, old), (s, audio)]) {
          final from = offsetOf(file, 2);
          expect(host.requests, [head, (from, from + piece)]);
        }
        final file = openTrack(0, 0);
        final reader = _Reader(length: old.start);
        await file.read(reader, 0);
        await expectSegments(file, old, 2, 5);
        final sound = openTrack(0, 1);
        await expectAudio(sound, 0, 5000);
        await expectAudio(sound, offsetOf(audio, 2) + 100, offsetOf(audio, 4));
        expect(v1.requests, hasLength(2));
        expect(s.requests, hasLength(2));
      });

      test('刚到一段的开头时，从前一段取', () async {
        fetcher.prepare(0, const [0], _seconds(10.2));
        await until(() => v1.requests.length == 2);
        expect(v1.requests.last.$1, offsetOf(old, 1));
      });

      test('从头播时接着取', () async {
        fetcher.prepare(0, const [0, 1], _seconds(0.1));
        await wait();
        expect(v1.requests, [(0, piece)]);
        expect(s.requests, [(0, piece)]);
      });

      test('知道索引多长时，文件开头只取那么多', () async {
        fetcher
          ..open(1, [
            _track([v1.url], file: 'v1', indexEnd: old.start),
          ])
          ..prepare(1, const [0], _seconds(12));
        await until(() => v1.requests.length == 2);
        expect(v1.requests.first, (0, old.start + SegmentIndex.sample));
      });

      test('声音的开头一点一点到时，还没读的不丢', () async {
        s.rate = 500;
        fetcher.prepare(0, const [0, 1], _seconds(12));
        await wait(600);
        await expectAudio(openTrack(0, 1), 0, 20000);
        expect(s.requests, hasLength(2));
      });

      test('提前取过开头的，接着用', () async {
        final track = _track([v1.url], file: 'v1', bitrate: 160000);
        fetcher.preload(9, [track]);
        await wait();
        expect(v1.requests, [(0, 90000)]);
        fetcher
          ..open(1, [track])
          ..prepare(1, const [0], _seconds(42));
        await until(() => v1.requests.length == 2);
        expect(v1.requests.last.$1, offsetOf(old, 8));
        await expectSegments(openTrack(1, 0), old, 0, 0);
      });
    });

    group('播放器读到的位置以后，取够了就停：', () {
      const bitrate = size * 8 ~/ 5;

      CdnFile openWith(CdnAhead ahead) {
        fetcher.open(
          1,
          [
            _track([v1.url], file: 'v1', bitrate: bitrate),
            _track([s.url], file: 's', bitrate: bitrate, isAudio: true),
          ],
          ahead: ahead,
          size: (1920, 1080),
        );
        return openTrack(1, 0);
      }

      test('时长够了', () async {
        final file = openWith((
          time: const Duration(seconds: 12),
          bytes: data.length,
        ));
        await expectSegments(file, old, 0, 0);
        await wait();
        // 开头一段 4.5 秒，之后每段 3 秒
        int end() => v1.requests.last.$2 - old.start;
        expect(end(), inInclusiveRange(size * 2.4, size * 4));
        final count = v1.requests.length;
        await wait();
        expect(v1.requests, hasLength(count));
        await expectSegments(file, old, 1, 2);
        await wait();
        expect(end(), inInclusiveRange(size * 4.4, size * 6));
      });

      test('字节数够了', () async {
        final file = openWith((
          time: const Duration(minutes: 1),
          bytes: size * 3,
        ));
        await expectSegments(file, old, 0, 0);
        await wait();
        final end = v1.requests.last.$2 - old.start;
        expect(end, inInclusiveRange(size * 3, size * 4.7));
      });

      test('通知画面和声音都取到了第几秒', () async {
        final file = openWith((
          time: const Duration(seconds: 12),
          bytes: data.length,
        ));
        final sound = openTrack(1, 1);
        await expectSegments(file, old, 0, 0);
        await wait();
        // 声音还没开始取
        expect(buffered, isEmpty);
        await expectAudio(sound, 0, 1000);
        await wait();
        expect(buffered.last, inInclusiveRange(12, 20));
        expect(buffered, orderedEquals(buffered.toList()..sort()));
        expect(buffered.toSet(), hasLength(buffered.length));

        await expectSegments(file, old, 1, 19);
        await wait();
        final last = buffered.last;
        // 等声音
        expect(last, inInclusiveRange(12, 20));
        await expectAudio(sound, 0, audio.data.length);
        await wait();
        // 都到结尾了
        expect(buffered.last, 100);
      });

      test('在取到的里面跳转时不用再请求，往回 10 秒也留着', () async {
        final file = openWith((
          time: const Duration(seconds: 30),
          bytes: data.length,
        ));
        await expectSegments(file, old, 0, 6);
        await wait();
        final sent = v1.requests.toList();
        await expectSegments(file, old, 7, 7);
        await expectSegments(file, old, 5, 5);
        await wait();
        // 后面的照常取
        final later = v1.requests.sublist(sent.length);
        expect(later.every((e) => e.$1 >= sent.last.$2), isTrue);

        // 更前面的不留，各帧的说明除外
        v1.requests.clear();
        final segment = await readSegment(file, 0);
        final length = segment.length - SegmentIndex.dataOf(segment)!;
        expect(v1.requests.first.$1, offsetOf(old, 1) - length);
        // 很后面的
        v1.requests.clear();
        await expectSegments(file, old, 17, 17);
        expect(v1.requests.first.$1, offsetOf(old, 17));
      });

      test('读过的不多留', () async {
        final file = openWith((
          time: const Duration(seconds: 12),
          bytes: size,
        ));
        await expectSegments(file, old, 0, 9);
        v1.requests.clear();
        // 往回不到 10 秒，但比一段还多
        await expectSegments(file, old, 7, 7);
        expect(v1.requests, isNotEmpty);
      });
    });
  });

  group('主机调度', () {
    test('够快时只有一台在取；没测过的先试一段，之后用更快的', () async {
      // 约为码率的 5 倍；b 不限速
      a.rate = 13 * 1024;
      b.latency = const Duration(milliseconds: 60);
      final file = open([a.url, b.url], bitrate: lowBitrate);
      expect(await maxActive(() async => expect(await play(file), data)), 1);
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
      final file = open([a.url, b.url], bitrate: lowBitrate);
      const end = 2250000;
      expect(
        await maxActive(() async {
          expect(await play(file, 0, end), data.sublist(0, end));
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
    Future<CdnFile> prepare() async {
      await breakNetwork();
      final file = open([a.url, b.url], bitrate: lowBitrate);
      a.rate = slowRate;
      // 约为码率的 4 倍
      b
        ..rate = 10 * 1024
        ..latency = const Duration(milliseconds: 60);
      // a 慢于码率，由 b 接手，两台就都测过了
      await file.read(_Reader(length: start), 0);
      b
        ..rate = slowRate
        ..latency = Duration.zero;
      a.rateFrom = b.rateFrom = start;
      a.requests.clear();
      b.requests.clear();
      return file;
    }

    test('差不多快时各取一片，没有重复取的', () async {
      final file = await prepare();
      expect(
        await maxActive(() async {
          expect(await play(file, 0, end), data.sublist(0, end));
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
      final file = await prepare();
      Timer(const Duration(milliseconds: 700), () {
        expect((a.active, b.active), (1, 1));
        b
          ..disconnect()
          ..status = HttpStatus.forbidden;
        a.rate = null;
      });
      expect(await play(file, 0, end), data.sublist(0, end));
      expect(a.requests.length + b.requests.length, 4);
      expect(a.requests.last.$1, greaterThan(start));
      expect(renewCount, 0);
    });

    test('播放器关闭后两台都停', () async {
      final file = await prepare();
      final reader = _Reader();
      final reading = file.read(reader, 0);
      await Future<void>.delayed(const Duration(milliseconds: 700));
      expect((a.active, b.active), (1, 1));
      reader.close();
      file.close();
      await reading;
      await Future<void>.delayed(const Duration(milliseconds: 200));
      expect((a.active, b.active), (0, 0));
      expect(a.requests.length + b.requests.length, 3);
      expect(renewCount, 0);
    });

    test('播放中换网络，从断点接着取', () async {
      onRenew = () => [
        _track([c.url]),
      ];
      final file = await prepare();
      Timer(const Duration(milliseconds: 700), () {
        expect((a.active, b.active), (1, 1));
        fetcher.onNetworkChanged();
      });
      expect(await play(file), data);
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
      final file = open([a.url, b.url], race: false);
      expect(await play(file, 0, 800000), data.sublist(0, 800000));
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
