import 'package:PiliPlus/grpc/bilibili/playershared.pbenum.dart' show CodeType;
import 'package:PiliPlus/grpc/player.dart';
import 'package:PiliPlus/http/loading_state.dart';
import 'package:PiliPlus/http/video.dart';
import 'package:PiliPlus/models/common/account_type.dart';
import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/common/video/video_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/models_new/download/bili_download_media_file_info.dart';
import 'package:PiliPlus/utils/accounts.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:collection/collection.dart';

abstract final class DownloadHttp {
  static const String referer = "https://www.bilibili.com/";
  static const String userAgent = "Bilibili Freedoooooom/MarkII";

  /// [last] 是没下完的那一路流
  static Future<BiliDownloadMediaInfo> getVideoUrl({
    required BiliDownloadEntryInfo entry,
    Type2File? last,
    SourceInfo? source,
    PageInfo? pageData,
    EpInfo? ep,
  }) async {
    final isLogin = Accounts.get(AccountType.video).isLogin;
    final res = await VideoHttp.videoUrl(
      avid: entry.avid,
      bvid: entry.bvid,
      cid: entry.cid,
      seasonId: entry.seasonId,
      epid: ep?.episodeId,
      qn: entry.preferedVideoQuality,
      tryLook: !isLogin && Pref.p1080,
      videoType: switch (ep?.from) {
        'pugv' => VideoType.pugv,
        != null when isLogin => VideoType.pgc,
        _ => VideoType.ugc,
      },
      voiceBalance: true,
    );
    if (res case Success(:final response)) {
      final dash = response.dash;

      // segments
      if (ep != null) entry.segments = response.clipInfoList;
      // volume
      entry.volume = response.volume;

      if (dash != null) {
        final videoList = dash.video!;
        // 接着下没下完的那一路。否则先找选好的画质，手动选的不看设备是否支持
        var candidates = videoList
            .where((e) => e.id == last?.id && e.codecid == last?.codecid)
            .toList();
        if (candidates.isEmpty) {
          candidates = videoList
              .where((e) => e.id == entry.preferedVideoQuality)
              .toList();
        }
        final (
          int targetQuality,
          FormatItem targetFormat,
          VideoDecodeFormatType targetDecode,
          VideoItem videoDash,
        ) = VideoUtils.findTargetVideo(
          candidates.isEmpty ? videoList : candidates,
          entry.preferedVideoQuality,
          response.acceptQuality,
          response.supportFormats!,
          Pref.preferCodecs,
        );
        final videoUrls = VideoUtils.getCdnUrls(videoDash.playUrls);

        entry
          ..typeTag = targetQuality.toString()
          ..videoQuality = targetQuality
          ..preferedVideoQuality = targetQuality
          ..qualityPithyDescription =
              targetFormat.displayDesc ??
              VideoQuality.fromCode(targetQuality).shortDesc;

        final md5s = await _getMd5s(
          entry,
          ep,
          qn: targetQuality,
          codecid: videoDash.codecid,
        );

        Type2File? audioFile;
        final List<AudioItem>? audioList = dash.audio;
        if (audioList != null && audioList.isNotEmpty) {
          final preferAudioQa =
              entry.preferedAudioQuality ?? Pref.defaultAudioQa;
          final audioDash = VideoUtils.findTargetAudio(
            audioList,
            preferAudioQa,
          );

          entry
            ..preferedAudioQuality = audioDash.id
            ..audioQuality = audioDash.id
            ..audioQualityPithyDescription = audioDash.quality;

          final audioUrls = VideoUtils.getCdnUrls(
            audioDash.playUrls,
            isAudio: true,
          );
          audioFile = Type2File(
            id: audioDash.id,
            baseUrl: audioUrls.first,
            backupUrl: audioUrls.sublist(1),
            bandwidth: audioDash.bandWidth ?? 0,
            codecid: audioDash.codecid ?? 0,
            size: 0,
            md5: md5s[_fileName(audioUrls.first)] ?? '',
            noRexcode: false,
            frameRate: audioDash.frameRate ?? '',
            width: audioDash.width ?? 1,
            height: audioDash.height ?? 1,
            dashDrmType: 0,
          );
          entry.hasDashAudio = true;
        }

        final Type2File videoFile;
        if (entry.audioOnly) {
          if (audioFile != null) {
            videoFile = audioFile;
            audioFile = null;
          } else {
            throw DownloadStatus.noAudioFile;
          }
        } else {
          videoFile = Type2File(
            id: videoDash.id,
            baseUrl: videoUrls.first,
            backupUrl: videoUrls.sublist(1),
            bandwidth: videoDash.bandWidth ?? 0,
            codecid: videoDash.codecid ?? 0,
            size: 0,
            md5: md5s[_fileName(videoUrls.first)] ?? '',
            noRexcode: false,
            frameRate: videoDash.frameRate ?? '',
            width: videoDash.width ?? 1,
            height: videoDash.height ?? 1,
            dashDrmType: 0,
          );
        }

        return Type2(
          duration: dash.duration!,
          video: [videoFile],
          audio: audioFile != null ? [audioFile] : null,
          referer: referer,
          userAgent: userAgent,
        );
      } else {
        if (entry.audioOnly) {
          throw DownloadStatus.noAudioFile;
        }
        final first = response.durl!.first;
        final urls = VideoUtils.getCdnUrls(first.playUrls);
        final FormatItem? formatItem = response.supportFormats
            ?.firstWhereOrNull((e) => e.quality == response.quality);
        final String description =
            formatItem?.displayDesc ?? VideoQuality.clear480.shortDesc;
        final int targetVideoQa =
            formatItem?.quality ?? VideoQuality.clear480.code;

        entry
          ..mediaType = 1
          ..typeTag = targetVideoQa.toString()
          ..videoQuality = targetVideoQa
          ..preferedVideoQuality = targetVideoQa
          ..qualityPithyDescription = description;

        final md5s = await _getMd5s(entry, ep, qn: targetVideoQa);
        final List<Type1Segment> segmentList = [
          Type1Segment(
            backupUrls: urls.sublist(1),
            bytes: first.size ?? 0,
            duration: first.length ?? 0,
            md5: md5s[_fileName(urls.first)] ?? '',
            metaUrl: '',
            order: first.order ?? 0,
            url: urls.first,
          ),
        ];

        final List<Type1PlayerCodecConfig> playerCodecConfigList = [
          Type1PlayerCodecConfig(
            player: "IJK_PLAYER",
            useIjkMediaCodec: false,
          ),
          Type1PlayerCodecConfig(
            player: "ANDROID_PLAYER",
            useIjkMediaCodec: false,
          ),
        ];

        return Type1(
          from: pageData?.from ?? ep?.from,
          quality: entry.preferedVideoQuality,
          typeTag: entry.typeTag,
          description: description,
          playerCodecConfigList: playerCodecConfigList,
          segmentList: segmentList,
          parseTimestampMilli: 0,
          availablePeriodMilli: 0,
          isDownloaded: false,
          isResolved: true,
          timeLength: 0,
          marlinToken: '',
          videoCodecId: 0,
          videoProject: true,
          format: response.format!,
          playerError: 0,
          needVip: false,
          needLogin: false,
          intact: false,
          referer: referer,
          userAgent: userAgent,
        );
      }
    } else {
      throw res.toString();
    }
  }

  /// 各文件的 md5，以文件名为键。网页接口不给 md5，App 接口给，两边是同一批文件
  static Future<Map<String, String>> _getMd5s(
    BiliDownloadEntryInfo entry,
    EpInfo? ep, {
    required int qn,
    int? codecid,
  }) async {
    final res = await PlayerGrpc.playView(
      aid: entry.avid,
      cid: entry.cid,
      epid: ep?.episodeId,
      seasonId: entry.seasonId,
      qn: qn,
      codec: switch (codecid) {
        7 => CodeType.CODE264,
        12 => CodeType.CODE265,
        13 => CodeType.CODEAV1,
        _ => null,
      },
    );
    if (res case Success(:final response)) {
      final vodInfo = response.vodInfo;
      return {
        for (final stream in vodInfo.streamList) ...{
          if (stream.hasDashVideo())
            _fileName(stream.dashVideo.baseUrl): stream.dashVideo.md5,
          for (final segment in stream.segmentVideo.segment)
            _fileName(segment.url): segment.md5,
        },
        for (final audio in [
          ...vodInfo.dashAudio,
          ...vodInfo.dolby.audio,
          if (vodInfo.lossLessItem.hasAudio()) vodInfo.lossLessItem.audio,
        ])
          _fileName(audio.baseUrl): audio.md5,
      };
    }
    return const {};
  }

  static String _fileName(String url) => Uri.parse(url).path.split('/').last;
}
