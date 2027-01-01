import 'dart:io' show Platform;

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_range.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/darwin/video_helper.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:flutter/foundation.dart'
    show kDebugMode, debugPrint, visibleForTesting;

/// 设备能播放的格式，用 playurl 的 `fnval` 表示。
///
/// playurl 仍取全部的格式：播不了的留给用户手动选，自动选时跳过
abstract final class VideoSupport {
  static const _hevc = 4;
  static const _hdr = 64;
  static const _fourK = 128;
  static const _dolbyVision = 512;
  static const _eightK = 1024;
  static const _av1 = 2048;

  /// 各画质需要的格式。1080P 及以下没有要求
  static final _formats = {
    VideoQuality.hdrVivid.code: _hdr,
    VideoQuality.super8k.code: _eightK,
    VideoQuality.dolbyVision.code: _dolbyVision,
    VideoQuality.hdr.code: _hdr,
    VideoQuality.super4K.code: _fourK,
  };

  /// Windows 和 Linux 不判断，为 null
  @visibleForTesting
  static int? device = _query();

  static int? _query() {
    try {
      if (Platform.isAndroid) return AndroidHelper.fnval();
      if (PlatformUtils.isDarwin) {
        // 16 是 DASH，256 是杜比全景声。系统没有接口可查解码器支持的尺寸，4K、8K 不限制
        return 16 |
            256 |
            _fourK |
            _eightK |
            (DarwinVideoHelper.hasHardwareDecoder('hvc1') ? _hevc : 0) |
            (DarwinVideoHelper.hasHardwareDecoder('av01') ? _av1 : 0) |
            (DarwinVideoHelper.isHdrSupported ? _hdr | _dolbyVision : 0);
      }
    } catch (e) {
      if (kDebugMode) debugPrint('VideoSupport: $e');
    }
    return null;
  }

  /// 关了硬解时与硬件解码器无关，也不判断
  static int? get _current => device != null && Pref.enableHA ? device : null;

  /// 设置的画质为 [limit] 时要请求的格式，没有判断时是全部
  static int fnval(int limit) =>
      (_current ?? 4048) & ~(isHdr(limit) ? 0 : _hdr | _dolbyVision);

  /// 包括杜比视界
  static bool isHdr(int quality) => switch (_formats[quality]) {
    _hdr || _dolbyVision => true,
    _ => false,
  };

  /// 屏幕和解码器能不能显示 HDR
  static bool get hasHdrScreen => (_current ?? 0) & _hdr != 0;

  /// 屏幕和解码器能不能显示杜比视界
  static bool get hasDolbyVisionScreen => (_current ?? 0) & _dolbyVision != 0;

  static bool get hasHevcDecoder => (_current ?? 0) & _hevc != 0;

  /// 系统从 Android 10 起才能自己建画布
  @visibleForTesting
  static bool hasSurfaceControl =
      Platform.isAndroid && DeviceUtils.sdkInt >= 29;

  /// HDR 的画面能不能由解码器直接输出到屏幕。解码后要先复制出来的不行。
  /// 不能时由播放器转成普通的
  static bool get hasHdrOutput =>
      hasSurfaceControl &&
      hasHdrScreen &&
      !RegExp('^(no|[^,]*-copy)(,|\$)').hasMatch(Pref.hardwareDecoding);

  /// 显示出来的颜色对不对。普通的 HDR 在屏幕不支持时由播放器转成普通的画面
  static bool canShow(VideoRange range) =>
      range != .dolbyVision5 || hasHdrOutput && hasDolbyVisionScreen;

  /// 解码 HEVC 的中途能不能改变画面的大小，最大到 [width]x[height]。
  /// 软件解码、其他平台的都可以
  static bool canResizeHevc(int width, int height) =>
      !Platform.isAndroid ||
      !Pref.enableHA ||
      AndroidHelper.canResizeHevc(width, height);

  /// 设置的画质为 [limit] 时，能不能自动选画质为 [quality]、编码为 [codecid] 的流。
  /// HDR 的换了显示方式，亮度也不同，不支持时还会转成普通的画面，不比 4K 好，
  /// 所以只在设置的就是 HDR 时选
  static bool canSelect(int quality, int limit, [int? codecid]) =>
      (!isHdr(quality) || isHdr(limit)) && canPlay(quality, codecid);

  /// 能不能播放画质为 [quality]、编码为 [codecid] 的流
  static bool canPlay(int quality, [int? codecid]) {
    final fnval = _current;
    final format = _formats[quality];
    if (fnval == null || format == null) return true;
    final codec = switch (codecid) {
      12 => _hevc,
      13 => _av1,
      _ => 0,
    };
    return fnval & (format | codec) == format | codec;
  }
}
