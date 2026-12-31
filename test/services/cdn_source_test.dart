import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/cdn_source.dart';
import 'package:PiliPlus/services/cdn_source/cdn_stream.dart';
import 'package:PiliPlus/services/cdn_source/segment_index.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_cdn.dart';

/// 同 mpv/stream_cb.h
final class _Info extends Struct {
  external Pointer<Void> cookie;
  external Pointer<
    NativeFunction<Int64 Function(Pointer<Void>, Pointer<Uint8>, Uint64)>
  >
  read;
  external Pointer<NativeFunction<Int64 Function(Pointer<Void>, Int64)>> seek;
  external Pointer<NativeFunction<Int64 Function(Pointer<Void>)>> size;
  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> close;
  external Pointer<NativeFunction<Void Function(Pointer<Void>)>> cancel;
}

/// 像 mpv 那样使用 cdn:// 地址
class _Stream {
  _Stream(this._info);

  /// 打不开时返回 null
  static _Stream? open(String url) => using((arena) {
    final info = calloc<_Info>();
    final result =
        cdnStreamOpen
            .asFunction<int Function(Pointer<Void>, Pointer<Char>, Pointer)>()(
          NativeApi.postCObject.cast(),
          url.toNativeUtf8(allocator: arena).cast(),
          info,
        );
    if (result == 0) return _Stream(info);
    calloc.free(info);
    return null;
  });

  final Pointer<_Info> _info;

  /// 读 [length] 字节，到文件末尾为止。没有数据时会阻塞线程，所以在另一个 isolate 里读
  Future<Uint8List> read(int length) {
    final address = _info.address;
    return Isolate.run(
      () => _Stream(Pointer.fromAddress(address)).readSync(length),
    );
  }

  Uint8List readSync(int length) => using((arena) {
    const bufferSize = 64 * 1024;
    final buffer = arena<Uint8>(bufferSize);
    final read = _info.ref.read
        .asFunction<int Function(Pointer<Void>, Pointer<Uint8>, int)>();
    final builder = BytesBuilder();
    while (builder.length < length) {
      final count = read(
        _info.ref.cookie,
        buffer,
        min(bufferSize, length - builder.length),
      );
      if (count <= 0) break;
      builder.add(buffer.asTypedList(count));
    }
    return builder.takeBytes();
  });

  int seek(int offset) => _info.ref.seek
      .asFunction<int Function(Pointer<Void>, int)>()(_info.ref.cookie, offset);

  int get size => _info.ref.size.asFunction<int Function(Pointer<Void>)>()(
    _info.ref.cookie,
  );

  void cancel() => _info.ref.cancel.asFunction<void Function(Pointer<Void>)>()(
    _info.ref.cookie,
  );

  void close() => _info.ref.close.asFunction<void Function(Pointer<Void>)>()(
    _info.ref.cookie,
  );
}

CdnTrack _track(
  List<String> urls, {
  String? file,
  int bitrate = 0,
  bool isAudio = false,
}) => CdnTrack(
  urls,
  headers: const ('ua', 'https://www.bilibili.com'),
  file: file,
  bitrate: bitrate,
  isAudio: isAudio,
);

void main() {
  final data = randomBytes(3 * 1024 * 1024 + 123);

  // 开头一段 4.5 秒，之后每段 3 秒
  const bitrate = 2000000;
  const firstEnd = 1125000;
  const secondEnd = 1875000;

  late FakeCdn a;
  late FakeCdn b;
  late FakeCdn c;

  setUp(() async {
    await CdnSource.ensureStarted();
    a = await FakeCdn.start(data);
    b = await FakeCdn.start(data);
    c = await FakeCdn.start(data);
  });

  tearDown(() => Future.wait([a.stop(), b.stop(), c.stop()]));

  CdnSession open(List<CdnTrack> tracks, {CdnRenew? onRenew}) {
    final session = CdnSource.open(
      tracks,
      onRenew: onRenew ?? Future.value,
    )!;
    addTearDown(session.close);
    return session;
  }

  String openUrl(FakeCdn host) => open([
    _track([host.url], bitrate: bitrate),
  ]).urls.single;

  test('读出的内容与文件一致，地址过期时经调用方重新请求 playurl', () async {
    a.status = HttpStatus.forbidden;
    int renewCount = 0;
    final session = open(
      [
        _track([a.url], bitrate: bitrate),
        _track([b.url], isAudio: true),
      ],
      onRenew: () async {
        renewCount++;
        return [
          _track([c.url]),
          _track([b.url]),
        ];
      },
    );
    String edl(List<String> urls) =>
        'edl://${[for (final e in urls) '%${e.length}%$e'].join(';')}';
    final media = edl(session.urls);
    expect(CdnSource.restoreUrls(media), edl([a.url, b.url]));

    final streams = session.urls.map((e) => _Stream.open(e)!).toList();
    final result = await Future.wait(streams.map((e) => e.read(1 << 30)));
    expect(result, [data, data]);
    expect(streams.map((e) => e.size), [data.length, data.length]);
    expect(renewCount, 1);
    expect(CdnSource.restoreUrls(session.urls[0]), c.url);
    expect(CdnSource.restoreUrls(media), edl([c.url, b.url]));
    expect(c.headers, containsPair('user-agent', 'ua'));
    expect(c.headers, containsPair('referer', 'https://www.bilibili.com'));

    // 会话关闭后，已经打开的仍能 seek，新打开的没有内容
    session.close();
    expect(CdnSource.restoreUrls(media), media);
    streams[0].seek(1000);
    expect(await streams[0].read(1000), data.sublist(1000, 2000));
    final other = _Stream.open(session.urls[0])!;
    expect(await other.read(1000), isEmpty);
    for (final stream in [...streams, other]) {
      stream.close();
    }
  });

  test('更新地址后文件换了：之后的不接着播，重新打开时播新的', () async {
    final other = await FakeCdn.start(randomBytes(data.length + 1, 2));
    addTearDown(other.stop);
    a.cutAfter = 300000;
    final url = open(
      [
        _track([a.url], bitrate: bitrate),
      ],
      onRenew: () async => [
        _track([other.url]),
      ],
    ).urls.single;
    final stream = _Stream.open(url)!;
    expect(await stream.read(300000), data.sublist(0, 300000));
    // seek 后也一样
    stream.seek(100);
    bool isReturned = false;
    final reading = stream.read(100).whenComplete(() => isReturned = true);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(isReturned, isFalse);
    stream.cancel();
    expect(await reading, isEmpty);
    stream.close();

    final reopened = _Stream.open(url)!;
    expect(await reopened.read(1 << 30), other.data);
    expect(reopened.size, other.data.length);
    reopened.close();
  });

  test('seek 后从新的位置读，之前要的数据不再给出', () async {
    final url = openUrl(a);
    final stream = _Stream.open(url)!;
    expect(stream.seek(0), 0);
    expect(await stream.read(100), data.sublist(0, 100));
    expect(a.requests, hasLength(1));
    // 没有离开当前位置时不重新请求
    expect(stream.seek(100), 100);
    expect(await stream.read(100), data.sublist(100, 200));
    expect(a.requests, hasLength(1));

    final random = Random(1);
    for (int i = 0; i < 50; i++) {
      final from = random.nextInt(data.length);
      final to = min(from + random.nextInt(100000), data.length);
      expect(stream.seek(from), from);
      if (random.nextBool()) continue;
      expect(await stream.read(to - from), data.sublist(from, to));
    }
    // 跳到末尾，或者一打开就跳到末尾
    stream.seek(data.length);
    expect(await stream.read(100), isEmpty);
    final other = _Stream.open(url)!..seek(data.length);
    expect(await other.read(100), isEmpty);
    stream
      ..seek(0)
      ..close();
    other.close();
  });

  test('没有数据时等待；停止播放时立刻返回', () async {
    a.latency = const Duration(milliseconds: 300);
    final stream = _Stream.open(openUrl(a))!;
    final clock = Stopwatch()..start();
    expect(await stream.read(100), data.sublist(0, 100));
    expect(clock.elapsedMilliseconds, greaterThan(250));

    a.status = HttpStatus.serviceUnavailable;
    stream.seek(3000000);
    bool isReturned = false;
    final reading = stream.read(100).whenComplete(() => isReturned = true);
    await Future<void>.delayed(const Duration(milliseconds: 500));
    expect(isReturned, isFalse);
    clock.reset();
    stream.cancel();
    expect(await reading, isEmpty);
    expect(clock.elapsedMilliseconds, lessThan(200));
    expect(await stream.read(100), isEmpty);

    stream
      ..close()
      // mpv 在关闭后仍可能调用
      ..cancel();
  });

  test('读完一段才取下一段', () async {
    final stream = _Stream.open(openUrl(a))!;
    await stream.read(1000);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.requests, [(0, firstEnd)]);
    await stream.read(firstEnd - 1000);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.requests, [(0, firstEnd), (firstEnd, secondEnd)]);
    // 关闭后不再取
    await stream.read(1000);
    stream.close();
    await Future<void>.delayed(const Duration(milliseconds: 300));
    expect(a.requests, hasLength(2));
  });

  test('提前取的开头，打开同一个文件时接着用；放弃后不再取', () async {
    void Function() preload(FakeCdn host) => CdnSource.preload([
      _track([host.url], file: 'v', bitrate: bitrate),
    ])!;
    Future<void> wait() =>
        Future<void>.delayed(const Duration(milliseconds: 200));

    preload(a);
    await wait();
    expect(a.requests, [(0, firstEnd)]);
    final url = open([
      _track([b.url], file: 'v', bitrate: bitrate),
    ]).urls.single;
    final stream = _Stream.open(url)!;
    expect(await stream.read(1 << 30), data);
    expect(stream.size, data.length);
    expect(a.requests, hasLength(1));
    expect(b.requests.first.$1, firstEnd);
    stream.close();

    c.rate = 10 * 1024;
    final cancel = preload(c);
    await wait();
    expect(c.active, 1);
    cancel();
    await wait();
    expect(c.active, 0);
  });

  test('播放器马上要打开时，各路流一起取开头', () async {
    final session = open([
      _track([a.url], file: 'v', bitrate: bitrate),
      _track([b.url], file: 'a', isAudio: true),
    ]);
    session.prepare(session.urls);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(a.requests, [(0, firstEnd)]);
    expect(b.requests, hasLength(1));

    final streams = session.urls.map((e) => _Stream.open(e)!).toList();
    for (final (index, host) in [a, b].indexed) {
      expect(await streams[index].read(1000), data.sublist(0, 1000));
      expect(streams[index].size, data.length);
      expect(host.requests, hasLength(1));
      streams[index].close();
    }
  });

  test('给出各路流是哪个文件', () {
    final session = open([
      _track([a.url], file: 'v'),
      _track([a.url], file: 'a', isAudio: true),
    ]);
    expect(session.urls.map(session.fileOf), ['v', 'a']);
    expect(session.fileOf(a.url), isNull);
    expect(session.fileOf(null), isNull);
  });

  test('播放中换画质：先取好，换过去时不用等，之前的不再读', () async {
    final video = dashFile(segments: 20, segmentSize: 100000);
    b = await FakeCdn.start(video.data);
    final session = open([
      _track([a.url], file: 'v1', bitrate: bitrate),
    ]);
    final [url] = session.urls;
    final stream = _Stream.open(url)!;
    await stream.read(1000);
    // 播放器正等着取不到的数据
    a.hangAfter = 0;
    stream.seek(3000000);
    bool isWaiting = true;
    final reading = stream.read(1)..whenComplete(() => isWaiting = false);

    // 之后才登记的地址，可以先放进播放列表
    final newUrl = session.urlOf(1);
    expect(session.add(_track([b.url], file: 'v2')), newUrl);
    expect(session.urls.map(session.fileOf), ['v1', 'v2']);
    final start = await session.prepareSwitch(
      newUrl,
      position: const Duration(milliseconds: 500),
      rate: 1,
      taken: Duration.zero,
      atOnce: false,
    );
    expect(start, const Duration(seconds: 5));
    while (b.requests.length < 2) {
      await Future<void>.delayed(const Duration(milliseconds: 5));
    }
    b.requests.clear();
    session.onSwitch(newUrl, start: start!);

    // 文件从那一段开始
    final newStream = _Stream.open(newUrl)!;
    final head = SegmentIndex.parse(video.data)!.headFrom(1);
    final from = video.start + 100000;
    expect(await newStream.read(100), head.sublist(0, 100));
    expect(newStream.size, head.length + video.data.length - from);
    expect(newStream.seek(head.length + 10), head.length + 10);
    expect(
      await newStream.read(50000),
      video.data.sublist(from + 10, from + 50010),
    );
    expect(b.requests, isEmpty);
    expect(isWaiting, isTrue);
    session.onSwitched(newUrl);
    expect(await reading, isEmpty);
    stream.close();
    newStream.close();
  });

  test('显示地址时去掉列表里没在播的画面', () {
    final session = open([
      _track([a.url]),
      _track([b.url], isAudio: true),
    ]);
    String quote(String url) => '%${url.length}%$url';
    String lazy(int index) =>
        '!no_chapters;!no_clip;!delay_open,media_type=video;'
        '${quote(session.urlOf(index))}';
    String media(List<String> streams) =>
        'Media(edl://${streams.join(';!new_stream;')}, extras: null)';
    final [video, audio] = [
      for (final url in session.urls) '!no_chapters;${quote(url)}',
    ];
    final [videoSource, audioSource] = [
      for (final host in [a, b]) '!no_chapters;${quote(host.url)}',
    ];
    expect(
      CdnSource.restoreUrls(media([video, lazy(2), lazy(3), audio])),
      media([videoSource, audioSource]),
    );
    // 换过之后重新加载时，在播的不是第一个
    session.add(_track([c.url]));
    expect(
      CdnSource.restoreUrls(
        media([lazy(0), '!no_chapters;${quote(session.urlOf(2))}', audio]),
      ),
      contains('${quote(c.url)};!new_stream;$audioSource,'),
    );
  });

  test('取数据的 isolate 已经不在时打不开', () {
    final port = ReceivePort();
    final url = 'cdn://${port.sendPort.nativePort}/1/0';
    port.close();
    expect(_Stream.open(url), isNull);
  });

  test('几个播放器同时打开、seek、停止、关闭', () async {
    final url = openUrl(a);
    await Future.wait([
      for (int seed = 0; seed < 4; seed++) _useRandomly(url, data, seed),
    ]);
    await Future<void>.delayed(const Duration(milliseconds: 200));
    expect(a.active, 0);
  });
}

/// 在另一个 isolate 里反复打开 [url]，读到的内容都应与 [data] 一致
Future<void> _useRandomly(String url, Uint8List data, int seed) =>
    Isolate.run(() {
      final random = Random(seed);
      for (int i = 0; i < 30; i++) {
        final stream = _Stream.open(url)!;
        int position = 0;
        for (int j = random.nextInt(8); j > 0; j--) {
          if (random.nextBool()) {
            stream.seek(position = random.nextInt(data.length));
          }
          final bytes = stream.readSync(random.nextInt(300000));
          for (int k = 0; k < bytes.length; k++) {
            if (bytes[k] != data[position + k]) {
              throw StateError('$position + $k');
            }
          }
          position += bytes.length;
        }
        if (random.nextBool()) stream.cancel();
        stream.close();
      }
    });
