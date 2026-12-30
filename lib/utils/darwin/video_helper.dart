import 'dart:ffi';

import 'package:ffi/ffi.dart';

/// iOS 和 macOS 的解码、显示能力
abstract final class DarwinVideoHelper {
  static const _frameworks = '/System/Library/Frameworks';

  /// VideoToolbox 的 `VTIsHardwareDecodeSupported`，[codec] 如 `hvc1`
  static bool hasHardwareDecoder(String codec) {
    final isSupported =
        DynamicLibrary.open(
          '$_frameworks/VideoToolbox.framework/VideoToolbox',
        ).lookupFunction<Bool Function(Uint32), bool Function(int)>(
          'VTIsHardwareDecodeSupported',
        );
    return isSupported(codec.codeUnits.fold(0, (code, e) => code << 8 | e));
  }

  /// `AVPlayer.eligibleForHDRPlayback`，包括杜比视界
  static bool get isHdrSupported {
    final lib = DynamicLibrary.open(
      '$_frameworks/AVFoundation.framework/AVFoundation',
    );
    final getClass = lib
        .lookupFunction<
          Pointer Function(Pointer<Utf8>),
          Pointer Function(Pointer<Utf8>)
        >('objc_getClass');
    final getSelector = lib
        .lookupFunction<
          Pointer Function(Pointer<Utf8>),
          Pointer Function(Pointer<Utf8>)
        >('sel_registerName');
    final send = lib
        .lookupFunction<
          Bool Function(Pointer, Pointer),
          bool Function(Pointer, Pointer)
        >('objc_msgSend');
    return using(
      (arena) => send(
        getClass('AVPlayer'.toNativeUtf8(allocator: arena)),
        getSelector('eligibleForHDRPlayback'.toNativeUtf8(allocator: arena)),
      ),
    );
  }
}
