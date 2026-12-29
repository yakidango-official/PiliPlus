import 'dart:io' show Platform;

import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:connectivity_plus/connectivity_plus.dart';
import 'package:flutter/foundation.dart' show listEquals;
import 'package:nm/nm.dart';

abstract final class ConnectivityUtils {
  /// 换到另一个网络，或断网后恢复；断网时不触发
  static final Stream<void> onSwitched = _watch()
      .handleError((_) {})
      .asBroadcastStream();

  static List<ConnectivityResult>? _current;

  static Stream<void> _watch() async* {
    final connectivity = Connectivity();
    _current = await connectivity.checkConnectivity();
    await for (final value in connectivity.onConnectivityChanged) {
      if (listEquals(_current, value)) continue;
      _current = value;
      if (!value.contains(ConnectivityResult.none)) yield null;
    }
  }

  /// 同 [isWiFi]，不用等。监听过 [onSwitched] 才知道，Linux 上总是不知道
  static bool? get isWiFiNow => PlatformUtils.isMobile
      ? _current?.contains(ConnectivityResult.wifi)
      : null;

  static Future<bool> get isWiFi async {
    try {
      if (Platform.isLinux) {
        final client = NetworkManagerClient();
        try {
          await client.connect();
          return switch (client.metered) {
            NetworkManagerMetered.yes ||
            NetworkManagerMetered.guessYes => false,
            _ => true,
          };
        } finally {
          await client.close();
        }
      }
      return PlatformUtils.isMobile &&
          (await Connectivity().checkConnectivity()).contains(
            ConnectivityResult.wifi,
          );
    } catch (_) {
      return true;
    }
  }
}
