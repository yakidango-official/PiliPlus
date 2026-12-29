import 'dart:async';
import 'dart:ffi';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/cdn_fetcher.dart';

typedef CdnStreamOpen = Int Function(
  Pointer<Void> postCObject,
  Pointer<Char> url,
  Pointer info,
);

@Native<CdnStreamOpen>(symbol: 'cdn_stream_open')
external int _open(Pointer<Void> postCObject, Pointer<Char> url, Pointer info);

@Native<Void Function(Int64, Int64, Int64, Pointer<Uint8>, Int64)>(
  symbol: 'cdn_stream_write',
  isLeaf: true,
)
external void _write(
  int id,
  int seeks,
  int size,
  Pointer<Uint8> data,
  int length,
);

@Native<Void Function(Int64, Int64)>(symbol: 'cdn_stream_end', isLeaf: true)
external void _end(int id, int seeks);

@Native<Bool Function(Int64, Int64)>(
  symbol: 'cdn_stream_wait_empty',
  isLeaf: true,
)
external bool _waitEmpty(int id, int seeks);

/// mpv 打开 cdn:// 地址时调用的函数，见 mpv_stream_cb_add_ro
Pointer<NativeFunction<CdnStreamOpen>> get cdnStreamOpen =>
    Native.addressOf(_open);

/// mpv 打开的各个 cdn:// 地址：接收 src/cdn_stream.c 的消息，把 [CdnFetcher] 取到的数据写给它
class CdnStreams {
  CdnStreams(this._fetcher);

  final CdnFetcher _fetcher;
  final _streams = <int, _Stream>{};

  /// 格式见 src/cdn_stream.c
  void onEvent(List<Object?> event) {
    switch (event) {
      case [_Event.open, final int id, _, final String url]:
        final [..., session, index] = url.split('/');
        final serve = _fetcher.openTrack(int.parse(session), int.parse(index));
        _streams[id] = _Stream(id, serve)..start(0, 0);
      case [_Event.seek, final int id, final int seeks, final int position]:
        _streams[id]!.start(seeks, position);
      case [_Event.empty, final int id, _, _]:
        _streams[id]!._reader!._onEmpty();
      case [_Event.close, final int id, _, _]:
        _streams.remove(id)!._reader!.close();
    }
  }
}

abstract final class _Event {
  static const open = 0;
  static const seek = 1;
  static const empty = 2;
  static const close = 3;
}

class _Stream {
  _Stream(this._id, this._serve);

  final int _id;

  /// 会话已经关闭时为 null
  final CdnServe? _serve;
  _Reader? _reader;

  void start(int seeks, int position) {
    final previous = _reader?..close();
    final reader = _reader = _Reader(_id, seeks, previous?.size ?? 0);
    if (_serve case final serve?) {
      serve(reader, position);
    } else {
      reader.end();
    }
  }
}

class _Reader extends CdnReader {
  _Reader(this._id, this._seeks, super.size);

  final int _id;

  /// seek 的次数。mpv 又 seek 过时，写入的数据会被丢弃
  final int _seeks;
  Completer<void>? _emptied;

  @override
  void add(List<int> data) {
    final bytes = data is Uint8List ? data : Uint8List.fromList(data);
    _write(_id, _seeks, size, bytes.address, bytes.length);
  }

  @override
  Future<void> flush() async {
    if (_waitEmpty(_id, _seeks)) await (_emptied = Completer()).future;
  }

  @override
  void end() => _end(_id, _seeks);

  void _onEmpty() => _emptied!.complete();
}
