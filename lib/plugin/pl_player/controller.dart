import 'dart:async' show Completer, StreamSubscription, Timer;
import 'dart:convert' show ascii, utf8;
import 'dart:io' show Platform;
import 'dart:math' show max, min;
import 'dart:ui' as ui;

import 'package:PiliPlus/common/assets.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/audio_normalization.dart';
import 'package:PiliPlus/models/common/super_resolution_type.dart';
import 'package:PiliPlus/models/common/video/video_range.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/user/danmaku_rule.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/video/video_shot/data.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/double_tap_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/duration.dart';
import 'package:PiliPlus/plugin/pl_player/models/fullscreen_mode.dart';
import 'package:PiliPlus/plugin/pl_player/models/heart_beat_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_repeat.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/plugin/pl_player/models/video_fit_type.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/plugin/pl_player/utils/fullscreen.dart';
import 'package:PiliPlus/plugin/pl_player/utils/hdr_layer.dart';
import 'package:PiliPlus/plugin/pl_player/utils/player_properties.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/screenshot_layout.dart';
import 'package:PiliPlus/services/cdn_source/cdn_source.dart';
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/android/android_helper.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/asset_utils.dart';
import 'package:PiliPlus/utils/desktop/window_controller.dart';
import 'package:PiliPlus/utils/device_utils.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/extension/box_ext.dart';
import 'package:PiliPlus/utils/extension/native_geometry_ext.dart';
import 'package:PiliPlus/utils/extension/num_ext.dart';
import 'package:PiliPlus/utils/feed_back.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/image_utils.dart';
import 'package:PiliPlus/utils/ios/pip_helper.dart';
import 'package:PiliPlus/utils/max_screen_size.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:PiliPlus/utils/video_utils.dart' show playerOptions;
import 'package:archive/archive.dart' show getCrc32;
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show kDebugMode;
import 'package:flutter/services.dart'
    show DeviceOrientation, HapticFeedback, KeyDownEvent, MethodChannel;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart';
import 'package:media_kit_video/media_kit_video.dart';
import 'package:native_device_orientation/native_device_orientation.dart';
import 'package:nativeapi/nativeapi.dart' as nativeapi show Size, Rectangle;
import 'package:path/path.dart' as path;
import 'package:screen_brightness_platform_interface/screen_brightness_platform_interface.dart';
import 'package:wakelock_plus/wakelock_plus.dart';
import 'package:window_manager/window_manager.dart';

typedef PlayCallback = Future<void>? Function();
typedef LiveErrorCallback = void Function({required bool isOpenFailed});
typedef PlayOwner = ({String tag, Type? type});

/// 提前取换画面时要用的部分，返回播到哪里换，见 [CdnFetcher.prepareSwitch]
typedef PrepareVideoSwitch = Future<CdnSwitch?> Function({
  required Duration position,
  required double rate,
  required bool atOnce,
});

/// 播放中换成的画面，见 [PlPlayerController.switchVideo]
class _VideoSwitch {
  _VideoSwitch({
    required this.range,
    required this.prepare,
    required this.onSwitch,
    required this.onSwitched,
    required this.restart,
  });

  final VideoRange range;
  final PrepareVideoSwitch prepare;
  final void Function(Duration start) onSwitch;
  final VoidCallback onSwitched;
  final Future<bool>? Function() restart;

  /// 播到这里就换，之前没有它。还不知道在哪里换时为 null，马上就换时从头到尾都有，为 0
  Duration? start;

  /// 它接在之前的画面的文件里，播放器不用换，见 [CdnSwitch]
  bool isMixed = false;

  final _done = Completer<bool>();
  Future<bool> get done => _done.future;
  void finish(bool isSwitched) {
    if (!_done.isCompleted) _done.complete(isSwitched);
  }
}

/// media_kit 在 Android 上看到画面的大小变了，就把画布也改成那么大，正在画的一帧会错位。
/// 画布已经由 [PlPlayerController._resizeSurface] 定好大小，或者画面在 [HdrLayer] 上时，不让它改
class _VideoConfiguration extends VideoControllerConfiguration {
  const _VideoConfiguration(
    this._hasSurface, {
    super.hwdec,
    super.enableHardwareAcceleration,
    super.androidAttachSurfaceAfterVideoParameters,
  });

  final ValueGetter<bool> _hasSurface;

  /// 它只在这里正好是 gpu 时才改。结尾的逗号表示用不了时再试别的输出
  @override
  String? get vo => _hasSurface() ? 'gpu,' : null;
}

class PlPlayerController with BlockConfigMixin, AudioNormalizationMixin {
  Player? _videoPlayerController;
  VideoController? _videoController;

  static PlPlayerController? _instance;

  final Rx<PlayerStatus> _playerStatus = Rx(.paused);
  PlayerStatus get playerStatus => _playerStatus.value;

  final Rx<DataStatus> dataStatus = Rx(.none);

  Duration? seekToPos;
  bool hasToasted = false;
  final RxBool isSeeking = false.obs;

  final RxInt position = RxInt(0);
  final RxInt seekPosition = RxInt(0);
  int get progress =>
      isSeeking.value && hoverDx == null ? seekPosition.value : position.value;

  int get positionInMilliseconds =>
      videoPlayerController?.state.position.inMilliseconds ?? 0;

  final RxInt buffered = RxInt(0);

  final RxInt duration = RxInt(0);

  int durationInMilliseconds = 0;

  void updateDuration(Duration value) {
    duration.value = value.inSeconds;
    durationInMilliseconds = value.inMilliseconds;
  }

  int _playerCount = 0;

  late double lastPlaybackSpeed = 1.0;
  final RxDouble _playbackSpeed = Pref.playSpeedDefault.obs;
  late final RxDouble _longPressSpeed = Pref.longPressSpeedDefault.obs;

  final RxDouble volume = RxDouble(
    PlatformUtils.isDesktop ? Pref.desktopVolume : 1.0,
  );
  final setSystemBrightness = Pref.setSystemBrightness;

  final RxDouble brightness = (-1.0).obs;

  final RxBool showControls = false.obs;

  final RxBool showBrightnessStatus = false.obs;

  final RxBool longPressStatus = false.obs;

  final RxBool controlsLock = false.obs;

  final RxBool isFullScreen = false.obs;
  bool isLive = false;

  bool _isVertical = false;

  final Rx<VideoFitType> videoFit = Rx(.contain);

  late final RxBool continuePlayInBackground =
      Pref.continuePlayInBackground.obs;

  /// 关闭了「后台播放」，在后台暂停着，回到前台再继续
  bool pausedInBackground = false;

  bool _autoPlay = false;

  // 记录历史记录
  int? _aid;
  String? _bvid;
  int? cid;
  int? _epid;
  int? _seasonId;
  int? _pgcType;
  VideoType _videoType = VideoType.ugc;
  int _heartDuration = 0;
  int? width;
  int? height;

  late final tryLook = !Accounts.get(AccountType.video).isLogin && Pref.p1080;

  late DataSource dataSource;

  Timer? _timer;

  Box setting = GStorage.setting;

  // final Durations durations;

  String get bvid => _bvid!;

  /// 视频播放速度
  double get playbackSpeed => _playbackSpeed.value;

  // 长按倍速
  double get longPressSpeed => _longPressSpeed.value;

  /// [videoPlayerController] instance of Player
  Player? get videoPlayerController => _videoPlayerController;

  /// [videoController] instance of Player
  VideoController? get videoController => _videoController;

  bool isMuted = false;

  /// 听视频
  late final RxBool onlyPlayAudio = false.obs;

  /// 镜像
  late final RxBool flipX = false.obs;

  late final RxBool flipY = false.obs;

  final RxBool isBuffering = true.obs;

  /// 全屏方向
  // ignore: unnecessary_getters_setters
  bool get isVertical => _isVertical;

  set isVertical(bool value) {
    _isVertical = value;
  }

  /// 弹幕开关
  late final RxBool enableShowDanmaku = Pref.enableShowDanmaku.obs;
  late final RxBool enableShowLiveDanmaku = Pref.enableShowLiveDanmaku.obs;
  RxBool get enableShowDanmakuAdaptive =>
      isLive ? enableShowLiveDanmaku : enableShowDanmaku;

  late final bool autoPiP = Pref.autoPiP;
  bool get isPipMode =>
      (Platform.isAndroid && AndroidHelper.isPipMode) ||
      (PlatformUtils.isDesktop && isDesktopPip);
  late bool isDesktopPip = false;
  late nativeapi.Rectangle _lastWindowBounds;
  static nativeapi.Rectangle? _lastPipBounds;

  nativeapi.Rectangle _adjustPipBounds(
    nativeapi.Rectangle lastRect,
    nativeapi.Size size,
    double aspectRatio,
  ) {
    final lastSize = lastRect.size;
    final lastOrientation = lastSize.orientation;
    final orientation = size.orientation;

    if (lastOrientation != orientation) {
      final double width, height;
      switch (orientation) {
        case .portrait:
          if (lastSize.width > size.height) {
            height = min(lastSize.width, _lastWindowBounds.size.height);
            width = height * aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
        case .landscape:
          if (lastSize.height > size.width) {
            width = lastSize.height;
            height = width / aspectRatio;
          } else {
            height = size.height;
            width = size.width;
          }
      }

      return _lastPipBounds = nativeapi.Rectangle(
        x: lastRect.x,
        y: lastRect.y,
        width: width,
        height: height,
      );
    }
    return _lastPipBounds = nativeapi.Rectangle(
      x: lastRect.x,
      y: lastRect.y,
      width: lastSize.width,
      height: lastSize.width / aspectRatio,
    );
  }

  bool updatePipBounds(Window window) {
    if (isDesktopPip) {
      _lastPipBounds = window.bounds;
      return true;
    }
    return false;
  }

  late final showWindowTitleBar = Pref.showWindowTitleBar;
  late final RxBool isAlwaysOnTop = false.obs;
  void setAlwaysOnTop(bool value, {Window? window}) {
    window ??= WindowController.instance.window;
    if (window == null) return;

    isAlwaysOnTop.value = value;
    window.isAlwaysOnTop = value;
  }

  void exitDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    isDesktopPip = false;
    isFullScreen.value = false;
    if (showWindowTitleBar) window.titleBarStyle = .normal;
    window
      ..aspectRatio = 0
      ..minimumSize = DeviceUtils.desktopMinSize
      ..bounds = _lastWindowBounds;
    setAlwaysOnTop(false, window: window);
  }

  void enterDesktopPip() {
    final window = WindowController.instance.window;
    if (window == null) return;

    if (isFullScreen.value) return;

    isDesktopPip = true;
    isFullScreen.value = true;

    _lastWindowBounds = window.bounds;

    if (showWindowTitleBar) window.titleBarStyle = .hidden;

    const shortSide = 280.0;
    const minShortSide = 160.0;
    final nativeapi.Size size;
    final nativeapi.Size minimumSize;
    final state = videoPlayerController!.state;
    int width = state.width;
    int height = state.height;
    if (width == 0) width = this.width ?? 16;
    if (height == 0) height = this.height ?? 9;
    final aspectRatio = width / height;
    if (height > width) {
      size = nativeapi.Size(width: shortSide, height: shortSide / aspectRatio);
      minimumSize = nativeapi.Size(
        width: minShortSide,
        height: minShortSide / aspectRatio,
      );
    } else {
      size = nativeapi.Size(width: shortSide * aspectRatio, height: shortSide);
      minimumSize = nativeapi.Size(
        width: minShortSide * aspectRatio,
        height: minShortSide,
      );
    }

    window.minimumSize = minimumSize;
    setAlwaysOnTop(true, window: window);
    if (_lastPipBounds != null) {
      window.bounds = _adjustPipBounds(_lastPipBounds!, size, aspectRatio);
    } else {
      window.contentSize = size;
    }
    window.aspectRatio = aspectRatio;
  }

  void toggleDesktopPip() {
    if (isDesktopPip) {
      exitDesktopPip();
    } else {
      enterDesktopPip();
    }
  }

  late bool _isAutoEnterPip = false;
  bool get isAutoEnterPip => _isAutoEnterPip;

  static bool get _isCurrVideoPage {
    final routing = Get.routing;
    if (routing.route is! GetPageRoute) {
      return false;
    }
    return _isVideoPage(routing.current);
  }

  static bool _isVideoPage(String routeName) {
    return routeName == '/videoV' || routeName == '/liveRoom';
  }

  void enterPip({bool autoEnter = false}) {
    if (videoPlayerController case NativePlayer(:final state)) {
      if (Platform.isIOS) {
        if (videoController?.id.value case final textureId?) {
          IOSPipHelper.enter(
            textureId,
            width: state.width == 0 ? width : state.width,
            height: state.height == 0 ? height : state.height,
            autoEnter: autoEnter,
            state: _iosPipState(state),
          );
        }
        return;
      }
      PageUtils.enterPip(
        autoEnter: autoEnter,
        width: state.width == 0 ? width : state.width,
        height: state.height == 0 ? height : state.height,
        isLive: isLive,
        isPlaying: playerStatus.isPlaying,
      );
    }
  }

  void _disableAutoEnterPip() {
    if (_isAutoEnterPip) {
      if (Platform.isIOS) {
        IOSPipHelper.disableAutoEnter();
      } else {
        PiliAndroidHelper.disableAutoEnterPip();
      }
    }
  }

  Map<String, Object> _iosPipState(PlayerState state, [Duration? position]) {
    return {
      'isPlaying': playerStatus.isPlaying,
      'isBuffering': isBuffering.value,
      'isLive': isLive,
      'position': (position ?? state.position).inMilliseconds,
      'duration': durationInMilliseconds,
      'speed': state.rate,
    };
  }

  void _updateIOSPip([Duration? position]) {
    if (Platform.isIOS && IOSPipHelper.needsUpdate) {
      if (_videoPlayerController case final player?) {
        IOSPipHelper.update(_iosPipState(player.state, position));
      }
    }
  }

  // 弹幕相关配置
  late final enableTapDm = PlatformUtils.isMobile && Pref.enableTapDm;
  late final enableTwoFingerDoubleTapDm =
      PlatformUtils.isMobile && Pref.enableTwoFingerDoubleTapDm;
  late RuleFilter filters = Pref.danmakuFilterRule;
  // 关联弹幕控制器
  DanmakuController<DanmakuExtra>? danmakuController;
  bool showDanmaku = true;
  Set<int> dmState = <int>{};
  late final mergeDanmaku = Pref.mergeDanmaku;
  late final String midHash = getCrc32(
    ascii.encode(Accounts.main.mid.toString()),
    0,
  ).toRadixString(16);
  late final RxDouble danmakuOpacity = Pref.danmakuOpacity.obs;

  late List<double> speedList = Pref.speedList;
  late bool enableAutoLongPressSpeed = Pref.enableAutoLongPressSpeed;
  late final showControlDuration = Pref.enableLongShowControl
      ? const Duration(seconds: 30)
      : const Duration(seconds: 3);
  // 字幕
  late double subtitleFontScale = Pref.subtitleFontScale;
  late double subtitleFontScaleFS = Pref.subtitleFontScaleFS;
  late int subtitlePaddingH = Pref.subtitlePaddingH;
  int? tmpSubtitlePaddingB;
  late int subtitlePaddingB = Pref.subtitlePaddingB;
  late double subtitleBgOpacity = Pref.subtitleBgOpacity;
  final bool showVipDanmaku = Pref.showVipDanmaku; // loop unswitching
  late double subtitleStrokeWidth = Pref.subtitleStrokeWidth;
  late int subtitleFontWeight = Pref.subtitleFontWeight;

  // settings
  late final showFSActionItem = Pref.showFSActionItem;
  late final enableShrinkVideoSize = Pref.enableShrinkVideoSize;
  late final darkVideoPage = Pref.darkVideoPage;
  late final enableSlideVolumeBrightness = Pref.enableSlideVolumeBrightness;
  late final enableSlideFS = Pref.enableSlideFS;
  late final enableScrollVolume = Pref.enableScrollVolume;
  late final enableDragSubtitle = Pref.enableDragSubtitle;
  late final fastForBackwardInSeconds = Pref.fastForBackwardDuration;
  late final fastForBackwardDuration = Duration(
    seconds: fastForBackwardInSeconds,
  );

  late final horizontalSeasonPanel = Pref.horizontalSeasonPanel;
  late final preInitPlayer = Pref.preInitPlayer;
  late final showRelatedVideo = Pref.showRelatedVideo;
  late final showVideoReply = Pref.showVideoReply;
  late final showBangumiReply = Pref.showBangumiReply;
  late final reverseFromFirst = Pref.reverseFromFirst;
  late final horizontalPreview = Pref.horizontalPreview;
  late final showDmChart = Pref.showDmChart;
  late final showViewPoints = Pref.showViewPoints;
  late final showFsScreenshotBtn = Pref.showFsScreenshotBtn;
  late final showFsLockBtn = Pref.showFsLockBtn;
  late final keyboardControl = Pref.keyboardControl;
  late final uiScale = Pref.uiScale;

  late final bool autoEnterFullScreen = Pref.autoEnterFullScreen;
  late final bool autoExitFullscreen = Pref.autoExitFullscreen;
  late final bool autoPlayEnable = Pref.autoPlayEnable;
  late final bool enableVerticalExpand = Pref.enableVerticalExpand;
  late final bool pipNoDanmaku = Pref.pipNoDanmaku;

  late final bool tempPlayerConf = Pref.tempPlayerConf;

  late int? cacheVideoQa = PlatformUtils.isMobile || Platform.isLinux
      ? null
      : Pref.defaultVideoQa;
  late int cacheAudioQa = Pref.defaultAudioQa;
  bool enableHeart = true;
  late final String? hwdec = Pref.enableHA ? Pref.hardwareDecoding : null;

  late final progressType = Pref.btmProgressBehavior;
  late final enableQuickDouble = Pref.enableQuickDouble;
  late final fullScreenGestureReverse = Pref.fullScreenGestureReverse;

  late final isRelative = Pref.useRelativeSlide;
  late final offset = isRelative
      ? Pref.sliderDuration / 100
      : Pref.sliderDuration * 1000;

  num get sliderScale => isRelative ? durationInMilliseconds * offset : offset;

  // 播放顺序相关
  late PlayRepeat playRepeat = Pref.playRepeat;

  TextStyle get subTitleStyle => TextStyle(
    height: 1.5,
    fontSize:
        16 * (isFullScreen.value ? subtitleFontScaleFS : subtitleFontScale),
    letterSpacing: 0.1,
    wordSpacing: 0.1,
    color: Colors.white,
    fontWeight: FontWeight.values[subtitleFontWeight],
    backgroundColor: subtitleBgOpacity == 0
        ? null
        : Colors.black.withValues(alpha: subtitleBgOpacity),
  );

  late final Rx<SubtitleViewConfiguration> subtitleConfig = getSubConfig.obs;

  SubtitleViewConfiguration get getSubConfig {
    final subTitleStyle = this.subTitleStyle;
    return SubtitleViewConfiguration(
      style: subTitleStyle,
      strokeStyle: subtitleBgOpacity == 0
          ? subTitleStyle.copyWith(
              color: null,
              background: null,
              backgroundColor: null,
              foreground: Paint()
                ..color = Colors.black
                ..style = PaintingStyle.stroke
                ..strokeWidth = subtitleStrokeWidth,
            )
          : null,
      padding: EdgeInsets.only(
        left: subtitlePaddingH.toDouble(),
        right: subtitlePaddingH.toDouble(),
        bottom: subtitlePaddingB.toDouble(),
      ),
      textScaleFactor: 1,
    );
  }

  void updateSubtitleStyle() {
    subtitleConfig.value = getSubConfig;
  }

  void onUpdatePadding(EdgeInsets padding) {
    tmpSubtitlePaddingB = null;
    subtitlePaddingB = padding.bottom.round().clamp(0, 200);
    updateSubtitleStyle();
    putSubtitleSettings();
  }

  static PlPlayerController? get instance => _instance;

  static bool instanceExists() {
    return _instance != null;
  }

  static void setPlayCallBack(
    PlayCallback? playCallBack, {
    PlayOwner? playOwner,
    ValueGetter<bool>? isPreparing,
    VoidCallback? onRefresh,
    LiveErrorCallback? onLiveError,
  }) {
    _playCallBack = playCallBack;
    _playOwner = playOwner;
    _isPreparing = isPreparing;
    _onRefresh = onRefresh;
    _onLiveError = onLiveError;
  }

  static PlayOwner? _playOwner;
  static PlayOwner? get playOwner => _playOwner;
  static PlayCallback? _playCallBack;

  /// 播放页是否正在取接着要播放的：换视频、直播重连
  static ValueGetter<bool>? _isPreparing;

  /// 直播重新获取地址，由直播间处理
  static VoidCallback? _onRefresh;

  /// 直播打不开或断开，由直播间处理
  static LiveErrorCallback? _onLiveError;

  static Future<void>? playIfExists() {
    return _playCallBack?.call();
  }

  // try to get PlayerStatus
  static PlayerStatus? getPlayerStatusIfExists() {
    return _instance?.playerStatus;
  }

  static Future<void>? pauseIfExists({
    bool notify = true,
    bool isInterrupt = false,
  }) {
    if ((_instance?.playerStatus.isPlaying ?? false) ||
        (audioSessionHandler?.willResume ?? false)) {
      return _instance?.pause(notify: notify, isInterrupt: isInterrupt);
    }
    return null;
  }

  static void updatePlaybackStateIfExists() {
    _instance?._updatePlaybackState();
  }

  static Future<void>? seekToIfExists(Duration position) {
    return _instance?.seekTo(position);
  }

  static double? getVolumeIfExists() {
    return _instance?.volume.value;
  }

  static Future<void>? setVolumeIfExists(
    double volumeNew, {
    bool showIndicator = true,
  }) {
    return _instance?.setVolume(volumeNew, showIndicator: showIndicator);
  }

  Box video = GStorage.video;

  bool visible = true;

  DeviceOrientation? _orientation;
  late final checkIsAutoRotate = Platform.isAndroid && mode != .gravity;
  StreamSubscription<OrientationParams>? _orientationListener;

  void _stopOrientationListener() {
    _orientationListener?.cancel();
    _orientationListener = null;
  }

  void _onOrientationChanged(OrientationParams param) {
    _orientation = param.orientation;
    if (Platform.isIOS && !visible) return;
    if (controlsLock.value) return;
    final orientation = param.orientation;
    final isFullScreen = this.isFullScreen.value;
    if (checkIsAutoRotate &&
        param.isAutoRotate != true &&
        (!isFullScreen ||
            _isVertical ||
            orientation == .portraitUp ||
            orientation == .portraitDown)) {
      return;
    }
    switch (orientation) {
      case .portraitUp:
        if (!horizontalScreen && !_isVertical && isFullScreen) {
          if (!isManualFS) {
            triggerFullScreen(status: false, orientation: orientation);
          }
        } else {
          portraitUpMode();
        }
      case .portraitDown:
        if (!horizontalScreen) return;
        portraitDownMode();
      case .landscapeLeft:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeLeftMode();
        }
      case .landscapeRight:
        if (!horizontalScreen && !isFullScreen) {
          triggerFullScreen(orientation: orientation, isManualFS: false);
        } else {
          landscapeRightMode();
        }
    }
  }

  // 添加一个私有构造函数
  PlPlayerController._() {
    if (PlatformUtils.isMobile && !DeviceUtils.isChromeOS) {
      _orientationListener = NativeDeviceOrientationPlatform.instance
          .onOrientationChanged(
            checkIsAutoRotate: checkIsAutoRotate,
            angleDegrees: Platform.isAndroid ? Pref.angleDegrees : null,
          )
          .listen(_onOrientationChanged);
    }

    if (!Accounts.heartbeat.isLogin || Pref.historyPause) {
      enableHeart = false;
    }

    if (Platform.isAndroid && autoPiP) {
      if (DeviceUtils.sdkInt < 31) {
        final func = Runnable.implement($Runnable(run: _onUserLeaveHint));
        AndroidHelper$ToDart.onUserLeaveHint = func;
        func.release();
      } else {
        _isAutoEnterPip = true;
      }
    } else if (Platform.isIOS && autoPiP && IOSPipHelper.isAvailable) {
      _isAutoEnterPip = true;
    }
  }

  void _onUserLeaveHint() {
    if (playerStatus.isPlaying && _isCurrVideoPage) {
      enterPip();
    }
  }

  // 获取实例 传参
  static PlPlayerController getInstance({bool isLive = false}) {
    // 如果实例尚未创建，则创建一个新实例
    return (_instance ??= PlPlayerController._())
      ..isLive = isLive
      .._playerCount += 1;
  }

  bool _processing = false;
  bool get processing => _processing;

  /// 正在播放，或者打开后就播放
  bool get willPlay =>
      _processing ? _autoPlay : _videoPlayerController?.state.playing ?? false;

  /// 从点开算起，800 毫秒后还没播出来，才显示加载中，免得一闪而过
  final RxBool isOpening = false.obs;
  Timer? _openingTimer;
  void onOpening() {
    isOpening.value = true;
    _openingTimer?.cancel();
    _openingTimer = Timer(
      const Duration(milliseconds: 800),
      () => isOpening.value = false,
    );
  }

  // offline
  bool get isFileSource => dataSource is FileSource;

  // 初始化资源
  Future<void> setDataSource(
    DataSource dataSource, {
    bool isLive = false,
    bool autoplay = true,
    // 初始化播放位置
    Duration? seekTo,
    // 初始化播放速度
    double speed = 1.0,
    int? width,
    int? height,
    VideoRange range = .sdr,
    // 打开的画面的大小，和播放中最大会换成多大的
    (int, int)? videoSize,
    (int, int)? maxVideoSize,
    Duration? duration,
    // 方向
    bool? isVertical,
    // 记录历史记录
    int? aid,
    String? bvid,
    int? cid,
    int? epid,
    int? seasonId,
    int? pgcType,
    VideoType? videoType,
    VoidCallback? onInit,
    Volume? volume,
    bool autoFullScreenFlag = false,
    int? rotate,
  }) async {
    try {
      _processing = true;
      this.isLive = isLive;
      _videoType = videoType ?? VideoType.ugc;
      this.width = width;
      this.height = height;
      this.dataSource = dataSource;
      _autoPlay = autoplay;
      // 初始化数据加载状态
      dataStatus.value = DataStatus.loading;
      // 初始化全屏方向
      _isVertical = isVertical ?? false;
      _aid = aid;
      _bvid = bvid;
      this.cid = cid;
      _epid = epid;
      _seasonId = seasonId;
      _pgcType = pgcType;

      if (showSeekPreview) {
        _clearPreview();
      }
      cancelLongPressTimer();
      if (_videoPlayerController != null &&
          _videoPlayerController!.state.playing) {
        await pause(notify: false);
      }

      if (_playerCount == 0) {
        return;
      }
      _surface = _surfaceFor(videoSize, maxVideoSize);
      // 只听声音时不打开画面
      _range = onlyPlayAudio.value ? .sdr : range;
      _hasLayerFailed = false;
      _texture = null;
      _selecting = null;
      if (_range.isHdr && _canUseLayer) {
        _hdrLayer!.show(width ?? 0, height ?? 0);
      } else {
        _hdrLayer?.hide();
      }
      // 打开后就会通知取到了哪里
      buffered.value = seekTo?.inSeconds ?? 0;
      // 配置Player 音轨、字幕等等
      await _createVideoController(dataSource, seekTo, volume, rotate);

      if (_playerCount == 0) {
        _removeListeners();
        _videoPlayerController?.dispose();
        _videoPlayerController = null;
        _videoController = null;
        return;
      }

      updateDuration(duration ?? _videoPlayerController!.state.duration);
      position.value = seekTo?.inSeconds ?? 0;

      dataStatus.value = .loaded;

      if (autoFullScreenFlag && autoEnterFullScreen) {
        triggerFullScreen(status: true);
      }

      await _initializePlayer();
      onInit?.call();
    } catch (err, stackTrace) {
      dataStatus.value = DataStatus.error;
      if (kDebugMode) {
        debugPrint(stackTrace.toString());
        debugPrint('plPlayer err:  $err');
      }
    } finally {
      _processing = false;
    }
  }

  String? shadersDirPath;
  Future<String> get copyShadersToExternalDirectory async {
    if (shadersDirPath != null) {
      return shadersDirPath!;
    }

    return shadersDirPath = await AssetUtils.getOrCopy(
      'assets/shaders',
      Assets.mpvAnime4KShaders.followedBy(Assets.mpvAnime4KShadersLite),
      path.join(appSupportDirPath, 'anime_shaders'),
    );
  }

  late final isAnim = _pgcType == 1 || _pgcType == 4;
  late final Rx<SuperResolutionType> superResolutionType =
      (isAnim ? Pref.superResolutionType : SuperResolutionType.disable).obs;
  Future<void> setShader([SuperResolutionType? type, NativePlayer? pp]) async {
    if (type == null) {
      type = superResolutionType.value;
    } else {
      superResolutionType.value = type;
      if (isAnim && !tempPlayerConf) {
        setting.put(SettingBoxKey.superResolutionType, type.index);
      }
      if (_output != null && type != .disable) {
        SmartDialog.showToast('HDR 画面由屏幕直接显示，超分辨率不起作用');
      }
    }
    pp ??= _videoPlayerController!;
    switch (type) {
      case SuperResolutionType.disable:
        return pp.command(const ['change-list', 'glsl-shaders', 'clr', '']);
      case SuperResolutionType.efficiency:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShadersLite,
          ),
        ]);
      case SuperResolutionType.quality:
        return pp.command([
          'change-list',
          'glsl-shaders',
          'set',
          PathUtils.buildShadersAbsolutePath(
            await copyShadersToExternalDirectory,
            Assets.mpvAnime4KShaders,
          ),
        ]);
    }
  }

  Future<Player> _initPlayer() async {
    assert(_videoPlayerController == null);
    final opt = {
      ...playerOptions,
      'video-sync': Pref.videoSync,
      if (Platform.isAndroid) ...{
        'ao': Pref.audioOutput,
        // 硬解的画面不经复制直接显示，播放器每拿着一帧，就占用解码器的一个输出缓冲，一共只有十几个。
        // mpv 默认要多解一帧才能算出当前帧的时长，来不及显示而丢帧时缓冲就会用完，画面从此停住。
        // 打开后时长按帧率算，不再多占一帧，mpv 自己的硬解直出（vo=mediacodec_embed）也是这样
        'video-latency-hacks': 'yes',
      },
    };
    final autosync = Pref.autosync;
    if (autosync != '0') {
      opt['autosync'] = autosync;
    }

    final player = await Player.create(
      configuration: PlayerConfiguration(
        logLevel: kDebugMode ? .warn : .error,
        options: opt,
      ),
    );

    // >100% 的音量走 af 增益+限幅，避免直接放大 mpv volume 导致削波
    await setVolumeCapped(
      player,
      PlatformUtils.isMobile ? Pref.playerVolume / 100 : volume.value,
    );

    assert(_videoController == null);

    _videoController = await VideoController.create(
      player,
      configuration: _VideoConfiguration(
        () => _surface != null || _output != null,
        enableHardwareAcceleration: hwdec != null,
        androidAttachSurfaceAfterVideoParameters: false,
        hwdec: hwdec,
      ),
    );

    if (Platform.isAndroid) {
      // Avoid sizing the surface using mpv's idle window between media loads.
      player.setProperty('force-window', 'no');
    }

    if (_hdrLayer != null) {
      player.onLoadHooks
        // 之前的已经关了，media_kit 接着会换一个纹理
        ..insert(0, () async => _texture = _output = null)
        ..add(() async => _initOutput(player));
    }

    player.setMediaHeader(userAgent: BrowserUa.pc, referer: HttpString.baseUrl);

    _startListeners(player);

    return player;
  }

  late final buffer = Pref.initBuffer(_playbackSpeed.value);
  late final liveBuffer = Pref.initLiveBuffer();

  /// [CdnSource] 缓冲时，播放器只往后读一秒，它读过的就不能再换成别的画质了
  static const _cacheSecs = '1';

  /// 是不是由 [CdnSource] 缓冲
  bool get _isBufferedBySource => switch (dataSource) {
    NetworkSource(videos: _?) => true,
    _ => false,
  };

  // 配置播放器
  Future<void> _createVideoController(
    DataSource dataSource,
    Duration? seekTo,
    Volume? volume,
    int? rotate,
  ) async {
    isBuffering.value = false;
    _heartDuration = 0;
    danmakuController?.clear();

    var player = _videoPlayerController;

    if (player == null) {
      player = await _initPlayer();
      if (_playerCount == 0) {
        _removeListeners();
        player.dispose();
        player = null;
        _videoController = null;
        return;
      }
      _videoPlayerController = player;
      if (isAnim && superResolutionType.value != .disable) {
        await setShader();
      }
    }

    _finishVideoSwitch(false);
    _onOpen();

    final Map<String, String> extras = {
      if (dataSource is FileSource)
        'cache': 'no'
      else if (isLive) ...{
        ...liveBuffer,
        // 播完就是断流了，会重新打开。播放器播完时默认还会暂停，暂停的通知往往先到，
        // 会被当成用户暂停的，重新打开后就停着
        'keep-open-pause': 'no',
      } else ...{
        ...buffer,
        if (_isBufferedBySource) ...{
          'cache-secs': _cacheSecs,
          'demuxer-hysteresis-secs': '0',
        },
      },
      'video-rotate': ?rotate?.toString(),
      ..._videoOptions,
      // 不然 mpv 会把 [switchAudio] 选的是第几条音轨带到下一个视频
      'aid': 'auto',
    };

    final video = _uriOf(dataSource);
    if (dataSource.audioSource?.isNotEmpty == true) {
      audioFilterExtras(volume, map: extras);
    }

    // mpv 0.40 起把 EDL 都当作播放列表文件，不让里面引用自定义协议，以防来历不明的文件乱用。
    // 这里的 EDL 是上面自己拼的，引用 cdn:// 时放行，同 0.39 及以前
    if (video.startsWith('edl://') && video.contains('cdn://')) {
      extras['load-unsafe-playlists'] = 'yes';
    }

    assert(!isLive || seekTo == null);
    CdnSource.attach(player.ctx);
    await _resizeSurface();
    await player.open(
      Media(
        video,
        start: seekTo,
        extras: extras.isEmpty ? null : extras,
      ),
      play: false,
    );
  }

  /// 交给播放器打开的地址
  String _uriOf(DataSource dataSource) {
    final video = dataSource.videoSource;
    final audio = dataSource.audioSource;
    final hasAudio = audio != null && audio.isNotEmpty;
    if (hasAudio && onlyPlayAudio.value) return audio;
    final videos = dataSource is NetworkSource ? dataSource.videos : null;
    if (!hasAudio && videos == null) return video;
    String quote(String url) =>
        '%${isFileSource ? utf8.encode(url).length : url.length}%$url';
    final streams = [
      for (final e in videos ?? [video])
        // 其余的画面换成它时才打开。这时不知道时长，不能按时长裁剪
        '${e == video ? '' : '!no_clip;!delay_open,media_type=video;'}'
            '${quote(e)}',
      if (hasAudio) quote(audio),
    ];
    return 'edl://!no_chapters;${streams.join(';!new_stream;!no_chapters;')}';
  }

  /// media_kit 的视频输出
  static const _videoOutput = MethodChannel(
    'com.alexmercerind/media_kit_video',
  );

  /// Android 上画布的大小，打开时就定好，播放中换成别的画质也不变，由播放器缩放。
  ///
  /// 为 null 时由 media_kit 在解码出第一帧后再设。那一帧已经画进了旧大小的缓冲区，
  /// 停着时就一直是错的，所以知道画面的大小时不用它
  (int, int)? _surface;

  /// 放得下打开的画面 [size]。播放中可能换成更大的 [maxSize] 时按它，超出屏幕的没有用
  static (int, int)? _surfaceFor((int, int)? size, (int, int)? maxSize) {
    if (!Platform.isAndroid || size == null) return null;
    final screen = MaxScreenSize.pixels;
    if (maxSize == null || screen == null) return size;
    final (width, height) = maxSize;
    final scale = min(
      1,
      min(
        max(screen.$1, screen.$2) / max(width, height),
        min(screen.$1, screen.$2) / min(width, height),
      ),
    );
    return width * scale > size.$1
        ? ((width * scale).round(), (height * scale).round())
        : size;
  }

  /// 把画布设成 [_surface]，之后新建的输出用它
  Future<void>? _resizeSurface() => switch (_surface) {
    null => null,
    (final width, final height) => _videoOutput.invokeMethod(
      'VideoOutputManager.SetSurfaceTextureSize',
      {
        'handle': '${_videoPlayerController!.handle}',
        'width': '$width',
        'height': '$height',
      },
    ),
  };

  /// HDR 画面单独用的一层，不能直接输出时没有
  late final HdrLayer? _hdrLayer = VideoSupport.hasHdrOutput
      ? HdrLayer()
      : null;

  /// 有 [HdrLayer]，界面上画面的位置要留空
  bool get hasHdrLayer => _hdrLayer?.isShown.value ?? false;

  /// 现在的画面，只听声音时为 [VideoRange.sdr]
  VideoRange _range = .sdr;

  /// 现在的画面不能直接输出到 [_hdrLayer]
  bool _hasLayerFailed = false;

  /// 正在截图，要先转成普通的，见 [screenshot]
  bool _isCapturing = false;

  /// 单独的一层由系统显示，不能翻转
  bool get _canUseLayer =>
      _hdrLayer != null &&
      !_hasLayerFailed &&
      !_isCapturing &&
      !flipX.value &&
      !flipY.value;

  /// 画面应该直接输出到的画布。为 null 时先转成普通的，输出到 [_texture]
  Surface? get _hdrSurface =>
      _range.isHdr && _canUseLayer ? _hdrLayer!.surface : null;

  /// media_kit 的纹理，mpv 的 wid 用。正在打开时为 null，打开后才能换输出
  String? _texture;

  /// 正输出到的画布，为 null 时是 [_texture]
  Surface? _output;

  /// 正在打开，media_kit 刚把输出设成了它的纹理
  void _initOutput(NativePlayer player) {
    if (_videoPlayerController != player) return;
    _texture = player.getProperty('wid');
    _hdrLayer!.release();
    if (_hdrSurface != null) {
      _setOutput(_hdrSurface, player.setOption);
      _properties!.observe('vid');
    } else {
      _setDolbyVision(false, player.setOption);
    }
    _updateLayer();
  }

  /// 直接输出到屏幕时 [value] 为 true，屏幕支持杜比视界的话解码器原样输出。
  /// 否则当普通的 HDR 解，其中 Profile 5 不能这样解，由解码器转成普通的画面
  static void _setDolbyVision(
    bool value,
    void Function(String name, String value) set,
  ) => set(
    'vd-lavc-o',
    value && VideoSupport.hasDolbyVisionScreen ? 'dolby_vision=1' : '',
  );

  /// 之后新建的输出用 [surface]，为 null 时用 [_texture]
  void _setOutput(
    Surface? surface,
    void Function(String name, String value) set,
  ) {
    _output = surface;
    _setDolbyVision(surface != null, set);
    if (surface == null) {
      if (_surface case (final width, final height)) {
        set('android-surface-size', '${width}x$height');
      }
      set('wid', _texture!);
      set('vo', 'gpu,');
      return;
    }
    set('wid', surface.wid);
    set('vo', 'mediacodec_embed');
    _hdrLayer!.whenDrawn(() {
      // 纹理盖在它上面，还留着之前的画面
      if (_texture != null && identical(_output, surface)) {
        HdrLayer.clear(_texture!);
      }
    });
  }

  /// 要用 [HdrLayer] 时先建好，不再用时去掉
  void _updateLayer() {
    if (_canUseLayer && (_range.isHdr || _videoSwitch?.range.isHdr == true)) {
      _hdrLayer!.prepare(width ?? 0, height ?? 0);
    } else if (_output == null) {
      _hdrLayer?.leave();
    }
  }

  /// 画面能不能用 [HdrLayer] 变了以后调用
  Future<void> _updateOutput() async {
    if (_output != null && _surface == null) {
      // 打开时不知道画面多大，现在知道了
      final PlayerState(:width, :height) = _videoPlayerController!.state;
      if (width > 0) {
        _surface = (width, height);
        await _resizeSurface();
      }
    }
    if (_texture == null) return;
    _updateLayer();
    if (!identical(_output, _hdrSurface)) updateVideoTrack();
  }

  /// 现在的画面
  Future<ui.Image?> screenshot() async {
    final player = _videoPlayerController;
    if (player == null || _output == null) return player?.screenshot();
    final PlayerState(:width, :height) = player.state;
    if (width == 0) return null;
    // 离线的只有播放器知道
    if (_range != .dolbyVision5 && _properties![_dolbyVisionProfile] != '5') {
      return _hdrLayer!.capture(width, height);
    }

    // 解码器给屏幕的没有转换过，取来的颜色不对，先换成转换过的输出
    _isCapturing = true;
    try {
      await _updateOutput();
      await _selecting;
      await _properties?.nextRestart;
      return await _videoPlayerController?.screenshot();
    } finally {
      _isCapturing = false;
      _updateOutput();
    }
  }

  /// 打开 [videoTrack] 这路画面用的 mpv 选项
  Map<String, String> get _videoOptions => {
    'vid': videoTrack,
    if (_surface case (final width, final height)) ...{
      'android-surface-size': '${width}x$height',
      // 各个画质的宽高取整后，比例差一点。画满整个画布，显示时再按画面的比例缩放
      'keepaspect': 'no',
    },
  };

  /// 正在播第几路画面，给 mpv 的 vid 用
  String get videoTrack => switch (dataSource) {
    NetworkSource(:final videos?, :final videoSource) =>
      '${videos.indexOf(videoSource) + 1}',
    _ => 'auto',
  };

  /// 正要换成的画面，见 [switchVideo]
  _VideoSwitch? _videoSwitch;

  /// 已经换成的画面。打开后没有换过时为 null
  _VideoSwitch? _switchedVideo;

  /// 接在同一个文件里换画面的位置，播放器已经读过、还没有播到的，从前往后。只有 Android 要用，
  /// 见 [_checkMixedStarts]
  final _mixedStarts = <Duration>[];

  /// 就要播到 [_mixedStarts] 里的第一处
  bool _isNearMixedStart = false;

  /// 打开时播的、现在选着的是第几路画面
  String? _openedTrack, _selectedTrack;

  /// [_selectVideo] 最近发出的命令
  Future<void>? _selecting;

  /// 画面不跟着声音放时，用来看声画差补完没有，见 [_followAudio]。跟着放时为 null
  Timer? _syncTimer;

  void _onOpen() {
    // 重新打开时从头读
    _switchedVideo?.onSwitch(.zero);
    _switchedVideo = null;
    _mixedStarts.clear();
    _isNearMixedStart = false;
    _openedTrack = _selectedTrack = videoTrack;
    _selecting = null;
    _syncTimer?.cancel();
    _syncTimer = null;
    _properties!
      ..observe('demuxer-cache-time')
      ..unobserve('total-avsync-change');
  }

  /// mpv 0.39 ～ 0.41 离开播放中才打开的画面时，释放了它的解码器名字，却还留着指针，
  /// 之后读各路流的信息就会出错。0.42 起修好了，见 mpv 的提交 24500c5e27
  static final _leavesDanglingName =
      NativePlayer.apiVersion >= 0x20003 && NativePlayer.apiVersion < 0x20006;

  /// 画面要不要跟着声音放。
  ///
  /// 声音播着时接上画面，0.42 之前的 mpv 从零算起两者差多少，漏掉了已经交给系统、还没播出来的声音：
  /// 第二帧要多等这么久，之后每帧最多补回帧时长的十分之一，好几秒里画面都落后。
  /// 这时先让画面按自己的时长放，一两秒补完后再跟着声音。0.42 起修好了，见 mpv 的提交 1ee945a7ea
  ///
  /// 画面自己放时不管声音怎样了，所以暂停、缓冲、跳转、改倍速、换音轨时马上跟回去
  void _followAudio(bool value) {
    final wasFollowing = _syncTimer == null;
    _syncTimer?.cancel();
    _syncTimer = null;
    if (value && wasFollowing) return;

    void set(String name, String value) => _videoPlayerController!.command([
      'set',
      'file-local-options/$name',
      value,
    ]);
    set('video-sync', value ? Pref.videoSync : 'desync');
    if (value) {
      _properties!.unobserve('total-avsync-change');
      return;
    }

    // 每帧最多补几秒，不限制时补剩下的十分之一。没有差要补时不起作用，不用恢复
    set('mc', '1');
    var last = .0;
    _syncTimer = Timer.periodic(const Duration(milliseconds: 250), (_) {
      // mpv 一共补了几秒，见 [_selectVideo]。接上的画面还没放起来时为 0
      final change = double.tryParse(_properties!['total-avsync-change']) ?? 0;
      // 这么久只补了不到 10 ms 时，剩下的不到一帧
      if (last != 0 && (change - last).abs() < .01) _followAudio(true);
      last = change;
    });
  }

  /// 离开现在的画面时，要不要让 mpv 清掉它留下的指针，见 [_selectVideo]
  bool get _needsCleanup =>
      _leavesDanglingName &&
      _selectedTrack != _openedTrack &&
      _selectedTrack != 'no';

  /// 播放中换成 [video]，它是 [NetworkSource.videos] 之一。
  ///
  /// 正播着时先用 [prepare] 提前取要用的部分，播到它返回的位置再换：能接在正在播的文件里的，
  /// 播放器接着读就是它，画面、声音都不停；其余的由播放器换过去，声音不停，
  /// 画面停在最后一帧，等新的解码器解出第一帧。停着、停下来缓冲、跳转时马上换，边取边读。
  ///
  /// 播放器换过去之前调用 [onSwitch]，告诉它从哪里开始播，换好后调用 [onSwitched]。
  /// 换成后返回 true，中途又换成别的时返回 false。还没有打开时返回 null
  ///
  /// [onSwitch] 给出的位置之前没有内容。跳转到那之前时调用 [restart]，
  /// 由它用另一个地址重新换成同样的画面，[willSeek] 为 true，[seekTo] 接着就换过去
  Future<bool>? switchVideo(
    String video, {
    required int width,
    required int height,
    required VideoRange range,
    required PrepareVideoSwitch prepare,
    required void Function(Duration start) onSwitch,
    required VoidCallback onSwitched,
    required Future<bool>? Function() restart,
    bool willSeek = false,
  }) {
    final player = _videoPlayerController;
    if (player == null || player.state.duration == .zero || !hasOpened(video)) {
      return null;
    }
    _finishVideoSwitch(false);
    this.width = width;
    this.height = height;
    _updateSource(videoSource: video);
    final pending = _videoSwitch = _VideoSwitch(
      range: range,
      prepare: prepare,
      onSwitch: onSwitch,
      onSwitched: onSwitched,
      restart: restart,
    );
    _updateLayer();
    if (willSeek) return pending.done;
    if (onlyPlayAudio.value || !_isAdvancing) {
      _switchVideoAt(currentPosition!);
    } else {
      prepare(
        position: player.state.position,
        rate: player.state.rate,
        atOnce: false,
      ).then((result) {
        // 中途又换成别的、已经马上换了
        if (result == null || _videoSwitch != pending) return;
        pending
          ..start = result.start
          ..isMixed = result.isMixed;
        if (result.isMixed) {
          _switchedVideo = pending;
          if (Platform.isAndroid) _mixedStarts.add(result.start);
          _checkMixedStarts(player.state.position);
        }
        _checkVideoSwitch(player.state.position);
      });
    }
    return pending.done;
  }

  /// 播到要换的位置时换
  void _checkVideoSwitch(Duration position) {
    if (_videoSwitch case final pending? when pending.start != null) {
      if (position < pending.start!) return;
      pending.isMixed ? _finishVideoSwitch(true) : _applyVideoSwitch();
    }
  }

  /// 同一个文件里的画面变了大小时，有的 MediaCodec 解码器要先收回之前解出的所有画面，
  /// 才接着解后面的，等了 3 秒还没收齐就报错，之后到下一段才又有画面。有两种情况收不齐：
  ///
  /// - 来不及显示而丢掉的一帧，播放器要到下一帧来了才还，解码器却不再给它下一帧。
  ///   所以快播到时不丢帧，迟到的也显示出来
  /// - 停着时没有人取解码器里的画面。所以在这里停下来时，马上换成新的解码器
  void _checkMixedStarts(Duration position) {
    _mixedStarts.removeWhere((start) => start <= position);
    // 解码器里最多有十几帧
    final isNear =
        _mixedStarts.isNotEmpty &&
        _mixedStarts.first - position <= const Duration(seconds: 1);
    if (isNear == _isNearMixedStart) return;
    _isNearMixedStart = isNear;
    _videoPlayerController!.command([
      'set',
      'file-local-options/framedrop',
      isNear ? 'no' : 'vo',
    ]);
  }

  /// 正在往前播，没有停着、跳转或停下来缓冲
  bool get _isAdvancing =>
      // 刚让它停下来，还没有执行时，播放器的状态还是停之前的
      _videoPlayerController!.state.playing &&
      _properties!['core-idle'] == 'no';

  /// 正在打开、跳转或停下来缓冲，停着时也一样
  bool get _isWaiting =>
      _properties!['seeking'] != 'no' ||
      _properties!['paused-for-cache'] == 'yes';

  /// 不等播到要换的位置，马上换，播放器接着从 [position] 读。
  /// 换成的画面接在之前的文件里时，改成从它自己的文件播，那里从头到尾都有它。
  ///
  /// [willSeek] 时调用方接着就跳转到 [position]。没有要换的时返回 false
  bool _switchVideoAt(Duration position, {bool willSeek = false}) {
    final pending = _videoSwitch ?? _switchedVideo;
    if (pending == null || pending != _videoSwitch && !pending.isMixed) {
      return false;
    }
    _videoSwitch = pending
      ..start = .zero
      ..isMixed = false;
    if (!onlyPlayAudio.value) {
      pending.prepare(
        position: position,
        rate: _videoPlayerController!.state.rate,
        atOnce: true,
      );
    }
    _applyVideoSwitch(willSeek: willSeek);
    _mixedStarts.clear();
    _checkMixedStarts(position);
    return true;
  }

  /// 换成 [videoTrack]
  void _applyVideoSwitch({bool willSeek = false}) {
    final switched = _videoSwitch;
    _finishVideoSwitch(true);
    _selectVideo(switched: switched, willSeek: willSeek);
  }

  /// 打开 [videoTrack] 这路画面，只听声音时关掉。[switched] 不为 null 时刚换成它
  void _selectVideo({_VideoSwitch? switched, bool willSeek = false}) {
    final player = _videoPlayerController!;
    final isAdvancing = _isAdvancing;
    // 上一次选好以后，又读到了数据
    final hasRead = _properties!['demuxer-cache-time'].isNotEmpty;
    // 关掉画面后，播放器的位置就成了声音交给系统的位置，要往后零点几秒，所以取现在的。
    // 正在跳转时是跳转的目标，这里还不知道，由播放器自己算
    final position = _properties!['seeking'] == 'no' ? currentPosition : null;
    // 上一次选好之前的不再有用
    _properties!
      ..unobserve('demuxer-cache-time')
      ..unobserve('total-avsync-change')
      ..unobserve('vid');
    Future<void> set(String name, String value) =>
        player.command(['set', name, value]);
    Future<void> select(String track) => set('file-local-options/vid', track);

    if (switched != null) {
      // 换好之前不往后多读：关掉画面后缓冲区空出来，mpv 会接着读声音，
      // 读完已经取到的就要等网络，等到了才去读换成的画面
      set('file-local-options/cache-secs', '0');
      _switchedVideo = switched..onSwitch(switched.start!);
    }
    final needsCleanup = _needsCleanup;
    final old = _selectedTrack!;
    final track = _selectedTrack = onlyPlayAudio.value ? 'no' : videoTrack;
    final surface = _hdrSurface;
    final changesOutput =
        _texture != null && track != 'no' && !identical(_output, surface);
    // 正常播放时，mpv 会从当前位置往回 1 秒的地方开始重新读，声音不停。停着、像下面那样接连选时，
    // 它可能刚定位完、还没读到数据，就不会为换成的画面重新定位，而是从它的开头、上次读到的地方读起，
    // 所以要在原地跳转一次。它从当前位置才开始有时，从开头读正好。
    //
    // 只换输出时也跳转。声音不停的话，要从前面的关键帧解码到声音播到的位置才有画面，
    // 解码器不比播放快多少时，要等好几秒。跳转时声音等着画面，用不到的帧也不解，一两秒就好
    final startsHere = switched != null && switched.start! > .zero;
    final needsSeek =
        track != 'no' &&
        !willSeek &&
        (!isAdvancing ||
            !startsHere && (changesOutput || needsCleanup || !hasRead));

    if (changesOutput || switched != null && Platform.isAndroid) {
      // 下面会让输出重画，解码器这时关掉的话要白等 100 ms，先连输出一起关掉
      select('no');
    } else if (needsCleanup) {
      select(_openedTrack!);
    }
    if (changesOutput) _setOutput(surface, set);
    // 跳转后声音和画面一起重新开始，不会差
    _followAudio(
      track == 'no' ||
          willSeek ||
          needsSeek ||
          NativePlayer.apiVersion >= 0x20006,
    );
    // 离开后又选回来，还没开始解码再离开，mpv 会自己清掉
    if (needsCleanup) select(old);
    var selecting = select(track);
    if (needsSeek) {
      selecting = player.command(
        position == null
            ? const ['seek', '0', 'exact']
            : [
                'seek',
                '${position.inMicroseconds / 1e6}',
                'absolute+exact',
              ],
      );
    }
    if (switched != null) {
      selecting = set('file-local-options/cache-secs', _cacheSecs);
    }
    _selecting = selecting;
    selecting.whenComplete(() {
      switched?.onSwitched();
      // 又选了别的，或者已经重新打开
      if (_selecting != selecting) return;
      _properties?.observe('demuxer-cache-time');
      if (_syncTimer != null) _properties?.observe('total-avsync-change');
      if (_output != null) _properties?.observe('vid');
      _hdrLayer?.release();
      _updateLayer();
    });
  }

  /// 改了 [onlyPlayAudio]、要换输出时调用。正要换成别的画面时直接换
  void updateVideoTrack() {
    if (!_switchVideoAt(currentPosition!)) _selectVideo();
  }

  void _finishVideoSwitch(bool isSwitched) {
    if (_videoSwitch case final pending?) {
      if (isSwitched) {
        _range = pending.range;
        _hasLayerFailed = false;
      }
      pending.finish(isSwitched);
      _videoSwitch = null;
    }
  }

  /// 播放器打开的列表里有没有 [video]，见 [NetworkSource.videos]
  bool hasOpened(String? video) =>
      _videoPlayerController?.current.isNotEmpty == true &&
      switch (dataSource) {
        NetworkSource(:final videos?) => videos.contains(video),
        _ => false,
      };

  /// 播放中换了一路，重新加载时用新的
  void _updateSource({String? videoSource, String? audioSource}) {
    dataSource = (dataSource as NetworkSource).copyWith(
      videoSource: videoSource,
      audioSource: audioSource,
    );
    final current = _videoPlayerController!.current;
    current.last = current.last.copyWith(
      uri: _uriOf(dataSource),
      extras: {...?current.last.extras, ..._videoOptions},
    );
  }

  /// 播放中换成 [audio] 这条音轨，画面不停
  Future<void> switchAudio(String audio) {
    _updateSource(audioSource: audio);
    _followAudio(true);
    return _videoPlayerController!.command(['audio-add', audio, 'select']);
  }

  /// 播放进度。还没加载出来时播放器给出的是 0，这时取打开时指定的起点
  Duration? get currentPosition {
    final player = _videoPlayerController;
    if (player == null) return null;
    final state = player.state;
    return state.position == .zero && state.duration == .zero
        ? player.current.lastOrNull?.start ?? .zero
        : state.position;
  }

  Future<void>? refreshPlayer() {
    if (dataSource is FileSource) {
      return null;
    }
    if (isLive) {
      _onRefresh?.call();
      return null;
    }
    if (_videoPlayerController case final ctr? when (ctr.current.isNotEmpty)) {
      return _reopen(ctr, currentPosition, play: true);
    }
    return null;
  }

  Future<void> _reopen(Player player, Duration? start, {required bool play}) {
    _finishVideoSwitch(true);
    _onOpen();
    return player.open(
      player.current.last.copyWith(start: start),
      play: play,
    );
  }

  // 开始播放
  Future<void> _initializePlayer() async {
    if (_instance == null) return;
    // 设置倍速
    if (_videoPlayerController != null) {
      final speed = isLive ? 1.0 : playbackSpeed;
      if (_videoPlayerController!.state.rate != speed) {
        await setPlaybackSpeed(speed);
      }
    }
    _initVideoFit();

    // 自动播放
    if (_autoPlay) {
      playIfExists();
    }
  }

  List<StreamSubscription>? _subscriptions;
  final Set<ValueChanged<Duration>> _positionListeners = {};
  final Set<ValueChanged<PlayerStatus>> _statusListeners = {};

  Timer? _wakeLockTimer;

  void _startWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = Timer(
      const Duration(milliseconds: 500),
      _stopWakeLock,
    );
  }

  void _stopWakeLockTimer() {
    _wakeLockTimer?.cancel();
    _wakeLockTimer = null;
  }

  void _stopWakeLock() {
    WakelockPlus.disable();
    _updatePlaybackState(debugLabel: 'onVideoPaused');
  }

  void _updatePlaybackState({Duration? position, String? debugLabel}) {
    if (!playerStatus.isPlaying &&
        (_processing || (_isPreparing?.call() ?? false))) {
      // 接着还要播放，先不报告停止，播不了再报告。报告停止后媒体服务会退出前台，
      // 而 Android 12 起应用在后台时不能自己再进入前台，接着播放时随时可能被系统冻结或结束
      _startWakeLockTimer();
    } else {
      videoPlayerServiceHandler?.onUpdateState(
        playerStatus,
        isBuffering.value,
        isLive,
        position: position ?? _videoPlayerController!.state.position,
        speed: playbackSpeed,
        debugLabel: debugLabel,
      );
    }
    _updateIOSPip(position);
  }

  /// media_kit 没有转发，或者合并成了别的状态的属性
  PlayerProperties? _properties;

  /// 播放中才打开的画面没有
  static const _dolbyVisionProfile =
      'current-tracks/video/dolby-vision-profile';

  void _onPropertiesChanged() {
    // 停着时，加载好了 media_kit 也不通知
    if (playerStatus.isPaused) isBuffering.value = _isWaiting;
    if (_texture != null &&
        _output != null &&
        _selectedTrack != 'no' &&
        _properties!['vid'] == 'no') {
      // 出错后播放器关掉了画面，转成普通的再播
      _hasLayerFailed = true;
      _updateOutput();
    } else if (_isAdvancing) {
      if (isBuffering.value && !_videoPlayerController!.state.buffering) {
        isBuffering.value = false;
        _updatePlaybackState();
      }
    } else if (_videoSwitch?.isMixed == false &&
        _properties!['paused-for-cache'] == 'yes') {
      _switchVideoAt(currentPosition!);
    }
  }

  /// 播放事件监听
  void _startListeners(NativePlayer player) {
    assert(_subscriptions == null);
    _properties = PlayerProperties(player, _onPropertiesChanged)
      ..observe('core-idle')
      ..observe('seeking')
      ..observe('paused-for-cache');
    if (_hdrLayer != null) _properties!.observe(_dolbyVisionProfile);
    final stream = player.stream;
    _subscriptions = [
      if (_hdrLayer != null) ...[
        flipX.listen((_) => _updateOutput()),
        flipY.listen((_) => _updateOutput()),
      ],

      /// playing
      stream.playing.listen((bool playing) {
        if (playing) {
          _playerStatus.value = .playing;
          _stopWakeLockTimer();
          _updatePlaybackState();
          WakelockPlus.enable();

          if (_isAutoEnterPip) {
            if (_isCurrVideoPage) {
              enterPip(autoEnter: true);
            } else {
              _disableAutoEnterPip();
            }
          }
        } else {
          _playerStatus.value = .paused;
          isBuffering.value = _isWaiting;
          _followAudio(true);
          if (_isNearMixedStart) _switchVideoAt(currentPosition!);
          _startWakeLockTimer();
          _disableAutoEnterPip();
          _updateIOSPip();
        }

        for (final element in _statusListeners) {
          element(playing ? .playing : .paused);
        }

        final seconds = videoPlayerController!.state.position.inSeconds;
        if (seconds != 0) {
          makeHeartBeat(seconds, type: .status);
        }
      }),

      ///completed
      stream.completed.listen((bool completed) {
        if (completed) {
          _playerStatus.value = .completed;
          _startWakeLockTimer();

          for (final element in _statusListeners) {
            element(.completed);
          }

          makeHeartBeat(-1, type: .completed);
          if (isLive) _onLiveError?.call(isOpenFailed: false);
        }
      }),

      /// position
      stream.position.listen((Duration position) {
        final posInSeconds = position.inSeconds;

        if (posInSeconds != this.position.value) {
          if (posInSeconds == 0 && playerStatus.isPlaying) {
            _updatePlaybackState(position: position);
          }

          this.position.value = posInSeconds;

          makeHeartBeat(posInSeconds);
        }

        _checkMixedStarts(position);
        _checkVideoSwitch(position);

        for (final element in _positionListeners) {
          element(position);
        }
      }),
      stream.duration.listen((Duration duration) {
        updateDuration(duration);
        _updateIOSPip();
      }),
      stream.buffer.listen((Duration buffer) {
        if (!_isBufferedBySource) buffered.value = buffer.inSeconds;
      }),
      stream.buffering.listen((bool buffering) {
        if (buffering) _followAudio(true);
        // 停着时不一定通知，见 [_onPropertiesChanged]
        if (playerStatus.isPlaying) {
          // 停下来缓冲时跳转、换画质，数据还没到也会通知不再缓冲，
          // 之后真的接着播时不再通知，见 [_onPropertiesChanged]
          isBuffering.value = buffering || isBuffering.value && !_isAdvancing;
          _updatePlaybackState();
        }
      }),
      if (kDebugMode)
        stream.log.listen(((PlayerLog log) {
          if (log.level == 'error' || log.level == 'fatal') {
            Utils.reportError(
              '${log.level}: ${log.prefix}: ${log.text}\n${player.current}',
              null,
            );
          } else {
            debugPrint(log.toString());
          }
        })),
      stream.error.listen((String event) {
        if (dataSource is FileSource &&
            event.startsWith("Failed to open file")) {
          return;
        }
        if (isLive) {
          if (event.startsWith("Failed to open http") ||
              event.startsWith("Can not open external file http")) {
            _onLiveError?.call(isOpenFailed: true);
          }
          return;
        }
        if (event.startsWith("Failed to open https://") ||
            event.startsWith("Can not open external file https://") ||
            //tcp: ffurl_read returned 0xdfb9b0bb
            //tcp: ffurl_read returned 0xffffff99
            event.startsWith('tcp: ffurl_read returned ')) {
          EasyThrottle.throttle(
            'controllerStream.error.listen',
            const Duration(milliseconds: 10000),
            () => Timer(const Duration(milliseconds: 3000), () {
              // if (kDebugMode) {
              //   debugPrint("isBuffering.value: ${isBuffering.value}");
              // }
              // if (kDebugMode) {
              //   debugPrint("_buffered.value: ${_buffered.value}");
              // }
              if (isBuffering.value && buffered.value == 0) {
                SmartDialog.showToast(
                  '视频链接打开失败，重试中',
                  displayTime: const Duration(milliseconds: 500),
                );
                refreshPlayer();
              }
            }),
          );
        } else if (event.startsWith('Could not open codec')) {
          SmartDialog.showToast('无法加载解码器, $event，可能会切换至软解');
        } else if (!onlyPlayAudio.value) {
          if (event.startsWith("error running") ||
              event.startsWith("Failed to open .") ||
              event.startsWith("Cannot open") ||
              event.startsWith("Can not open")) {
            return;
          }
          if (!kDebugMode) {
            Utils.reportError(
              CdnSource.restoreUrls('$event\n${player.current}'),
            );
          }
          // SmartDialog.showToast('视频加载错误, $event');
        }
      }),
    ];
  }

  /// 移除事件监听
  void _removeListeners() {
    _subscriptions?.forEach((e) => e.cancel());
    _subscriptions?.clear();
    _subscriptions = null;
    _properties?.close();
    _properties = null;
  }

  /// 跳转到 [position] 之前，要换画面的先换好。只能重新打开时返回 false
  bool _switchForSeek(Duration position) {
    if (_videoSwitch?.isMixed != false) {
      final switched = _switchedVideo;
      if (switched == null || position >= switched.start!) return true;
      // 那里还是之前的画面，或者没有内容
      if (!switched.isMixed && switched.restart() == null) return false;
    }
    // 跳转后反正要重新读，直接读要换成的
    return _switchVideoAt(position, willSeek: true);
  }

  /// 跳转至指定位置
  Future<void> seekTo(Duration position) async {
    if (_playerCount == 0) return;

    _heartDuration = position.inSeconds;

    danmakuController?.clear();
    try {
      final player = _videoPlayerController;
      if (_switchForSeek(position)) {
        _followAudio(true);
        await player?.seek(position);
      } else {
        await _reopen(player!, position, play: player.state.playing);
      }
      _updateIOSPip(position);
    } catch (e) {
      if (kDebugMode) debugPrint('seek failed: $e');
    }
  }

  /// 设置倍速
  Future<void> setPlaybackSpeed(double speed) async {
    lastPlaybackSpeed = playbackSpeed;

    if (speed == _videoPlayerController?.state.rate) return;

    _followAudio(true);
    await _videoPlayerController?.setRate(speed);
    if (!isLive) _playbackSpeed.value = speed;
    _updatePlaybackState();
    if (danmakuController != null) {
      try {
        danmakuController?.updateOption(
          danmakuController!.option.copyWith(
            duration: DanmakuOptions.danmakuDuration / speed,
            staticDuration: DanmakuOptions.danmakuStaticDuration / speed,
          ),
        );
      } catch (_) {}
    }
  }

  /// 播放视频
  Future<void> play({bool repeat = false, bool hideControls = true}) async {
    if (_playerCount == 0) return;
    // 播放时自动隐藏控制条
    if (hideControls) controls = false;
    // repeat为true，将从头播放。播完了也是，不让播放器自己跳转，见 [seekTo]
    if (repeat || _videoPlayerController?.state.completed == true) {
      await seekTo(Duration.zero);
    }

    await _videoPlayerController?.play();

    audioSessionHandler?.setActive(true);

    _playerStatus.value = .playing;
  }

  /// 暂停播放
  Future<void> pause({bool notify = true, bool isInterrupt = false}) async {
    await _videoPlayerController?.pause();
    _playerStatus.value = .paused;

    // 主动暂停时让出音频焦点
    if (!isInterrupt) {
      audioSessionHandler?.setActive(false);
    }
  }

  /// 来电等暂时的打断结束，继续播放
  Future<void> resumeFromInterrupt() {
    // 关闭了「后台播放」时，不在后台继续
    if (!continuePlayInBackground.value &&
        const <AppLifecycleState>[.paused, .detached].contains(
          WidgetsBinding.instance.lifecycleState,
        ) &&
        !(Platform.isIOS && IOSPipHelper.isActive)) {
      pausedInBackground = true;
      return pause();
    }
    return play();
  }

  bool tripling = false;

  /// 隐藏控制条
  void hideTaskControls() {
    _timer?.cancel();
    _timer = Timer(showControlDuration, () {
      if (!isSeeking.value && !tripling && hoverDx == null) {
        controls = false;
      }
      _timer = null;
    });
  }

  void onSeekStart(int seekFrom) {
    seekPosition.value = seekFrom;
    isSeeking.value = true;
  }

  void onSeekEnd() {
    hidePreviewIfNeeded();
    hasToasted = false;
    isSeeking.value = false;
    hideTaskControls();
  }

  final RxBool volumeIndicator = false.obs;
  Timer? volumeTimer;
  bool volumeInterceptEventStream = false;

  final double maxVolume = PlatformUtils.isDesktop ? Pref.maxVolume : 1.0;
  Future<void> setVolume(double volume, {bool showIndicator = true}) async {
    if (this.volume.value != volume) {
      this.volume.value = volume;
      try {
        if (PlatformUtils.isDesktop) {
          await setVolumeCapped(_videoPlayerController, volume);
        } else {
          FlutterVolumeController.updateShowSystemUI(false);
          await FlutterVolumeController.setVolume(volume);
        }
      } catch (err) {
        if (kDebugMode) debugPrint(err.toString());
      }
    }
    if (showIndicator) {
      volumeIndicator.value = true;
    }
    volumeInterceptEventStream = true;
    volumeTimer?.cancel();
    volumeTimer = Timer(const Duration(milliseconds: 200), () {
      volumeIndicator.value = false;
      volumeInterceptEventStream = false;
      if (PlatformUtils.isDesktop) {
        setting.put(SettingBoxKey.desktopVolume, volume.toPrecision(3));
      }
    });
  }

  /// Toggle Change the videofit accordingly
  void toggleVideoFit(VideoFitType value) {
    _prefFit = videoFit.value = value;
    video.put(VideoBoxKey.cacheVideoFit, value.index);
  }

  /// 读取fit
  var _prefFit = VideoFitType.values[Pref.cacheVideoFit];
  void _initVideoFit() {
    if (_prefFit == .fill && _isVertical) {
      videoFit.value = .contain;
    } else {
      videoFit.value = _prefFit;
    }
  }

  /// 设置后台播放
  void setBackgroundPlay(bool val) {
    videoPlayerServiceHandler?.enableBackgroundPlay = val;
    if (!tempPlayerConf) {
      setting.put(SettingBoxKey.enableBackgroundPlay, val);
    }
  }

  set controls(bool visible) {
    showControls.value = visible;
    _timer?.cancel();
    if (visible) {
      hideTaskControls();
    }
  }

  Timer? longPressTimer;
  void cancelLongPressTimer() {
    longPressTimer?.cancel();
    longPressTimer = null;
  }

  /// 设置长按倍速状态 live模式下禁用
  Future<void> setLongPressStatus(bool val) async {
    if (isLive) {
      return;
    }
    if (controlsLock.value) {
      return;
    }
    if (longPressStatus.value == val) {
      return;
    }
    if (val) {
      if (playerStatus.isPlaying) {
        longPressStatus.value = val;
        HapticFeedback.lightImpact();
        await setPlaybackSpeed(
          enableAutoLongPressSpeed ? playbackSpeed * 2 : longPressSpeed,
        );
      }
    } else {
      // if (kDebugMode) debugPrint('$playbackSpeed');
      longPressStatus.value = val;
      await setPlaybackSpeed(lastPlaybackSpeed);
    }
  }

  bool get isCompleted {
    // The overlay can rebuild before the native player exists or after disposal.
    final player = _videoPlayerController;
    if (player == null || player.disposed) return false;
    return player.state.completed ||
        (durationInMilliseconds > 0 &&
            durationInMilliseconds - player.state.position.inMilliseconds <=
                50);
  }

  void toggleDanmaku() {
    final newVal = !enableShowDanmakuAdaptive.value;
    enableShowDanmakuAdaptive.value = newVal;
    if (!tempPlayerConf) {
      setting.put(
        isLive
            ? SettingBoxKey.enableShowLiveDanmaku
            : SettingBoxKey.enableShowDanmaku,
        newVal,
      );
    }
  }

  // 双击播放、暂停
  Future<void> onDoubleTapCenter() async {
    final player = _videoPlayerController;
    if (player == null || player.disposed) return;
    if (!isLive && isCompleted) {
      await seekTo(Duration.zero);
      if (_videoPlayerController != player || player.disposed) return;
      await player.play();
    } else if (player.state.playing) {
      await pause();
    } else {
      await play(hideControls: false);
    }
  }

  final RxBool mountSeekBackwardButton = false.obs;
  final RxBool mountSeekForwardButton = false.obs;

  void onDoubleTapSeekBackward() {
    mountSeekBackwardButton.value = true;
  }

  void onDoubleTapSeekForward() {
    mountSeekForwardButton.value = true;
  }

  void onForward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position + duration);
  }

  void onBackward(Duration duration) {
    onForwardBackward(videoPlayerController!.state.position - duration);
  }

  void multiBackwardStart([_]) {
    isSeeking.value = true;
    seekPosition.value = max(0, seekPosition.value - fastForBackwardInSeconds);
  }

  void multiBackwardEnd() {
    if (isSeeking.value) {
      isSeeking.value = false;
      onForwardBackward(Duration(seconds: seekPosition.value));
    } else {
      onBackward(fastForBackwardDuration);
    }
  }

  void onForwardBackward(Duration duration) {
    seekTo(
      duration.clamp(Duration.zero, videoPlayerController!.state.duration),
    ).whenComplete(play);
  }

  void doubleTapFuc(DoubleTapType type) {
    if (!enableQuickDouble) {
      onDoubleTapCenter();
      return;
    }
    switch (type) {
      case DoubleTapType.left:
        // 双击左边区域 👈
        onDoubleTapSeekBackward();
        break;
      case DoubleTapType.center:
        onDoubleTapCenter();
        break;
      case DoubleTapType.right:
        // 双击右边区域 👈
        onDoubleTapSeekForward();
        break;
    }
  }

  /// 关闭控制栏
  void onLockControl(bool val) {
    feedBack();
    controlsLock.value = val;
    if (!val && showControls.value) {
      showControls.refresh();
    }
    controls = !val;
  }

  void _setFullScreen(bool val) {
    isFullScreen.value = val;
    updateSubtitleStyle();
  }

  double screenRatio = 0.0;
  bool isManualFS = true;
  late final FullScreenMode mode = Pref.fullScreenMode;
  late final horizontalScreen = GlobalData().horizontalScreen;
  late final removeSafeArea = Pref.removeSafeArea;

  Future<void>? changeOrientation({
    required bool isVertical,
    DeviceOrientation? orientation,
  }) {
    if (orientation == null && (mode == .none || mode == .gravity)) {
      return null;
    }
    if (orientation == null &&
        (mode == .vertical ||
            (mode == .auto && isVertical) ||
            (mode == .ratio && (isVertical || screenRatio < kScreenRatio)))) {
      return portraitUpMode();
    } else {
      // https://github.com/flutter/flutter/issues/73651
      // https://github.com/flutter/flutter/issues/183708
      if (Platform.isAndroid) {
        if ((orientation ?? _orientation) == .landscapeRight) {
          return landscapeRightMode();
        } else {
          return landscapeLeftMode();
        }
      } else {
        if (orientation == .landscapeLeft) {
          return landscapeLeftMode();
        } else {
          return landscapeRightMode();
        }
      }
    }
  }

  // 全屏
  bool _fsProcessing = false;
  Future<void> triggerFullScreen({
    bool status = true,
    bool inAppFullScreen = false,
    DeviceOrientation? orientation,
    bool isManualFS = true,
  }) async {
    if (isDesktopPip) return;
    if (isFullScreen.value == status) return;

    if (_fsProcessing) return;
    _fsProcessing = true;
    this.isManualFS = isManualFS;
    try {
      if (status) {
        if (PlatformUtils.isMobile) {
          hideSystemBar();
          await changeOrientation(
            isVertical: isVertical,
            orientation: orientation,
          );
        } else {
          enterDesktopFullScreen(inAppFullScreen: inAppFullScreen);
        }
      } else {
        if (PlatformUtils.isMobile) {
          if (!removeSafeArea) {
            showSystemBar();
          }
          if (orientation == null && mode == .none) {
            return;
          }
          await resetScreenRotation();
        } else {
          exitDesktopFullScreen();
        }
      }
    } finally {
      _setFullScreen(status);
      _fsProcessing = false;
    }
  }

  void addPositionListener(ValueChanged<Duration> listener) {
    if (_playerCount == 0) return;
    _positionListeners.add(listener);
  }

  void removePositionListener(ValueChanged<Duration> listener) =>
      _positionListeners.remove(listener);

  void addStatusLister(ValueChanged<PlayerStatus> listener) {
    if (_playerCount == 0) return;
    _statusListeners.add(listener);
  }

  void removeStatusLister(ValueChanged<PlayerStatus> listener) =>
      _statusListeners.remove(listener);

  /// 上报过的播放进度，秒，播完的是 -1
  static final _reportedProgress = <int, int>{};

  /// 刚才看到哪里，毫秒，播完的是 0。没有上报过时返回 null
  static int? reportedProgress(int cid) => switch (_reportedProgress[cid]) {
    null => null,
    final progress => max(progress, 0) * 1000,
  };

  // 记录播放记录
  Future<void>? makeHeartBeat(
    int progress, {
    HeartBeatType type = .playing,
    bool isManual = false,
    dynamic aid,
    dynamic bvid,
    dynamic cid,
    dynamic epid,
    dynamic seasonId,
    dynamic pgcType,
    VideoType? videoType,
  }) {
    if (isLive ||
        !enableHeart ||
        progress == 0 ||
        (playerStatus.isPaused && !isManual)) {
      return null;
    }

    Future<void> send() {
      cid ??= this.cid;
      _reportedProgress[cid] = progress;
      return VideoHttp.heartBeat(
        aid: aid ?? _aid,
        bvid: bvid ?? _bvid,
        cid: cid,
        progress: progress,
        epid: epid ?? _epid,
        seasonId: seasonId ?? _seasonId,
        subType: pgcType ?? _pgcType,
        videoType: videoType ?? _videoType,
      );
    }

    switch (type) {
      case .playing:
        if (progress - _heartDuration >= 5) {
          _heartDuration = progress;
          return send();
        }
      case .status:
        if (progress - _heartDuration >= 2) {
          _heartDuration = progress;
          return send();
        }
      case .completed:
        if (playerStatus.isCompleted &&
            (durationInMilliseconds - positionInMilliseconds) <= 1000) {
          progress = -1;
        }
        return send();
    }
    return null;
  }

  void setPlayRepeat(PlayRepeat type) {
    playRepeat = type;
    if (!tempPlayerConf) video.put(VideoBoxKey.playRepeat, type.index);
  }

  void putSubtitleSettings() {
    setting.putAllNE({
      SettingBoxKey.subtitleFontScale: subtitleFontScale,
      SettingBoxKey.subtitleFontScaleFS: subtitleFontScaleFS,
      SettingBoxKey.subtitlePaddingH: subtitlePaddingH,
      SettingBoxKey.subtitlePaddingB: subtitlePaddingB,
      SettingBoxKey.subtitleBgOpacity: subtitleBgOpacity,
      SettingBoxKey.subtitleStrokeWidth: subtitleStrokeWidth,
      SettingBoxKey.subtitleFontWeight: subtitleFontWeight,
    });
  }

  bool _isCloseAll = false;
  bool get isCloseAll => _isCloseAll;

  Future<void>? resetScreenRotation() {
    if (horizontalScreen) {
      return fullMode();
    } else {
      return portraitUpMode();
    }
  }

  void onCloseAll() {
    _isCloseAll = true;
    if (PlatformUtils.isDesktop) exitDesktopFullScreen();
    dispose();
    Get.until((route) => route.isFirst);
  }

  void dispose() {
    // 每次减1，最后销毁
    resetScreenRotation();
    cancelLongPressTimer();
    if (!_isCloseAll && _playerCount > 1) {
      _playerCount -= 1;
      _heartDuration = 0;
      return;
    }

    _playerCount = 0;
    if (removeSafeArea) {
      showSystemBar();
    }
    danmakuController = null;
    _stopOrientationListener();
    _disableAutoEnterPip();
    setPlayCallBack(null);
    dmState.clear();
    if (showSeekPreview) {
      _clearPreview();
    }
    if (Platform.isAndroid) {
      AndroidHelper$ToDart.onUserLeaveHint = null;
    } else if (Platform.isIOS) {
      IOSPipHelper.dispose();
    }
    _timer?.cancel();
    _openingTimer?.cancel();
    _syncTimer?.cancel();
    // _position.close();
    // _playerEventSubs?.cancel();
    // _sliderPosition.close();
    // _sliderTempPosition.close();
    // _isSliderMoving.close();
    // _duration.close();
    // _buffered.close();
    // _showControls.close();
    // _controlsLock.close();

    // playerStatus.close();
    // dataStatus.close();

    if (PlatformUtils.isDesktop && isAlwaysOnTop.value) {
      WindowController.instance.window?.isAlwaysOnTop = false;
    }

    _removeListeners();
    _finishVideoSwitch(false);
    _positionListeners.clear();
    _statusListeners.clear();
    _stopWakeLockTimer();
    WakelockPlus.disable();
    if (kDebugMode) {
      debugPrint('dispose player');
    }
    _range = .sdr;
    _texture = null;
    _selecting = null;
    _hdrLayer?.hide();
    if (_output != null) {
      // 下面停下来时不会等画面关掉，所以先关掉，才能放开它的画布
      _videoPlayerController!.command(
        const ['set', 'file-local-options/vid', 'no'],
      );
    }
    Future.value(_videoPlayerController?.dispose()).whenComplete(
      () => _hdrLayer?.release(),
    );
    _videoPlayerController = null;
    _videoController = null;
    _instance = null;
    videoPlayerServiceHandler?.clear();
  }

  static void updatePlayCount() {
    if (_instance?._playerCount == 1) {
      _instance?.dispose();
    } else {
      _instance?._playerCount -= 1;
    }
  }

  void setContinuePlayInBackground() {
    continuePlayInBackground.toggle();
    if (!tempPlayerConf) {
      setting.put(
        SettingBoxKey.continuePlayInBackground,
        continuePlayInBackground.value,
      );
    }
  }

  late final Map<String, ui.Image?> previewCache = {};
  LoadingState<VideoShotData>? videoShot;
  double? hoverDx;
  late final RxBool showPreview = false.obs;
  late final showSeekPreview = Pref.showSeekPreview;
  late final previewIndex = RxnInt();

  void updatePreviewIndex(int seconds) {
    if (videoShot == null) {
      videoShot = LoadingState.loading();
      getVideoShot();
      return;
    }
    if (videoShot case Success(:final response)) {
      showPreview.value = true;
      final index = max(
        0,
        (response.index.where((item) => item <= seconds).length - 2),
      );
      if (previewIndex.value != index) {
        previewIndex.value = index;
      } else if (hoverDx != null) {
        previewIndex.refresh();
      }
    }
  }

  void hidePreviewIfNeeded() {
    if (showSeekPreview) {
      hidePreview();
    }
  }

  void hidePreview() {
    hoverDx = null;
    showPreview.value = false;
  }

  void _clearPreview() {
    hidePreview();
    previewIndex.value = null;
    videoShot = null;
    for (final i in previewCache.values) {
      i?.dispose();
    }
    previewCache.clear();
  }

  Future<void> getVideoShot() async {
    videoShot = await VideoHttp.videoshot(bvid: bvid, cid: cid!);
  }

  int _screenshotState = 0;
  Future<void> takeScreenshot() async {
    if (_screenshotState > 0) return;
    _screenshotState = 1;
    SmartDialog.showToast('截图中');
    final image = await screenshot();
    if (image != null) {
      SmartDialog.showToast('点击弹窗或按 Enter 保存截图');
      await showDialog(
        context: Get.context!,
        requestFocus: true,
        builder: (context) {
          Future<void> save() async {
            if (_screenshotState > 1) return;
            _screenshotState = 2;
            final bytes = await image.toByteData(format: .png);
            if (bytes != null) {
              final time = DurationUtils.formatDuration(
                positionInMilliseconds / 1000,
              ).replaceAll(':', '-');
              ImageUtils.saveByteImg(
                bytes: bytes.buffer.asUint8List(),
                fileName: 'screenshot_${cid}_$time',
              );
            } else {
              SmartDialog.showToast('保存失败');
            }
            Get.back();
          }

          return Focus(
            autofocus: true,
            onKeyEvent: (node, event) {
              if (event is KeyDownEvent) {
                final key = event.logicalKey;
                if (key == .keyS || key == .enter || key == .numpadEnter) {
                  save();
                  return .handled;
                }
              }
              return .ignored;
            },
            child: GestureDetector(
              onTap: save,
              child: ScreenshotLayout(
                color: ColorScheme.of(context).onInverseSurface,
                child: RawImage(image: image),
              ),
            ),
          );
        },
      );
      image.dispose();
    } else {
      SmartDialog.showToast('截图失败');
    }
    _screenshotState = 0;
  }

  void onPopInvokedWithResult(bool didPop, Object? result) {
    if (didPop) {
      if (playerStatus.isPlaying) {
        pause();
      }

      setPlayCallBack(null);

      if (Platform.isAndroid && _playerCount <= 1) {
        _disableAutoEnterPip();
        if (!setSystemBrightness) {
          ScreenBrightnessPlatform.instance.resetApplicationScreenBrightness();
        }
      }

      return;
    }

    if (controlsLock.value) {
      onLockControl(false);
      return;
    }
    if (isDesktopPip) {
      exitDesktopPip();
      return;
    }
    if (isFullScreen.value) {
      triggerFullScreen(status: false);
      return;
    }
    Get.back();
  }
}
