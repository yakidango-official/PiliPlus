import 'dart:io';

import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/services/audio_handler.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:audio_service/audio_service.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory dir;
  setUpAll(() async {
    dir = await Directory.systemTemp.createTemp('piliplus-session-test-');
    Hive.init(dir.path);
    GStorage.setting = await Hive.openBox('setting');
  });
  tearDownAll(() async {
    await Hive.close();
    await dir.delete(recursive: true);
  });

  (bool, AudioProcessingState) report(PlayerStatus status, bool isBuffering) {
    final handler = VideoPlayerServiceHandler()
      ..onVideoDetailChange(VideoDetailData(title: 'title'), 1, 'tag')
      ..onUpdateState(status, isBuffering, false, position: .zero, speed: 1);
    final state = handler.playbackState.value;
    return (state.playing, state.processingState);
  }

  test('a video paused while loading is not reported as playing', () {
    expect(report(.playing, true), (true, AudioProcessingState.buffering));
    expect(report(.playing, false), (true, AudioProcessingState.ready));
    expect(report(.paused, true), (false, AudioProcessingState.ready));
    expect(report(.paused, false), (false, AudioProcessingState.ready));
    expect(report(.completed, false), (false, AudioProcessingState.completed));
  });
}
