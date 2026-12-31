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

export 'package:PiliPlus/services/cdn_source/cdn_fetcher.dart'
    show CdnAhead, CdnSwitch, CdnTrack;

typedef _AddProtocol<T> = T Function(
  Pointer mpv,
  Pointer<Utf8> protocol,
  Pointer userData,
  Pointer<NativeFunction<CdnStreamOpen>> open,
);

/// 重新请求 playurl，按 [CdnSession.urls] 的顺序返回同样的各路流，没有的为 null
typedef CdnRenew = Future<List<CdnTrack?>?> Function();

/// 在线点播的数据源：播放器打开的是 cdn:// 地址，数据由 [CdnFetcher] 取来交给它。
///
/// 取数据在单独的 isolate：视频数据是大量小块，不宜都经过 UI isolate。
abstract final class CdnSource {
  static final _sessions = <int, CdnSession>{};

  /// 等待结果的 [CdnSession.prepareSwitch]
  static final _switches = <int, Completer<CdnSwitch?>>{};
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
        case (final int id, final int seconds):
          _sessions[id]?._onBuffered?.call(seconds);
        case (final int request, final CdnSwitch? result):
          _switches.remove(request)!.complete(result);
        case final SendPort isolate:
          started.complete(isolate);
      }
    });
    final isolate = _isolate = await started.future;
    ConnectivityUtils.onSwitched.listen(
      (_) => isolate.send(const _NetworkChanged()),
    );
  }

  /// 登记一次 playurl 请求得到的各路流，见 [CdnFetcher.open]。没能启动时返回 null。
  ///
  /// [onBuffered] 的参数是取到了第几秒，给出 [ahead] 时才会调用
  static CdnSession? open(
    List<CdnTrack> tracks, {
    required CdnRenew onRenew,
    CdnAhead? ahead,
    (int, int)? size,
    void Function(int seconds)? onBuffered,
  }) {
    final isolate = _isolate;
    if (isolate == null) return null;
    final id = ++_lastId;
    isolate.send(_Open(id, tracks, ahead, size));
    return _sessions[id] = CdnSession._(
      isolate,
      id,
      tracks,
      onRenew,
      onBuffered,
    );
  }

  /// 提前取各路流的开头，之后 [open] 同一个文件时接着用，见 [CdnFetcher.preload]。
  /// 返回的函数用于放弃
  static void Function()? preload(
    List<CdnTrack> tracks, {
    CdnAhead? ahead,
    bool whenIdle = false,
  }) {
    final isolate = _isolate;
    if (isolate == null) return null;
    final id = ++_lastId;
    isolate.send(_Preload(id, tracks, ahead, whenIdle));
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

  /// [CdnSession.urlOf] 给出的地址，在 EDL 里时连同前面的长度
  static final _url = RegExp(r'(%\d+%)?cdn://\d+/(\d+)/(\d+)');

  /// EDL 里没在播的画面，见 [NetworkSource.videos]
  static final _unused = RegExp(
    r'(!new_stream;)?!no_chapters;!no_clip;!delay_open,media_type=video;%\d+%cdn://[\d/]+;',
  );

  /// 把 [text] 里的 cdn:// 地址换成实际在用的 CDN 地址，用于显示和记录
  static String restoreUrls(String text) =>
      text.replaceAll(_unused, '').replaceAllMapped(_url, (match) {
        final url = _sessions[int.parse(match[2]!)]?._sources.elementAtOrNull(
          int.parse(match[3]!),
        );
        if (url == null) return match[0]!;
        return match[1] == null ? url : '%${url.length}%$url';
      });

  static Future<void> _renew(int id) async {
    List<CdnTrack?>? tracks;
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
    final renewing = <int, Completer<List<CdnTrack?>?>>{};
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
      onBuffered: (id, seconds) => sendPort.send((id, seconds)),
    );
    final streams = CdnStreams(fetcher);
    final receivePort = ReceivePort()
      ..listen((message) {
        switch (message) {
          case _Preload(:final id, :final tracks):
            fetcher.preload(
              id,
              tracks,
              ahead: message.ahead,
              whenIdle: message.whenIdle,
            );
          case _Open(:final id, :final tracks):
            fetcher.open(
              id,
              tracks,
              ahead: message.ahead,
              size: message.size,
            );
          case _Prepare(:final id, :final indexes):
            fetcher.prepare(id, indexes, message.position);
          case _Add(:final id, :final track):
            fetcher.add(id, track);
          case _PrepareSwitch(:final id, :final request):
            fetcher
                .prepareSwitch(
                  id,
                  message.index,
                  position: message.position,
                  rate: message.rate,
                  atOnce: message.atOnce,
                )
                .then((result) => sendPort.send((request, result)));
          case _Switch(:final id, :final index, :final start):
            fetcher.onSwitch(id, index, start: start);
          case _Switched(:final id, :final index):
            fetcher.onSwitched(id, index);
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
    this._isolate,
    this._id,
    List<CdnTrack> tracks,
    this._onRenew,
    this._onBuffered,
  ) : _files = [for (final track in tracks) track.file],
      _sources = [for (final track in tracks) track.urls.firstOrNull ?? ''];

  final SendPort _isolate;
  final int _id;
  final CdnRenew _onRenew;
  final void Function(int seconds)? _onBuffered;

  final List<String?> _files;

  /// 各路流实际在用的 CDN 地址
  final List<String> _sources;

  /// 交给播放器的地址，与登记的各路流一一对应
  List<String> get urls => List.generate(_files.length, urlOf);

  /// 第 [index] 路流的地址，还没登记的也可以先放进播放列表，用到之前 [add] 就行
  String urlOf(int index) => 'cdn://${_isolate.nativePort}/$_id/$index';

  static int _indexOf(String url) => int.parse(url.split('/').last);

  /// [url] 是哪个文件，地址不同的也可能是同一个。不是 [urls] 之一时返回 null
  String? fileOf(String? url) =>
      urls.contains(url) ? _files[_indexOf(url!)] : null;

  /// 多登记一路，播放中换成它时用。返回它的地址
  String add(CdnTrack track) {
    _files.add(track.file);
    _sources.add(track.urls.firstOrNull ?? '');
    _isolate.send(_Add(_id, track));
    return urlOf(_files.length - 1);
  }

  /// 播放器马上要打开 [urls]，从 [position] 开始播，见 [CdnFetcher.prepare]
  void prepare(Iterable<String> urls, Duration position) =>
      _isolate.send(_Prepare(_id, urls.map(_indexOf).toList(), position));

  /// 播放中要换成画面 [url]，提前取要用的部分，返回播到哪里换，
  /// 见 [CdnFetcher.prepareSwitch]
  Future<CdnSwitch?> prepareSwitch(
    String url, {
    required Duration position,
    required double rate,
    required bool atOnce,
  }) {
    final request = ++CdnSource._lastId;
    _isolate.send(
      _PrepareSwitch(
        _id,
        request,
        _indexOf(url),
        position,
        rate,
        atOnce,
      ),
    );
    return (CdnSource._switches[request] = Completer()).future;
  }

  /// 播放器要换成视频 [url]，见 [CdnFetcher.onSwitch]
  void onSwitch(String url, {Duration start = Duration.zero}) =>
      _isolate.send(_Switch(_id, _indexOf(url), start));

  /// 播放器已经换成 [url]，见 [CdnFetcher.onSwitched]
  void onSwitched(String url) => _isolate.send(_Switched(_id, _indexOf(url)));

  void close() {
    CdnSource._sessions.remove(_id);
    _isolate.send(_Close(_id));
  }
}

class _Open {
  const _Open(this.id, this.tracks, this.ahead, this.size);

  final int id;
  final List<CdnTrack> tracks;
  final CdnAhead? ahead;
  final (int, int)? size;
}

class _Preload {
  const _Preload(this.id, this.tracks, this.ahead, this.whenIdle);

  final int id;
  final List<CdnTrack> tracks;
  final CdnAhead? ahead;
  final bool whenIdle;
}

class _Prepare {
  const _Prepare(this.id, this.indexes, this.position);

  final int id;
  final List<int> indexes;
  final Duration position;
}

class _Add {
  const _Add(this.id, this.track);

  final int id;
  final CdnTrack track;
}

class _PrepareSwitch {
  const _PrepareSwitch(
    this.id,
    this.request,
    this.index,
    this.position,
    this.rate,
    this.atOnce,
  );

  final int id;
  final int request;
  final int index;
  final Duration position;
  final double rate;
  final bool atOnce;
}

class _Switch {
  const _Switch(this.id, this.index, this.start);

  final int id;
  final int index;
  final Duration start;
}

class _Switched {
  const _Switched(this.id, this.index);

  final int id;
  final int index;
}

class _Close {
  const _Close(this.id);

  final int id;
}

class _Renewed {
  const _Renewed(this.id, this.tracks);

  final int id;
  final List<CdnTrack?>? tracks;
}

class _NetworkChanged {
  const _NetworkChanged();
}
