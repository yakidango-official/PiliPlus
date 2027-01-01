import 'dart:async';
import 'dart:io';
import 'dart:isolate';

import 'package:PiliPlus/http/init.dart';
import 'package:PiliPlus/models_new/download/bili_download_entry_info.dart';
import 'package:PiliPlus/utils/extension/file_ext.dart';
import 'package:PiliPlus/utils/extension/string_ext.dart';
import 'package:crypto/crypto.dart' as crypto;
import 'package:dio/dio.dart';

class DownloadManager {
  /// 分段请求，每次最多取这么多。
  /// 网页接口给出的地址，有的 CDN 拒绝没有终点或超过约 60 MB 的范围
  static const _maxRange = 32 * 1024 * 1024;

  /// 前一个失败，才从断点换下一个
  final List<String> urls;
  final String path;

  /// 下完后核对，空的不核对
  final String md5;
  final void Function(int, int)? onReceiveProgress;

  /// 下完了，开始核对
  final void Function()? onVerify;
  final void Function([Object? error]) onDone;

  DownloadStatus _status = DownloadStatus.downloading;

  DownloadStatus get status => _status;

  /// 所有地址都因网络原因失败。取消、写文件出错不算
  bool allUrlsFailed = false;

  final _cancelToken = CancelToken();
  late Future<void> task;

  DownloadManager({
    required this.urls,
    required this.path,
    this.md5 = '',
    required this.onReceiveProgress,
    this.onVerify,
    required this.onDone,
  }) {
    task = _start();
  }

  Future<void> _start([int index = 0]) async {
    int received;

    final file = File(path);
    if (file.existsSync()) {
      received = await file.length();
      if (received > 0) {
        // 重下最后一个字节。文件已经下完时，从末尾请求会越界，
        // 有的 CDN 会返回错误信息或整个文件，不能写进去
        final raf = await file.open(mode: FileMode.append);
        await raf.truncate(--received);
        await raf.close();
      }
    } else {
      file.createSync(recursive: true);
      received = 0;
    }

    var sink = file.openWrite(
      mode: received == 0 ? FileMode.writeOnly : FileMode.writeOnlyAppend,
    );

    Future<void> onError(Object e) async {
      try {
        await sink.close();
      } catch (_) {}
      // 已经下到的部分留着续传
      if (received == 0 && file.existsSync()) {
        await file.tryDel();
      }
      final urlFailed = !_cancelToken.isCancelled && e is! FileSystemException;
      if (urlFailed && index + 1 < urls.length) {
        return _start(index + 1);
      }
      if (_status == DownloadStatus.downloading) {
        _status = DownloadStatus.failDownload;
        allUrlsFailed = urlFailed;
      }
      onDone(e);
    }

    Response<ResponseBody> response;
    try {
      response = await Request.http11Dio.get<ResponseBody>(
        urls[index].http2https,
        options: Options(
          headers: {'range': 'bytes=$received-${received + _maxRange - 1}'},
          responseType: ResponseType.stream,
          validateStatus: (status) =>
              status != null &&
              (status == 416 || (status >= 200 && status < 300)),
        ),
        cancelToken: _cancelToken,
      );
    } on DioException catch (e) {
      await onError(e);
      return;
    }
    final data = response.data!;
    if (response.statusCode == 416) {
      // 已下的比文件还长，不是同一个文件，删掉重下
      received = 0;
      await onError(StateError('range not satisfiable'));
      return;
    }
    if (received > 0 && response.statusCode == 200) {
      // Server ignored the Range header and sent the whole file;
      // appending it would corrupt the download. Restart from scratch.
      await sink.close();
      sink = file.openWrite(mode: FileMode.writeOnly);
      received = 0;
    }
    final contentRange = response.headers.value('content-range');
    final total =
        int.tryParse(contentRange?.split('/').last ?? '') ??
        data.contentLength + received;

    if (received == 0) {
      onReceiveProgress?.call(0, total);
    }

    int? last;
    try {
      await for (final chunk in data.stream) {
        sink.add(chunk);
        received += chunk.length;
        final now = DateTime.now().millisecondsSinceEpoch ~/ 1000;
        if (last != now) {
          last = now;
          onReceiveProgress?.call(received, total);
        }
      }
      await sink.close();
      if (received < total) return await _start(index);
      if (md5.isNotEmpty) {
        onVerify?.call();
        final actual = await _fileMd5();
        if (_cancelToken.isCancelled) throw StateError('cancelled');
        if (actual != md5.toLowerCase()) {
          // 不知道错在哪一段，删掉重下
          received = 0;
          throw StateError('md5 is $actual, should be $md5');
        }
      }
      _status = DownloadStatus.completed;
      onDone();
    } catch (e) {
      await onError(e);
      return;
    }
  }

  /// 取消时中途停下，免得等它读完整个文件
  Future<String> _fileMd5() async {
    final port = RawReceivePort(
      (SendPort stop) => _cancelToken.whenCancel.then((_) => stop.send(null)),
    );
    try {
      return await _computeMd5(path, port.sendPort);
    } finally {
      port.close();
    }
  }

  static Future<String> _computeMd5(String path, SendPort port) =>
      Isolate.run(() async {
        bool stopped = false;
        port.send(RawReceivePort((_) => stopped = true).sendPort);
        final data = File(path).openRead().takeWhile((_) => !stopped);
        return (await crypto.md5.bind(data).single).toString();
      });

  Future<void> cancel({required bool isDelete}) {
    if (!isDelete && _status == DownloadStatus.downloading) {
      _status = DownloadStatus.pause;
    }
    if (!_cancelToken.isCancelled) {
      _cancelToken.cancel();
    }
    return task;
  }
}
