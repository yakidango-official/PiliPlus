import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:PiliPlus/tcp/live.dart';
import 'package:flutter_test/flutter_test.dart';

Uint8List _packet(int operation, Object body) {
  final data = utf8.encode(jsonEncode(body));
  return (BytesBuilder()
        ..add(
          PackageHeader(
            protocolVer: 1,
            operationCode: operation,
            seq: 1,
          ).toBytes(data.length),
        )
        ..add(data))
      .toBytes();
}

/// 假的弹幕服务器
class _Server {
  _Server._(this._server) {
    _server.listen((request) async {
      connectedAt.add(DateTime.now());
      final socket = await WebSocketTransformer.upgrade(request);
      sockets.add(socket);
      socket.listen((data) {
        final header = PackageHeaderRes.fromBytesData(data as Uint8List)!;
        if (header.operationCode == 7) {
          auths.add(jsonDecode(utf8.decode(data.sublist(16))));
          socket.add(_packet(8, const {'code': 0}));
        }
      });
    });
  }

  static Future<_Server> start() async =>
      _Server._(await HttpServer.bind(InternetAddress.loopbackIPv4, 0));

  final HttpServer _server;
  final connectedAt = <DateTime>[];
  final sockets = <WebSocket>[];
  final auths = <dynamic>[];

  String get url => 'ws://127.0.0.1:${_server.port}/sub';

  void send(Object message) => sockets.last.add(_packet(5, message));
  Future<void> close() => _server.close(force: true);
}

Future<void> _until(bool Function() test) async {
  final watch = Stopwatch()..start();
  while (!test()) {
    if (watch.elapsed > const Duration(seconds: 10)) fail('等待超时');
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
}

void main() {
  late _Server a;
  late _Server b;
  late LiveMessageStream stream;
  final received = <Object?>[];

  setUp(() async {
    a = await _Server.start();
    b = await _Server.start();
    received.clear();
    stream = LiveMessageStream(
      streamToken: 'token',
      roomId: 1,
      uid: 0,
      servers: [a.url, b.url],
    )..addEventListener((obj) => received.add(obj['cmd']));
    await stream.init();
    await _until(() => a.auths.isNotEmpty);
  });

  tearDown(() async {
    stream.close();
    await a.close();
    await b.close();
  });

  test('断开后等 2 秒换下一个服务器，之后照常收消息', () async {
    a.send(const {'cmd': 'A'});
    await _until(() => received.contains('A'));

    final closedAt = DateTime.now();
    await a.sockets.last.close();
    await _until(() => b.auths.isNotEmpty);
    final wait = b.connectedAt.single.difference(closedAt).inMilliseconds;
    expect(wait, inInclusiveRange(1900, 2900));
    expect(b.auths, a.auths);
    b.send(const {'cmd': 'B'});
    await _until(() => received.contains('B'));
    expect(received.where((e) => e != null), ['A', 'B']);
    expect(a.sockets, hasLength(1));
  });

  test('关闭后不再重连', () async {
    await a.sockets.last.close();
    await Future<void>.delayed(const Duration(milliseconds: 100));
    stream.close();
    await Future<void>.delayed(const Duration(milliseconds: 2500));
    expect(a.sockets.length + b.sockets.length, 1);
  });

  test('网络切换后立即重连，只保留一个连接', () async {
    stream
      ..onNetworkSwitched()
      ..onNetworkSwitched();
    await _until(() => a.auths.length == 2);
    await Future<void>.delayed(const Duration(milliseconds: 300));
    a.send(const {'cmd': 'A'});
    await _until(() => received.contains('A'));
    expect(received.where((e) => e == 'A'), hasLength(1));
    expect(a.auths, hasLength(2));
    expect(
      a.sockets.where((e) => e.readyState == WebSocket.open),
      hasLength(1),
    );
    expect(b.sockets, isEmpty);
  });
}
