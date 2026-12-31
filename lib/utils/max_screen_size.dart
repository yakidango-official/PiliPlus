import 'dart:io' show Platform;

import 'package:PiliPlus/utils/android/android_helper.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:flutter/widgets.dart' show WidgetsBinding;

abstract final class MaxScreenSize {
  /// 屏幕的宽高各有多少像素，不知道时为 null
  static (int, int)? pixels;

  static void init() {
    _initScreenSize();
    if (AndroidHelper.isFoldable) {
      final func = Runnable.implement($Runnable(run: _initScreenSize));
      AndroidHelper$ToDart.onConfigurationChanged = func;
      func.release();
    }
  }

  static void _initScreenSize() {
    pixels = PiliAndroidHelper.maxScreenSize() ?? pixels;
  }

  static bool isWindowMode({required num width, required num height}) {
    if (!Platform.isAndroid) return false;
    final pixels = MaxScreenSize.pixels;
    if (pixels == null) return true;
    final ratio =
        WidgetsBinding.instance.platformDispatcher.views.first.devicePixelRatio;
    final maxWidth = (pixels.$1 / ratio).round();
    final maxHeight = (pixels.$2 / ratio).round();
    width = width.round();
    height = height.round();
    final hasWidthMatch = width == maxWidth || width == maxHeight;
    final hasHeightMatch = height == maxWidth || height == maxHeight;
    return !(hasWidthMatch && hasHeightMatch);
  }
}
