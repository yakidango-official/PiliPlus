import 'dart:io';

import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/video_decode_type.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/storage_pref.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  const avc = 7, hevc = 12, av1 = 13;

  // fnval 的各位：DASH 16、HEVC 4、HDR 64、4K 128、杜比全景声 256、
  // 杜比视界 512、8K 1024、AV1 2048
  const full = 16 | 4 | 64 | 128 | 256 | 512 | 1024 | 2048;
  const hdr4K = 16 | 4 | 64 | 128 | 256;
  const hevc1080 = 16 | 4 | 256;
  const avcOnly = 16 | 256;

  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-support-test-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDown(() async {
    VideoSupport.device = null;
    VideoSupport.hasSurfaceControl = false;
    await GStorage.setting.clear();
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  /// playurl 返回的流，同一画质的编码顺序同接口
  PlayUrlModel playUrl(Map<int, List<int>> formats) => PlayUrlModel.fromJson({
    'accept_quality': formats.keys.toList(),
    'support_formats': [
      for (final MapEntry(key: id, value: codecids) in formats.entries)
        {
          'quality': id,
          'codecs': [for (final e in codecids) _codecs[e]],
        },
    ],
    'dash': {
      'duration': 0,
      'video': [
        for (final MapEntry(key: id, value: codecids) in formats.entries)
          for (final e in codecids)
            {'id': id, 'codecid': e, 'codecs': _codecs[e]},
      ],
    },
  });

  (int, int?) select(
    Map<int, List<int>> formats, {
    int quality = 127,
    List<VideoDecodeFormatType>? codecs,
  }) {
    final data = playUrl(formats);
    final (id, format, decode, video) = VideoUtils.findTargetVideo(
      data.dash!.video!,
      quality,
      data.acceptQuality,
      data.supportFormats!,
      codecs ?? Pref.preferCodecs,
    );
    expect(id, video.id);
    expect(format.quality, video.id);
    expect(decode.codes.any(video.codecs!.startsWith), isTrue);
    return (video.id, video.codecid);
  }

  const all = [av1, avc, hevc];
  const dolby = {
    126: [hevc],
    125: [hevc],
    120: all,
    112: all,
    80: all,
  };
  const eightK = {
    127: [av1, hevc],
    120: all,
    80: all,
  };

  test('有 HEVC 的硬件解码器时默认优先用它', () async {
    const avcFirst = <VideoDecodeFormatType>[.AVC, .AV1];
    const hevcFirst = <VideoDecodeFormatType>[.HEVC, .AVC, .AV1];

    // 不知道有没有
    expect(Pref.preferCodecs, avcFirst);

    VideoSupport.device = hdr4K;
    expect(Pref.preferCodecs, hevcFirst);
    expect(Pref.preferCodecsCellular, hevcFirst);

    VideoSupport.device = avcOnly;
    expect(Pref.preferCodecs, avcFirst);

    // 用户自己设置的不变
    VideoSupport.device = hdr4K;
    await GStorage.setting.put(SettingBoxKey.preferCodecs, ['AVC']);
    expect(Pref.preferCodecs, [VideoDecodeFormatType.AVC]);
    expect(Pref.preferCodecsCellular, [VideoDecodeFormatType.AVC]);
  });

  test('自动选时跳过杜比视界、HDR，除非设置的就是它们', () {
    for (final device in [null, full, hdr4K]) {
      VideoSupport.device = device;
      expect(select(dolby), (120, device == null ? avc : hevc));
    }
    expect(select(dolby, quality: 125), (125, hevc));
    // 播放不了 8K 时也一样
    expect(
      select(const {
        127: [hevc],
        ...dolby,
      }),
      (120, hevc),
    );
  });

  test('设置的就是杜比视界、HDR 时，跳过屏幕不支持的', () {
    VideoSupport.device = full;
    expect(select(dolby, quality: 126), (126, hevc));
    expect(select(dolby, quality: 129), (126, hevc));
    VideoSupport.device = hdr4K;
    expect(select(dolby, quality: 126), (125, hevc));
    VideoSupport.device = hdr4K & ~64;
    expect(select(dolby, quality: 126), (120, hevc));
  });

  test('自动选时跳过解码器不支持的 8K、4K', () {
    VideoSupport.device = full;
    expect(select(eightK), (127, hevc));
    VideoSupport.device = hdr4K;
    expect(select(eightK), (120, hevc));
    VideoSupport.device = hevc1080;
    expect(select(eightK), (80, hevc));
    VideoSupport.device = avcOnly;
    expect(select(eightK), (80, avc));
  });

  test('4K 以上不用设备没有硬件解码器的编码', () {
    const codecs = [VideoDecodeFormatType.AV1, VideoDecodeFormatType.HEVC];
    VideoSupport.device = full;
    expect(select(eightK, codecs: codecs), (127, av1));
    VideoSupport.device = full & ~2048;
    expect(select(eightK, codecs: codecs), (127, hevc));
    expect(
      select(const {
        127: [av1],
        80: all,
      }, codecs: codecs),
      (80, av1),
    );
  });

  test('1080P 及以下按设置的编码选', () {
    VideoSupport.device = hdr4K;
    const formats = {
      116: all,
      80: all,
      32: [av1],
    };
    expect(select(formats, codecs: [.AV1]), (116, av1));
    expect(select(formats, quality: 80, codecs: [.AVC]), (80, avc));
    expect(select(formats, quality: 32), (32, av1));
  });

  test('跳过后仍以设置的画质为上限', () {
    VideoSupport.device = hdr4K & ~64;
    expect(select(dolby, quality: 126), (120, hevc));
    expect(select(dolby, quality: 125), (120, hevc));
    expect(select(dolby, quality: 116), (112, hevc));
    // 都比设置的高
    expect(select(dolby, quality: 32), (80, hevc));
  });

  test('都播放不了时不跳过', () {
    VideoSupport.device = avcOnly;
    expect(
      select(const {
        126: [hevc],
      }),
      (126, hevc),
    );
  });

  test('没有判断、关了硬解时不跳过', () async {
    expect(select(dolby, quality: 126), (126, hevc));
    VideoSupport.device = avcOnly;
    await GStorage.setting.put(SettingBoxKey.enableHA, false);
    expect(select(dolby, quality: 126), (126, hevc));
    expect(select(eightK).$1, 127);
    expect(Pref.preferCodecs.first, VideoDecodeFormatType.AVC);
    expect(VideoSupport.fnval(126), 4048);
  });

  group('杜比视界', () {
    /// 126 的编码是 [codecs] 时列出哪些画质
    List<int> listed(String codecs, {bool isOnlyOne = false}) {
      final ids = [
        126,
        if (!isOnlyOne) ...const [125, 120],
      ];
      final data = PlayUrlModel.fromJson({
        'accept_quality': [...ids],
        'support_formats': [
          for (final id in ids) {'quality': id},
        ],
        'dash': {
          'duration': 0,
          'video': [
            for (final id in ids)
              {
                'id': id,
                'codecid': hevc,
                'codecs': id == 126 ? codecs : 'hev1',
              },
          ],
        },
      });
      final result = data.dash!.video!.map((e) => e.id).toList();
      expect(data.acceptQuality, result);
      expect(data.supportFormats!.map((e) => e.quality), result);
      return result;
    }

    const profile5 = 'dvh1.05.07';

    test('Profile 5 只在能由解码器直接输出到支持的屏幕时列出来', () async {
      // 其他平台
      for (final device in [null, full]) {
        VideoSupport.device = device;
        expect(listed(profile5), [125, 120]);
      }
      VideoSupport.hasSurfaceControl = true;
      expect(listed(profile5), [126, 125, 120]);
      VideoSupport.device = hdr4K;
      expect(listed(profile5), [125, 120]);

      VideoSupport.device = full;
      for (final (hwdec, isListed) in const [
        ('mediacodec,mediacodec-copy', true),
        ('auto-safe', true),
        ('mediacodec-copy', false),
        ('no', false),
      ]) {
        await GStorage.setting.put(SettingBoxKey.hardwareDecoding, hwdec);
        expect(listed(profile5).contains(126), isListed, reason: hwdec);
      }
      await GStorage.setting.delete(SettingBoxKey.hardwareDecoding);
      await GStorage.setting.put(SettingBoxKey.enableHA, false);
      expect(listed(profile5), [125, 120]);
    });

    test('其余的也能当普通的 HDR 显示，都列出来', () {
      for (final device in [null, hdr4K, full]) {
        VideoSupport.device = device;
        expect(listed('dvh1.08.09'), [126, 125, 120]);
        expect(listed('hvc1.2.4.L153.90'), [126, 125, 120]);
      }
    });

    test('只有它时也列出来', () {
      expect(listed(profile5, isOnlyOne: true), [126]);
    });

    test('只有名字没有地址的留着，要大会员才能看', () {
      final data = PlayUrlModel.fromJson({
        'accept_quality': [126, 80],
        'support_formats': [
          {
            'quality': 126,
            'codecs': [profile5],
          },
          {'quality': 80},
        ],
        'dash': {
          'duration': 0,
          'video': [
            {'id': 80, 'codecid': avc, 'codecs': 'avc1'},
          ],
        },
      });
      expect(data.acceptQuality, [126, 80]);
      expect(data.supportFormats!.map((e) => e.quality), [126, 80]);
    });
  });

  test('播放中最大会换成多大的画面：能播放的里面，不超过 4K 的', () {
    (int, int)? maxSize(Map<int, (int, int)?> sizes) => PlayUrlModel(
      dash: Dash(
        video: [
          for (final MapEntry(key: id, value: size) in sizes.entries)
            VideoItem(
              id: id,
              quality: VideoQuality.fromCode(id),
              codecid: hevc,
              width: size?.$1,
              height: size?.$2,
            ),
        ],
      ),
    ).maxSize;
    const sizes = {
      127: (7680, 4320),
      125: (3840, 2160),
      120: (3840, 2160),
      80: (1920, 1080),
      32: (852, 480),
    };
    expect(maxSize(sizes), (3840, 2160));
    VideoSupport.device = hevc1080;
    expect(maxSize(sizes), (1920, 1080));
    expect(maxSize(const {80: (1080, 1920), 32: (480, 852)}), (1080, 1920));
    expect(maxSize(const {80: null}), isNull);
  });

  test('列表随带的地址里去掉了更高的画质时，仍按去掉之前的', () {
    final data = PlayUrlModel(
      supportFormats: [
        for (final e in [80, 32]) FormatItem(quality: e),
      ],
      dash: Dash(
        video: [
          for (final (id, width, height) in [(80, 1920, 1080), (32, 852, 480)])
            VideoItem(
              id: id,
              quality: VideoQuality.fromCode(id),
              width: width,
              height: height,
            ),
        ],
      ),
    ).limitQuality(80, isLogin: false, isVip: false)!;
    expect(data.dash!.video!.map((e) => e.id), [32]);
    expect(data.maxSize, (1920, 1080));
  });

  test('列表随带的地址按自动选的要', () {
    expect(VideoSupport.fnval(126), 4048);
    expect(VideoSupport.fnval(127), 4048 & ~(64 | 512));
    VideoSupport.device = hdr4K;
    expect(VideoSupport.fnval(125), 468);
    expect(VideoSupport.fnval(127), 404);
    expect(VideoSupport.fnval(80), 404);
  });

  // 列表列出视频的所有画质，不管设备能不能播放
  test('列表随带的地址是自动选的最高画质时可以用', () {
    List<(int, int?)>? used(Map<int, List<int>> included, {int max = 126}) {
      final data = playUrl(included)
        ..supportFormats = [
          for (final e in [127, 126, 125, 120, 116, 80, 64])
            FormatItem(quality: e),
        ];
      return data
          .limitQuality(max, isLogin: true, isVip: true)
          ?.dash!
          .video!
          .map((e) => (e.id, e.codecid))
          .toList();
    }

    const two = {
      120: [avc, hevc],
      64: [avc, hevc],
    };
    VideoSupport.device = full;
    expect(used(two), isNull);
    expect(used(two, max: 127), isNull);
    expect(used(two, max: 120), hasLength(4));
    VideoSupport.device = hdr4K;
    expect(used(two), isNull);
    expect(used(two, max: 127), hasLength(4));
    VideoSupport.device = hdr4K & ~64;
    expect(used(two), hasLength(4));
    VideoSupport.device = hevc1080;
    expect(used(two), isNull);
    // 只带了播放不了的编码
    VideoSupport.device = hdr4K & ~64;
    expect(
      used(const {
        120: [av1],
        64: [avc],
      }),
      isNull,
    );
  });
}

const _codecs = {7: 'avc1.640033', 12: 'hev1.1.6.L153.90', 13: 'av01.0.12M.08'};
