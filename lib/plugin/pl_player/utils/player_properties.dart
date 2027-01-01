import 'dart:async' show Completer;
import 'dart:ffi';

import 'package:flutter/foundation.dart' show VoidCallback;
import 'package:media_kit/ffi/ffi.dart';
import 'package:media_kit/generated/libmpv/bindings.dart';
import 'package:media_kit/media_kit.dart';

/// 播放器几个属性现在的值，由它在变化时通知，读的时候不用等它。
///
/// [NativePlayer.getProperty] 要等播放器空下来才返回。它正在等解码器时，界面会跟着停住；
/// 解码器一直解不出画面时，界面就再也不动了
class PlayerProperties {
  /// [_onChanged] 在有属性变化时调用
  PlayerProperties(NativePlayer player, this._onChanged)
    : _client = _mpv.mpv_create_weak_client(player.ctx, nullptr) {
    _mpv.mpv_set_wakeup_callback(_client, _wakeup.nativeFunction, nullptr);
  }

  static final _mpv = NativePlayer.mpv;

  /// 连着 [NativePlayer.ctx] 的播放器，事件另外收一份
  final Pointer<mpv_handle> _client;
  final VoidCallback _onChanged;
  late final _wakeup = NativeCallable<Void Function(Pointer<Void>)>.listener(
    _readEvents,
  );
  final _values = <String, String>{};
  Completer<void>? _restarted;
  bool _isClosed = false;

  /// [name] 现在的值，格式同 [NativePlayer.getProperty]。还没有通知过时为空
  String operator [](String name) => _values[name] ?? '';

  /// 开始关注 [name]。已经关注时重新开始，之前的值不再有
  void observe(String name) {
    unobserve(name);
    final ptr = name.toNativeUtf8();
    _mpv.mpv_observe_property(
      _client,
      name.hashCode,
      ptr,
      mpv_format.MPV_FORMAT_STRING,
    );
    calloc.free(ptr);
  }

  void unobserve(String name) {
    _mpv.mpv_unobserve_property(_client, name.hashCode);
    _values.remove(name);
  }

  /// 下一次打开、跳转、换输出后有了画面时完成
  Future<void> get nextRestart => (_restarted ??= Completer<void>()).future;

  void _readEvents(Pointer<Void> _) {
    // 关闭之前发出的，可能之后才到
    if (_isClosed) return;
    var isChanged = false;
    while (true) {
      final event = _mpv.mpv_wait_event(_client, 0).ref;
      switch (event.event_id) {
        case mpv_event_id.MPV_EVENT_NONE:
          // 同时变化的都读到以后再通知
          if (isChanged) _onChanged();
          return;
        case mpv_event_id.MPV_EVENT_PLAYBACK_RESTART:
          _restarted?.complete();
          _restarted = null;
        case mpv_event_id.MPV_EVENT_PROPERTY_CHANGE:
          final property = event.data.cast<mpv_event_property>().ref;
          _values[property.name
              .toDartString()] = property.format == mpv_format.MPV_FORMAT_STRING
              ? property.data.cast<Pointer<Uint8>>().value.toDartString()
              : '';
          isChanged = true;
      }
    }
  }

  void close() {
    _isClosed = true;
    _mpv
      ..mpv_set_wakeup_callback(_client, nullptr, nullptr)
      ..mpv_destroy(_client);
    _wakeup.close();
  }
}
