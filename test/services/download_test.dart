import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/grpc/bilibili/app/playerunite/v1.pb.dart';
import 'package:PiliPlus/grpc/bilibili/playershared.pb.dart';
import 'package:PiliPlus/grpc/grpc_req.dart';
import 'package:PiliPlus/grpc/url.dart';
import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models/common/video/cdn_type.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/services/download/download_manager.dart';
import 'package:PiliPlus/services/download/download_service.dart';
import 'package:PiliPlus/utils/path_utils.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:PiliPlus/utils/video_support.dart';
import 'package:PiliPlus/utils/video_utils.dart';
import 'package:crypto/crypto.dart' show md5;
import 'package:flutter/foundation.dart' show listEquals;
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

/// 下载一律用 https，这里把连接按域名转到本地的明文服务器
class _LocalHosts extends HttpOverrides {
  final ports = <String, int>{};

  @override
  HttpClient createHttpClient(SecurityContext? context) =>
      super.createHttpClient(context)
        ..connectionFactory = (uri, _, _) =>
            Socket.startConnect(InternetAddress.loopbackIPv4, ports[uri.host]!);
}

/// 假的 CDN 主机
class _FakeCdn {
  _FakeCdn(this._server, this._data) {
    _server.listen(_onRequest);
  }

  final HttpServer _server;
  final Uint8List _data;

  int status = HttpStatus.partialContent;

  /// 同 Akamai，拒绝没有终点或过长的范围
  bool limitsRange = false;

  /// 不理会范围，总是返回整个文件
  bool ignoresRange = false;

  /// 发送这么多字节后断开
  int? cutAfter;

  /// 发送这么多字节后卡住
  int? hangAfter;

  /// 每次请求的起点
  final requests = <int>[];

  Future<void> _onRequest(HttpRequest request) async {
    final range = RegExp(
      r'^bytes=(\d+)-(\d*)$',
    ).firstMatch(request.headers.value('range')!)!;
    int from = int.parse(range[1]!);
    final last = int.tryParse(range[2]!);
    requests.add(from);

    final response = request.response
      ..persistentConnection = false
      ..statusCode = status;
    if (limitsRange && (last == null || last - from >= 60 * 1024 * 1024)) {
      response.statusCode = HttpStatus.forbidden;
    }
    if (response.statusCode != HttpStatus.partialContent) {
      response.write('error');
      return response.close();
    }
    int to = min((last ?? _data.length) + 1, _data.length);
    if (ignoresRange) {
      response.statusCode = HttpStatus.ok;
      from = 0;
      to = _data.length;
    } else if (from < _data.length) {
      response.headers.set(
        'content-range',
        'bytes $from-${to - 1}/${_data.length}',
      );
    } else {
      response
        ..statusCode = HttpStatus.requestedRangeNotSatisfiable
        ..headers.set('content-range', 'bytes */${_data.length}')
        ..write('error');
      return response.close();
    }
    response.contentLength = to - from;
    final socket = await response.detachSocket();
    unawaited(socket.done.then((_) {}, onError: (_) {}));
    final sent = cutAfter ?? hangAfter ?? _data.length;
    socket.add(Uint8List.sublistView(_data, from, min(from + sent, to)));
    // 对端可能已经取消
    try {
      await socket.flush();
      if (hangAfter == null) await socket.close();
    } catch (_) {}
  }
}

void main() {
  final data = Uint8List.fromList([
    for (int i = 0; i < 300000; i++) (i * i) >> 3 & 0xff,
  ]);
  final dataMd5 = md5.convert(data).toString();

  /// 和 [data] 一样长，只差一个字节
  final wrongData = Uint8List.fromList(data)..[1000] ^= 1;
  final hosts = _LocalHosts();
  late Directory tempDir;
  late File file;
  late _FakeCdn a;
  late _FakeCdn b;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-download-test-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
    GStorage.localCache = await Hive.openBox('localCache');
    HttpOverrides.global = hosts;
    Request();
  });

  tearDownAll(() async {
    HttpOverrides.global = null;
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  Future<_FakeCdn> serve(String host, [Uint8List? bytes]) async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    hosts.ports[host] = server.port;
    return _FakeCdn(server, bytes ?? data);
  }

  setUp(() async {
    VideoUtils.cdnService = CDNService.baseUrl;
    file = File('${tempDir.path}/video.m4s');
    if (file.existsSync()) file.deleteSync();
    a = await serve('a.test');
    b = await serve('b.test');
  });

  /// 下载到结束，返回 onDone 收到的错误
  Future<(DownloadManager, Object?)> download(
    List<String> hosts, {
    String md5 = '',
    void Function(int, int)? onReceiveProgress,
  }) async {
    final done = Completer<Object?>();
    final manager = DownloadManager(
      urls: [for (final host in hosts) 'http://$host/video.m4s'],
      path: file.path,
      md5: md5,
      onReceiveProgress: onReceiveProgress,
      onDone: done.complete,
    );
    return (manager, await done.future);
  }

  group('DownloadManager', () {
    test('中途断开时，从断点换下一个地址', () async {
      a.cutAfter = 100000;
      final (manager, error) = await download(['a.test', 'b.test']);
      expect(error, isNull);
      expect(manager.status, DownloadStatus.completed);
      expect(manager.allUrlsFailed, isFalse);
      expect(a.requests, [0]);
      expect(b.requests, [99999]);
      expect(file.readAsBytesSync(), data);
    });

    test('没失败就只用第一个地址', () async {
      await download(['a.test', 'b.test']);
      expect(b.requests, isEmpty);
      expect(file.readAsBytesSync(), data);
    });

    test('已经下完的文件再下一次，内容不变', () async {
      file.writeAsBytesSync(data);
      final (manager, _) = await download(['a.test']);
      expect(manager.status, DownloadStatus.completed);
      expect(a.requests, [data.length - 1]);
      expect(file.readAsBytesSync(), data);
    });

    test('CDN 不理会范围、返回整个文件时，从头写', () async {
      a.ignoresRange = true;
      file.writeAsBytesSync(data.sublist(0, 100000));
      final (manager, _) = await download(['a.test']);
      expect(manager.status, DownloadStatus.completed);
      expect(a.requests, [99999]);
      expect(file.readAsBytesSync(), data);
    });

    test('已下的比文件还长时，删掉重下', () async {
      file.writeAsBytesSync([...data, ...data]);
      final (manager, _) = await download(['a.test', 'b.test']);
      expect(manager.status, DownloadStatus.completed);
      expect(a.requests, [data.length * 2 - 1]);
      expect(b.requests, [0]);
      expect(file.readAsBytesSync(), data);
    });

    test('CDN 限制范围长度时，分段下载', () async {
      final big = Uint8List(33 * 1024 * 1024);
      for (int i = 0; i < big.length; i += 1000) {
        big[i] = i >> 10 & 0xff;
      }
      a = await serve('a.test', big)
        ..limitsRange = true;
      final totals = <int>{};
      await download(
        ['a.test'],
        onReceiveProgress: (_, total) => totals.add(total),
      );
      expect(a.requests, [0, 32 * 1024 * 1024 - 1]);
      expect(totals, {big.length});
      expect(listEquals(file.readAsBytesSync(), big), isTrue);
    });

    test('地址都失败时保留已下的部分，不留空文件', () async {
      a.status = HttpStatus.forbidden;
      b.status = HttpStatus.notFound;
      final (manager, error) = await download(['a.test', 'b.test']);
      expect(error, isNotNull);
      expect(manager.status, DownloadStatus.failDownload);
      expect(manager.allUrlsFailed, isTrue);
      expect(b.requests, [0]);
      expect(file.existsSync(), isFalse);

      file.writeAsBytesSync(data.sublist(0, 100000));
      await download(['a.test', 'b.test']);
      expect(file.lengthSync(), closeTo(100000, 2));
    });

    test('暂停后不换地址', () async {
      a.hangAfter = 100000;
      final manager = DownloadManager(
        urls: const ['http://a.test/video.m4s', 'http://b.test/video.m4s'],
        path: file.path,
        onReceiveProgress: null,
        onDone: ([_]) {},
      );
      while (!file.existsSync() || file.lengthSync() < 100000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await manager.cancel(isDelete: false);
      expect(manager.status, DownloadStatus.pause);
      expect(manager.allUrlsFailed, isFalse);
      expect(b.requests, isEmpty);
    });

    test('md5 不对时删掉，从下一个地址重下', () async {
      a = await serve('a.test', wrongData);
      final (manager, error) = await download([
        'a.test',
        'b.test',
      ], md5: dataMd5.toUpperCase());
      expect(error, isNull);
      expect(manager.status, DownloadStatus.completed);
      expect(a.requests, [0]);
      expect(b.requests, [0]);
      expect(file.readAsBytesSync(), data);
    });

    test('接上的是另一个文件时，从头重下', () async {
      file.writeAsBytesSync(wrongData.sublist(0, 100000));
      final (manager, _) = await download(['a.test', 'b.test'], md5: dataMd5);
      expect(manager.status, DownloadStatus.completed);
      expect(a.requests, [99999]);
      expect(b.requests, [0]);
      expect(file.readAsBytesSync(), data);
    });

    test('每个地址的 md5 都不对时失败，不留文件', () async {
      a = await serve('a.test', wrongData);
      b = await serve('b.test', wrongData);
      final (manager, error) = await download([
        'a.test',
        'b.test',
      ], md5: dataMd5);
      expect(error, isNotNull);
      expect(manager.status, DownloadStatus.failDownload);
      expect(manager.allUrlsFailed, isTrue);
      expect(file.existsSync(), isFalse);
    });

    test('核对时暂停，留着文件', () async {
      // 够大，暂停时还没算完
      final big = Uint8List(100 * 1024 * 1024);
      a = await serve('a.test', big);
      file.writeAsBytesSync(big);
      late final DownloadManager manager;
      Future<void>? cancelled;
      final done = Completer<Object?>();
      manager = DownloadManager(
        urls: const ['http://a.test/video.m4s', 'http://b.test/video.m4s'],
        path: file.path,
        md5: dataMd5,
        onReceiveProgress: null,
        onVerify: () => cancelled = manager.cancel(isDelete: false),
        onDone: done.complete,
      );
      expect(await done.future, isNotNull);
      await cancelled;
      expect(manager.status, DownloadStatus.pause);
      expect(manager.allUrlsFailed, isFalse);
      expect(b.requests, isEmpty);
      expect(file.lengthSync(), big.length);
    });
  });

  group('DownloadService', () {
    late DownloadService service;
    late BiliDownloadEntryInfo entry;
    late int playUrlCount;

    /// 第 n 次 playurl 返回的视频（1080P AVC）、音频主机
    late List<(List<String>, List<String>)> playUrls;

    /// 其他视频的画质、编码、主机
    late List<(int, int, String)> otherVideos;

    /// App 接口给的视频、音频的 md5，空的表示接口失败
    late (String, String)? md5s;

    /// App 接口收到的请求
    late List<PlayViewUniteReq> playViews;

    setUp(() async {
      playUrlCount = 0;
      otherVideos = const [];
      md5s = null;
      playViews = [];
      final app = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => app.close(force: true));
      hosts.ports['app.bilibili.com'] = app.port;
      app.listen((request) async {
        expect(request.uri.path, GrpcUrl.playViewUnite);
        final body = await request.expand((e) => e).toList();
        playViews.add(
          PlayViewUniteReq.fromBuffer(
            GrpcReq.decompressProtobuf(Uint8List.fromList(body)),
          ),
        );
        final response = request.response;
        if (md5s case (final video, final audio)) {
          final reply = PlayViewUniteReply(
            vodInfo: VodInfo(
              streamList: [
                Stream(
                  dashVideo: DashVideo(
                    baseUrl: 'https://c.test/80.m4s?e=1',
                    md5: video,
                  ),
                ),
              ],
              dashAudio: [
                DashItem(baseUrl: 'https://c.test/30280.m4s?e=1', md5: audio),
              ],
            ),
          );
          response
            ..headers.set('grpc-status', '0')
            ..add(GrpcReq.compressProtobuf(reply.writeToBuffer()));
        } else {
          response.headers.set('grpc-status', '2');
        }
        response.close();
      });
      final api = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => api.close(force: true));
      hosts.ports['api.bilibili.com'] = api.port;
      api.listen((request) {
        final response = request.response..headers.contentType = .json;
        if (request.uri.path.endsWith('/playurl')) {
          final (video, audio) = playUrls[playUrlCount++];
          Map<String, Object> item(
            int id,
            List<String> hosts, [
            int codecid = 7,
          ]) => {
            'id': id,
            'codecs': codecid == 7 ? 'avc1.640028' : 'hev1.1.6.L150',
            'codecid': codecid,
            'base_url': 'http://${hosts.first}/$id.m4s',
            'backup_url': [for (final e in hosts.skip(1)) 'http://$e/$id.m4s'],
          };
          response.write(
            jsonEncode({
              'code': 0,
              'data': {
                'quality': 80,
                'accept_quality': [80],
                'support_formats': [
                  {
                    'quality': 80,
                    'codecs': ['avc1.640028', 'hev1.1.6.L150'],
                  },
                ],
                'dash': {
                  'duration': 1,
                  'video': [
                    if (video.isNotEmpty) item(80, video),
                    for (final (id, codecid, host) in otherVideos)
                      item(id, [host], codecid),
                  ],
                  'audio': [item(30280, audio)],
                },
              },
            }),
          );
        } else {
          response.write('{"code": -1}');
        }
        response.close();
      });

      final dir = Directory('${tempDir.path}/entry')..createSync();
      addTearDown(() => dir.delete(recursive: true));
      // 已有弹幕和封面，不用再下
      File('${dir.path}/${PathUtils.danmakuName}').createSync();
      File('${dir.path}/${PathUtils.coverName}').createSync();
      entry =
          BiliDownloadEntryInfo(
              isCompleted: false,
              totalBytes: 0,
              downloadedBytes: 0,
              title: '',
              cover: '',
              preferedVideoQuality: 80,
              guessedTotalBytes: 0,
              totalTimeMilli: 0,
              danmakuCount: 0,
              avid: 1,
              bvid: 'BV1',
              pageData: PageInfo(cid: 1, page: 1, hasAlias: false, tid: 0),
            )
            ..pageDirPath = dir.path
            ..entryDirPath = dir.path;
      service = DownloadService();
    });

    Uint8List read(String name) =>
        File('${entry.entryDirPath}/80/$name').readAsBytesSync();

    /// 下载到完成或失败
    Future<void> download() async {
      await service.queueDownload(entry);
      while (entry.status.isDownloading && !entry.isCompleted) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
    }

    test('备用地址也失败后，重新请求 playurl 接着下', () async {
      a.cutAfter = 100000;
      hosts.ports['a2.test'] = hosts.ports['a.test']!;
      playUrls = [
        (['a.test', 'a2.test'], ['b.test']),
        (['b.test'], ['b.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(playUrlCount, 2);
      expect(a.requests, [0, 99999]);
      expect(b.requests, contains(199998));
      expect(read(PathUtils.videoNameType2), data);
      expect(read(PathUtils.audioNameType2), data);
    });

    test('只有音频失败时，已下完的视频不重下', () async {
      b.status = HttpStatus.forbidden;
      playUrls = [
        (['a.test'], ['b.test']),
        (['a.test'], ['a.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(playUrlCount, 2);
      expect(a.requests, unorderedEquals([0, data.length - 1, 0]));
      expect(read(PathUtils.videoNameType2), data);
      expect(read(PathUtils.audioNameType2), data);
    });

    test('最多重试 3 次，手动重新开始后重新计数', () async {
      a.status = HttpStatus.forbidden;
      playUrls = List.filled(8, (['a.test'], ['b.test']));
      await download();
      expect(entry.status, DownloadStatus.failDownload);
      expect(playUrlCount, 4);

      await download();
      expect(playUrlCount, 8);
    });

    /// 下到 100000 字节时暂停
    Future<void> pauseHalfway() async {
      a.hangAfter = 100000;
      service.queueDownload(entry);
      final video = File(
        '${entry.entryDirPath}/80/${PathUtils.videoNameType2}',
      );
      while (!video.existsSync() || video.lengthSync() < 100000) {
        await Future<void>.delayed(const Duration(milliseconds: 10));
      }
      await service.cancelDownload(isDelete: false, downloadNext: false);
      expect(entry.status, DownloadStatus.pause);
      a.hangAfter = null;
    }

    test('暂停后改了首选的编码，接着下原来的', () async {
      final hevc = await serve('hevc.test', Uint8List(data.length * 2));
      otherVideos = [(80, 12, 'hevc.test')];
      playUrls = List.filled(3, (['a.test'], ['b.test']));
      await pauseHalfway();

      addTearDown(() => GStorage.setting.delete(SettingBoxKey.preferCodecs));
      await GStorage.setting.put(SettingBoxKey.preferCodecs, ['HEVC']);
      await download();
      expect(entry.isCompleted, isTrue);
      expect(a.requests, [0, 99999]);
      expect(hevc.requests, isEmpty);
      expect(read(PathUtils.videoNameType2), data);
    });

    test('暂停后原来的编码没有了，删掉重下', () async {
      final hevcData = Uint8List(data.length * 2);
      final hevc = await serve('hevc.test', hevcData);
      playUrls = [
        (['a.test'], ['b.test']),
        ([], ['b.test']),
      ];
      await pauseHalfway();

      otherVideos = [(80, 12, 'hevc.test')];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(a.requests, [0]);
      expect(hevc.requests, [0]);
      expect(read(PathUtils.videoNameType2), hevcData);
    });

    for (final (name, quality, expected) in [
      ('选好的画质设备不支持也照下', 120, 120),
      ('没有选好的画质时，跳过设备不支持的', 127, 80),
    ]) {
      test(name, () async {
        addTearDown(() => VideoSupport.device = null);
        VideoSupport.device = 16;
        await serve('hevc.test');
        otherVideos = [(120, 12, 'hevc.test')];
        playUrls = [
          (['a.test'], ['b.test']),
        ];
        entry.preferedVideoQuality = quality;
        await download();
        expect(entry.isCompleted, isTrue);
        expect(entry.videoQuality, expected);
      });
    }

    test('还没开始下的，按首选的编码选', () async {
      final hevc = await serve('hevc.test');
      otherVideos = [(80, 12, 'hevc.test')];
      addTearDown(() => GStorage.setting.delete(SettingBoxKey.preferCodecs));
      await GStorage.setting.put(SettingBoxKey.preferCodecs, ['HEVC']);
      playUrls = [
        (['a.test'], ['b.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(a.requests, isEmpty);
      expect(hevc.requests, [0]);
    });

    test('md5 按文件名对应，都不对时重新请求地址', () async {
      a = await serve('a.test', wrongData);
      md5s = (dataMd5, dataMd5);
      playUrls = [
        (['a.test'], ['b.test']),
        (['b.test'], ['b.test']),
      ];
      final statuses = <DownloadStatus>{};
      service.curDownload.listen((e) {
        if (e != null) statuses.add(e.status);
      });
      await download();
      expect(entry.isCompleted, isTrue);
      expect(statuses, contains(DownloadStatus.verifying));
      expect(playUrlCount, 2);
      expect(read(PathUtils.videoNameType2), data);
      expect(read(PathUtils.audioNameType2), data);

      expect(playViews, hasLength(2));
      final PlayViewUniteReq(:vod, :extraContent) = playViews.first;
      expect(vod.aid.toInt(), 1);
      expect(vod.cid.toInt(), 1);
      expect(vod.qn.toInt(), 80);
      expect(vod.preferCodecType, CodeType.CODE264);
      expect(extraContent, isEmpty);
    });

    test('音频的 md5 不对时也重下', () async {
      b = await serve('b.test', wrongData);
      md5s = (dataMd5, dataMd5);
      playUrls = [
        (['a.test'], ['b.test']),
        (['a.test'], ['a.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(playUrlCount, 2);
      expect(read(PathUtils.audioNameType2), data);
    });

    test('没有 md5 时照样完成', () async {
      a = await serve('a.test', wrongData);
      playUrls = [
        (['a.test'], ['b.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(playViews, hasLength(1));
      expect(read(PathUtils.videoNameType2), wrongData);
    });

    test('其他 CDN 设置也一样重试', () async {
      VideoUtils.cdnService = CDNService.backupUrl;
      a.status = HttpStatus.forbidden;
      playUrls = [
        (['a.test'], ['b.test']),
        (['b.test'], ['b.test']),
      ];
      await download();
      expect(entry.isCompleted, isTrue);
      expect(playUrlCount, 2);
      expect(read(PathUtils.videoNameType2), data);
    });
  });
}
