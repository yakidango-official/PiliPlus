// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:isolate';

import 'package:PiliPlus/services/cdn_source/cdn_fetcher.dart';
import 'package:PiliPlus/services/cdn_source/cdn_stream.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:ffi/ffi.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:media_kit/src/player/native/core/native_library.dart';

export 'package:PiliPlus/services/cdn_source/cdn_fetcher.dart' show CdnTrack;

typedef _AddProtocol<T> = T Function(
  Pointer mpv,
  Pointer<Utf8> protocol,
  Pointer userData,
  Pointer<NativeFunction<CdnStreamOpen>> open,
);

/// 重新请求 playurl，返回同样的各路流，顺序与 [CdnSource.open] 的 tracks 一致
typedef CdnRenew = Future<List<CdnTrack>?> Function();

/// 在线点播的数据源：播放器打开的是 cdn:// 地址，数据由 [CdnFetcher] 取来交给它。
///
/// 取数据在单独的 isolate：视频数据是大量小块，不宜都经过 UI isolate。
abstract final class CdnSource {
  static final _sessions = <int, CdnSession>{};
  static int _lastId = 0;
  static Future<void>? _starting;
  static SendPort? _isolate;
  static late Pointer<NativeFunction<CdnStreamOpen>> _streamOpen;

  /// 启动失败时 [open] 返回 null，由调用方直连
  static Future<void> ensureStarted() => _starting ??= _start();

  static bool get isStarted => _isolate != null;

  static Future<void> _start() async {
    final receivePort = ReceivePort();
    try {
      _streamOpen = cdnStreamOpen;
      await Isolate.spawn(
        _run,
        (receivePort.sendPort, kDebugMode || Pref.badCertificateCallback),
        errorsAreFatal: false,
        debugName: 'cdn_source',
      );
    } catch (e, s) {
      receivePort.close();
      _starting = null;
      Utils.reportError(e, s);
      return;
    }
    final started = Completer<SendPort>();
    receivePort.listen((message) {
      switch (message) {
        case final int id:
          _renew(id);
        case (final int id, final int index, final String url):
          _sessions[id]?._sources[index] = url;
        case final SendPort isolate:
          started.complete(isolate);
      }
    });
    final isolate = _isolate = await started.future;
    ConnectivityUtils.onSwitched.listen(
      (_) => isolate.send(const _NetworkChanged()),
    );
  }

  /// 登记一次 playurl 请求得到的各路流。没能启动时返回 null
  static CdnSession? open(
    List<CdnTrack> tracks, {
    required CdnRenew onRenew,
  }) {
    final isolate = _isolate;
    if (isolate == null) return null;
    final id = ++_lastId;
    isolate.send(_Open(id, tracks));
    return _sessions[id] = CdnSession._(
      id,
      tracks,
      [
        for (int i = 0; i < tracks.length; i++)
          'cdn://${isolate.nativePort}/$id/$i',
      ],
      [for (final track in tracks) track.urls.firstOrNull ?? ''],
      onRenew,
    );
  }

  /// 提前取各路流的开头，之后 [open] 同一个文件时接着用，见 [CdnFetcher.preload]。
  /// 返回的函数用于放弃
  static void Function()? preload(
    List<CdnTrack> tracks, {
    Duration length = Duration.zero,
    bool whenIdle = false,
  }) {
    final isolate = _isolate;
    if (isolate == null) return null;
    final id = ++_lastId;
    isolate.send(_Preload(id, tracks, length, whenIdle));
    return () => isolate.send(_Close(id));
  }

  static final _addProtocol = DynamicLibrary.open(NativeLibrary.path)
      .lookupFunction<_AddProtocol<Int>, _AddProtocol<int>>(
        'mpv_stream_cb_add_ro',
      );

  /// 让 [mpv] 认识 cdn:// 地址，打开 [CdnSession.urls] 之前调用。
  /// 已经认识时会返回错误，没有影响
  static void attach(Pointer mpv) {
    if (_isolate == null) return;
    final protocol = 'cdn'.toNativeUtf8();
    _addProtocol(mpv, protocol, NativeApi.postCObject, _streamOpen);
    malloc.free(protocol);
  }

  /// [CdnSession.urls] 里的地址，在 EDL 里时连同前面的长度
  static final _url = RegExp(r'(%\d+%)?cdn://\d+/(\d+)/(\d+)');

  /// 把 [text] 里的 cdn:// 地址换成实际在用的 CDN 地址，用于显示和记录
  static String restoreUrls(String text) =>
      text.replaceAllMapped(_url, (match) {
        final sources = _sessions[int.parse(match[2]!)]?._sources;
        if (sources == null) return match[0]!;
        final url = sources[int.parse(match[3]!)];
        return match[1] == null ? url : '%${url.length}%$url';
      });

  static Future<void> _renew(int id) async {
    List<CdnTrack>? tracks;
    try {
      tracks = await _sessions[id]?._onRenew();
    } catch (e, s) {
      Utils.reportError(e, s);
    }
    _isolate!.send(_Renewed(id, tracks));
  }

  /// 取数据的 isolate
  static void _run((SendPort, bool) args) {
    final (sendPort, allowBadCertificate) = args;
    final renewing = <int, Completer<List<CdnTrack>?>>{};
    final fetcher = CdnFetcher(
      createClient: () {
        final client = HttpClient()
          ..connectionTimeout = const Duration(seconds: 3)
          // 音频十几秒才取一片，留住连接
          ..idleTimeout = const Duration(minutes: 1)
          ..autoUncompress = false;
        if (allowBadCertificate) {
          client.badCertificateCallback = (_, _, _) => true;
        }
        return client;
      },
      onRenew: (id) {
        sendPort.send(id);
        return (renewing[id] = Completer()).future;
      },
      onSource: (id, index, url) => sendPort.send((id, index, url)),
    );
    final streams = CdnStreams(fetcher);
    final receivePort = ReceivePort()
      ..listen((message) {
        switch (message) {
          case _Preload(:final id, :final tracks):
            fetcher.preload(
              id,
              tracks,
              length: message.length,
              whenIdle: message.whenIdle,
            );
          case _Open(:final id, :final tracks):
            fetcher.open(id, tracks);
          case _Prepare(:final id):
            fetcher.prepare(id);
          case _Close(:final id):
            fetcher.close(id);
          case _Renewed(:final id, :final tracks):
            renewing.remove(id)?.complete(tracks);
          case _NetworkChanged():
            fetcher.onNetworkChanged();
          case final List<Object?> event:
            streams.onEvent(event);
        }
      });
    sendPort.send(receivePort.sendPort);
  }
}

/// 一组登记过的流
class CdnSession {
  CdnSession._(
    this._id,
    this._tracks,
    this.urls,
    this._sources,
    this._onRenew,
  );

  final int _id;
  final List<CdnTrack> _tracks;

  /// 交给播放器的地址，与登记的各路流一一对应
  final List<String> urls;

  /// 各路流实际在用的 CDN 地址
  final List<String> _sources;

  final CdnRenew _onRenew;

  /// 各路流是哪个文件，地址不同也可能是同一个
  List<String?> get files => [for (final track in _tracks) track.file];

  /// 播放器马上要打开 [urls]，见 [CdnFetcher.prepare]
  void prepare() => CdnSource._isolate!.send(_Prepare(_id));

  void close() {
    CdnSource._sessions.remove(_id);
    CdnSource._isolate!.send(_Close(_id));
  }
}

class _Open {
  const _Open(this.id, this.tracks);

  final int id;
  final List<CdnTrack> tracks;
}

class _Preload extends _Open {
  const _Preload(super.id, super.tracks, this.length, this.whenIdle);

  final Duration length;
  final bool whenIdle;
}

class _Prepare {
  const _Prepare(this.id);

  final int id;
}

class _Close {
  const _Close(this.id);

  final int id;
}

class _Renewed {
  const _Renewed(this.id, this.tracks);

  final int id;
  final List<CdnTrack>? tracks;
}

class _NetworkChanged {
  const _NetworkChanged();
}
