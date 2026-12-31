import 'dart:convert';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const cid = 44732055791;

  Map<String, Object> item(int id, int bandwidth, [int? codecid]) => {
    'id': id,
    'base_url': 'https://base/$id-$codecid.m4s',
    'backup_url': ['https://backup/$id-$codecid.m4s'],
    'bandwidth': bandwidth,
    'codecid': ?codecid,
  };

  Map<String, Object> format(int quality) => {
    'quality': quality,
    'format': 'mp4',
    'new_description': '${quality}P',
    'display_desc': '${quality}P',
    'need_login': quality > 32,
  };

  /// 推荐、UP 主投稿列表里卡片的链接，[missing] 是没有给出的
  String card({
    int expiresIn = 60,
    int quality = 32,
    Object? dash,
    String? progress,
    Set<String> missing = const {},
  }) => Uri(
    scheme: 'bilibili',
    host: 'video',
    path: '/117840447279535',
    queryParameters: {
      'cid': '$cid',
      'player_width': '1920',
      'player_height': '1080',
      'player_rotate': '0',
      'history_progress': ?progress,
      'player_preload': jsonEncode(
        {
          'expire_time':
              DateTime.now().millisecondsSinceEpoch ~/ 1000 + expiresIn,
          'cid': cid,
          'quality': quality,
          'video_codecid': 7,
          'fnval': 4048,
          'dash':
              dash ??
              {
                'video': [item(32, 582535, 7), item(32, 387654, 12)],
                'audio': [item(30216, 65686), item(30280, 128000)],
              },
          'accept_formats': [80, 64, 32, 16].map(format).toList(),
          'file_info': {
            '$quality': {
              'infos': [
                {'filesize': 1, 'timelength': 60000},
                {'filesize': 1, 'timelength': 1234},
              ],
            },
          },
        }..removeWhere((key, _) => missing.contains(key)),
      ),
    }..removeWhere((key, _) => missing.contains(key)),
  ).toString();

  VideoItem select(
    PlayUrlModel data,
    List<VideoDecodeFormatType> codecs, {
    int quality = 80,
  }) => VideoUtils.findTargetVideo(
    data.dash!.video!,
    quality,
    data.acceptQuality,
    data.supportFormats!,
    codecs,
  ).$4;

  test('按编码的设置选随带的地址', () {
    final data = PlayUrlModel.fromCard(card(), cid)!;
    expect(data.quality, 32);

    final hevc = select(data, [.HEVC, .AVC]);
    expect(hevc.codecid, 12);
    expect(hevc.bandWidth, 387654);
    expect(hevc.playUrls, [
      'https://base/32-12.m4s',
      'https://backup/32-12.m4s',
    ]);
    expect(select(data, [.AVC]).codecid, 7);
    // 没有 AV1
    expect(select(data, [.AV1, .HEVC]).codecid, 12);

    expect(data.dash!.audio!.map((e) => e.id), [30216, 30280]);
  });

  test('开播要用的信息都有', () {
    final data = PlayUrlModel.fromCard(card(), cid)!;
    expect(data.isCard, isTrue);
    expect(data.timeLength, 61234);
    expect(data.lastPlayTime, 0);
    // 列出视频的所有画质，编码只知道带了地址的
    expect(data.supportFormats!.map((e) => e.quality), [80, 64, 32, 16]);
    expect(data.supportFormats!.map((e) => e.codecs), [
      null,
      null,
      ['avc1', 'hev1'],
      null,
    ]);
    final video = data.dash!.video!.first;
    expect((video.width, video.height), (1920, 1080));
    expect(video.quality.desc, '32P');

    expect(
      PlayUrlModel.fromCard(card(progress: '305000'), cid)!.lastPlayTime,
      305000,
    );
  });

  test('只知道原片多大，转码后不超过 1080P、4K', () {
    (int, int)? sizeOf(int quality, int width, int height, {bool? isCard}) =>
        (PlayUrlModel()..isCard = isCard ?? true).sizeOf(
          VideoItem(
            id: quality,
            quality: VideoQuality.fromCode(quality),
            width: width,
            height: height,
          ),
        );
    expect(sizeOf(32, 1280, 720), (1280, 720));
    expect(sizeOf(80, 1920, 1080), (1920, 1080));
    expect(sizeOf(80, 3840, 2160), (1920, 1080));
    expect(sizeOf(120, 3840, 2160), (3840, 2160));
    expect(sizeOf(120, 7680, 4320), (3840, 2160));
    // 竖屏的，和比 16:9 更宽、更方的
    expect(sizeOf(80, 2160, 3840), (1080, 1920));
    expect(sizeOf(80, 3840, 1600), (1920, 800));
    expect(sizeOf(80, 1440, 1440), (1080, 1080));
    // playurl 给出的就是各个画质的
    expect(sizeOf(80, 3840, 2160, isCard: false), (3840, 2160));
  });

  // 登录后都这样：能看的最高的，和建议先用来开播的
  test('带了两种画质时按设置的选', () {
    final data = PlayUrlModel.fromCard(
      card(
        quality: 64,
        dash: {
          'video': [
            for (final id in [80, 64])
              for (final codecid in [7, 12]) item(id, 100000, codecid),
          ],
          'audio': [item(30280, 128000)],
        },
      ),
      cid,
    )!;
    expect(data.quality, 64);
    expect(data.supportFormats!.map((e) => e.codecs), [
      ['avc1', 'hev1'],
      ['avc1', 'hev1'],
      null,
      null,
    ]);
    (int, int?) selected(int quality) {
      final video = select(data, [.HEVC], quality: quality);
      return (video.id, video.codecid);
    }

    expect(selected(127), (80, 12));
    expect(selected(80), (80, 12));
    // 720P60 没有带
    expect(selected(74), (64, 12));
    expect(selected(64), (64, 12));
    // 都比设置的高
    expect(selected(32), (64, 12));
  });

  test('只用接口会选的画质', () {
    List<int>? used(
      List<int> accepted,
      List<int> included,
      int max, {
      bool login = true,
      bool vip = false,
    }) {
      final card = PlayUrlModel(
        supportFormats: [for (final e in accepted) FormatItem(quality: e)],
        dash: Dash(
          video: [
            for (final e in included)
              VideoItem(id: e, quality: VideoQuality.fromCode(e)),
          ],
        ),
      ).limitQuality(max, isLogin: login, isVip: vip);
      return card?.dash!.video!.map((e) => e.id).toList();
    }

    // 没登录最高 480P，列表有时还带 720P
    expect(used([80, 64, 32], [32], 127, login: false), [32]);
    expect(used([80, 64, 32], [64, 32], 127, login: false), [32]);
    expect(used([80, 64, 32], [64], 127, login: false), isNull);

    // 不是大会员最高 1080P
    const all = [120, 116, 80, 64, 32];
    expect(used(all, [80, 64], 127), [80, 64]);
    expect(used(all, [80, 64], 127, vip: true), isNull);
    expect(used(all, [120, 64], 127, vip: true), [120, 64]);

    // 设置的画质以内最高的
    expect(used(all, [116, 64], 116, vip: true), [116, 64]);
    expect(used(all, [80, 64], 112, vip: true), [80, 64]);
    expect(used(all, [80, 64], 74), [64]);
    expect(used(all, [80, 64], 32), isNull);

    // 都比设置的高
    expect(used([80, 64], [80, 64], 16), isNull);
  });

  test('缺少开播要用的信息时不用', () {
    for (final key in [
      'accept_formats',
      'file_info',
      'expire_time',
      'quality',
      'dash',
      'player_width',
    ]) {
      expect(
        PlayUrlModel.fromCard(card(missing: {key}), cid),
        isNull,
        reason: key,
      );
    }
  });

  test('过期的、其他视频的不用', () {
    expect(PlayUrlModel.fromCard(card(expiresIn: -1), cid), isNull);
    expect(PlayUrlModel.fromCard(card(), cid + 1), isNull);
  });

  test('没有随带、格式不对时不用', () {
    for (final uri in [
      'bilibili://video/117840447279535?cid=$cid',
      'bilibili://video/117840447279535?player_preload=%7B',
      'bilibili://video/117840447279535?player_preload=%7B%7D',
      card(dash: const {'video': <Object>[]}),
      card(dash: const <Object>[]),
      '',
    ]) {
      expect(PlayUrlModel.fromCard(uri, cid), isNull, reason: uri);
    }
  });
}
