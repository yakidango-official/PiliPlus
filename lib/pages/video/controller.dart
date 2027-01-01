import 'dart:async';
import 'dart:convert' show utf8, jsonDecode;
import 'dart:io' show Platform, File;
import 'dart:math' show min;

import 'package:PiliPlus/common/style.dart';
import 'package:PiliPlus/common/widgets/modal_bottom_sheet_layout.dart';
import 'package:PiliPlus/common/widgets/pair.dart';
import 'package:PiliPlus/common/widgets/progress_bar/segment_progress_bar.dart';
import 'package:PiliPlus/common/widgets/scaffold/mini_scaffold.dart';
import 'package:PiliPlus/grpc/bilibili/app/listener/v1.pbenum.dart'
    show PlaylistSource;
import 'package:PiliPlus/grpc/dm.dart';
import 'package:PiliPlus/http/browser_ua.dart';
import 'package:PiliPlus/http/fav.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/user.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/action_type.dart';
import 'package:PiliPlus/models/common/sponsor_block/post_segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_model.dart';
import 'package:PiliPlus/models/common/sponsor_block/segment_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models/common/video/source_type.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/media_list/media_list.dart';
import 'package:PiliPlus/models_new/pgc/pgc_info_model/result.dart';
import 'package:PiliPlus/models_new/video/video_detail/data.dart';
import 'package:PiliPlus/models_new/video/video_detail/dimension.dart';
import 'package:PiliPlus/models_new/video/video_detail/episode.dart' as ugc;
import 'package:PiliPlus/models_new/video/video_pbp/data.dart';
import 'package:PiliPlus/models_new/video/video_play_info/subtitle.dart';
import 'package:PiliPlus/models_new/video/video_stein_edgeinfo/data.dart';
import 'package:PiliPlus/pages/audio/view.dart';
import 'package:PiliPlus/pages/common/publish/publish_route.dart';
import 'package:PiliPlus/pages/search/widgets/search_text.dart';
import 'package:PiliPlus/pages/sponsor_block/block_mixin.dart';
import 'package:PiliPlus/pages/video/download_panel/view.dart';
import 'package:PiliPlus/pages/video/introduction/local/controller.dart';
import 'package:PiliPlus/pages/video/introduction/pgc/controller.dart';
import 'package:PiliPlus/pages/video/introduction/ugc/controller.dart';
import 'package:PiliPlus/pages/video/medialist/view.dart';
import 'package:PiliPlus/pages/video/note/view.dart';
import 'package:PiliPlus/pages/video/post_panel/view.dart';
import 'package:PiliPlus/pages/video/send_danmaku/view.dart';
import 'package:PiliPlus/plugin/pl_player/controller.dart';
import 'package:PiliPlus/plugin/pl_player/models/data_source.dart';
import 'package:PiliPlus/plugin/pl_player/models/heart_beat_type.dart';
import 'package:PiliPlus/plugin/pl_player/models/play_status.dart';
import 'package:PiliPlus/services/cdn_source/cdn_source.dart';
import 'package:PiliPlus/services/download/download_service.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/connectivity_utils.dart';
import 'package:PiliPlus/utils/extension/nested_scroll_ext.dart';
import 'package:PiliPlus/utils/page_utils.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/platform_utils.dart';
import 'package:PiliPlus/utils/reply_scheme_helper.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/subtitle_utils.dart';
import 'package:PiliPlus/utils/theme_utils.dart';
import 'package:PiliPlus/utils/utils.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:collection/collection.dart';
import 'package:dio/dio.dart' show Options;
import 'package:extended_nested_scroll_view/extended_nested_scroll_view.dart'
    show ExtendedNestedScrollViewState, NestedScrollPosition;
import 'package:flutter/foundation.dart' show kDebugMode, compute;
import 'package:flutter_smart_dialog/flutter_smart_dialog.dart';
import 'package:flutter_volume_controller/flutter_volume_controller.dart';
import 'package:get/get.dart';
import 'package:hive_ce/hive.dart';
import 'package:material_ui/material_ui.dart';
import 'package:media_kit/media_kit.dart' hide Subtitle;

typedef SubtitleData = ({bool isData, String id});

class VideoDetailController extends GetxController
    with GetTickerProviderStateMixin, BlockMixin {
  /// 路由传参
  late final Map args;
  late String bvid;
  late int aid;
  late final RxInt cid;
  int? epId;
  int? seasonId;
  int? pgcType;
  late final String heroTag;
  late final RxString cover;

  // 视频类型 默认投稿视频
  late final VideoType videoType;
  @override
  late final isUgc = videoType == VideoType.ugc;
  VideoType? _actualVideoType;
  late final localIntroCtr = Get.find<LocalIntroController>(tag: heroTag);
  late final ugcIntroCtr = Get.find<UgcIntroController>(tag: heroTag);
  late final pgcIntroCtr = Get.find<PgcIntroController>(tag: heroTag);

  // 页面来源 稍后再看 收藏夹
  late bool isPlayAll;
  late SourceType sourceType;
  late BiliDownloadEntryInfo entry;
  @override
  late bool isFileSource;
  late bool _mediaDesc = false;
  late final RxList<MediaListItemModel> mediaList = <MediaListItemModel>[].obs;
  late String watchLaterTitle;

  /// tabs相关配置
  late TabController tabCtr;

  // 请求返回的视频信息
  late PlayUrlModel data;
  final RxBool videoState = false.obs;

  /// 播放器配置 画质 音质 解码格式
  final Rxn<VideoQuality> currentVideoQa = Rxn<VideoQuality>();
  AudioQuality? currentAudioQa;
  late VideoDecodeFormatType currentDecodeFormats;

  // 是否开始自动播放 存在多p的情况下，第二p需要为true
  final RxBool _autoPlay = Pref.autoPlayEnable.obs;

  final videoPlayerKey = GlobalKey();
  final childKey = GlobalKey<MiniScaffoldState>();

  final plPlayerController = PlPlayerController.getInstance()
    ..brightness.value = -1;
  bool get setSystemBrightness => plPlayerController.setSystemBrightness;
  bool get removeSafeArea => plPlayerController.removeSafeArea;
  double get uiScale => plPlayerController.uiScale;

  late VideoItem firstVideo;
  String? videoUrl;
  String? audioUrl;

  /// 正在播放的流，[videoUrl]、[audioUrl] 是它的 cdn:// 地址
  CdnSession? _cdnSession;

  /// [_cdnSession] 里登记的各路流，播放中换成别的时增加
  List<BaseItem> _items = const [];

  /// 播放中可以换成的画面，见 [NetworkSource.videos]
  List<String>? _videoUrls;

  /// 用列表随带的地址开播后，还在请求的 playurl，见 [_supplement]
  Future<LoadingState<PlayUrlModel>>? _playUrl;

  /// 提前请求的下一个视频，见 [preloadNext]
  ({int cid, Future<LoadingState<PlayUrlModel>> playUrl})? _next;
  StreamSubscription<void>? _switchedListener;
  VoidCallback? _cancelPreload;
  Duration? defaultST;
  Duration? playedTime;
  String playedTimePos(bool hasParams) {
    final pos = playedTime?.inMilliseconds;
    if (pos != null && pos > 0) {
      return '${hasParams ? '&' : '?'}t=${pos / 1000}';
    }
    return '';
  }

  // 亮度
  double? brightness;

  int? _rotate = PlatformUtils.isDesktop ? 0 : null;
  int calcRotate(int value) => (_rotate! + value) % 360;
  set rotate(int value) {
    if (_rotate == value) return;
    final player = plPlayerController.videoPlayerController;
    if (player == null) return;
    _rotate = value;
    player.setProperty('video-rotate', _rotate.toString());
  }

  VoidCallback? onShowSettingSheet;
  AnimationController? _toolbarAnimCtr;
  AnimationController get toolbarAnimCtr =>
      _toolbarAnimCtr ??= AnimationController(
        vsync: this,
        duration: const Duration(milliseconds: 100),
      );

  Box setting = GStorage.setting;

  // 预设的解码格式
  late List<VideoDecodeFormatType> preferCodecs = Pref.preferCodecs;

  bool get showReply => isFileSource
      ? false
      : isUgc
      ? plPlayerController.showVideoReply
      : plPlayerController.showBangumiReply;

  bool get showRelatedVideo =>
      isFileSource ? false : plPlayerController.showRelatedVideo;

  ScrollController? introScrollCtr;
  ScrollController get effectiveIntroScrollCtr =>
      introScrollCtr ??= ScrollController();

  PlayerStatus? playerStatus;

  late final nestedKey = GlobalKey<ExtendedNestedScrollViewState>();
  ScrollController? _nestedScrollController;
  ScrollController get nestedScrollController =>
      _nestedScrollController ??= ScrollController();

  late double ratio;
  late bool verticalLayout;
  late final RxBool isVertical;
  late final RxDouble scrollRatio = 0.0.obs;

  late double videoHeight;
  late double minVideoHeight;
  late double maxVideoHeight;
  late double lastPinnedHeight = maxVideoHeight;

  void onSetVideoConstraints(
    double videoHeight,
    double minVideoHeight,
    double maxVideoHeight,
  ) {
    this.videoHeight = videoHeight;
    this.minVideoHeight = minVideoHeight;
    this.maxVideoHeight = maxVideoHeight;
  }

  void _refreshPage() {
    final positions = _nestedScrollController?.positions;
    if (positions == null || positions.isEmpty) return;
    (positions.single as NestedScrollPosition).localJumpTo(0);
    nestedKey.currentState?.refresh();
  }

  void animToTop([_]) {
    nestedKey.currentState?.animToTop();
  }

  bool _needRefreshOnDimensionChanged(bool isVertical) {
    if (isFullScreen) {
      if (PlatformUtils.isMobile) {
        plPlayerController.changeOrientation(isVertical: isVertical);
      }
      return false;
    }
    return true;
  }

  @pragma('vm:notify-debugger-on-exception')
  void _setVideoHeight() {
    try {
      var width = firstVideo.width;
      var height = firstVideo.height;
      if (width == null || height == null) {
        if (isUgc && !isFileSource) {
          final cid = this.cid.value;
          final part = ugcIntroCtr.videoDetail.value.pages?.firstWhereOrNull(
            (e) => e.cid == cid,
          );
          if (part != null && part.dimension != null) {
            final dimension = part.dimension!;
            width = dimension.width;
            height = dimension.height;
          } else {
            return;
          }
        } else {
          return;
        }
      }

      final layoutInfo = Dimension.calcLayoutInfo(width, height);
      final newRatio = layoutInfo.ratio;
      final newIsVertical = layoutInfo.isVertical;
      verticalLayout = layoutInfo.verticalLayout;
      final needsRefresh = ratio != newRatio;
      ratio = newRatio;

      if (_nestedScrollController?.hasClients != true) {
        if (isVertical.rawValue != newIsVertical) {
          isVertical.value = newIsVertical;
          _needRefreshOnDimensionChanged(newIsVertical);
        }
        return;
      }
      if (isVertical.rawValue != newIsVertical) {
        isVertical.value = newIsVertical;
        if (_needRefreshOnDimensionChanged(newIsVertical) || needsRefresh) {
          _refreshPage();
        }
      } else if (needsRefresh) {
        _refreshPage();
      }
    } catch (_) {}
  }

  final isLoginVideo = Accounts.get(AccountType.video).isLogin;

  late final watchProgress = GStorage.watchProgress;
  void cacheLocalProgress() {
    if (plPlayerController.playerStatus.isCompleted) {
      watchProgress.put(cid.value.toString(), entry.totalTimeMilli);
    } else if (playedTime case final playedTime?) {
      watchProgress.put(cid.value.toString(), playedTime.inMilliseconds);
    }
  }

  void _initLocalSkipIfNeeded() {
    if (plPlayerController.enableBlock) {
      resetBlock();
      if (entry.segments case final list? when list.isNotEmpty) {
        handleSBData(list);
      }
    }
  }

  void initFileSource(BiliDownloadEntryInfo entry) {
    this.entry = entry;
    // block
    _initLocalSkipIfNeeded();
    // viewPoint
    if (plPlayerController.showViewPoints) {
      final viewPoints = entry.viewPoints;
      if (viewPoints != null && viewPoints.isNotEmpty) {
        try {
          final duration = (entry.totalTimeMilli / 1000);
          viewPointList.value = viewPoints
              .map((e) => e.toSegment(duration))
              .toList();
        } catch (_) {
          if (kDebugMode) rethrow;
        }
      }
    }
    // subtitle
    final subtitles = entry.subtitles;
    if (subtitles != null && subtitles.isNotEmpty) {
      this.subtitles.assignAll(subtitles);
      vttSubtitlesIndex.value = 0;
    }
    // volume
    volume = entry.volume;
    final audioQuality = entry.audioQuality;
    currentAudioQa = audioQuality == null ? null : .fromCode(audioQuality);
    firstVideo = VideoItem(
      id: entry.preferedVideoQuality,
      quality: VideoQuality.fromCode(entry.preferedVideoQuality),
      width: entry.ep?.width ?? entry.pageData?.width ?? 1,
      height: entry.ep?.height ?? entry.pageData?.height ?? 1,
    );
    if (watchProgress.get(cid.value.toString()) case final int progress?) {
      if (progress >= entry.totalTimeMilli - 400) {
        defaultST = Duration.zero;
      } else {
        defaultST = Duration(milliseconds: progress);
      }
    } else {
      defaultST = Duration.zero;
    }
    data = PlayUrlModel(timeLength: entry.totalTimeMilli);
    _setVideoHeight();
  }

  @override
  void onInit() {
    super.onInit();
    args = Get.arguments;
    videoType = args['videoType'];
    if (videoType == VideoType.pgc) {
      if (!isLoginVideo) {
        _actualVideoType = VideoType.ugc;
      }
    }

    bvid = args['bvid'];
    aid = args['aid'];
    cid = RxInt(args['cid']);
    epId = args['epId'];
    seasonId = args['seasonId'];
    pgcType = args['pgcType'];
    heroTag = args['heroTag'];
    cover = RxString(args['cover'] ?? '');

    final Dimension? dimension = args['dimension'];
    final layoutInfo = dimension?.layoutInfo ?? Dimension.kVideoLayoutInfo;
    ratio = layoutInfo.ratio;
    isVertical = RxBool(layoutInfo.isVertical);
    verticalLayout = layoutInfo.verticalLayout;

    sourceType = args['sourceType'] ?? SourceType.normal;
    isFileSource = sourceType == SourceType.file;
    isPlayAll = sourceType != SourceType.normal && !isFileSource;
    if (isFileSource) {
      initFileSource(args['entry']);
    } else if (isPlayAll) {
      watchLaterTitle = args['favTitle'];
      _mediaDesc = args['desc'];
      getMediaList();
    }

    tabCtr = TabController(
      length: 2,
      vsync: this,
      initialIndex: Pref.defaultShowComment || args.containsKey(rootRpIdKey)
          ? 1
          : 0,
    );
  }

  Future<void> getMediaList({
    bool isReverse = false,
    bool isLoadPrevious = false,
  }) async {
    final count = args['count'];
    if (!isReverse && count != null && mediaList.length >= count) {
      return;
    }
    final res = await UserHttp.getMediaList(
      type: args['mediaType'] ?? sourceType.mediaType,
      bizId: args['mediaId'] ?? -1,
      ps: 20,
      direction: isLoadPrevious ? true : false,
      oid: isReverse
          ? null
          : mediaList.isEmpty
          ? args['isContinuePlaying'] == true
                ? args['oid']
                : null
          : isLoadPrevious
          ? mediaList.first.aid
          : mediaList.last.aid,
      otype: isReverse
          ? null
          : mediaList.isEmpty
          ? null
          : isLoadPrevious
          ? mediaList.first.type
          : mediaList.last.type,
      desc: _mediaDesc,
      sortField: args['sortField'] ?? 1,
      withCurrent: mediaList.isEmpty && args['isContinuePlaying'] == true
          ? true
          : false,
    );
    if (res case Success(:final response)) {
      if (response.mediaList.isNotEmpty) {
        if (isReverse) {
          mediaList.value = response.mediaList;
          for (final item in mediaList) {
            if (item.cid != null) {
              try {
                ugcIntroCtr.onChangeEpisode(item);
              } catch (_) {}
              break;
            }
          }
        } else if (isLoadPrevious) {
          mediaList.insertAll(0, response.mediaList);
        } else {
          mediaList.addAll(response.mediaList);
        }
      }
    } else {
      res.toast();
    }
  }

  void showMediaListPanel(BuildContext context) {
    if (mediaList.isNotEmpty) {
      Widget panel() => MediaListPanel(
        mediaList: mediaList,
        onChangeEpisode: (episode) {
          try {
            ugcIntroCtr.onChangeEpisode(episode);
          } catch (_) {}
        },
        panelTitle: watchLaterTitle,
        bvid: bvid,
        count: args['count'],
        loadMoreMedia: getMediaList,
        desc: _mediaDesc,
        onReverse: () {
          _mediaDesc = !_mediaDesc;
          getMediaList(isReverse: true);
        },
        loadPrevious: args['isContinuePlaying'] == true
            ? () => getMediaList(isLoadPrevious: true)
            : null,
        onDelete:
            sourceType == SourceType.watchLater ||
                (sourceType == SourceType.fav && args['isOwner'] == true)
            ? (item, index) async {
                if (sourceType == SourceType.watchLater) {
                  final res = await UserHttp.toViewDel(aids: item.aid!);
                  if (res.isSuccess) {
                    mediaList.removeAt(index);
                  }
                } else {
                  final res = await FavHttp.favVideo(
                    resources: '${item.aid}:${item.type}',
                    delIds: '${args['mediaId']}',
                  );
                  if (res.isSuccess) {
                    mediaList.removeAt(index);
                    SmartDialog.showToast('取消收藏');
                  } else {
                    res.toast();
                  }
                }
              }
            : null,
      );
      if (plPlayerController.isFullScreen.value || showVideoSheet) {
        PageUtils.showVideoBottomSheet(
          context,
          child: plPlayerController.darkVideoPage
              ? Theme(data: ThemeUtils.darkTheme, child: panel())
              : panel(),
        );
      } else {
        childKey.currentState?.showBottomSheet(
          constraints: const BoxConstraints(),
          (context) => panel(),
        );
      }
    } else {
      getMediaList();
    }
  }

  bool isPortrait = true;

  bool get horizontalScreen => plPlayerController.horizontalScreen;

  bool get showVideoSheet =>
      (!horizontalScreen && !isPortrait) || plPlayerController.isDesktopPip;

  @override
  late final RxString videoLabel = ''.obs;
  @override
  int? get timeLength => data.timeLength;
  @override
  BlockConfigMixin get blockConfig => plPlayerController;
  @override
  Player? get player => plPlayerController.videoPlayerController;
  @override
  bool get isFullScreen => plPlayerController.isFullScreen.value;
  @override
  bool get autoPlay => _autoPlay.value;
  set autoPlay(bool value) => _autoPlay.value = value;
  @override
  bool get preInitPlayer => plPlayerController.preInitPlayer;
  @override
  int get currPosInMilliseconds =>
      defaultST?.inMilliseconds ?? plPlayerController.positionInMilliseconds;
  @override
  Future<void> onSeek(Duration duration) => plPlayerController.seekTo(duration);

  @override
  Widget buildItem(Object item, Animation<double> animation) {
    final theme = ThemeUtils.theme;
    return Align(
      alignment: Alignment.centerLeft,
      child: SlideTransition(
        position: animation.drive(
          Tween<Offset>(
            begin: const Offset(-1.0, 0.0),
            end: Offset.zero,
          ),
        ),
        child: Padding(
          padding: const EdgeInsets.only(top: 5),
          child: GestureDetector(
            onHorizontalDragUpdate: (DragUpdateDetails details) {
              if (details.delta.dx < 0) {
                onRemoveItem(listData.indexOf(item), item);
              }
            },
            child: SearchText(
              bgColor: theme.colorScheme.secondaryContainer.withValues(
                alpha: 0.8,
              ),
              textColor: theme.colorScheme.onSecondaryContainer,
              padding: const .symmetric(horizontal: 8, vertical: 4),
              fontSize: 14,
              text: item is SegmentModel
                  ? '跳过: ${item.segmentType.shortTitle}'
                  : '上次看到第${(item as int) + 1}P，点击跳转',
              onTap: (_) {
                if (item is int) {
                  try {
                    final part = ugcIntroCtr.videoDetail.value.pages![item];
                    ugcIntroCtr.onChangeEpisode(part);
                    SmartDialog.showToast('已跳至第${item + 1}P');
                  } catch (e) {
                    if (kDebugMode) debugPrint('$e');
                    SmartDialog.showToast('跳转失败');
                  }
                  onRemoveItem(listData.indexOf(item), item);
                } else if (item is SegmentModel) {
                  onSkip(item);
                  onRemoveItem(listData.indexOf(item), item);
                }
              },
            ),
          ),
        ),
      ),
    );
  }

  ({int mode, int fontSize, Color color})? dmConfig;
  String? savedDanmaku;

  /// 发送弹幕
  Future<void> showShootDanmakuSheet() async {
    if (plPlayerController.dmState.contains(cid.value)) {
      SmartDialog.showToast('UP主已关闭弹幕');
      return;
    }
    final isPlaying =
        _autoPlay.value && plPlayerController.playerStatus.isPlaying;
    if (isPlaying) {
      await plPlayerController.pause();
    }
    await Get.key.currentState!.push(
      PublishRoute(
        pageBuilder: (buildContext, animation, secondaryAnimation) {
          final child = SendDanmakuPanel(
            cid: cid.value,
            bvid: bvid,
            progress: plPlayerController.positionInMilliseconds,
            initialValue: savedDanmaku,
            onSave: (danmaku) => savedDanmaku = danmaku,
            onSuccess: (danmakuModel) {
              savedDanmaku = null;
              plPlayerController.danmakuController?.addDanmaku(danmakuModel);
            },
            dmConfig: dmConfig,
            onSaveDmConfig: (dmConfig) => this.dmConfig = dmConfig,
          );
          if (plPlayerController.darkVideoPage) {
            return Theme(data: ThemeUtils.darkTheme, child: child);
          }
          return child;
        },
      ),
    );
    if (isPlaying) {
      plPlayerController.play();
    }
  }

  VideoItem findVideoByQa(int qa, {bool setCodecs = false}) {
    /// 根据currentVideoQa和currentDecodeFormats 重新设置videoUrl
    final videoList = data.dash!.video!.where((i) => i.id == qa).toList();

    final currentCodes = currentDecodeFormats.codes;
    VideoItem? bestVideo;
    int bestIndex = preferCodecs.length;
    for (final video in videoList) {
      final codecs = video.codecs!;
      if (currentCodes.any(codecs.startsWith)) {
        return video;
      }
      for (int i = 0; i < bestIndex; i++) {
        if (preferCodecs[i].codes.any(codecs.startsWith)) {
          bestIndex = i;
          bestVideo = video;
          break;
        }
      }
    }

    if (setCodecs) {
      if (bestIndex < preferCodecs.length) {
        currentDecodeFormats = preferCodecs[bestIndex];
      } else {
        currentDecodeFormats = VideoDecodeFormatType.fromString(
          videoList.first.codecs!,
        );
      }
    }

    return bestVideo ?? videoList.first;
  }

  /// 换成选好的画质、编码、音质，换好后提示 [message]
  Future<void> updatePlayer(String message) async {
    final currentVideoQa = this.currentVideoQa.value;
    if (currentVideoQa == null) return;

    firstVideo = findVideoByQa(currentVideoQa.code, setCodecs: true);

    /// 根据currentAudioQa 重新设置audioUrl
    AudioItem? firstAudio;
    if (currentAudioQa != null) {
      firstAudio = data.dash!.audio!.firstWhere(
        (i) => i.id == currentAudioQa!.code,
        orElse: () => data.dash!.audio!.first,
      );
    }

    if (_switchTracks(firstAudio) case final switched?) {
      SmartDialog.showToast('正在切换');
      if (!await switched) return;
    } else {
      _autoPlay.value = true;
      playedTime = plPlayerController.currentPosition;
      plPlayerController
        ..isBuffering.value = false
        ..buffered.value = 0;
      _openDash(firstVideo, firstAudio);
      playerInit();
    }
    SmartDialog.showToast(message);
  }

  /// 播放中换成 [firstVideo] 和 [audio]，声音和画面都不停。换好后返回 true，
  /// 中途又换成别的时返回 false。不能这样换时返回 null，由调用方重新打开
  Future<bool>? _switchTracks(AudioItem? audio) {
    final session = _cdnSession;
    final hasAudio = audioUrl?.isNotEmpty == true;
    final needsVideo = session?.fileOf(videoUrl) != _fileOf(firstVideo);
    final needsAudio =
        audio != null && session?.fileOf(audioUrl) != _fileOf(audio);
    if (!needsVideo && !needsAudio) return Future.value(true);
    if (session == null ||
        firstVideo.width == null ||
        firstVideo.height == null ||
        !_isUsingPlayer ||
        !plPlayerController.hasOpened(videoUrl) ||
        // 音量均衡的滤镜接在打开时的音轨上，换不了
        needsAudio &&
            (!hasAudio || plPlayerController.enableAudioNormalization)) {
      return null;
    }

    final switched = needsVideo ? _switchVideo() : Future.value(true);
    if (switched != null && needsAudio) {
      final url = audioUrl = _addTrack(audio);
      plPlayerController
          .switchAudio(url)
          .whenComplete(() => session.onSwitched(url));
    }
    return switched;
  }

  /// 见 [PlPlayerController.switchVideo]
  Future<bool>? _switchVideo({bool willSeek = false}) {
    final session = _cdnSession;
    if (session == null) return null;
    final url = _addTrack(firstVideo);
    final switched = plPlayerController.switchVideo(
      url,
      width: firstVideo.width!,
      height: firstVideo.height!,
      isHdr: VideoSupport.isHdr(firstVideo.quality.code),
      prepare: ({required position, required rate, required atOnce}) =>
          session.prepareSwitch(
            url,
            position: position,
            rate: rate,
            atOnce: atOnce,
          ),
      onSwitch: (start) => session.onSwitch(url, start: start),
      onSwitched: () => session.onSwitched(url),
      restart: () => _switchVideo(willSeek: true),
      willSeek: willSeek,
    );
    if (switched != null) videoUrl = url;
    return switched;
  }

  String _addTrack(BaseItem item) {
    _items.add(item);
    return _cdnSession!.add(_trackOf(item, isCard: data.isCard));
  }

  /// 返回交给播放器的地址，与 [tracks] 一一对应。[CdnSource] 没能启动时直连
  List<String> _openTracks(
    List<CdnTrack> tracks,
    CdnRenew onRenew, {
    CdnAhead? ahead,
    (int, int)? size,
  }) {
    _closeTracks();
    // 等待 playurl 期间可能已经退出
    if (!isClosed) {
      _cdnSession = CdnSource.open(
        tracks,
        onRenew: onRenew,
        ahead: ahead,
        size: size,
        onBuffered: (seconds) {
          if (_isUsingPlayer) plPlayerController.buffered.value = seconds;
        },
      );
    }
    return _cdnSession?.urls ?? [for (final track in tracks) track.urls.first];
  }

  /// 缓冲多少，按 [seconds] 秒内容算，默认是设置的时长。画面、声音分开算，够了一个就停
  CdnAhead _aheadOf([double? seconds]) => (
    time:
        const Duration(seconds: 1) *
        (seconds ?? Pref.bufferSec * plPlayerController.playbackSpeed),
    bytes: (Pref.bufferSize * 0x100000).toInt(),
  );

  /// 从 [position] 开始播。只听声音时不打开视频流，没有排队的
  void _prepareTracks(Duration position) {
    if (plPlayerController.onlyPlayAudio.value) return;
    _cdnSession?.prepare(
      [?videoUrl, ?audioUrl].where(_cdnSession!.urls.contains),
      position,
    );
  }

  void _closeTracks() {
    _cdnSession?.close();
    _cdnSession = null;
  }

  static String _fileOf(BaseItem item) =>
      Uri.parse(item.playUrls.first).pathSegments.last;

  static CdnTrack _trackOf(BaseItem item, {bool isCard = false}) {
    final isAudio = item is AudioItem;
    return CdnTrack(
      VideoUtils.getCdnUrls(item.playUrls, isAudio: isAudio),
      headers: playerHeaders(isCard),
      file: _fileOf(item),
      bitrate: item.bandWidth ?? 0,
      isAudio: isAudio,
      indexEnd: item.indexEnd,
      race:
          VideoUtils.cdnService == CDNService.auto &&
          !(isAudio && VideoUtils.disableAudioCDN),
    );
  }

  /// 重新请求 playurl，取与 [items] 同样画质、编码和音质的流
  Future<List<CdnTrack?>?> _renewDash(List<BaseItem> items) async {
    // 列表随带的地址取不到时，playurl 已经在请求了
    final playUrl =
        _playUrl ?? _getVideoUrl(items.whereType<VideoItem>().last.id);
    final dash = (await playUrl).dataOrNull?.dash;
    if (dash == null) return null;
    BaseItem? find(BaseItem item) => item is AudioItem
        ? dash.audio?.firstWhereOrNull((e) => e.id == item.id)
        : dash.video?.firstWhereOrNull(
            (e) => e.id == item.id && e.codecid == item.codecid,
          );
    return [
      for (final item in items)
        if (find(item) case final newItem?) _trackOf(newItem) else null,
    ];
  }

  /// 一次播放里最多换这么多次，再换时重新打开
  static const _maxSwitches = 16;

  void _openDash(VideoItem video, AudioItem? audio) {
    final items = _items = [video, ?audio];
    final size = data.maxSize;
    final urls = _openTracks(
      [for (final item in items) _trackOf(item, isCard: data.isCard)],
      () => _renewDash(items),
      ahead: _aheadOf(),
      size: size != null && VideoSupport.canResizeHevc(size.$1, size.$2)
          ? size
          : null,
    );
    videoUrl = urls.first;
    audioUrl = audio == null ? '' : urls.last;
    if (_cdnSession case final session?) {
      _videoUrls = [
        urls.first,
        for (int i = 0; i < _maxSwitches; i++) session.urlOf(urls.length + i),
      ];
    }
  }

  /// 单独取 [video] 的画面，用于动态截图。[CdnSource] 没能启动时返回 null
  CdnSession? openVideo(VideoItem video) => CdnSource.open(
    [_trackOf(video, isCard: data.isCard)],
    onRenew: () => _renewDash([video]),
  );

  void _openDurl(List<Durl> durl) {
    final quality = data.quality!;
    CdnTrack trackOf(Durl e) => CdnTrack(
      VideoUtils.getCdnUrls(e.playUrls),
      headers: playerHeaders(false),
      bitrate: e.bitrate,
    );
    final urls = _openTracks(
      durl.map(trackOf).toList(),
      () async {
        final newData = (await _getVideoUrl(quality)).dataOrNull;
        final newDurl = newData?.durl;
        if (newDurl == null ||
            newDurl.length != durl.length ||
            newData!.quality != quality) {
          return null;
        }
        return newDurl.map(trackOf).toList();
      },
    );
    // it will cause all files to be opened simultaneously
    if (urls.length > 1) {
      // TODO: refa
      final sb = StringBuffer('edl://!no_chapters;');
      for (final (i, video) in urls.indexed) {
        sb.write('%${video.length}%$video,length=${durl[i].length! / 1000};');
      }
      videoUrl = sb.toString();
    } else {
      videoUrl = urls.single;
    }

    audioUrl = '';
  }

  /// 列表随带的播放地址。接口建议先播低画质再换成最高的，但有的编码换画质时画面会停，
  /// 所以直接播最高的，没带时不用
  PlayUrlModel? _takeCard() {
    final String? uri = args.remove('uri');
    if (uri == null || !VideoHttp.canUseCardPlayUrl) return null;
    return PlayUrlModel.fromCard(uri, cid.value)?.limitQuality(
      plPlayerController.cacheVideoQa!,
      isLogin: isLoginVideo,
      isVip: Accounts.isVideoVip,
    );
  }

  /// 先取列表随带的地址的开头，playurl 返回后打开同一个文件时接着用
  void _preloadCard(PlayUrlModel card) {
    final (video, _, audio) = _selectStreams(card);
    _cancelPreload = CdnSource.preload([
      _trackOf(video, isCard: true),
      if (audio != null) _trackOf(audio, isCard: true),
    ]);
  }

  /// 列表随带了播放地址时直接开播，不等 playurl。
  /// 从刚才看到的地方开始，刚才没看过时从列表给出的地方开始
  void _openCard(
    PlayUrlModel card,
    Future<LoadingState<PlayUrlModel>> playUrl,
  ) {
    data = card;
    volume = card.volume;
    _playUrl = playUrl;
    defaultST = Duration(
      milliseconds:
          args.remove('progress') ??
          PlPlayerController.reportedProgress(cid.value) ??
          card.lastPlayTime,
    );
    final audio = _selectDash();
    _openDash(firstVideo, audio);
    _prepareTracks(defaultST!);
  }

  /// playurl 返回后补上其余的信息，不中断播放。有更高的画质、音质时换成它们
  Future<void> _supplement(Future<LoadingState<PlayUrlModel>> playUrl) async {
    final result = await playUrl;
    // 已经退出、换了视频，或者重新请求过
    if (isClosed || _playUrl != playUrl) return;
    _playUrl = null;

    bool needsOpen = false;
    final response = result.dataOrNull;
    if (response?.dash?.video?.isNotEmpty == true) {
      _setData(response!);
      final audio = _selectDash();
      if (_switchTracks(audio) == null) {
        needsOpen = true;
        _openDash(firstVideo, audio);
      }
    } else if (result is Error) {
      result.toast();
    }

    // 不在用时，返回本页会重新打开
    if (!_isUsingPlayer) return;
    if (needsOpen) {
      playedTime = plPlayerController.currentPosition;
      playerInit(autoplay: plPlayerController.willPlay);
      return;
    }
    if (vttSubtitlesIndex.value == -1) _queryPlayInfo();
  }

  /// 先请求下一个视频的播放信息；当前视频都取完后，再取它的开头，最多 1 分钟
  Future<void> preloadNext({required int cid, String? bvid, int? epId}) async {
    if (cid == this.cid.value || cid == _next?.cid) return;
    final playUrl = _queryPlayUrl(cid: cid, bvid: bvid, epId: epId);
    _next = (cid: cid, playUrl: playUrl);
    _switchedListener ??= ConnectivityUtils.onSwitched.listen(
      (_) => _next = null,
    );

    final data = (await playUrl).dataOrNull;
    if (data?.dash?.video?.isNotEmpty != true || _next?.playUrl != playUrl) {
      return;
    }
    final (video, _, audio) = _selectStreams(data!);
    final tracks = [
      if (audio == null || !plPlayerController.onlyPlayAudio.value)
        _trackOf(video),
      if (audio != null) _trackOf(audio),
    ];
    _cancelPreload = CdnSource.preload(
      tracks,
      // 有播放进度时会跳过去，只要第一段
      ahead: data.lastPlayTime > 0 ? null : _aheadOf(min(60, Pref.bufferSec)),
      whenIdle: true,
    );
  }

  /// 回到前台后，放弃 [preloadNext] 提前取的，它只为后台接着播放准备
  void cancelNext() {
    if (_next == null) return;
    _next = null;
    _cancelPreload?.call();
  }

  /// 播放器由所有视频页共用，本页已关闭或被其他视频页盖住时不再用它，
  /// 返回本页时由 didPopNext 重新初始化
  bool get _isUsingPlayer {
    final owner = PlPlayerController.playOwner?.tag;
    return !isClosed && (owner == null || owner == heroTag);
  }

  Future<void>? initPlayerIfNeeded(bool autoFullScreenFlag) {
    if (!_isUsingPlayer) return null;

    if (_autoPlay.value ||
        (plPlayerController.preInitPlayer && !plPlayerController.processing) &&
            (isFileSource
                ? true
                : videoPlayerKey.currentState?.mounted == true)) {
      return playerInit(
        autoFullScreenFlag: autoFullScreenFlag && _autoPlay.value,
      );
    }
    return null;
  }

  Future<void> playerInit({
    bool? autoplay,
    bool autoFullScreenFlag = false,
  }) async {
    Duration? seek = defaultST ?? playedTime;
    if (seek == .zero) seek = null;
    seek ??= getFirstSegment();
    if (!isQuerying) plPlayerController.onOpening();
    _prepareTracks(seek ?? .zero);
    final videos = _videoUrls?.contains(videoUrl) == true ? _videoUrls : null;
    await plPlayerController.setDataSource(
      isFileSource
          ? FileSource.fromEntry(entry)
          : NetworkSource(
              videoSource: videoUrl!,
              audioSource: audioUrl,
              videos: videos,
            ),
      seekTo: seek,
      duration: data.timeLength == null
          ? null
          : Duration(milliseconds: data.timeLength!),
      isVertical: isVertical.value,
      aid: aid,
      bvid: bvid,
      cid: cid.value,
      autoplay: autoplay ?? _autoPlay.value,
      epid: isUgc ? null : epId,
      seasonId: isUgc ? null : seasonId,
      pgcType: isUgc ? null : pgcType,
      videoType: videoType,
      onInit: () {
        videoState.value = true;
        setSubtitle(vttSubtitlesIndex.value);
      },
      width: firstVideo.width,
      height: firstVideo.height,
      isHdr: VideoSupport.isHdr(firstVideo.quality.code),
      videoSize: videos == null ? null : data.sizeOf(firstVideo),
      maxVideoSize: videos == null ? null : data.maxSize,
      // 接口给的是普通音轨的响度，不适用于杜比音轨
      volume: currentAudioQa?.isDolby == true ? null : volume,
      autoFullScreenFlag: autoFullScreenFlag,
      rotate: _rotate,
    );

    if (isClosed) return;

    if (plPlayerController.enableBlock) {
      initSkip();
    }

    if (!isFileSource) {
      // 返回的内容要对照视频信息来用，和 playurl 一起请求时它多半还没取到
      if (vttSubtitlesIndex.value == -1 && _playUrl == null) {
        _queryPlayInfo();
      }

      if (plPlayerController.showDmChart && dmTrend.value == null) {
        _getDmTrend();
      }
    }

    defaultST = null;
  }

  bool isQuerying = false;

  final languages = Rxn<List<LanguageItem>>();
  final currLang = Rxn<String>();
  void setLanguage(String language) {
    if (currLang.value == language) return;
    if (!isLoginVideo) {
      SmartDialog.showToast('账号未登录');
      return;
    }
    currLang.value = language;
    queryVideoUrl(fromReset: true);
  }

  /// 没有给出 [cid] 时是当前视频
  Future<LoadingState<PlayUrlModel>> _getVideoUrl(
    int quality, {
    int? cid,
    String? bvid,
    int? epId,
  }) {
    return VideoHttp.videoUrl(
      cid: cid ?? this.cid.value,
      bvid: bvid ?? this.bvid,
      qn: quality,
      epid: epId ?? this.epId,
      seasonId: seasonId,
      tryLook: plPlayerController.tryLook,
      videoType: _actualVideoType ?? videoType,
      language: cid == null ? currLang.value : null,
      voiceBalance: plPlayerController.enableAudioNormalization,
    );
  }

  Future<LoadingState<PlayUrlModel>> _queryPlayUrl({
    int? cid,
    String? bvid,
    int? epId,
  }) async {
    Future<LoadingState<PlayUrlModel>> query(int quality) =>
        _getVideoUrl(quality, cid: cid, bvid: bvid, epId: epId);
    final result = await query(VideoQuality.hdrVivid.code);
    if (result case Success(response: final data)) {
      final quality = data.missingVideoQualityBelowHighest;
      if (quality != -1) {
        final other = (await query(quality)).dataOrNull;
        data.dash!.video!.merge(other?.dash?.video);
      }
    }
    return result;
  }

  /// 按画质、编码、音质的设置选出要播放的
  (VideoItem, VideoDecodeFormatType, AudioItem?) _selectStreams(
    PlayUrlModel data,
  ) {
    final (_, _, decodeFormat, video) = VideoUtils.findTargetVideo(
      data.dash!.video!,
      plPlayerController.cacheVideoQa!,
      data.acceptQuality,
      data.supportFormats!,
      preferCodecs,
    );
    final audioList = data.dash!.audio;
    final audio = audioList == null || audioList.isEmpty
        ? null
        : VideoUtils.findTargetAudio(
            audioList,
            plPlayerController.cacheAudioQa,
          );
    return (video, decodeFormat, audio);
  }

  /// 从 [data] 里选出要播放的，返回音频
  AudioItem? _selectDash() {
    final (video, decodeFormat, audio) = _selectStreams(data);
    firstVideo = video;
    currentDecodeFormats = decodeFormat;
    currentVideoQa.value = VideoQuality.fromCode(video.id);
    if (audio != null) {
      currentAudioQa = AudioQuality.fromCode(audio.id);
    }
    return audio;
  }

  void _setData(PlayUrlModel response) {
    data = response;

    languages.value = data.language?.items;
    currLang.value = data.curLanguage;

    volume = data.volume;

    if (data.acceptDesc?.contains('试看') == true) {
      SmartDialog.showToast(
        '该视频为专属视频，仅提供试看',
        displayTime: const Duration(seconds: 3),
      );
    }
  }

  /// 优先用 [preloadNext] 提前请求的
  Future<LoadingState<PlayUrlModel>> _takePlayUrl() async {
    final next = _next;
    _next = null;
    if (next?.cid == cid.value) {
      final result = await next!.playUrl;
      if (result.isSuccess) return result;
    }
    return _queryPlayUrl();
  }

  Volume? volume;

  // 视频链接
  /// TODO: merge [DownloadHttp.getVideoUrl].
  Future<void> queryVideoUrl({
    bool fromReset = false,
    bool autoFullScreenFlag = false,
  }) async {
    if (isFileSource) {
      return initPlayerIfNeeded(autoFullScreenFlag);
    }
    if (isQuerying) {
      return;
    }
    isQuerying = true;
    try {
      await _queryVideoUrl(fromReset, autoFullScreenFlag);
    } finally {
      isQuerying = false;
    }
  }

  @pragma('vm:prefer-inline')
  Future<void> _queryVideoUrl(bool fromReset, bool autoFullScreenFlag) async {
    if (plPlayerController.enableSponsorBlock && isBlock && !fromReset) {
      querySponsorBlock(bvid: bvid, cid: cid.value);
    }
    if (PlatformUtils.isMobile || Platform.isLinux) {
      final isWiFi =
          ConnectivityUtils.isWiFiNow ?? await ConnectivityUtils.isWiFi;
      if (plPlayerController.cacheVideoQa == null) {
        plPlayerController
          ..cacheVideoQa = isWiFi
              ? Pref.defaultVideoQa
              : Pref.defaultVideoQaCellular
          ..cacheAudioQa = isWiFi
              ? Pref.defaultAudioQa
              : Pref.defaultAudioQaCellular;
      }
      preferCodecs = isWiFi ? Pref.preferCodecs : Pref.preferCodecsCellular;
    }
    _playUrl = null;
    final playUrl = _takePlayUrl();
    final card = _takeCard();
    if (!CdnSource.isStarted) await CdnSource.ensureStarted();
    bool isCardOpened = false;
    if (card != null && CdnSource.isStarted) {
      isCardOpened = card.volume != null || !plPlayerController.needsVolume;
      // 打开时就要按响度设置，列表多半不带，等 playurl 给出
      isCardOpened ? _openCard(card, playUrl) : _preloadCard(card);
    }
    // 上面在构建页面时就开始取了，下面要更新界面，等构建完
    await null;
    plPlayerController.onOpening();
    if (isCardOpened) {
      _setVideoHeight();
      await initPlayerIfNeeded(autoFullScreenFlag);
      _supplement(playUrl);
      return;
    }
    final result = await playUrl;

    if (result case Success(:final response)) {
      _setData(response);

      if (!fromReset) {
        final progress = args.remove('progress');
        if (progress != null) {
          defaultST = Duration(milliseconds: progress);
        } else {
          defaultST = Duration(milliseconds: data.lastPlayTime);
        }
      }

      if (!isUgc && !fromReset && plPlayerController.enablePgcSkip) {
        if (data.clipInfoList case final clipInfoList?) {
          resetBlock();
          handleSBData(clipInfoList);
        }
      }

      final dash = data.dash;
      if (dash == null) {
        if (data.durl case final durl?) {
          _openDurl(durl);

          // 实际为FLV/MP4格式，但已被淘汰，这里仅做兜底处理
          final videoQuality = VideoQuality.fromFormat(
            data.quality!,
            data.supportFormats,
          );
          firstVideo = VideoItem(
            id: data.quality!,
            baseUrl: videoUrl,
            codecs: 'avc1',
            quality: videoQuality,
          );
          _setVideoHeight();
          currentDecodeFormats = VideoDecodeFormatType.AVC;
          currentVideoQa.value = videoQuality;
          await initPlayerIfNeeded(autoFullScreenFlag);
          return;
        } else {
          SmartDialog.showToast('视频资源不存在');
          _autoPlay.value = false;
          videoState.value = false;
          if (plPlayerController.isFullScreen.value) {
            plPlayerController.triggerFullScreen(status: false);
          }
          return;
        }
      }

      final video = dash.video;
      if (video == null || video.isEmpty) {
        Utils.reportError(
          'null or empty dash video:\n'
          'bvid: $bvid, cid: $cid, seasonId: $seasonId, epId: $epId, '
          'videoType: $_actualVideoType',
        );
        return;
      }
      final firstAudio = _selectDash();
      _setVideoHeight();
      _openDash(firstVideo, firstAudio);
      await initPlayerIfNeeded(autoFullScreenFlag);
    } else {
      _autoPlay.value = false;
      videoState.value = false;
      if (plPlayerController.isFullScreen.value) {
        plPlayerController.triggerFullScreen(status: false);
      }
      result.toast();
    }
  }

  late final List<PostSegmentModel> postList = <PostSegmentModel>[];
  void onBlock(BuildContext context) {
    if (postList.isEmpty) {
      postList.add(
        PostSegmentModel(
          segment: Pair(
            first: 0,
            second: plPlayerController.positionInMilliseconds / 1000,
          ),
          category: SegmentType.sponsor,
          actionType: ActionType.skip,
        ),
      );
    }
    if (plPlayerController.isFullScreen.value || showVideoSheet) {
      final child = PostPanel(
        enableSlide: false,
        videoDetailController: this,
        plPlayerController: plPlayerController,
      );
      PageUtils.showVideoBottomSheet(
        context,
        child: plPlayerController.darkVideoPage
            ? Theme(data: ThemeUtils.darkTheme, child: child)
            : child,
      );
    } else {
      childKey.currentState?.showBottomSheet(
        constraints: const BoxConstraints(),
        (context) => PostPanel(
          videoDetailController: this,
          plPlayerController: plPlayerController,
        ),
      );
    }
  }

  late final showVP = true.obs;
  late final viewPointList = <ViewPointSegment>[].obs;

  final RxList<Subtitle> subtitles = RxList<Subtitle>();
  final Map<int, SubtitleData> vttSubtitles = {};
  late final vttSubtitlesIndex = (-1).obs;
  Future<SubtitleData?> loadFileSubtitle({
    required String path,
    required String fileName,
  }) async {
    SubtitleData? data;
    final length = subtitles.length;
    if (SubtitleUtils.isJson(fileName)) {
      final file = File(path);
      final stream = file.openRead().transform(utf8.decoder);
      final buffer = StringBuffer();
      await for (final chunk in stream) {
        if (isClosed) return null;
        buffer.write(chunk);
      }
      if (isClosed) return null;
      String sub = buffer.toString();
      sub = await compute<List, String>(
        SubtitleUtils.json2Vtt,
        jsonDecode(sub)['body'],
      );
      if (isClosed) return null;
      data = (isData: true, id: sub);
      vttSubtitles[length] = data;
    } else {
      data = (isData: false, id: path);
      vttSubtitles[length] = data;
    }
    return data;
  }

  // 设定字幕轨道
  Future<void> setSubtitle(int index) async {
    if (index <= 0) {
      await plPlayerController.videoPlayerController?.setSubtitleTrack(.no());
      vttSubtitlesIndex.value = index;
      return;
    }

    var subtitle = vttSubtitles[index - 1];
    if (subtitle == null) {
      final rawSub = subtitles[index - 1];
      if (rawSub is LocalSubtitle) {
        subtitle = await loadFileSubtitle(
          path: rawSub.path,
          fileName: PathUtils.subtitleExt,
        );
      } else {
        final result = await VideoHttp.getSubtitles(
          subtitles[index - 1].subtitleUrl!,
        );
        if (!isClosed && result != null) {
          subtitle = (isData: true, id: result);
          vttSubtitles[index - 1] = subtitle;
        } else {
          return;
        }
      }
    }
    if (subtitle == null) return;
    await _setSub(index, subtitle);
  }

  Future<void> _setSub(int index, SubtitleData subtitle) async {
    final sub = subtitles[index - 1];

    String subUri = subtitle.id;
    if (subtitle.isData) {
      subUri = 'memory://$subUri';
    }
    await plPlayerController.videoPlayerController?.setSubtitleTrack(
      SubtitleTrack(subUri, sub.lanDoc, sub.lan, uri: true),
    );
    vttSubtitlesIndex.value = index;
  }

  // interactive video
  int? graphVersion;
  EdgeInfoData? steinEdgeInfo;
  late final RxBool showSteinEdgeInfo = false.obs;

  Future<void> getSteinEdgeInfo([int? edgeId]) async {
    steinEdgeInfo = null;
    try {
      final res = await Request().get(
        '/x/stein/edgeinfo_v2',
        queryParameters: {
          'bvid': bvid,
          'graph_version': graphVersion,
          'edge_id': ?edgeId,
        },
      );
      if (res.data['code'] == 0) {
        steinEdgeInfo = EdgeInfoData.fromJson(res.data['data']);
      } else {
        if (kDebugMode) {
          debugPrint('getSteinEdgeInfo error: ${res.data['message']}');
        }
      }
    } catch (e) {
      if (kDebugMode) debugPrint('getSteinEdgeInfo: $e');
    }
  }

  late bool continuePlayingPart = Pref.continuePlayingPart;

  Future<void> _queryPlayInfo() async {
    vttSubtitles.clear();
    vttSubtitlesIndex.value = 0;
    if (plPlayerController.showViewPoints) {
      viewPointList.clear();
    }
    final res = await VideoHttp.playInfo(
      bvid: bvid,
      cid: cid.value,
      seasonId: seasonId,
      epId: epId,
    );
    if (res case Success(:final response)) {
      // interactive video
      if (isUgc && graphVersion == null) {
        try {
          if (ugcIntroCtr.videoDetail.value.rights?.isSteinGate == 1) {
            graphVersion = response.interaction?.graphVersion;
            getSteinEdgeInfo();
          }
        } catch (e) {
          if (kDebugMode) debugPrint('handle stein: $e');
        }
      }

      if (isUgc && continuePlayingPart) {
        continuePlayingPart = false;
        final lastCid = response.lastPlayCid;
        if (lastCid != null && lastCid != 0 && lastCid != cid.value) {
          try {
            final pages = ugcIntroCtr.videoDetail.value.pages;
            if (pages != null && pages.length > 1) {
              final index = pages.indexWhere((item) => item.cid == lastCid);
              if (index != -1) {
                onAddItem(index);
              }
            }
          } catch (_) {}
        }
      }

      if (plPlayerController.showViewPoints &&
          response.viewPoints?.firstOrNull?.type == 2) {
        try {
          final duration = (data.timeLength! / 1000);
          viewPointList.value = response.viewPoints!
              .map((e) => e.toSegment(duration))
              .toList();
        } catch (_) {}
      }

      if (response.subtitle?.subtitles case final sub? when (sub.isNotEmpty)) {
        _setSubtitle(sub);
      } else if (!Accounts.main.isLogin) {
        final res = await DmGrpc.dmView(aid, cid.value);
        if (res case Success(:final response)) {
          if (DmGrpc.dmViewToSubtitle(response) case final sub?
              when (sub.isNotEmpty)) {
            _setSubtitle(sub);
          }
        } else {
          res.toast();
        }
      }
    }
  }

  Future<void> _setSubtitle(List<Subtitle> sub) async {
    subtitles.value = sub;
    final idx = switch (Pref.subtitlePreferenceV2) {
      .off => 0,
      .on => 1,
      .withoutAi => sub.first.lan.startsWith('ai') ? 0 : 1,
      .auto =>
        !sub.first.lan.startsWith('ai') ||
                (PlatformUtils.isMobile &&
                    (await FlutterVolumeController.getVolume() ?? 0.0) <= 0.0)
            ? 1
            : 0,
    };
    await setSubtitle(idx);
  }

  void updateMediaListHistory(int aid) {
    if (args['sortField'] != null) {
      VideoHttp.medialistHistory(
        desc: _mediaDesc ? 1 : 0,
        oid: aid,
        upperMid: args['mediaId'],
      );
    }
  }

  void makeHeartBeat() {
    if (plPlayerController.enableHeart &&
        !plPlayerController.playerStatus.isCompleted &&
        playedTime != null) {
      try {
        plPlayerController.makeHeartBeat(
          data.timeLength != null
              ? (data.timeLength! - playedTime!.inMilliseconds).abs() <= 1000
                    ? -1
                    : playedTime!.inSeconds
              : playedTime!.inSeconds,
          type: HeartBeatType.completed,
          isManual: true,
          aid: aid,
          bvid: bvid,
          cid: cid.value,
          epid: isUgc ? null : epId,
          seasonId: isUgc ? null : seasonId,
          pgcType: isUgc ? null : pgcType,
          videoType: videoType,
        );
      } catch (_) {}
    }
  }

  @override
  void onClose() {
    cid.close();
    _closeTracks();
    _next = null;
    _cancelPreload?.call();
    _switchedListener?.cancel();
    if (isFileSource) {
      cacheLocalProgress();
    }
    introScrollCtr?.dispose();
    introScrollCtr = null;
    tabCtr.dispose();
    _nestedScrollController?.dispose();
    subtitles.clear();
    vttSubtitles.clear();
    _toolbarAnimCtr?.dispose();
    _toolbarAnimCtr = null;
    onShowSettingSheet = null;
    super.onClose();
  }

  void onReset({bool isStein = false}) {
    if (isFileSource) {
      cacheLocalProgress();
    }

    playedTime = null;
    defaultST = null;
    videoUrl = null;
    audioUrl = null;
    _playUrl = null;
    _closeTracks();

    // danmaku
    savedDanmaku = null;

    // subtitle
    subtitles.clear();
    vttSubtitlesIndex.value = -1;
    vttSubtitles.clear();

    // sponsor block
    if (blockConfig.enableBlock) {
      resetBlock();
    }

    // view point
    if (plPlayerController.showViewPoints) {
      viewPointList.clear();
    }

    // volume
    volume = null;

    if (!isFileSource) {
      // language
      languages.value = null;
      currLang.value = null;

      // dm trend
      if (plPlayerController.showDmChart) {
        dmTrend.value = null;
      }

      // interactive video
      if (!isStein) {
        graphVersion = null;
      }
      steinEdgeInfo = null;
      showSteinEdgeInfo.value = false;
    }
  }

  late final Rx<LoadingState<List<double>>?> dmTrend =
      Rx<LoadingState<List<double>>?>(null);
  late final RxBool showDmTrendChart = true.obs;

  Future<void> _getDmTrend() async {
    dmTrend.value = LoadingState<List<double>>.loading();
    try {
      final res = await Request().get(
        'https://bvc.bilivideo.com/pbp/data',
        queryParameters: {
          'aid': aid,
          'bvid': bvid,
          'cid': cid.value,
          'r': 'loader',
        },
        options: Options(
          headers: {
            'user-agent': BrowserUa.pc,
            'origin': 'https://www.bilibili.com',
            'referer': 'https://www.bilibili.com/video/$bvid',
          },
        ),
      );
      dynamic json;
      try {
        json = (res.data['modules'] as List).first['params']['data'];
      } catch (_) {
        json = res.data;
      }
      final data = PbpData.fromJson(json);
      final stepSec = data.stepSec ?? 0;
      if (stepSec != 0 && data.events?.eDefault?.isNotEmpty == true) {
        dmTrend.value = Success(data.events!.eDefault!);
        return;
      }
      dmTrend.value = const Error(null);
    } catch (e) {
      dmTrend.value = const Error(null);
      if (kDebugMode) debugPrint('_getDmTrend: $e');
    }
  }

  void showNoteList(BuildContext context) {
    String? title;
    try {
      title = ugcIntroCtr.videoDetail.value.title;
    } catch (_) {}
    if (plPlayerController.isFullScreen.value || showVideoSheet) {
      final child = NoteListPage(
        oid: aid,
        enableSlide: false,
        heroTag: heroTag,
        isStein: graphVersion != null,
        title: title,
      );
      PageUtils.showVideoBottomSheet(
        context,
        child: plPlayerController.darkVideoPage
            ? Theme(data: ThemeUtils.darkTheme, child: child)
            : child,
      );
    } else {
      childKey.currentState?.showBottomSheet(
        constraints: const BoxConstraints(),
        (context) => NoteListPage(
          oid: aid,
          heroTag: heroTag,
          isStein: graphVersion != null,
          title: title,
        ),
      );
    }
  }

  @pragma('vm:notify-debugger-on-exception')
  bool onSkipSegment() {
    try {
      if (plPlayerController.enableBlock) {
        if (listData.lastOrNull case final SegmentModel item) {
          onSkip(item);
          onRemoveItem(listData.indexOf(item), item);
          return true;
        }
      }
    } catch (e, s) {
      Utils.reportError(e, s);
    }
    return false;
  }

  void toAudioPage() {
    int? id;
    int? extraId;
    PlaylistSource from = .UP_ARCHIVE;
    if (isPlayAll) {
      id = args['mediaId'];
      extraId = sourceType.extraId;
      from = sourceType.playlistSource!;
    } else if (isUgc) {
      try {
        id = ugcIntroCtr.videoDetail.value.ugcSeason?.id;
        if (id != null) {
          extraId = 8;
          from = .MEDIA_LIST;
        }
      } catch (_) {}
    }
    AudioPage.toAudioPage(
      itemType: 1,
      id: id,
      oid: aid,
      subId: [cid.value],
      from: from,
      heroTag: _autoPlay.value ? heroTag : null,
      start: playedTime,
      audioUrl: audioUrl,
      grpc: false,
      extraId: extraId,
      offline: isFileSource,
      playlist: isFileSource
          ? List<BiliDownloadEntryInfo>.from(localIntroCtr.list)
          : null,
      index: isFileSource ? localIntroCtr.index.rawValue : null,
    );
  }

  Future<void> onDownload(BuildContext context) async {
    VideoDetailData? videoDetail;
    List<ugc.BaseEpisodeItem>? episodes;
    PgcInfoModel? pgcItem;
    if (isUgc) {
      try {
        videoDetail = ugcIntroCtr.videoDetail.value;
        if (videoDetail.ugcSeason?.sections case final sections?) {
          episodes = <ugc.BaseEpisodeItem>[];
          for (final i in sections) {
            if (i.episodes case final e?) {
              episodes.addAll(e);
            }
          }
        } else {
          episodes = videoDetail.pages;
        }
      } catch (e, s) {
        if (kDebugMode) {
          debugPrint('download ugc: $e\n\n$s');
        }
      }
    } else {
      try {
        pgcItem = pgcIntroCtr.pgcItem;
        episodes = pgcItem.episodes;
      } catch (e, s) {
        if (kDebugMode) {
          debugPrint('download pgc: $e\n\n$s');
        }
      }
    }
    if (episodes != null && episodes.isNotEmpty) {
      final downloadService = Get.find<DownloadService>();
      await downloadService.waitForInitialization;
      if (!context.mounted) {
        return;
      }
      final Set<int> cidSet = downloadService.downloadList
          .followedBy(downloadService.waitDownloadQueue)
          .map((e) => e.cid)
          .toSet();
      final targetCid = isUgc && videoDetail?.hasSeason == true
          ? ugcIntroCtr.seasonCid ?? cid.value
          : cid.value;
      final index = episodes.indexWhere((e) => e.cid == targetCid);

      showModalBottomSheet(
        context: context,
        useSafeArea: true,
        isScrollControlled: true,
        constraints: const BoxConstraints(),
        builder: (context) {
          final maxChildSize =
              PlatformUtils.isMobile && !MediaQuery.isPortraitOf(context)
              ? 1.0
              : 0.7;
          final child = DraggableScrollableSheet(
            snap: true,
            expand: false,
            minChildSize: 0,
            snapSizes: [maxChildSize],
            maxChildSize: maxChildSize,
            initialChildSize: maxChildSize,
            builder: (context, scrollController) => DownloadPanel(
              index: index,
              videoDetail: videoDetail,
              pgcItem: pgcItem,
              episodes: episodes!,
              scrollController: scrollController,
              videoDetailController: this,
              heroTag: heroTag,
              ugcIntroController: isUgc ? ugcIntroCtr : null,
              cidSet: cidSet,
            ),
          );
          return ModalBottomSheetLayout.width(child: child);
        },
      );
    }
  }

  void editPlayUrl() {
    String videoUrl = CdnSource.restoreUrls(this.videoUrl ?? '');
    String audioUrl = CdnSource.restoreUrls(this.audioUrl ?? '');
    Widget textField({
      required String label,
      required String initialValue,
      required ValueChanged<String> onChanged,
    }) => TextFormField(
      minLines: 1,
      maxLines: 3,
      onChanged: onChanged,
      initialValue: initialValue,
      decoration: InputDecoration(
        label: Text(label),
        border: const OutlineInputBorder(),
      ),
    );
    showDialog(
      context: Get.context!,
      builder: (context) => AlertDialog(
        constraints: Style.dialogFixedConstraints,
        title: const Text('播放地址'),
        content: Column(
          spacing: 20,
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            textField(
              label: 'Video Url',
              initialValue: videoUrl,
              onChanged: (value) => videoUrl = value,
            ),
            textField(
              label: 'Audio Url',
              initialValue: audioUrl,
              onChanged: (value) => audioUrl = value,
            ),
          ],
        ),
        actions: [
          TextButton(
            onPressed: () {
              Get.back();
              this.videoUrl = videoUrl;
              this.audioUrl = audioUrl;
              _closeTracks();
              playerInit();
            },
            child: const Text('确定'),
          ),
        ],
      ),
    );
  }

  @pragma('vm:notify-debugger-on-exception')
  Future<void> onCast() async {
    SmartDialog.showLoading();
    final res = await VideoHttp.tvPlayUrl(
      cid: cid.value,
      objectId: epId ?? aid,
      playurlType: epId != null ? 2 : 1,
      qn: currentVideoQa.value?.code,
    );
    SmartDialog.dismiss();
    if (res case Success(:final response)) {
      final first = response.durl?.firstOrNull;
      if (first == null || first.playUrls.isEmpty) {
        SmartDialog.showToast('不支持投屏');
        return;
      }
      // 电视只能用一个地址，「自动」时给它 base
      final url = VideoUtils.getCdnUrls(first.playUrls).first;

      String? title;
      try {
        if (isUgc) {
          title = Get.find<UgcIntroController>(
            tag: heroTag,
          ).videoDetail.value.title;
        } else {
          title = Get.find<PgcIntroController>(
            tag: heroTag,
          ).videoDetail.value.title;
        }
      } catch (_) {}
      if (kDebugMode) {
        debugPrint(title);
      }
      Get.toNamed(
        '/dlna',
        parameters: {
          'url': url,
          'title': ?title,
        },
      );
    } else {
      res.toast();
    }
  }
}
