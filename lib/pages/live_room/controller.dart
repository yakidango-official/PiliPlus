import 'dart:async' show Timer, StreamSubscription;
import 'dart:convert' show jsonDecode;
import 'dart:io' show Platform;
import 'dart:math' as math;

import 'package:PiliPlus/common/widgets/dialog/report.dart';
import 'package:PiliPlus/common/widgets/flutter/text_field/controller.dart';
import 'package:PiliPlus/http/constants.dart';
import 'package:PiliPlus/http/live.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/super_chat_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/model_owner.dart';
import 'package:PiliPlus/models_new/live/live_danmaku/danmaku_msg.dart';
import 'package:PiliPlus/models_new/live/live_danmaku/live_emote.dart';
import 'package:PiliPlus/models_new/live/live_dm_info/data.dart';
import 'package:PiliPlus/models_new/live/live_info_by_user/medal.dart';
import 'package:PiliPlus/models_new/live/live_medal_wall/uinfo_medal.dart';
import 'package:PiliPlus/models_new/live/live_room_info_h5/data.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/stream.dart';
import 'package:PiliPlus/models_new/live/live_superchat/item.dart';
import 'package:PiliPlus/models_new/live/live_trace/data.dart';
import 'package:PiliPlus/pages/common/publish/publish_route.dart';
import 'package:PiliPlus/pages/danmaku/danmaku_model.dart';
import 'package:PiliPlus/pages/fans_medal/controller.dart';
import 'package:PiliPlus/pages/live_room/live_retry.dart';
import 'package:PiliPlus/pages/live_room/send_danmaku/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/utils/danmaku_options.dart';
import 'package:PiliPlus/services/logger.dart' show logger;
import 'package:PiliPlus/services/service_locator.dart';
import 'package:PiliPlus/tcp/live.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/accounts/account.dart';
import 'package:PiliPlus/utils/android/bindings.g.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/danmaku_utils.dart';
import 'package:PiliPlus/utils/duration_utils.dart';
import 'package:PiliPlus/utils/extension/get_ext.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/extension/rx_ext.dart';
import 'package:PiliPlus/utils/global_data.dart';
import 'package:PiliPlus/utils/num_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/theme_utils.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:canvas_danmaku/canvas_danmaku.dart';
import 'package:collection/collection.dart';
import 'package:easy_debounce/easy_throttle.dart';
import 'package:flutter/foundation.dart' show kDebugMode, kReleaseMode;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:get/get.dart';
import 'package:material_ui/material_ui.dart';

part 'package:PiliPlus/pages/live_room/controller_mixin/block.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/data.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/dm.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/dm_stream.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/dm_trim.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/like.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/medal.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/sc.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/size.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/time.dart';
part 'package:PiliPlus/pages/live_room/controller_mixin/trace.dart';

const int _kMaxChatCount = 500;
const int _kTrimCount = _kMaxChatCount + 50;
const int _kSafeTrimIndex = 200;

class LiveRoomController extends GetxController
    with
        _LiveDataMixin,
        _LiveSCMixin,
        _LiveTimeMixin,
        _LiveTraceMixin,
        _LiveMedalMixin,
        _LiveBlockMixin,
        _LiveDMMixin,
        _LiveDMTrimMixin,
        _LiveDMStreamMixin,
        _LiveSizeMixin,
        _LiveLikeMixin {
  LiveRoomController(this.heroTag);
  final String heroTag;

  @override
  int roomId = Get.arguments;
  @override
  final plPlayerController = PlPlayerController.getInstance(isLive: true);

  void startService({bool startTrace = true, bool startDM = true}) {
    _startLiveTimeTimer();
    if (startTrace) _startLiveTraceTimer();
    if (startDM) startLiveMsgStream();
  }

  void stopService({bool stopTrace = true, bool stopDM = true}) {
    _stopLiveTimeTimer();
    if (stopTrace) _stopLiveTraceTimer();
    if (stopDM) stopLiveMsgStream();
  }

  @override
  void onInit() {
    super.onInit();
    _networkSub = ConnectivityUtils.onSwitched.listen(_onNetworkSwitched);
    Future.wait(
      [queryLiveUrl(autoFullScreenFlag: true), queryLiveInfoH5()],
    ).whenComplete(_initLiveTraceIfNeeded);
    if (heartbeat.isLogin && !Pref.historyPause) {
      VideoHttp.roomEntryAction(roomId: roomId);
    }
  }

  Future<void>? playerInit({
    bool autoplay = true,
    bool autoFullScreenFlag = false,
  }) {
    if (videoUrl == null) {
      return null;
    }
    return plPlayerController.setDataSource(
      NetworkSource(videoSource: videoUrl!, audioSource: null),
      isLive: true,
      autoplay: autoplay,
      isVertical: isVertical.value,
      autoFullScreenFlag: autoFullScreenFlag,
    );
  }

  late final _retry = LiveRetry(
    openNextLine: _openNextLine,
    renew: _requestLiveUrl,
    open: () async {
      final isLoaded = this.isLoaded.value;
      await _openLiveUrl();
      // 进入时未开播，现在才开播
      if (!isLoaded) _initLiveTraceIfNeeded();
    },
    onStop: _onRetryStop,
  );
  bool get isReconnecting => _retry.isActive;

  StreamSubscription<void>? _networkSub;
  int _requestId = 0;

  /// 用户暂停的时间，播放中为 null
  DateTime? _pausedAt;
  bool get isPaused => _pausedAt != null;

  /// 未开播或已下播，等开播消息
  bool _isEnded = false;

  /// 播放器正被另一个播放页使用
  bool get _isCovered {
    final owner = PlPlayerController.playOwner?.tag;
    return owner != null && owner != heroTag;
  }

  bool get _isPlaying =>
      plPlayerController.playerStatus.isPlaying &&
      !plPlayerController.isBuffering.value;

  /// 重新获取地址并播放。[silent] 时不弹窗，失败后自动重试
  Future<void> queryLiveUrl({
    bool autoFullScreenFlag = false,
    bool autoplay = true,
    bool silent = false,
  }) async {
    _retry.cancel();
    _pausedAt = autoplay ? null : DateTime.now();
    switch (await _requestLiveUrl(silent: silent)) {
      case .success:
        await _openLiveUrl();
      case .notLive when _isEnded || !silent:
        _onLiveEnd();
      case .notLive:
        _retry.onInterrupted();
      // 手动刷新失败时，原来的流可能还能播放
      case .failure when silent || isLoaded.value && !_isPlaying:
        _retry.onInterrupted();
      case .failure || .canceled:
    }
  }

  Future<LiveRenewResult> _requestLiveUrl({bool silent = true}) async {
    final id = ++_requestId;
    currentQn.value ??= .fromCode(
      await ConnectivityUtils.isWiFi
          ? Pref.liveQuality
          : Pref.liveQualityCellular,
    );
    final res = await LiveHttp.liveRoomInfo(
      roomId: roomId,
      qn: currentQn.value!.code,
      onlyAudio: plPlayerController.onlyPlayAudio.value,
    );
    if (id != _requestId || isClosed || _isCovered) return .canceled;
    if (res case Success(:final response)) {
      if (response.liveStatus != 1) {
        if (!silent) _showDialog('当前直播间未开播');
        return .notLive;
      }
      final playurl = response.playurlInfo?.playurl;
      if (playurl == null) {
        if (!silent) _showDialog('无法获取播放地址');
        return .failure;
      }

      // uid
      ruid = response.uid;

      // roomId
      if (response.roomId case final roomId?) {
        this.roomId = roomId;
      }

      // live time
      liveTime.value = response.liveTime;
      _startLiveTimeTimer();

      isVertical.value = response.isPortrait ?? false;
      stream = playurl.stream;
      _initStreamIndex();
      _initLines(_lines.firstOrNull?.$1 ?? 0);
      return .success;
    } else {
      if (!silent) _showDialog(res.toString());
      return .failure;
    }
  }

  Future<void> _openLiveUrl() async {
    await Future.wait([
      ?_openLine(),
      if (!isLoaded.value && isMainLogin) _fetchBlockRules(),
    ]);
    isLoaded.value = true;
  }

  late List<Stream> stream;
  int streamIndex = 0;
  int formatIndex = 0;
  int codecIndex = 0;

  /// 正在使用的线路
  int liveUrlIndex = 0;

  /// 从用户选择的线路开始，打不开时依次往后换
  List<(int, String)> _lines = const [];
  int _line = 0;

  void _initStreamIndex() {
    final pref = Pref.liveStream;
    if (pref != null) {
      try {
        final String protocolName = pref[0];
        final String formatName = pref[1];
        final String codecName = pref[2];
        for (var (i, s) in stream.indexed) {
          if (s.protocolName == protocolName) {
            streamIndex = i;
            for (var (j, f) in s.format.indexed) {
              if (f.formatName == formatName) {
                formatIndex = j;
                for (var (k, c) in f.codec.indexed) {
                  if (c.codecName == codecName) {
                    codecIndex = k;
                    return;
                  }
                }
              }
            }
          }
        }
      } catch (_) {}
    }
  }

  Future<void>? initLiveUrl({
    int streamIndex = 0,
    int formatIndex = 0,
    int codecIndex = 0,
    int liveUrlIndex = 0,
  }) {
    _retry.cancel();
    _pausedAt = null;
    this.streamIndex = streamIndex;
    this.formatIndex = formatIndex;
    this.codecIndex = codecIndex;
    _initLines(liveUrlIndex);
    return _openLine();
  }

  void _initLines(int index) {
    final CodecItem item = stream
        .getOrFirst(streamIndex)
        .format
        .getOrFirst(formatIndex)
        .codec
        .getOrFirst(codecIndex);
    acceptQnList = item.acceptQn;
    // 以服务端返回的码率为准
    currentQn.value = item.currentQn;
    _lines = VideoUtils.getLiveCdnUrls(item, index: index);
    _line = 0;
  }

  Future<void>? _openLine() {
    final (index, url) = _lines[_line];
    liveUrlIndex = index;
    videoUrl = url;
    _isEnded = false;
    return playerInit(autoplay: !isPaused)?.whenComplete(_startSizeSub);
  }

  bool _openNextLine() {
    if (_line + 1 >= _lines.length) return false;
    _line++;
    _openLine();
    return true;
  }

  void onLiveError({required bool isOpenFailed}) {
    if (_isEnded) return;
    if (isOpenFailed) {
      _retry.onOpenFailed();
    } else {
      _retry.onInterrupted();
    }
    // 缓冲已播完，等待期间显示加载中
    if (_retry.isActive &&
        plPlayerController.videoPlayerController!.state.completed) {
      plPlayerController.dataStatus.value = .loading;
    }
  }

  void onPosition(Duration position) {
    if (position > Duration.zero) _retry.onPlaying();
  }

  void onPlay() {
    if (_isCovered) return;
    startService();
    if (_isEnded) {
      queryLiveUrl();
      return;
    }
    if (_pausedAt case final pausedAt?) {
      _pausedAt = null;
      // 暂停超过 15 秒，重新获取地址，回到最新画面
      if (DateTime.now().difference(pausedAt) >= const Duration(seconds: 15)) {
        _retry.restart(.zero);
      }
    }
  }

  void onPause() {
    // 换地址、断流、下播时也会暂停，这时保留弹幕连接
    if (_isCovered ||
        _isEnded ||
        plPlayerController.processing ||
        plPlayerController.videoPlayerController!.state.completed) {
      return;
    }
    _pausedAt ??= DateTime.now();
    stopService();
  }

  void _onNetworkSwitched(_) {
    if (_isCovered) return;
    _msgStream?.onNetworkSwitched();
    if (!_isEnded && isLoaded.value) _retry.restart();
  }

  void _onRetryStop({required bool isEnded}) {
    if (!isEnded) {
      plPlayerController.dataStatus.value = .loaded;
      SmartDialog.showToast('直播连接失败，请稍后刷新重试');
      return;
    }
    _onLiveEnd(notify: true);
  }

  /// 停止播放，留在直播间等开播
  void _onLiveEnd({bool notify = false}) {
    if (notify && !_isEnded) {
      if (Get.currentRoute.startsWith('/liveRoom')) {
        _showDialog('直播已结束');
      } else {
        SmartDialog.showToast('直播已结束');
      }
    }
    _isEnded = true;
    _retry.cancel();
    if (isLoaded.value) {
      plPlayerController
        ..pause()
        ..dataStatus.value = .loaded;
    }
    stopService(stopDM: false);
    startLiveMsgStream();
  }

  /// 流名，如 /live-bvc/1/live_x.flv、/live-bvc/1/live_x/index.m3u8 中的 live_x
  static final _streamName = RegExp(r'/(live_[^/]+?)(?:\.flv|\.m3u8|/)');

  static final _random = math.Random();

  @override
  void onLiveMessage(Map<String, dynamic> message) {
    if (_isCovered) return;
    switch (message['cmd']) {
      case 'PREPARING':
        _onLiveEnd(notify: true);
      case 'LIVE':
        final range = message['refresh_delay_range'];
        final int minDelay = range?['min'] ?? 0;
        final int maxDelay = range?['max'] ?? 0;
        // 已在播放时，服务端要求才刷新
        if (_isPlaying && (minDelay <= 0 || maxDelay <= 0)) return;
        _retry.restart(_randomDelay(minDelay, maxDelay));
      case 'PLAYURL_RELOAD':
        final option = message['data']?['reload_option'];
        final List? names = option?['reload_stream_name'];
        if (videoUrl == null ||
            names != null &&
                !names.contains(_streamName.firstMatch(videoUrl!)?[1])) {
          return;
        }
        _retry.restart(_randomDelay(0, option?['scatter'] ?? 1000));
    }
  }

  static Duration _randomDelay(int min, int max) => Duration(
    milliseconds: max > min ? min + _random.nextInt(max - min + 1) : min,
  );

  Future<void> queryLiveInfoH5() async {
    final res = await LiveHttp.liveRoomInfoH5(roomId: roomId);
    if (res case Success(:final response)) {
      roomInfoH5.value = response;
      title.value = response.roomInfo?.title ?? '';
      watchedShow.value = response.watchedShow?.textLarge;
      videoPlayerServiceHandler?.onVideoDetailChange(response, roomId, heroTag);
    } else {
      res.toast();
    }
  }

  void _showDialog(String title) {
    showDialog(
      context: Get.context!,
      builder: (_) => AlertDialog(
        title: Text(title),
        actions: [
          TextButton(
            onPressed: Get.back,
            child: Text(
              '关闭',
              style: TextStyle(color: ThemeUtils.theme.colorScheme.outline),
            ),
          ),
          TextButton(
            onPressed: () {
              if (plPlayerController.isDesktopPip) {
                plPlayerController.exitDesktopPip();
              }
              Get
                ..back()
                ..back();
            },
            child: const Text('退出'),
          ),
        ],
      ),
    );
  }

  @override
  void onClose() {
    _networkSub?.cancel();
    _retry.cancel();
    stopService();
    super.onClose();
  }

  // 修改画质
  Future<void>? changeQn(LiveQuality qn) {
    if (currentQn.value == qn) {
      return null;
    }
    currentQn.value = qn;
    return queryLiveUrl();
  }

  void toastNotLogin() {
    SmartDialog.showToast('账号未登录');
  }

  void onSendDanmaku([bool fromEmote = false]) {
    if (kReleaseMode && !isMainLogin) {
      toastNotLogin();
      return;
    }
    getUserMedal();
    Get.key.currentState!.push(
      PublishRoute(
        barrierColor: Colors.transparent,
        pageBuilder: (context, animation, secondaryAnimation) {
          return Theme(
            data: ThemeUtils.darkTheme,
            child: LiveSendDmPanel(
              liveRoomController: this,
              items: savedDanmaku,
              autofocus: !fromEmote,
              panelType: fromEmote ? .emoji : .none,
              onSave: (msg) {
                if (msg.isEmpty) {
                  savedDanmaku?.clear();
                  savedDanmaku = null;
                } else {
                  savedDanmaku = msg.toList();
                }
              },
            ),
          );
        },
        transitionDuration: fromEmote
            ? const Duration(milliseconds: 400)
            : PlatformUtils.isDesktop
            ? const Duration(milliseconds: 350)
            : const Duration(milliseconds: 400),
      ),
    );
  }

  void onAtUser(DanmakuMsg item) {
    savedDanmaku = [
      RichTextItem.fromStart(
        '@${item.name} ',
        rawText: item.extra.mid.toString(),
        type: .at,
        id: item.extra.id.toString(),
      ),
    ];
    onSendDanmaku();
  }

  void reportSC(SuperChatItem item) {
    if (!isMainLogin) {
      toastNotLogin();
      return;
    }
    autoWrapReportDialog(
      Get.context!,
      ReportOptions.liveDanmakuReport,
      withContent: ReportOptions.liveDanmakuReportCheck,
      contentRequired: ReportOptions.liveDanmakuReportCheck,
      (reasonType, reasonDesc, banUid) {
        return LiveHttp.superChatReport(
          id: item.id,
          roomId: roomId,
          uid: item.uid,
          msg: item.message,
          reason: ReportOptions.liveDanmakuReport['']![reasonType]!,
          ts: item.ts,
          token: item.token,
        );
      },
    );
  }

  void toggleDanmaku() {
    final newVal = !plPlayerController.enableShowLiveDanmaku.rawValue;
    plPlayerController.enableShowLiveDanmaku.value = newVal;
    if (!plPlayerController.tempPlayerConf) {
      GStorage.setting.put(
        SettingBoxKey.enableShowLiveDanmaku,
        newVal,
      );
    }
  }
}
