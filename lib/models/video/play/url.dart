import 'dart:convert' show jsonDecode;
import 'dart:math' show max, min, pow;

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_range.dart';
import 'package:PiliPlus/models_new/sponsor_block/segment_item.dart';
import 'package:PiliPlus/utils/extension/dimension_ext.dart';
import 'package:PiliPlus/utils/extension/iterable_ext.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:collection/collection.dart';
import 'package:flutter/foundation.dart' show kDebugMode;

class PlayUrlModel {
  PlayUrlModel({
    this.from,
    this.result,
    this.message,
    this.quality,
    this.format,
    this.timeLength,
    this.acceptFormat,
    this.acceptDesc,
    this.acceptQuality,
    this.videoCodecid,
    this.seekParam,
    this.seekType,
    this.dash,
    this.supportFormats,
    this._lastPlayTime = 0,
    this.lastPlayCid,
  });

  String? from;
  String? result;
  String? message;
  int? quality;
  String? format;
  int? timeLength;
  String? acceptFormat;
  List<dynamic>? acceptDesc;
  List<int>? acceptQuality;
  int? videoCodecid;
  String? seekParam;
  String? seekType;
  Dash? dash;
  List<Durl>? durl;
  List<FormatItem>? supportFormats;
  Volume? volume;

  late int _lastPlayTime;
  int get lastPlayTime => _lastPlayTime;
  set lastPlayTime(int? value) {
    if (value != null && value > 0) {
      _lastPlayTime = value;
    } else {
      _lastPlayTime = 0;
    }
  }

  int? lastPlayCid;
  String? curLanguage;
  Language? language;
  List<SegmentItemModel>? clipInfoList;

  /// 是否来自 [fromCard]，它的地址要用 App 的请求头
  bool isCard = false;

  /// [video] 的画面有多大，未知为 null。[fromCard] 的只知道原片多大，转码后不超过 1080P、4K
  (int, int)? sizeOf(VideoItem video) {
    final VideoItem(:width, :height) = video;
    if (width == null || height == null) return null;
    if (!isCard) return (width, height);
    final (long, short) = video.id < VideoQuality.super4K.code
        ? (1920, 1080)
        : (3840, 2160);
    final scale = min(
      1,
      min(long / max(width, height), short / min(width, height)),
    );
    return ((width * scale).round(), (height * scale).round());
  }

  /// 能播放的里面最大的画面，不超过 4K。播放中可能换成它
  (int, int)? get maxSize => _maxSize ?? _findMaxSize();
  (int, int)? _maxSize;

  (int, int)? _findMaxSize() => dash!.video!
      .where((e) => VideoSupport.canPlay(e.id, e.codecid))
      .map(sizeOf)
      .nonNulls
      .where((e) => max(e.$1, e.$2) <= 3840 && min(e.$1, e.$2) <= 2160)
      .sortedBy((e) => e.$1 * e.$2)
      .lastOrNull;

  /// 列表随带的播放地址（卡片链接里的 player_preload）。列出了视频的所有画质，但只带一两种的地址：
  /// 登录后是能看的最高的，和建议先用来开播的 [quality]；没登录时是 480P，有时还有 720P。
  /// 不是 [cid] 的、过期的都不用
  @pragma('vm:notify-debugger-on-exception')
  static PlayUrlModel? fromCard(String uri, int cid) {
    try {
      final params = Uri.parse(uri).queryParameters;
      final preload = params['player_preload'];
      if (preload == null) return null;
      final Map<String, dynamic> json = jsonDecode(preload);
      final int expireTime = json['expire_time'];
      if (json['cid'] != cid ||
          expireTime * 1000 < DateTime.now().millisecondsSinceEpoch) {
        return null;
      }
      final int quality = json['quality'];
      final List parts = json['file_info']['$quality']['infos'];
      final data = PlayUrlModel.fromJson({
        ...json,
        // 只从带了地址的里面选
        'accept_quality': null,
        'support_formats': json['accept_formats'],
        'timelength': [for (final e in parts) e['timelength'] as int].sum,
        'last_play_time': int.tryParse(params['history_progress'] ?? ''),
      });
      final dimension = uri.dimension!;
      final videos = data.dash!.video!;
      for (final video in videos) {
        video
          ..codecs = switch (video.codecid) {
            13 => 'av01',
            12 => 'hev1',
            _ => 'avc1',
          }
          ..width = dimension.width
          ..height = dimension.height;
        final format = data.supportFormats!.firstWhere(
          (e) => e.quality == video.id,
        );
        (format.codecs ??= []).add(video.codecs!);
      }
      return videos.isEmpty ? null : (data..isCard = true);
    } catch (_) {
      return null;
    }
  }

  /// 只用 playurl 返回后会选的画质：设置的 [maxQuality] 以内、自动选的里面最高的，
  /// 没登录最高 480P，不是大会员最高 1080P。没带时返回 null，比它高的去掉
  PlayUrlModel? limitQuality(
    int maxQuality, {
    required bool isLogin,
    required bool isVip,
  }) {
    final limit = !isLogin
        ? VideoQuality.clear480.code
        : isVip
        ? maxQuality
        : VideoQuality.high1080.code;
    final best = supportFormats!
        .map((e) => e.quality!)
        .where(
          (e) =>
              e <= min(limit, maxQuality) &&
              VideoSupport.canSelect(e, maxQuality),
        )
        .maxOrNull;
    final videos = dash!.video!;
    if (!videos.any(
      (e) => e.id == best && VideoSupport.canPlay(e.id, e.codecid),
    )) {
      return null;
    }
    _maxSize = _findMaxSize();
    videos.removeWhere((e) => e.id > best!);
    return this;
  }

  @pragma('vm:notify-debugger-on-exception')
  int get missingVideoQualityBelowHighest {
    int best = -1;
    try {
      final video = dash!.video!;
      final available = video.availableVideoQualities;
      final highest = video.first.id;

      for (final item in supportFormats!) {
        final quality = item.quality;
        if (quality != null &&
            best < quality &&
            quality < highest &&
            !available.contains(quality)) {
          best = quality;
        }
      }
    } catch (_) {}
    return best;
  }

  PlayUrlModel.fromJson(Map<String, dynamic> json) {
    from = json['from'];
    result = json['result'];
    message = json['message'];
    quality = json['quality'];
    format = json['format'];
    timeLength = json['timelength'];
    acceptFormat = json['accept_format'];
    acceptDesc = json['accept_description'];
    acceptQuality = (json['accept_quality'] as List?)
        ?.map<int>((e) => e as int)
        .toList();
    videoCodecid = json['video_codecid'];
    seekParam = json['seek_param'];
    seekType = json['seek_type'];
    supportFormats = (json['support_formats'] as List?)
        ?.map<FormatItem>((e) => FormatItem.fromJson(e))
        .toList();
    dash = json['dash'] != null
        ? Dash.fromJson(json['dash'], supportFormats)
        : null;
    _hideUnshowable();
    durl = (json['durl'] as List?)?.map<Durl>((e) => Durl.fromJson(e)).toList();
    volume = json['volume'] == null ? null : Volume.fromJson(json['volume']);
    lastPlayTime = json['last_play_time'];
    lastPlayCid = json['last_play_cid'];
    curLanguage = json['cur_language'];
    language = json['language'] == null
        ? null
        : Language.fromJson(json['language']);
    // debug
    // final clipInfoList = [
    //   {
    //     "start": 0,
    //     "end": 150,
    //     "clipType": "CLIP_TYPE_OP",
    //   },
    //   {
    //     "start": timeLength! ~/ 1000 - 150,
    //     "end": timeLength! ~/ 1000,
    //     "clipType": "CLIP_TYPE_ED",
    //   },
    // ];
    try {
      final List? clipInfoList = json['clip_info_list'];
      if (clipInfoList != null && clipInfoList.isNotEmpty) {
        this.clipInfoList = clipInfoList
            .map((e) => SegmentItemModel.fromPgcJson(e, timeLength))
            .toList();
      }
    } catch (_) {
      if (kDebugMode) rethrow;
    }
  }

  /// 显示不了的画质不列出来。只留下名字的话，会当成要大会员才能看的
  void _hideUnshowable() {
    bool canShow(VideoItem video) => VideoSupport.canShow(video.range);
    final videos = dash?.video;
    if (videos == null || !videos.any(canShow)) return;
    final hidden = videos.availableVideoQualities;
    videos.retainWhere(canShow);
    hidden.removeAll(videos.availableVideoQualities);
    acceptQuality?.removeWhere(hidden.contains);
    supportFormats?.removeWhere((e) => hidden.contains(e.quality));
  }
}

class Language {
  Language({
    this.support,
    this.items,
  });

  bool? support;
  List<LanguageItem>? items;

  Language.fromJson(Map<String, dynamic> json) {
    support = json['support'];
    items =
        (json['items'] as List?)?.map((e) => LanguageItem.fromJson(e)).toList()
          ?..sort(_sort);
  }
}

int _sort(LanguageItem a, LanguageItem b) {
  final aHasZh = a.lang?.contains('zh') ?? false;
  final bHasZh = b.lang?.contains('zh') ?? false;
  if (aHasZh != bHasZh) return aHasZh ? -1 : 1;
  if (a.isAi != b.isAi) return a.isAi ? 1 : -1;
  return 0;
}

class LanguageItem {
  LanguageItem({
    this.lang,
    this.title,
    this.subtitleLang,
  });

  String? lang;
  String? title;
  String? subtitleLang;
  bool isAi = false;

  LanguageItem.fromJson(Map<String, dynamic> json) {
    lang = json['lang'];
    isAi = json['production_type'] == 2;
    title = '${json['title']}${isAi ? '（AI）' : ''}';
    subtitleLang = json['subtitle_lang'];
  }
}

class Dash {
  Dash({
    this.duration,
    this.minBufferTime,
    this.video,
    this.audio,
  });

  int? duration;
  double? minBufferTime;
  List<VideoItem>? video;
  List<AudioItem>? audio;

  Dash.fromJson(Map<String, dynamic> json, List<FormatItem>? supportFormats) {
    duration = json['duration'];
    minBufferTime = json['minBufferTime'];
    video = (json['video'] as List?)
        ?.map<VideoItem>((e) => VideoItem.fromJson(e, supportFormats))
        .toList();
    final audio = [
      if (json['flac']?['audio'] case Map<String, dynamic> flac)
        AudioItem.fromJson(flac),
      if (json['dolby']?['audio'] case List list)
        ...list.map((e) => AudioItem.fromJson(e)),
      if (json['audio'] case List list)
        ...list.map((e) => AudioItem.fromJson(e)),
    ];
    this.audio = audio.isEmpty ? null : audio;
  }
}

class Durl {
  int? order;
  int? length;
  int? size;
  String? ahead;
  String? vhead;
  String? url;
  List<String>? backupUrl;

  Durl({
    this.order,
    this.length,
    this.size,
    this.ahead,
    this.vhead,
    this.url,
    this.backupUrl,
  });

  factory Durl.fromJson(Map<String, dynamic> json) {
    return Durl(
      order: json['order'],
      length: json['length'],
      size: json['size'],
      ahead: json['ahead'],
      vhead: json['vhead'],
      url: json['url'],
      backupUrl: (json['backup_url'] as List?)?.fromCast<String>(),
    );
  }

  /// bit/s，未知为 0
  int get bitrate => switch ((size, length)) {
    (final size?, final length?) when length > 0 => size * 8000 ~/ length,
    _ => 0,
  };

  Iterable<String> get playUrls sync* {
    if (url?.isNotEmpty == true) yield url!;
    if (backupUrl?.isNotEmpty == true) yield* backupUrl!;
  }
}

abstract class BaseItem {
  late int id;
  String? baseUrl;
  List<String>? backupUrl;
  int? bandWidth;
  String? mimeType;
  String? codecs;
  int? width;
  int? height;
  String? frameRate;
  String? sar;
  int? startWithSap;
  Map? segmentBase;
  int? codecid;

  BaseItem({
    required this.id,
    this.baseUrl,
    this.backupUrl,
    this.bandWidth,
    this.mimeType,
    this.codecs,
    this.width,
    this.height,
    this.frameRate,
    this.sar,
    this.startWithSap,
    this.segmentBase,
    this.codecid,
  });

  BaseItem.fromJson(Map<String, dynamic> json) {
    id = json['id'];
    baseUrl = json['baseUrl'] ?? json['base_url'];
    backupUrl = ((json['backupUrl'] ?? json['backup_url']) as List?)
        ?.fromCast<String>();
    bandWidth = json['bandWidth'] ?? json['bandwidth'];
    mimeType = json['mime_type'];
    codecs = json['codecs'];
    width = json['width'];
    height = json['height'];
    frameRate = json['frameRate'] ?? json['frame_rate'];
    sar = json['sar'];
    startWithSap = json['startWithSap'] ?? json['start_with_sap'];
    segmentBase = json['segmentBase'] ?? json['segment_base'];
    codecid = json['codecid'];
  }

  /// 文件开头的索引到哪里为止，用列表随带的地址时没有
  int? get indexEnd {
    // 如 940-1087
    final range = segmentBase?['index_range'] ?? segmentBase?['indexRange'];
    return range is String ? int.parse(range.split('-').last) + 1 : null;
  }

  Iterable<String> get playUrls sync* {
    if (baseUrl?.isNotEmpty == true) yield baseUrl!;
    if (backupUrl?.isNotEmpty == true) yield* backupUrl!;
  }
}

class VideoItem extends BaseItem {
  late VideoQuality quality;

  VideoItem({
    required super.id,
    super.baseUrl,
    super.backupUrl,
    super.bandWidth,
    super.mimeType,
    super.codecs,
    super.width,
    super.height,
    super.frameRate,
    super.sar,
    super.startWithSap,
    super.segmentBase,
    super.codecid,
    required this.quality,
  });

  VideoItem.fromJson(Map<String, dynamic> json, List<FormatItem>? formats)
    : super.fromJson(json) {
    quality = VideoQuality.fromFormat(json['id'], formats);
  }

  VideoRange get range => codecs?.startsWith('dvh1.05') == true
      ? .dolbyVision5
      : VideoSupport.isHdr(quality.code)
      ? .hdr
      : .sdr;
}

class AudioItem extends BaseItem {
  late String quality;

  AudioItem.fromJson(Map<String, dynamic> json) : super.fromJson(json) {
    quality = AudioQuality.fromCode(json['id']).desc;
  }
}

extension BaseItemExt<T extends BaseItem> on List<T> {
  void merge(List<T>? other) {
    if (other == null) return;
    final keys = {for (final item in this) (item.id, item.codecid)};
    for (final item in other) {
      if (keys.add((item.id, item.codecid))) {
        add(item);
      }
    }
    sort((a, b) => b.id.compareTo(a.id));
  }

  Set<int> get availableVideoQualities => map((i) => i.id).toSet();
}

class FormatItem {
  FormatItem({
    this.quality,
    this.format,
    this.newDesc,
    this.displayDesc,
    this.codecs,
  });

  int? quality;
  String? format;
  String? newDesc;
  String? displayDesc;
  List<String>? codecs;

  FormatItem.fromJson(Map<String, dynamic> json) {
    quality = json['quality'];
    format = json['format'];
    newDesc = json['new_description'];
    displayDesc = json['display_desc'];
    codecs = (json['codecs'] as List?)?.fromCast<String>();
  }
}

class Volume {
  Volume({
    required this.measuredI,
    required this.measuredLra,
    required this.measuredTp,
    required this.measuredThreshold,
    required this.targetOffset,
    required this.targetI,
    required this.targetTp,
    // required this.multiSceneArgs,
  });

  final num measuredI;
  final num measuredLra;
  final num measuredTp;
  final num measuredThreshold;
  final num targetOffset;
  final num targetI;
  final num targetTp;

  // final MultiSceneArgs? multiSceneArgs;

  // FFmpeg loudnorm 滤镜的标准有效范围（https://ffmpeg.org/ffmpeg-filters.html#loudnorm）
  static const double minTpValue = -9.0;
  static const double maxTpValue = 0.0;

  factory Volume.fromJson(Map<String, dynamic> json) {
    return Volume(
      measuredI: json["measured_i"] ?? 0,
      measuredLra: json["measured_lra"] ?? 0,
      measuredTp: json["measured_tp"] ?? 0,
      measuredThreshold: json["measured_threshold"] ?? 0,
      targetOffset: json["target_offset"] ?? 0,
      targetI: json["target_i"] ?? 0,
      targetTp: json["target_tp"] ?? 0,
      // multiSceneArgs: json["multi_scene_args"] == null ? null : MultiSceneArgs.fromJson(json["multi_scene_args"]),
    );
  }

  Map<String, dynamic> toJson() => {
    'measured_i': measuredI,
    'measured_lra': measuredLra,
    'measured_tp': measuredTp,
    'measured_threshold': measuredThreshold,
    'target_offset': targetOffset,
    'target_i': targetI,
    'target_tp': targetTp,
  };

  static Volume? fromCache(dynamic json) {
    if (json == null) return null;
    try {
      return .fromJson(json);
    } catch (_) {}
    return null;
  }

  /// 按 loudnorm 的参数 [config] 把整体响度调到目标的滤镜。
  ///
  /// 最多调大 10 dB，而且真峰值最多到 +3 dBTP，超过目标峰值的部分由 alimiter 压住。
  /// 低于 -28 LUFS 的本来就该这么轻，不调
  String format(Map<String, num?> config) {
    num gain = min((config['i'] ?? targetI) - measuredI, 10);
    if (measuredI < -28) {
      gain = 0;
    } else if (gain > 0) {
      gain = min(gain, max(0, 3 - measuredTp));
    }
    final tp = (config['tp'] ?? targetTp).clamp(minTpValue, maxTpValue);
    return 'alimiter=level_in=${_linear(gain)}:limit=${_linear(tp)}:level=0';
  }

  static String _linear(num db) => pow(10, db / 20).toStringAsFixed(4);

  bool get isNotEmpty => measuredI < 0;
}
