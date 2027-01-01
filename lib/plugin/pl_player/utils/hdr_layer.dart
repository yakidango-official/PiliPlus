import 'dart:async' show Completer;
import 'dart:ffi' show Pointer;
import 'dart:io' show Platform;
import 'dart:ui' as ui;

import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:flutter/foundation.dart';
import 'package:get/get.dart';
import 'package:jni/jni.dart';

/// Android 上 HDR 画面单独用的一层，见 VideoLayer.java。
///
/// 画进 Flutter 纹理的画面要先由播放器转成普通的，HDR 也就没有了。
/// 由解码器直接输出到界面下面单独的一层，屏幕才会按 HDR 显示
class HdrLayer {
  /// 系统从 Android 10 起才能自己建画布
  static bool get isSupported =>
      Platform.isAndroid &&
      DeviceUtils.sdkInt >= 29 &&
      VideoSupport.hasHdrScreen;

  /// 有没有这一层。有时，界面上画面的位置要留空，见 [HdrHole]
  final isShown = false.obs;

  /// 这一层和它的画布。播放器只记着画布的指针，所以用完之前要一直拿着
  (VideoLayer, Surface)? _layer;

  /// 去掉了，但是播放器可能还在用的
  final _hidden = <(VideoLayer, Surface)>[];

  /// 等界面盖住以后去掉
  bool _isLeaving = false;

  /// 解码器输出到的画布
  Surface? get surface => _layer?.$2;

  static void _call(ValueChanged<Runnable> method, VoidCallback callback) {
    final func = Runnable.implement($Runnable(run: callback));
    method(func);
    func.release();
  }

  /// 新建一层，代替之前的。画面的大小是 [width]x[height]
  void show(int width, int height) {
    final layer = VideoLayer.show(
      ui.PlatformDispatcher.instance.engineId!,
      width,
      height,
    );
    _replace(layer == null ? null : (layer, layer.surface));
  }

  /// 已经有一层时接着用
  void prepare(int width, int height) {
    if (_layer == null || _isLeaving) show(width, height);
  }

  void hide() {
    if (_layer == null) return;
    VideoLayer.hide();
    _replace(null);
  }

  void _replace((VideoLayer, Surface)? layer) {
    if (_layer case final old?) _hidden.add(old);
    _layer = layer;
    _isLeaving = false;
    isShown.value = layer != null;
  }

  /// 播放器已经不用这一层了。等界面盖住以后去掉，中途不会黑
  void leave() {
    if (_layer == null || _isLeaving) return;
    _isLeaving = true;
    _call(_layer!.$1.whenCovered, () {
      hide();
      release();
    });
  }

  /// 播放器已经不用去掉的那些了
  void release() {
    for (final (layer, surface) in _hidden) {
      surface.release();
      layer
        ..destroy()
        ..release();
    }
    _hidden.clear();
  }

  /// 有了画面后调用 [callback]
  void whenDrawn(VoidCallback callback) =>
      _call(_layer!.$1.whenDrawn, callback);

  static ui.Rect? _bounds;

  /// 移到界面上的 [bounds]，单位是像素
  static void moveTo(ui.Rect bounds) {
    if (bounds == _bounds) return;
    _bounds = bounds;
    // 不足一个像素的也要盖住
    VideoLayer.setBounds(
      bounds.left.floor(),
      bounds.top.floor(),
      bounds.right.ceil(),
      bounds.bottom.ceil(),
    );
  }

  /// 现在的画面，转成了普通的，缩放到 [width]x[height]。没能取到时为 null
  Future<ui.Image?> capture(int width, int height) async {
    final layer = _layer?.$1;
    if (layer == null) return null;
    final buffer = JByteBuffer.allocateDirect(width * height * 4);
    final captured = Completer<void>();
    _call(
      (func) => layer.capture(width, height, buffer, func),
      captured.complete,
    );
    await captured.future;
    if (buffer.position == 0) return null;
    final image = Completer<ui.Image>();
    ui.decodeImageFromPixels(
      buffer.asUint8List(releaseOriginal: true),
      width,
      height,
      .rgba8888,
      image.complete,
    );
    return image.future;
  }

  /// 把 [wid] 的画布清空成透明的
  static void clear(String wid) {
    // ignore: invalid_use_of_internal_member
    final ref = Jni.env.NewGlobalRef(Pointer.fromAddress(int.parse(wid)));
    final surface = JObject.fromReference(JGlobalReference(ref)) as Surface;
    VideoLayer.clear(surface);
    surface.release();
  }
}

extension SurfaceExt on Surface {
  /// 给播放器的 wid 用
  // ignore: invalid_use_of_internal_member
  String get wid => '${reference.pointer.address}';
}
