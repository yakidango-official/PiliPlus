import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 假的 CDN 主机：按 Range 返回 [data]，可以注入延迟、限速和各种故障
class FakeCdn {
  FakeCdn._(this._server, this.data) : _port = _server.port {
    _server.listen(_onRequest);
  }

  static Future<FakeCdn> start(Uint8List data) async =>
      FakeCdn._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), data);

  final HttpServer _server;

  /// 停了以后，还没关的取流可能再来要地址
  final int _port;
  final Uint8List data;

  int status = HttpStatus.partialContent;

  /// 收到请求后隔多久响应
  Duration latency = Duration.zero;

  /// 从 [rateFrom] 开始的内容，每 10 ms 最多发送的字节数
  int? rate;
  int rateFrom = 0;

  /// 每个响应发送这么多字节后断开
  int? cutAfter;

  /// 每个响应发送这么多字节后卡住
  int? hangAfter;

  /// 响应后保持连接，但再次使用时直接断开
  bool dropReused = false;
  final _connections = <int>{};

  /// 收到过的请求，[起, 止)
  final requests = <(int, int)>[];

  /// 正在发送的响应
  final _sending = <Socket>{};
  int get active => _sending.length;
  final headers = <String, String?>{};

  String get url => urlOf('/upgcxcode/1.m4s?upsig=1');
  String urlOf(String path, {String scheme = 'http'}) =>
      '$scheme://127.0.0.1:$_port$path';

  Future<void> _onRequest(HttpRequest request) async {
    final range = RegExp(
      r'^bytes=(\d+)-(\d+)$',
    ).firstMatch(request.headers.value('range')!)!;
    final from = int.parse(range[1]!);
    final to = min(int.parse(range[2]!) + 1, data.length);
    requests.add((from, to));
    for (final name in const ['user-agent', 'referer', 'accept-encoding']) {
      headers[name] = request.headers.value(name);
    }
    if (latency != Duration.zero) await Future<void>.delayed(latency);

    Socket? sending;
    try {
      final response = request.response
        ..statusCode = status
        ..persistentConnection = dropReused;
      if (dropReused && !_connections.add(request.connectionInfo!.remotePort)) {
        (await response.detachSocket(writeHeaders: false)).destroy();
        return;
      }
      if (status != HttpStatus.partialContent) {
        await response.close();
        return;
      }
      response.headers
        ..set('content-range', 'bytes $from-${to - 1}/${data.length}')
        ..set('content-type', 'video/mp4')
        ..contentLength = to - from;
      if (dropReused) {
        response.add(Uint8List.sublistView(data, from, to));
        await response.close();
        return;
      }
      final socket = sending = await response.detachSocket();
      void onDone(_) => _sending.remove(socket);
      unawaited(socket.done.then(onDone, onError: onDone));
      _sending.add(socket);
      final stop = min(to, from + (cutAfter ?? hangAfter ?? data.length));
      for (int i = from; i < stop && _sending.contains(socket);) {
        int next = stop;
        if (rate case final rate?) {
          next = min(stop, i < rateFrom ? rateFrom : i + rate);
        }
        socket.add(Uint8List.sublistView(data, i, next));
        i = next;
        if (next < stop) {
          await Future<void>.delayed(const Duration(milliseconds: 10));
        }
      }
      if (hangAfter != null && stop < to) return;
      await socket.flush();
      _sending.remove(socket);
      if (stop < to) {
        socket.destroy();
      } else {
        await socket.close();
      }
    } catch (_) {
      // 对端随时可能断开
      _sending.remove(sending);
    }
  }

  /// 断开正在发送的响应
  void disconnect() {
    for (final socket in _sending.toList()) {
      socket.destroy();
    }
  }

  Future<void> stop() => _server.close(force: true);
}

Uint8List randomBytes(int length, [int seed = 1]) {
  final random = Random(seed);
  return Uint8List.fromList(
    List.generate(length, (_) => random.nextInt(256), growable: false),
  );
}

/// 大端的整数
Uint8List _uint(int bytes, int value) =>
    Uint8List.sublistView(ByteData(8)..setUint64(0, value), 8 - bytes);

Uint8List _box(String type, List<List<int>> contents) {
  final content = BytesBuilder();
  contents.forEach(content.add);
  return (BytesBuilder()
        ..add(_uint(4, content.length + 8))
        ..add(type.codeUnits)
        ..add(content.takeBytes()))
      .takeBytes();
}

/// 假的 DASH 文件（fMP4），结构和真的一样，各帧的内容是随机的。
/// 第一段从 start 开始，一共 [segments] 段，每段 [segmentSize] 字节、[seconds] 秒
({Uint8List data, int start}) dashFile({
  required int segments,
  required int segmentSize,
  double seconds = 5,
  // 第一段是什么时刻，单位是 1/16000 秒
  int startTime = 0,
  // 各帧写的时刻比播放的时刻晚多少
  int delay = 0,
  int version = 0,
  int seed = 1,
  String codec = 'hev1',
  (int, int) size = (640, 360),
  int depth = 8,
  // 各段里有没有解码参数
  bool hasParameters = true,
}) {
  const timescale = 16000;
  final timeBytes = version == 0 ? 4 : 8;
  final duration = (seconds * timescale).round();
  final (width, height) = size;

  final moov = _box('moov', [
    _box('mvhd', [Uint8List(12), _uint(4, 1000), Uint8List(84)]),
    _box('trak', [
      _box('tkhd', [
        Uint8List(76),
        _uint(4, width << 16),
        _uint(4, height << 16),
      ]),
      if (delay != 0)
        _box('edts', [
          _box('elst', [
            _uint(4, version << 24),
            _uint(4, 1),
            _uint(timeBytes, 0),
            _uint(timeBytes, delay),
            _uint(4, 1 << 16),
          ]),
        ]),
      _box('mdia', [
        _box('mdhd', [Uint8List(12), _uint(4, timescale), Uint8List(8)]),
        _box('minf', [
          _box('stbl', [
            _box('stsd', [
              Uint8List(4),
              _uint(4, 1),
              _box(codec, [
                Uint8List(24),
                _uint(2, width),
                _uint(2, height),
                Uint8List(50),
                if (codec == 'hev1')
                  _box('hvcC', [
                    [1, 1],
                    Uint8List(14),
                    [1, depth - 8, depth - 8, 0, 0, 3, 0],
                  ]),
              ]),
            ]),
          ]),
        ]),
      ]),
    ]),
    _box('mvex', [
      _box('trex', [
        Uint8List(4),
        for (final value in [1, 1, 0, 0, 0x10000]) _uint(4, value),
      ]),
    ]),
  ]);
  final sidx = _box('sidx', [
    _uint(4, version << 24),
    _uint(4, 1), // 哪一路
    _uint(4, timescale),
    _uint(timeBytes, startTime),
    _uint(timeBytes, 0), // 隔多少字节开始
    _uint(4, segments),
    for (int i = 0; i < segments; i++) ...[
      _uint(4, segmentSize),
      _uint(4, duration),
      _uint(4, 0x90000000),
    ],
  ]);

  // 除了第一帧，后面几帧的大小
  const others = [20, 30, 40];
  Uint8List moof(int index, int start, int first) => _box('moof', [
    _box('mfhd', [Uint8List(4), _uint(4, index + 1)]),
    _box('traf', [
      // 时长写在这里，其余的用文件开头的默认值
      _box('tfhd', [_uint(4, 0x20008), _uint(4, 1), _uint(4, duration ~/ 4)]),
      _box('tfdt', [
        _uint(4, version << 24),
        _uint(timeBytes, startTime + delay + index * duration),
      ]),
      _box('trun', [
        _uint(4, 0x205),
        _uint(4, 1 + others.length),
        _uint(4, start),
        _uint(4, 0x2000000),
        for (final size in [first, ...others]) _uint(4, size),
      ]),
    ]),
  ]);
  final headLength = moof(0, 0, 0).length + 8;
  final first = segmentSize - headLength - others.fold<int>(0, (a, b) => a + b);

  final builder = BytesBuilder()
    ..add(_box('ftyp', [Uint8List(24)]))
    ..add(moov)
    ..add(sidx);
  final start = builder.length;
  for (int i = 0; i < segments; i++) {
    final content = randomBytes(segmentSize - headLength, seed * 1000 + i);
    final bytes = ByteData.sublistView(content);
    // VPS、SPS、PPS 各 10 字节，后面是 IDR 帧
    int at = 0;
    for (final type in [
      if (hasParameters) ...[32, 33, 34],
      19,
    ]) {
      final length = type == 19 ? first - at : 10;
      bytes
        ..setUint32(at, length - 4)
        ..setUint8(at + 4, type << 1);
      at += length;
    }
    builder
      ..add(moof(i, headLength, first))
      ..add(_uint(4, content.length + 8))
      ..add('mdat'.codeUnits)
      ..add(content);
  }
  return (data: builder.takeBytes(), start: start);
}
