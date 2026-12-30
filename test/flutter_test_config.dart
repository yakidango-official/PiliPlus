import 'dart:async';

import 'package:PiliPlus/utils/video_support.dart';

Future<void> testExecutable(FutureOr<void> Function() testMain) async {
  // 结果不能随运行测试的电脑变
  VideoSupport.device = null;
  await testMain();
}
