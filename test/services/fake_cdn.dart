import 'dart:async';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

/// 假的 CDN 主机：按 Range 返回 [data]，可以注入延迟、限速和各种故障
class FakeCdn {
  FakeCdn._(this._server, this.data) {
    _server.listen(_onRequest);
  }

  static Future<FakeCdn> start(Uint8List data) async =>
      FakeCdn._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0), data);

  final HttpServer _server;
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
      '$scheme://127.0.0.1:${_server.port}$path';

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

/// 假的 DASH 文件，开头有索引，内容从 start 开始，一共 [segments] 段，每段 [segmentSize] 字节、
/// [seconds] 秒
({Uint8List data, int start}) dashFile({
  required int segments,
  required int segmentSize,
  double seconds = 5,
  int startTime = 0,
  int version = 0,
  int seed = 1,
}) {
  const timescale = 16000;
  final builder = BytesBuilder();
  void add(int bytes, int value) {
    final data = ByteData(8)..setUint64(0, value);
    builder.add(Uint8List.sublistView(data, 8 - bytes));
  }

  void addBox(String type, int size) {
    add(4, size);
    builder.add(type.codeUnits);
  }

  addBox('ftyp', 32);
  builder.add(Uint8List(24));
  addBox('moov', 900);
  builder.add(Uint8List(892));
  final timeBytes = version == 0 ? 4 : 8;
  addBox('sidx', 24 + timeBytes * 2 + segments * 12);
  add(1, version);
  add(3, 0);
  add(4, 1); // 哪一路
  add(4, timescale);
  add(timeBytes, startTime);
  add(timeBytes, 0); // 隔多少字节开始
  add(2, 0);
  add(2, segments);
  for (int i = 0; i < segments; i++) {
    add(4, segmentSize);
    add(4, (seconds * timescale).round());
    add(4, 0x90000000);
  }
  final start = builder.length;
  builder.add(randomBytes(segments * segmentSize, seed));
  return (data: builder.takeBytes(), start: start);
}
