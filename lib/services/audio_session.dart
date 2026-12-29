import 'dart:io' show Platform;

import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:audio_session/audio_session.dart';

class AudioSessionHandler {
  late AudioSession _session;

  /// 播放时被打断的方式，没有被打断是 null
  AudioInterruptionType? _interruption;

  /// 被来电、语音消息等暂时打断，结束后会自动继续
  bool get willResume => _interruption == .pause;

  /// 同 [willResume]，加上 iOS 的打断：结束时才说明能不能继续
  bool get mayResume => willResume || (Platform.isIOS && _interruption != null);

  Future<bool> setActive(bool active) {
    cancelResume();
    return _session.setActive(active);
  }

  /// 已经继续播放，或者打断期间用户暂停、离开了播放页
  void cancelResume() => _setInterruption(null);

  void _setInterruption(AudioInterruptionType? type) {
    final willResume = this.willResume;
    _interruption = type;
    // 播放器本来就停着，不会再通知
    if (willResume && !this.willResume) {
      videoPlayerServiceHandler?.refreshState();
    }
  }

  AudioSessionHandler() {
    initSession();
  }

  Future<void> initSession() async {
    _session = await AudioSession.instance;
    _session.configure(const AudioSessionConfiguration.music());

    _session.interruptionEventStream.listen(_onInterrupted);

    // 耳机拔出暂停
    _session.becomingNoisyEventStream.listen((_) {
      videoPlayerServiceHandler?.onPause?.call() ??
          PlPlayerController.pauseIfExists();
    });
  }

  void _onInterrupted(AudioInterruptionEvent event) {
    if (event.begin) {
      final player = PlPlayerController.instance;
      switch (event.type) {
        case .duck:
          if (player != null && player.playerStatus.isPlaying) {
            player.setVolume(player.volume.value * 0.5, showIndicator: false);
          }
        case .pause:
        case .unknown:
          // 暂时被打断后，又被别的应用一直占用
          if (willResume) _setInterruption(event.type);
          final isAudioPlaying = videoPlayerServiceHandler?.isPlaying;
          if (isAudioPlaying != null) {
            if (isAudioPlaying()) {
              _setInterruption(event.type);
              videoPlayerServiceHandler?.onPause?.call(isInterrupt: true);
            }
          } else if (player != null && player.playerStatus.isPlaying) {
            _setInterruption(event.type);
            player.pause(isInterrupt: true);
          }
      }
    } else {
      switch (event.type) {
        case .duck:
          final player = PlPlayerController.instance;
          player?.setVolume(player.volume.value * 2, showIndicator: false);
        case .pause:
          if (_interruption != null) {
            videoPlayerServiceHandler?.onPlay?.call() ??
                PlPlayerController.instance?.resumeFromInterrupt();
          }
        case .unknown:
          cancelResume();
      }
    }
  }
}
