import 'package:PiliPlus/models/common/video/base_quality.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/codec.dart';
import 'package:PiliPlus/models_new/live/live_room_play_info/url_info.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  const cosov =
      'https://upos-sz-mirrorcosov.bilivideo.com/upgcxcode/01/video.m4s'
      '?os=cosovbv&upsig=cosov-signature';
  const akamai =
      'https://upos-hz-mirrorakam.akamaized.net/upgcxcode/01/video.m4s'
      '?os=akam&upsig=akamai-signature&hdnts=exp%3D123~hmac%3Dabc&x=one%2btwo';
  const mcdn = 'https://example.mcdn.bilivideo.cn:4483/v1/resource/video.m4s';

  setUp(() {
    VideoUtils.cdnService = CDNService.akamai;
    VideoUtils.disableAudioCDN = false;
  });

  test('Akamai selects its signed backup without changing any bytes', () {
    expect(VideoUtils.getCdnUrl([cosov, akamai]), akamai);
  });

  test('Akamai keeps a signed primary URL', () {
    expect(VideoUtils.getCdnUrl([akamai, cosov]), akamai);
  });

  test('Akamai finds its backup after a relay URL', () {
    expect(VideoUtils.getCdnUrl([mcdn, cosov, akamai]), akamai);
  });

  test('missing Akamai backup preserves the original primary URL', () {
    expect(VideoUtils.getCdnUrl([cosov]), cosov);
    expect(VideoUtils.getCdnUrl([mcdn, cosov]), mcdn);
  });

  test('Akamai selects the signed audio backup too', () {
    expect(VideoUtils.getCdnUrl([cosov, akamai], isAudio: true), akamai);
  });

  test('disabled audio CDN still keeps the original audio mirror', () {
    VideoUtils.disableAudioCDN = true;
    expect(VideoUtils.getCdnUrl([cosov, akamai], isAudio: true), cosov);
    expect(VideoUtils.getCdnUrl([cosov, akamai]), akamai);
  });

  test('base and backup selection retain their existing behavior', () {
    expect(
      VideoUtils.getCdnUrl([
        mcdn,
        cosov,
        akamai,
      ], defaultCDNService: CDNService.baseUrl),
      mcdn,
    );
    expect(
      VideoUtils.getCdnUrl([
        mcdn,
        cosov,
        akamai,
      ], defaultCDNService: CDNService.backupUrl),
      cosov,
    );
  });

  test('auto offers every API URL without changing any bytes', () {
    VideoUtils.cdnService = CDNService.auto;
    const urls = [mcdn, cosov, akamai];
    expect(VideoUtils.getCdnUrls(urls), urls);
    expect(VideoUtils.getCdnUrls(urls, isAudio: true), urls);

    VideoUtils.disableAudioCDN = true;
    expect(VideoUtils.getCdnUrls(urls), urls);
    expect(VideoUtils.getCdnUrls(urls, isAudio: true), [cosov, mcdn, akamai]);
  });

  test('other services try the configured CDN first, then the API URLs', () {
    const urls = [mcdn, cosov, akamai];
    VideoUtils.cdnService = CDNService.backupUrl;
    expect(VideoUtils.getCdnUrls(urls), [cosov, mcdn, akamai]);

    VideoUtils.cdnService = CDNService.ali;
    final ali = Uri.parse(cosov).replace(host: CDNService.ali.host).toString();
    expect(VideoUtils.getCdnUrls(urls), [ali, ...urls]);

    VideoUtils.disableAudioCDN = true;
    expect(VideoUtils.getCdnUrls(urls, isAudio: true), [cosov, mcdn, akamai]);
  });

  test('auto selects the same single URL as backup', () {
    VideoUtils.cdnService = CDNService.auto;
    for (final urls in const [
      [mcdn, cosov, akamai],
      [cosov, akamai],
      [mcdn],
    ]) {
      expect(
        VideoUtils.getCdnUrl(urls),
        VideoUtils.getCdnUrl(urls, defaultCDNService: CDNService.backupUrl),
      );
    }
  });

  test('other configured mirrors retain their existing behavior', () {
    expect(
      VideoUtils.getCdnUrl([cosov, akamai], defaultCDNService: CDNService.ali),
      Uri.parse(cosov).replace(host: CDNService.ali.host).toString(),
    );
  });

  test('Akamai hostname must match exactly', () {
    const lookalike =
        'https://upos-hz-mirrorakam.akamaized.net.example.com/video.m4s';
    expect(VideoUtils.getCdnUrl([cosov, lookalike, akamai]), akamai);
    expect(VideoUtils.getCdnUrl([cosov, lookalike]), cosov);
  });

  group('live lines', () {
    CodecItem codec(int lines) => CodecItem(
      currentQn: LiveQuality.values.first,
      acceptQn: const [],
      baseUrl: '/live-bvc/1/live_x.flv?',
      urlInfo: [
        for (int i = 0; i < lines; i++)
          UrlInfo(host: 'https://cdn$i.bilivideo.com', extra: 'trid=$i'),
      ],
    );
    String url(int i, [String? host]) =>
        '${host ?? 'https://cdn$i.bilivideo.com'}'
        '/live-bvc/1/live_x.flv?trid=$i';

    setUp(() => VideoUtils.liveCdnUrl = null);

    test('start from the selected line and wrap around', () {
      expect(VideoUtils.getLiveCdnUrls(codec(3)), [
        (0, url(0)),
        (1, url(1)),
        (2, url(2)),
      ]);
      expect(VideoUtils.getLiveCdnUrls(codec(3), index: 1), [
        (1, url(1)),
        (2, url(2)),
        (0, url(0)),
      ]);
      expect(VideoUtils.getLiveCdnUrls(codec(1), index: 1), [(0, url(0))]);
      expect(VideoUtils.getLiveCdnUrls(codec(0)), isEmpty);
    });

    test('custom host is tried before the hosts of the API', () {
      const host = 'https://custom.bilivideo.com';
      VideoUtils.liveCdnUrl = host;
      expect(VideoUtils.getLiveCdnUrls(codec(2), index: 1), [
        (1, url(1, host)),
        (1, url(1)),
        (0, url(0)),
      ]);
    });
  });
}
