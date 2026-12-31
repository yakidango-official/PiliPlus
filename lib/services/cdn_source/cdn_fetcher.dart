import 'dart:async';
import 'dart:collection';
import 'dart:io';
import 'dart:math' show max, min;
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/segment_index.dart';
import 'package:collection/collection.dart';

/// 一路流（视频或音频）的候选地址
class CdnTrack {
  const CdnTrack(
    this.urls, {
    required this.headers,
    this.file,
    this.bitrate = 0,
    this.isAudio = false,
    this.race = false,
    this.indexEnd,
  });

  /// 依次使用的地址
  final List<String> urls;

  /// 这些地址要求的请求头
  final (String userAgent, String? referer) headers;

  /// DASH 的文件名，相同的就是同一个文件，用于提前取，见 [CdnFetcher.preload]。
  /// 分段的 FLV/MP4 为 null，不看它们的开头
  final String? file;

  /// bit/s，未知为 0
  final int bitrate;

  final bool isAudio;

  /// 是否竞速、按测速切换。否则一直用第一个，失败才换下一个
  final bool race;

  /// 文件开头的索引到哪里为止，见 [SegmentIndex]。未知为 null
  final int? indexEnd;
}

/// 播放器读到的位置以后再取多少，时长、字节数够了一个就停
typedef CdnAhead = ({Duration time, int bytes});

/// 播到哪里换成新的画面。[isMixed] 时播放器还读同一个文件，见 [CdnFetcher.prepareSwitch]
typedef CdnSwitch = ({Duration start, bool isMixed});

/// 播放器打开的一个文件，由 [CdnFetcher.openTrack] 给出
abstract interface class CdnFile {
  /// 从 [position] 开始取数据交给 [reader]，直到文件末尾或 [reader] 关闭
  Future<void> read(CdnReader reader, int position);

  void close();
}

/// 播放器打开文件后从某个位置开始的一次读取，seek 之后是新的一次
abstract class CdnReader {
  /// 文件大小，[add] 之前就知道
  int size = 0;

  final _closed = Completer<void>();
  bool get isClosed => _closed.isCompleted;

  /// 播放器不再需要：seek、退出
  void close() {
    if (!isClosed) _closed.complete();
  }

  /// 接下来的数据，不能是空的
  void add(Uint8List data);

  /// 等播放器读完已有的数据，接着要后面的
  Future<void> flush();

  /// 后面没有数据了
  void end();

  Future<void> _orClosed(Future<void> future) =>
      Future.any([future, _closed.future]);
}

/// 从 CDN 取在线点播的数据交给播放器。
///
/// mpv 自己连 CDN 时只认一个地址，断开、过期时重连几次就当成播放结束，不会告诉外面。
/// 所以不让它连，由这里取好交给它，换地址时它感觉不到。
///
/// 所有的流（各项数值参考 B 站 Android 客户端 9.24.0）：
/// * 数据一段一段地取，见 [_Track._segmentLength]；
/// * 主机失败就从断点换下一个地址，见 [_Track._open]、[_Segment._fail]；
/// * 地址都用尽后重新请求 playurl，见 [_Session.renew]；
/// * 播放器打开之前就开始取，见 [prepare]、[preload]；
/// * 播放中换画质，提前取要用的部分，见 [prepareSwitch]。
///
/// 「自动」的 DASH（[CdnTrack.race]）还有：
/// * 前两个地址竞速，见 [_Track._compete]；
/// * 平时只有一台主机在取，它慢于码率时，另一台来接手，或者同时取后面的，
///   见 [_Segment._assign]；
/// * 一秒内没跑到码率，而用户的网络正常时，放弃这台主机，见 [_Segment._watchSpeed]。
class CdnFetcher {
  CdnFetcher({
    required this._createClient,
    required this._onRenew,
    required this._onSource,
    required this._onBuffered,
    this._timeout = const Duration(milliseconds: 2500),
    this._renewDelays = renewDelays,
  });

  /// 连续第 n 次重新请求 playurl 前的等待时间
  static const renewDelays = [
    Duration.zero,
    Duration(milliseconds: 100),
    Duration(milliseconds: 200),
    Duration(seconds: 2),
    Duration(seconds: 5),
  ];

  final HttpClient Function() _createClient;

  /// 重新请求会话的 playurl，按登记的顺序返回各路流，没有的为 null
  final Future<List<CdnTrack?>?> Function(int id) _onRenew;

  /// 会话的第 index 路流改从 url 取数据
  final void Function(int id, int index, String url) _onSource;

  /// 会话取到了第几秒，由这里提前取的才有，见 [open]
  final void Function(int id, int seconds) _onBuffered;

  /// 等待响应头、等待后续数据的超时
  final Duration _timeout;

  /// 见 [renewDelays]
  final List<Duration> _renewDelays;

  late HttpClient _client = _createClient();
  final _speeds = _SpeedHistory();
  final _network = _NetworkProbe();
  final _sessions = <int, _Session>{};

  /// [preload] 提前取的，按文件名
  final _preloaded = <String, _Buffer>{};
  int? _preloadId;

  /// 还没取完的，[preload] 要等空闲的不算。都取完后 [_idle] 完成
  final _loading = <_Buffer>{};
  Completer<void> _idle = Completer()..complete();

  /// 登记一次 playurl 请求得到的各路流。
  ///
  /// [ahead] 是播放器读到的位置以后再取多少，播放器自己不多缓冲。为 null 时由播放器缓冲，
  /// 这里取一段，等它读完再取下一段。
  ///
  /// [size] 是最大会换成多大的画面，解码器按它准备，见 [SegmentIndex.headFrom]。
  /// 为 null 时解码器不能中途改变大小
  void open(
    int id,
    List<CdnTrack> tracks, {
    CdnAhead? ahead,
    (int, int)? size,
  }) {
    final session = _sessions[id] = _Session(
      this,
      id,
      tracks,
      ahead: ahead,
      size: size,
    );
    for (final track in session.tracks) {
      if (_preloaded.remove(track._file) case final buffer?) {
        track.adopt(buffer);
      }
    }
    _cancelPreload();
  }

  /// 播放器已经打开的不受影响，它可能还在用，这时结束会被当成播放结束
  void close(int id) {
    if (id == _preloadId) return _cancelPreload();
    _sessions.remove(id)
      ?..cancelSwitch()
      ..tracks.forEach((track) => track.release());
  }

  /// 会话里多登记一路，播放中换成它时用
  void add(int id, CdnTrack track) => _sessions[id]?.add(track);

  /// 播放器马上要打开会话的第 [indexes] 路流，从 [position] 开始播。它打开一路才打开下一路，
  /// 读了文件开头才跳转，这里先一起取，不让后面的排队
  void prepare(int id, List<int> indexes, [Duration position = Duration.zero]) {
    final session = _sessions[id];
    if (session == null) return;
    session.restart();
    for (final index in indexes) {
      session.tracks[index]
        ..restart()
        ..prepare(position);
    }
  }

  /// 提前取 [tracks] 各自的开头，取到 [ahead] 为止，没有给出时取一段。
  /// 之后 [open] 同一个文件时交给播放器，还在取的接着取，不重复。
  /// 只留最近一次的，换网络、[open] 别的文件时放弃。
  ///
  /// [whenIdle] 时不与播放器抢网速：它要的都取完了才取。
  void preload(
    int id,
    List<CdnTrack> tracks, {
    CdnAhead? ahead,
    bool whenIdle = false,
  }) {
    _cancelPreload();
    _preloadId = id;
    for (final track in _Session(this, id, tracks, ahead: ahead).tracks) {
      if (track._file case final file?) {
        _preloaded[file] = track.load(0, whenIdle: whenIdle);
      }
    }
  }

  void _cancelPreload() {
    _preloadId = null;
    for (final buffer in _preloaded.values) {
      buffer.close();
    }
    _preloaded.clear();
  }

  /// 播放器打开会话的第 [index] 路流时调用，没有登记过或已经关闭时返回 null。
  /// 重新打开时从头开始选路
  CdnFile? openTrack(int id, int index) {
    final session = _sessions[id];
    if (session == null) return null;
    session.restart();
    final track = session.tracks[index]..restart();
    return track._opened = _File(track);
  }

  /// 播放中要换成会话的第 [index] 路画面，提前取要用的部分。
  /// [position] 是播放到哪里了，[rate] 是倍速。
  ///
  /// [atOnce] 时马上就换：播放器打开它，从 [position] 开始播。
  ///
  /// 否则返回播到哪里换，即 [_lead] 以后的下一段的开头：
  /// * 能混在一个文件里的（见 [SegmentIndex.canMix]），播放器还读原来的文件，
  ///   读到那里就是新的，不用做什么。读到了才返回，在这之前仍然可以改成 [atOnce]；
  /// * 其余的到那时由播放器换过去。到那时还没取到的话，它会停下来等。
  ///
  /// 正在播的只取到换的那一段，带宽留给新的。中途重新调用、关闭时放弃，返回 null
  Future<CdnSwitch?> prepareSwitch(
    int id,
    int index, {
    required Duration position,
    required double rate,
    bool atOnce = false,
  }) async {
    final session = _sessions[id];
    if (session == null) return null;
    final clock = Stopwatch()..start();
    final track = session.tracks[index];
    final next = session.startSwitch(track);
    if (atOnce) {
      await track.prepare(position);
      return null;
    }

    final segments = await track.loadIndex();
    if (session.next != next) return null;
    // 没有索引，不能提前取
    if (segments == null) return (start: Duration.zero, isMixed: false);

    final playing = session.video;
    int first = segments.at(position + (clock.elapsed + _lead) * rate) + 1;
    if (playing != null && playing.canMix(segments)) {
      first = max(first, playing.reading + 1);
      if (playing.canPlace(first)) return playing.mix(next, segments, first);
    }
    final start = segments.starts[first];
    // 播完之前来不及换时，返回的位置播不到
    if (first < segments.length) {
      track.load(segments.offsets[first]);
      playing?.stopAfter(start);
    }
    return (start: start, isMixed: false);
  }

  /// 至少留这么久来取
  static const _lead = Duration(seconds: 1);

  /// 播放器要换成会话的第 [index] 路画面，在它执行命令之前调用，执行完后调用 [onSwitched]。
  ///
  /// [start] 是 [prepareSwitch] 返回的，播到那里才换时，给播放器的文件就从那一段开始。
  /// 它换过去时会从当前位置往回一些读起，文件完整的话，要从那里之前的关键帧一直解码到当前位置，
  /// 画面才接着动。之后要跳转到 [start] 之前时，得换成另外登记的一路。
  ///
  /// 它读之前的画面时，换好之前都让它等着。告诉它没有了的话，它会接着读声音，
  /// 读完已经取到的就要等网络，等到了才去读换成的画面
  void onSwitch(int id, int index, {Duration start = Duration.zero}) {
    final session = _sessions[id];
    if (session == null) return;
    session.next = null;
    final track = session.tracks[index];
    track._first = start == Duration.zero ? 0 : track._segments!.at(start);
    for (final track in session.tracks.take(index)) {
      if (!track._isAudio) track.leave();
    }
  }

  /// 播放器已经换成会话的第 [index] 路，不再读在它之前登记的画面，[index] 是声音时则是声音
  void onSwitched(int id, int index) {
    final session = _sessions[id];
    if (session == null) return;
    final isAudio = session.tracks[index]._isAudio;
    for (final track in session.tracks.take(index)) {
      if (track._isAudio == isAudio) track.stop();
    }
  }

  /// 换网络后旧连接和测速都不再适用，下次取数据前重新请求 playurl
  void onNetworkChanged() {
    _cancelPreload();
    _speeds.clear();
    for (final session in _sessions.values) {
      session.onNetworkChanged();
    }
    _client.close(force: true);
    _client = _createClient();
  }

  void _setLoading(_Buffer buffer, bool isLoading) {
    final wasIdle = _loading.isEmpty;
    isLoading ? _loading.add(buffer) : _loading.remove(buffer);
    if (_loading.isEmpty == wasIdle) return;
    wasIdle ? _idle = Completer() : _idle.complete();
  }
}

const _unlimited = 1 << 62;

/// 各主机最近的下载速度（bit/s），不落盘
class _SpeedHistory {
  static const _maxSamples = 10;
  static const _maxHosts = 64;
  static const _window = Duration(seconds: 90);

  final _samples = <(String, bool), List<double>>{};

  /// 所有主机的视频样本和记录的时刻
  final _recent = <(Duration, double)>[];
  final _clock = Stopwatch()..start();

  static (String, bool) _key(Uri url, bool isAudio) => (url.authority, isAudio);

  void add(Uri url, bool isAudio, double speed) {
    final samples = _samples[_key(url, isAudio)] ??= [];
    if (samples.length == _maxSamples) samples.removeAt(0);
    samples.add(speed);
    // MCDN 的主机名每个视频都可能不同
    if (_samples.length > _maxHosts) _samples.remove(_samples.keys.first);
    if (!isAudio) _recent.add((_clock.elapsed, speed));
  }

  /// 一台主机的速度，没有样本时为 null
  double? of(Uri url, bool isAudio) => _median(_samples[_key(url, isAudio)]);

  /// 用户最近的带宽，没有样本时为 null
  double? get bandwidth {
    final start = _clock.elapsed - _window;
    _recent.removeWhere((e) => e.$1 < start);
    return _median(_recent.map((e) => e.$2));
  }

  static double? _median(Iterable<double>? samples) {
    if (samples == null || samples.isEmpty) return null;
    return (samples.toList()..sort())[samples.length ~/ 2];
  }

  void remove(Uri url, bool isAudio) => _samples.remove(_key(url, isAudio));

  void clear() {
    _samples.clear();
    _recent.clear();
  }
}

/// 判断用户自己的网络是否正常：同时连最近用过的 4 台主机，300 毫秒内至少连上两台、
/// 最多一台连不上，才算正常。结论 5 秒内有效。
class _NetworkProbe {
  static const _maxAddresses = 4;
  static const _timeout = Duration(milliseconds: 300);
  static const _validity = Duration(seconds: 5);

  /// 最近用过的在后
  final _addresses = <(InternetAddress, int)>{};
  final _age = Stopwatch();
  Future<bool>? _result;

  void add(HttpConnectionInfo info) {
    final address = (info.remoteAddress, info.remotePort);
    _addresses
      ..remove(address)
      ..add(address);
    if (_addresses.length > _maxAddresses) _addresses.remove(_addresses.first);
  }

  Future<bool> get isNormal {
    if (_result == null || _age.elapsed >= _validity) {
      _age
        ..reset()
        ..start();
      _result = _detect();
    }
    return _result!;
  }

  Future<bool> _detect() async {
    final results = await Future.wait(_addresses.map(_connect));
    final connected = results.where((e) => e).length;
    return connected >= 2 && connected >= results.length - 1;
  }

  static Future<bool> _connect((InternetAddress, int) address) async {
    try {
      (await Socket.connect(
        address.$1,
        address.$2,
        timeout: _timeout,
      )).destroy();
      return true;
    } catch (_) {
      return false;
    }
  }
}

/// 一路流里从某处开始接连取的数据，由 [_Track.fill] 取来。播放器读过的，留一些就丢掉
class _Buffer {
  _Buffer(this.track, this.start, this._limit, {this.whenIdle = false})
    : end = start,
      position = start,
      _needed = start + 1,
      size = track._size,
      ahead = track._session.ahead;

  /// 用谁的选路状态来取
  _Track track;

  /// 有文件的 [start, end)
  int start;
  int end;
  final _chunks = ListQueue<Uint8List>();

  /// 播放器读到了哪里，至少取到哪里它才能接着读
  int position;
  int _needed;

  /// 还要再取多少，见 [CdnFetcher.open]
  CdnAhead? ahead;

  /// 见 [CdnFetcher.preload]
  bool whenIdle;

  /// 文件大小，收到第一个响应后才知道，之前为 0。大小不同说明不是同一个文件，不能接着用
  int size;

  /// 正在取的一段
  _Segment? segment;

  /// 开头一段还没取完，播放器多半正等着
  bool isFirst = true;
  Future<void> _filling = Future.value();

  final _closed = Completer<void>();
  bool get isClosed => _closed.isCompleted;
  Completer<void> _changed = Completer();

  /// 又取到一些、播放器又读了一些、不再取时完成
  Future<void> get changed => _changed.future;

  void notify() {
    _changed.complete();
    _changed = Completer();
    track._session.updateBuffered();
  }

  void close() {
    if (isClosed) return;
    _closed.complete();
    segment?.close();
    notify();
  }

  Future<void> orClosed(Future<void> future) =>
      Future.any([future, _closed.future]);

  /// 取到这里为止
  int get limit => _limit;
  int _limit;
  set limit(int value) {
    if (value == _limit) return;
    _limit = value;
    segment?.truncate(value);
    notify();
  }

  int get last => size == 0 ? _limit : min(_limit, size);
  bool get isDone => end >= last;

  /// 够了，等播放器读一些再取。文件开头总是要取的
  bool get isFull {
    if (end < _needed || end < track._headLength) return false;
    final ahead = this.ahead;
    return ahead == null ||
        end - position >= ahead.bytes ||
        track.timeBetween(position, end) >= ahead.time;
  }

  /// 要从 [position] 开始读时，是不是等着就行，不用另外取。声音的数据少，正在取的也等
  bool contains(int position) =>
      !isClosed &&
      position >= start &&
      position <= (track._isAudio ? segment?.end ?? end : end);

  void add(List<int> data) {
    _chunks.add(data is Uint8List ? data : Uint8List.fromList(data));
    end += data.length;
    notify();
  }

  /// 已经取到的里面的 [from, to)
  Iterable<Uint8List> read(int from, int to) sync* {
    int offset = start;
    for (final chunk in _chunks) {
      if (offset >= to) return;
      if (offset + chunk.length > from) {
        yield Uint8List.sublistView(
          chunk,
          max(from - offset, 0),
          min(to - offset, chunk.length),
        );
      }
      offset += chunk.length;
    }
  }

  /// 从 [from] 开始已经取到的，最多 [length] 字节
  Uint8List peek(int from, int length) {
    final builder = BytesBuilder(copy: false);
    read(from, from + length).forEach(builder.add);
    return builder.takeBytes();
  }

  /// 播放器读到了 [position]，有 [needed] 之前的才能接着读，[kept] 之前的不再要
  void advance(int position, {required int needed, required int kept}) {
    this.position = position;
    _needed = needed;
    while (_chunks.isNotEmpty && start + _chunks.first.length <= kept) {
      start += _chunks.removeFirst().length;
    }
    notify();
  }
}

/// 播放中正要换成的画面，见 [CdnFetcher.prepareSwitch]
class _Switch {
  _Switch(this.track);

  final _Track track;

  /// 混在正在播的文件里时，从第几段起用它
  late final SegmentIndex index;
  late final int first;

  /// 播放器读到了那一段时为 true，放弃时为 false
  final placed = Completer<bool>();
}

/// 重排后的文件里的一段，见 [_File]
class _Part {
  _Part(this.track, this.head, this.start, this.end);

  final _Track track;

  /// 这一段的开头，见 [SegmentIndex.fit]
  final Uint8List head;

  /// 后面是 [track] 的文件里的 [start, end)
  final int start;
  final int end;
}

/// 播放器打开的一个文件。
///
/// 声音，和没有索引的，就是 [_slot] 的文件。画面是按段重排的（见 [SegmentIndex]），
/// 播放器还没读到的各段可以换成别的画质，它读的是同一个文件，解码器就不用停
class _File implements CdnFile {
  _File(this._slot) : _first = _slot._first;

  /// 播放器打开的是哪一路
  final _Track _slot;

  /// 从它的第几段开始，见 [CdnFetcher.onSwitch]
  final int _first;

  /// 接下来的各段用哪一路的，没有重排时索引为 null
  late _Track _track = _slot;
  SegmentIndex? _index;

  /// 重排后的开头，和是用哪个索引排的
  late final Uint8List _head;
  late final SegmentIndex _layout;

  /// 解码器按多大的画面准备，不能中途改变大小时为 null
  (int, int)? _size;

  /// 播放器读过的各段，不能再变了
  final _parts = <int, _Part>{};

  /// 正在读第几段
  late int reading = _first;

  /// 要换成的，见 [mix]
  _Switch? _next;

  /// [_track] 取到哪里为止，后面的不会再播
  int _limit = _unlimited;

  _Buffer? _buffer;

  @override
  void close() {
    if (_slot._opened == this) _slot._opened = null;
    stop();
  }

  /// 不再取
  void stop() => _buffer?.close();

  late final Future<void> _ready = _open();

  Future<void> _open() async {
    final loading = _slot.loadIndex();
    // 不重排，索引只用来算时间，不用等
    if (_slot._isAudio) return;
    final index = await loading;
    if (index == null) return;
    final size = _slot._session.size;
    if (index.fitsIn(size)) _size = size;
    _head = index.headFrom(_first, size: _size);
    _index = _layout = index;
  }

  @override
  Future<void> read(CdnReader reader, int position) async {
    if (_slot._isPlaying) await _ready;
    await (_index == null
        ? _copy(reader, _slot, position)
        : _readParts(reader, position));
    // 正在换成别的，换好之前让播放器等着
    if (_slot._leaving case final leaving?) {
      await reader._orClosed(leaving.future);
    }
    if (!reader.isClosed) reader.end();
  }

  /// 读重排后的文件，读完一段就结束，播放器会跳到下一段
  Future<void> _readParts(CdnReader reader, int position) async {
    reader.size = _head.length + (_layout.length - _first) * SegmentIndex.slot;
    if (position < _head.length) {
      reader.add(Uint8List.sublistView(_head, position));
      position = _head.length;
    }
    position -= _head.length;
    final segment = _first + position ~/ SegmentIndex.slot;
    if (segment >= _layout.length) return;
    reading = segment;
    final part = _parts[segment] ?? await _place(reader, segment);
    if (part == null) return;
    int offset = position % SegmentIndex.slot;
    if (offset < part.head.length) {
      reader.add(Uint8List.sublistView(part.head, offset));
      offset = part.head.length;
    }
    final from = part.start + offset - part.head.length;
    await _copy(reader, part.track, from, part.end);
  }

  /// 第一次读到第 [segment] 段，定下放什么。不用再读时返回 null
  Future<_Part?> _place(CdnReader reader, int segment) async {
    if (_next case final next? when segment >= next.first) {
      _track = next.track;
      _index = next.index;
      _next = null;
      _limit = _unlimited;
      _slot._session.next = null;
      next.placed.complete(true);
    }
    final track = _track;
    final index = _index!;
    final from = index.offsets[segment];
    final to = index.offsets[segment + 1];
    while (_slot._isPlaying && !reader.isClosed) {
      final buffer = _bufferAt(track, from, to, _maxHead);
      final head = buffer.peek(from, _maxHead);
      if (SegmentIndex.dataOf(head) case final length?) {
        return _parts[segment] = _Part(
          track,
          index.fit(Uint8List.sublistView(head, 0, length), _layout),
          from + length,
          to,
        );
      }
      await reader._orClosed(buffer.changed);
    }
    return null;
  }

  /// 一段里各帧的说明不会比这更长
  static const _maxHead = 64 * 1024;

  /// 把 [track] 的文件里的 [from, to) 交给 [reader]
  Future<void> _copy(
    CdnReader reader,
    _Track track,
    int from, [
    int to = _unlimited,
  ]) async {
    // 每次给一秒左右的，播放器读完才知道它读到了哪里
    final quota = (track._bitrate ~/ 8).clamp(64 * 1024, 1024 * 1024);
    while (_slot._isPlaying && !reader.isClosed) {
      if (track._size != 0) to = min(to, track._size);
      if (from >= to) return;
      final buffer = _bufferAt(track, from, to);
      if (from >= buffer.end) {
        if (buffer.size != 0 && from >= buffer.size) return;
        await reader._orClosed(buffer.changed);
        continue;
      }
      if (_index == null) reader.size = buffer.size;
      for (final chunk in buffer.read(from, min(from + quota, to))) {
        reader.add(chunk);
        from += chunk.length;
      }
      if (from < to) await reader._orClosed(reader.flush());
    }
  }

  /// 播放器读到了 [track] 的文件的 [from]，要读到 [to]，先要有 [length] 字节
  _Buffer _bufferAt(_Track track, int from, int to, [int length = 1]) {
    var buffer = _buffer;
    if (buffer == null ||
        buffer.track != track ||
        !buffer.contains(from) ||
        track.hasPrepared(from)) {
      buffer?.close();
      buffer = _buffer = track.take(from);
    }
    // 不会再播的，播放器却还要，就取到它要的为止
    if (from >= _limit) _limit = to;
    final needed = min(from + length, to);
    if (needed > buffer.limit || buffer.limit > _limit) buffer.limit = _limit;
    return buffer..advance(from, needed: needed, kept: track.keptFrom(from));
  }

  /// 能不能接着放 [index] 的
  bool canMix(SegmentIndex index) =>
      _index != null && _index!.canMix(index) && index.fitsIn(_size);

  /// 第 [segment] 段和之后的是不是都还没有定下来
  bool canPlace(int segment) =>
      segment < _layout.length && _parts.keys.every((e) => e < segment);

  /// 从第 [first] 段起放 [next] 的，播放器读到那里时返回
  Future<CdnSwitch?> mix(
    _Switch next,
    SegmentIndex index,
    int first,
  ) async {
    _next = next
      ..index = index
      ..first = first;
    next.track.load(index.offsets[first]);
    _stopAt(_index!.offsets[first]);
    return await next.placed.future
        ? (start: index.starts[first], isMixed: true)
        : null;
  }

  /// 播到 [time] 就换成别的，只取到那时的一段为止
  void stopAfter(Duration time) {
    if (_index case final index?) _stopAt(index.offsets[index.at(time) + 1]);
  }

  void _stopAt(int limit) {
    _limit = limit;
    if (_buffer case final buffer? when buffer.limit > limit) {
      buffer.limit = limit;
    }
  }

  /// 不换了，接着取
  void resume() {
    _next = null;
    final limit = _limit;
    _limit = _unlimited;
    if (_buffer case final buffer? when buffer.limit == limit) {
      buffer.limit = _unlimited;
    }
  }

  /// 取到了哪里，到结尾时 isEnd 为 true。还没开始取时返回 null
  ({Duration time, bool isEnd})? get buffered {
    var buffer = _buffer;
    if (buffer == null) return null;
    // 换之前的取完了，看换成的
    if (_next case final next? when buffer.isDone) {
      buffer = next.track._prepared.last;
    }
    return (
      time: buffer.track.timeBetween(0, buffer.end),
      isEnd: buffer.size != 0 && buffer.end >= buffer.size,
    );
  }
}

/// 一次 playurl 请求得到的各路流，地址一起过期、一起更新
class _Session {
  _Session(
    this.fetcher,
    this.id,
    List<CdnTrack> tracks, {
    this.ahead,
    this.size,
  }) {
    tracks.forEach(add);
  }

  final CdnFetcher fetcher;
  final int id;
  final tracks = <_Track>[];

  /// 见 [CdnFetcher.open]
  final CdnAhead? ahead;
  final (int, int)? size;

  void add(CdnTrack track) => tracks.add(_Track(this, tracks.length, track));

  /// 播放器正在读的画面、声音。正在换成别的时，换成的还没打开就没有
  _File? _playing({required bool isAudio}) => tracks
      .lastWhereOrNull(
        (e) => e._isAudio == isAudio && e._opened != null && e._isPlaying,
      )
      ?._opened;
  _File? get video => _playing(isAudio: false);

  /// 正要换成的画面，见 [CdnFetcher.prepareSwitch]
  _Switch? next;

  _Switch startSwitch(_Track track) {
    cancelSwitch(track);
    return next = _Switch(track);
  }

  /// 不换成之前要换的，[kept] 已经取到的留着
  void cancelSwitch([_Track? kept]) {
    final canceled = next;
    if (canceled == null) return;
    next = null;
    video?.resume();
    if (canceled.track != kept) canceled.track.release();
    if (!canceled.placed.isCompleted) canceled.placed.complete(false);
  }

  int? _bufferedSeconds;

  /// 声音和画面都取到了哪里，变了就通知
  void updateBuffered() {
    if (ahead == null || tracks.any((e) => e._leaving != null)) return;
    final files = [?video, ?_playing(isAudio: true)];
    final buffered = files.map((e) => e.buffered).nonNulls.toList();
    // 还有没开始取的
    if (buffered.length < files.length || buffered.isEmpty) return;
    // 取到结尾的不用再等，两个的结尾差一点
    final time =
        buffered.where((e) => !e.isEnd).map((e) => e.time).minOrNull ??
        buffered.map((e) => e.time).max;
    if (time.inSeconds == _bufferedSeconds) return;
    _bufferedSeconds = time.inSeconds;
    fetcher._onBuffered(id, time.inSeconds);
  }

  bool stale = false;
  Future<void>? _renewing;

  /// 连续重新请求的次数，各路流都取到数据才清零
  int _renewCount = 0;
  Completer<void> _restarted = Completer();

  void onData() {
    if (tracks.every((e) => e.isConnected)) _renewCount = 0;
  }

  /// 播放器重新打开、换网络后重新计次，正在等待的不再等
  void restart() {
    _renewCount = 0;
    _bufferedSeconds = null;
    _restarted.complete();
    _restarted = Completer();
  }

  void onNetworkChanged() {
    stale = true;
    restart();
    for (final track in tracks) {
      track._trials.clear();
    }
  }

  /// 各路流、播放器的各次读取共用同一次请求
  Future<void> renew() =>
      _renewing ??= _renew().whenComplete(() => _renewing = null);

  Future<void> _renew() async {
    final delays = fetcher._renewDelays;
    await Future.any([
      Future<void>.delayed(delays[min(_renewCount, delays.length - 1)]),
      _restarted.future,
    ]);
    stale = false;
    _renewCount++;
    final renewed = await fetcher._onRenew(id);
    for (final (index, track) in tracks.indexed) {
      // 请求失败时重试原来的地址，它们不一定过期了
      track.reset(renewed?.elementAtOrNull(index));
    }
  }
}

/// 一路流：已经取到的，和选路状态
class _Track {
  _Track(this._session, this._index, CdnTrack track)
    : _urls = track.urls,
      _headers = track.headers,
      _file = track.file,
      _bitrate = track.bitrate,
      _isAudio = track.isAudio,
      _race = track.race,
      _headLength = track.file == null
          ? 0
          : track.indexEnd == null
          ? 64 * 1024
          : track.indexEnd! + SegmentIndex.sample {
    reset();
  }

  /// 先连上的主机再等这么久，好让有测速记录的主机也有机会入选
  static const _competeWait = Duration(milliseconds: 20);

  /// 帧不按显示的顺序存放，跳到一段的开头时，FFmpeg 会从前一段开始读，跳到后面一点就不会。
  /// 各种编码的第一帧最多晚 4 帧显示，比它长就行
  static const _reorder = Duration(milliseconds: 300);

  /// 播放器换音轨、换画面时，各路都从播放位置往回 1 秒重新读。它读到的比播放位置靠后，
  /// 音量均衡的滤镜就要提前看七八秒，所以已经读过的留这么久
  static const _rewind = Duration(seconds: 10);

  static const _maxSegment = 8 * 1024 * 1024;

  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  final _Session _session;
  final int _index;
  final String? _file;
  final int _bitrate;
  final bool _isAudio;
  final bool _race;

  /// 文件开头要取这么多，见 [SegmentIndex.parse]。不知道索引多长时，
  /// 几个小时的视频也在这么多里面。不用看开头的为 0
  final int _headLength;

  /// 取到开头后才知道，见 [loadIndex]
  SegmentIndex? _segments;

  /// 文件大小，收到第一个响应后才知道，之前为 0
  int _size = 0;

  /// 已经开始取、播放器还没读到的
  final _prepared = <_Buffer>[];

  /// 播放器打开着的
  _File? _opened;

  /// 播放器下一次打开时，给它的从第几段开始，见 [CdnFetcher.onSwitch]
  int _first = 0;

  /// 播放器正在换成别的，换好后完成，见 [CdnFetcher.onSwitch]
  Completer<void>? _leaving;

  /// 播放器已经换成别的，见 [CdnFetcher.onSwitched]
  bool _isStopped = false;

  bool get _isPlaying => _leaving == null && !_isStopped;

  List<String> _urls;
  (String userAgent, String? referer) _headers;

  /// 正在用的主机，失败的会移除，都失败后换下一批
  List<Uri> _hosts = [];

  /// [_hosts] 都失败后才用的
  List<Uri> _deferred = [];

  /// [_hosts] 是否竞速过，以及里面连上过的
  bool _competed = false;
  final _reachable = <Uri>{};

  /// 本次播放里各主机测得的最低速度
  final _trials = <String, double>{};

  /// 最近一次请求的速度
  double? _speed;

  /// 因为低速而放弃主机的次数，和距离上一次的时间
  int _slowCount = 0;
  final _sinceSlow = Stopwatch();

  /// 最近一次是否取到了数据
  bool isConnected = true;

  /// 最近一次取数据的地址
  Uri? _source;

  CdnFetcher get _fetcher => _session.fetcher;

  /// 播放器重新打开时，不沿用上次播放的选路状态，历史测速仍在 [_SpeedHistory] 里。
  /// 文件也可能换了。已经开始取的除外
  void restart() {
    if (_prepared.isNotEmpty) return;
    reset();
    _trials.clear();
    _speed = null;
    _slowCount = 0;
    isConnected = true;
    _segments = null;
    _size = 0;
  }

  /// 播放器要换成别的，不用再取
  void leave() {
    _leaving ??= Completer();
    _opened?.stop();
    release();
  }

  /// 播放器不再读它。可能还在等它的数据，等的时候不会换过去
  void stop() {
    _isStopped = true;
    _opened?.stop();
    release();
    _leaving?.complete();
    _leaving = null;
    // 不影响其余几路重新计次，见 [_Session.onData]
    isConnected = true;
  }

  /// 已经取的不会再用到
  void release() {
    for (final buffer in _prepared) {
      buffer.close();
    }
    _prepared.clear();
  }

  /// 播放器马上要打开它，从 [position] 开始播：先读文件开头，再跳转到那时所在的一段
  Future<void> prepare(Duration position) async {
    if (_file == null) return;
    int from = 0;
    if (position > _reorder) {
      final index = await loadIndex();
      if (index == null) return;
      from = index.offsets[index.at(position - _reorder)];
    }
    // 更后面的已经取了时，取到那里为止
    final limit =
        _prepared.map((e) => e.start).where((e) => e > from).minOrNull ??
        _unlimited;
    for (final buffer in _prepared) {
      if (buffer.contains(from)) {
        buffer
          ..ahead = _session.ahead
          ..limit = limit;
        return;
      }
      if (buffer.start == 0) buffer.limit = _headLength;
    }
    load(from, limit: limit);
  }

  /// 文件开头的索引，没有取到时先取。没有索引、用不了时返回 null
  Future<SegmentIndex?> loadIndex() async {
    if (_segments != null || _file == null) return _segments;
    final head =
        _prepared.firstWhereOrNull((e) => e.contains(0)) ??
        load(0, limit: _headLength);
    while (!head.isClosed) {
      final index = SegmentIndex.parse(head.peek(0, _headLength));
      if (index != null) {
        return _segments = _isAudio || index.canArrange ? index : null;
      }
      if (head.end >= _headLength || head.isDone) return null;
      await head.changed;
      if (_segments != null) return _segments;
    }
    return null;
  }

  /// 从文件的 [from] 开始取，到 [limit] 为止
  _Buffer load(int from, {int limit = _unlimited, bool whenIdle = false}) {
    final buffer = _Buffer(this, from, limit, whenIdle: whenIdle);
    _prepared.add(buffer);
    buffer._filling = _fill(buffer);
    return buffer;
  }

  /// 接着取 [buffer]，它是别的 [_Track] 给同一个文件提前取的
  void adopt(_Buffer buffer) {
    _size = buffer.size;
    _prepared.add(buffer);
    buffer
      ..track = this
      ..whenIdle = false
      ..notify()
      .._filling = buffer._filling.then((_) => _fill(buffer));
  }

  bool hasPrepared(int position) => _prepared.any((e) => e.contains(position));

  /// 播放器从 [position] 开始读，没有开始取时马上取
  _Buffer take(int position) {
    if (!hasPrepared(position)) {
      release();
      load(position);
    }
    final buffer = _prepared.firstWhere((e) => e.contains(position));
    _prepared.remove(buffer);
    // 只为了索引取了开头，后面的没有另外取，就接着取
    if (_prepared.isEmpty) buffer.limit = _unlimited;
    return buffer..ahead = _session.ahead;
  }

  /// 文件的 [from, to) 大约播多久
  Duration timeBetween(int from, int to) => switch (_segments) {
    final index? => index.timeAt(to) - index.timeAt(from),
    null => Duration(microseconds: (to - from) * 8000000 ~/ max(_bitrate, 1)),
  };

  /// 播放器读到 [position] 时，从哪里起还留着，见 [_rewind]
  int keptFrom(int position) {
    final ahead = _session.ahead;
    if (ahead == null) return position;
    final kept = position - ahead.bytes;
    final index = _segments;
    // 还在读文件开头时也没有前面的
    if (index == null || position < index.offsets.first) return kept;
    final time = index.timeAt(position);
    int startOf(Duration time) => index.offsets[index.at(time)];
    return min(max(kept, startOf(time - _rewind)), startOf(time));
  }

  /// 从第一个地址开始用，[renewed] 是重新请求到的
  void reset([CdnTrack? renewed]) {
    if (renewed != null) {
      _urls = renewed.urls;
      _headers = renewed.headers;
    }
    _deferred = _urls.map(Uri.parse).toList();
    _hosts = _takeDeferred(_race && _canCompete(_deferred) ? 2 : 1);
  }

  /// 只让 base 和第一个 backup 竞速。base 在 MCDN 而 backup 不在、
  /// base 是 https 而 backup 不是时，backup 也留作后备。
  static bool _canCompete(List<Uri> urls) {
    if (urls.length < 2) return false;
    bool isMcdn(Uri url) => url.path.contains('v1/resource');
    final [base, backup, ...] = urls;
    return (!isMcdn(base) || isMcdn(backup)) &&
        (!base.isScheme('https') || backup.isScheme('https'));
  }

  List<Uri> _takeDeferred(int count) {
    final hosts = _deferred.take(count).toList();
    _deferred.removeRange(0, hosts.length);
    _competed = false;
    _reachable.clear();
    return hosts;
  }

  /// 换下一批主机，没有了返回 false
  bool _useDeferred() {
    // 播放器的另一次读取可能已经换过
    if (_hosts.isEmpty) _hosts = _takeDeferred(_race ? _deferred.length : 1);
    return _hosts.isNotEmpty;
  }

  void _drop(Uri url) {
    isConnected = false;
    _hosts.remove(url);
    _fetcher._speeds.remove(url, _isAudio);
  }

  double _historyOf(Uri url) => _fetcher._speeds.of(url, _isAudio) ?? -1;

  /// 主机接活的先后：本次播放里测得更快的在前；没测过的先试一次，开头一段（[isFirst]）除外；
  /// 都没测过的看历史测速
  List<Uri> _ranked({required bool isFirst}) {
    final untested = isFirst ? -1.0 : double.infinity;
    double speedOf(Uri url) => _trials[url.authority] ?? untested;
    final reachable = _hosts.where(_reachable.contains).toList();
    return (reachable.isEmpty ? _hosts.toList() : reachable)..sort((a, b) {
      final order = speedOf(b).compareTo(speedOf(a));
      return order != 0 ? order : _historyOf(b).compareTo(_historyOf(a));
    });
  }

  /// 请求发出后，竞速的则是选定后，多久可以认为主机慢，带宽未知或很低时等得久一些
  Duration get _hedgeDelay => (_fetcher._speeds.bandwidth ?? 0) < 3000000
      ? const Duration(seconds: 1)
      : const Duration(milliseconds: 300);

  bool _isLagging(_Fetch fetch) {
    final elapsed = fetch.clock.elapsed - fetch.raced;
    return _race &&
        elapsed >= _hedgeDelay &&
        fetch.received * 8e6 < _bitrate * elapsed.inMicroseconds;
  }

  /// [fetch] 取得慢时，空闲的 [host] 是否接手：没测过，或者快 1.5 倍以上
  bool _canTakeOver(Uri host, _Fetch fetch) {
    if (!_isLagging(fetch)) return false;
    final speed = _trials[host.authority];
    return speed == null || (speed > 0 && speed >= fetch.speed * 1.5);
  }

  /// 一段的长度：网速相对码率越低取得越多，开头至少 4.5 秒
  int _segmentLength({required bool isFirst}) {
    if (_bitrate == 0) return 1024 * 1024;
    final bandwidth = _fetcher._speeds.bandwidth ?? double.infinity;
    final speed = _speed;
    final seconds = bandwidth <= 4000000
        ? 7
        : bandwidth <= 6000000 || speed == null
        ? 4.5
        : speed < _bitrate * 5
        ? 7
        : speed < _bitrate * 8
        ? 4.5
        : 3;
    final length = _bitrate / 8 * (isFirst ? max(seconds, 4.5) : seconds);
    return min(length.round(), _maxSegment);
  }

  /// 一段分成几片：最快的主机也不到码率的 8 倍时，有几台主机就分几片
  int _sliceCount({required bool isFirst}) {
    if (isFirst || _bitrate == 0 || _trials.isEmpty) return 1;
    if (_trials.values.reduce(max) >= _bitrate * 8) return 1;
    return max(_hosts.length, 1);
  }

  /// 免得来回换：放弃过一次后，10 秒内不再放弃；第二次后 20 秒，再往后都是 30 秒
  bool get _canDropSlow =>
      _race &&
      (_slowCount == 0 ||
          _sinceSlow.elapsed >= Duration(seconds: 10 * min(_slowCount, 3)));

  void _onSlow() {
    _slowCount++;
    _sinceSlow
      ..reset()
      ..start();
  }

  /// 记下一次请求的速度。太短的不准，至少 15 KB 或 100 毫秒才算
  void _record(_Fetch fetch, {required bool isCompleted}) {
    if (fetch.received < 15360 && fetch.clock.elapsedMilliseconds < 100) return;
    final speed = _speed = fetch.speed;
    _fetcher._speeds.add(fetch.url, _isAudio, speed);
    if (isCompleted) {
      _trials.update(
        fetch.url.authority,
        (value) => min(value, speed),
        ifAbsent: () => speed,
      );
    }
  }

  void _onSource(Uri url) {
    if (_source == url) return;
    _source = url;
    _fetcher._onSource(_session.id, _index, url.toString());
  }

  /// 给 [buffer] 取数据，直到它关闭，或者交给了别的 [_Track]
  Future<void> _fill(_Buffer buffer) async {
    while (!buffer.isClosed && buffer.track == this) {
      final isWaiting = buffer.segment == null;
      final isDone = isWaiting && buffer.isDone;
      _fetcher._setLoading(buffer, !isDone && !buffer.whenIdle);
      if (isDone || isWaiting && buffer.isFull) {
        await buffer.changed;
        continue;
      }
      if (buffer.whenIdle && _fetcher._loading.isNotEmpty) {
        await Future.any([_fetcher._idle.future, buffer.changed]);
        continue;
      }
      if (_session.stale) {
        await buffer.orClosed(_session.renew());
        continue;
      }
      final isFirst = buffer.isFirst;
      final segment = buffer.segment ??= _Segment(
        this,
        buffer,
        min(buffer.end + _segmentLength(isFirst: isFirst), buffer.last),
        isFirst: isFirst,
      );
      await segment.run();
      if (segment.isCompleted) {
        buffer
          ..segment = null
          ..isFirst = false;
      } else if (!buffer.isClosed &&
          buffer.track == this &&
          !_session.stale &&
          !_useDeferred()) {
        await (_session.id == _fetcher._preloadId
            // 播放器打开后才重新请求
            ? buffer.changed
            // 一直重试到关闭
            : buffer.orClosed(_session.renew()));
      }
    }
    if (buffer.track == this) {
      _fetcher._setLoading(buffer, false);
    } else {
      buffer.segment = null;
    }
  }

  /// [_hosts] 同时请求 [from, to)，先响应的再等 [_competeWait]，从已经响应的里面选
  /// 历史测速最快的，都没有记录就用最先响应的。没赶上的只要连得上，之后也参与选路。
  Future<_Fetch?> _compete(_Buffer buffer, int from, int to) async {
    if (_hosts.isEmpty) return null;
    final opened = <_Fetch>[];
    final first = Completer<void>();
    final all = Completer<void>();
    int pending = _hosts.length;
    bool decided = false;

    Future<void> open(Uri url) async {
      final fetch = _Fetch(url);
      buffer._closed.future.then((_) => fetch.cancel());
      final isOpened = await _open(buffer, fetch, from, to);
      pending--;
      if (isOpened) {
        decided ? fetch.cancel() : opened.add(fetch);
      }
      if (pending == 0) all.complete();
      if (!first.isCompleted && (isOpened || pending == 0)) first.complete();
    }

    _hosts.toList().forEach(open);
    await first.future;
    if (pending > 0) {
      await Future.any([all.future, Future<void>.delayed(_competeWait)]);
    }
    decided = true;
    _competed = true;
    if (opened.isEmpty) return null;

    final winner = opened.reduce(
      (a, b) => _historyOf(b.url) > _historyOf(a.url) ? b : a,
    );
    for (final fetch in opened) {
      if (fetch != winner) fetch.cancel();
    }
    return winner..raced = winner.clock.elapsed;
  }

  /// 向 [fetch] 的主机请求 [from, to)，等到响应头。失败时排除这台主机，返回 false
  Future<bool> _open(
    _Buffer buffer,
    _Fetch fetch,
    int from,
    int to, {
    int retries = 3,
  }) async {
    HttpClientRequest? request;
    try {
      final (userAgent, referer) = _headers;
      request = await _fetcher._client.getUrl(fetch.url);
      request.headers
        ..set(HttpHeaders.userAgentHeader, userAgent)
        ..set(HttpHeaders.acceptEncodingHeader, 'identity')
        ..set(HttpHeaders.rangeHeader, 'bytes=$from-${to - 1}');
      if (referer != null) {
        request.headers.set(HttpHeaders.refererHeader, referer);
      }
      final response = await fetch.send(request).timeout(_fetcher._timeout);
      if (fetch.isCancelled) return false;

      if (response.connectionInfo case final info?) _fetcher._network.add(info);
      final match = _contentRange.firstMatch(
        response.headers.value(HttpHeaders.contentRangeHeader) ?? '',
      );
      if (response.statusCode == HttpStatus.partialContent && match != null) {
        final start = int.parse(match[1]!);
        final end = int.parse(match[2]!) + 1;
        final size = int.parse(match[3]!);
        final known = buffer.size == 0 ? buffer.track._size : buffer.size;
        // 大小不同说明不是同一个文件，不能接着播
        if (start == from &&
            end == min(to, size) &&
            (known == 0 || known == size)) {
          if (buffer.size == 0) {
            buffer
              ..size = buffer.track._size = size
              // 可能是从末尾开始读的，后面没有了
              ..notify();
          }
          fetch.end = end;
          _reachable.add(fetch.url);
          return true;
        }
      }
    } on HttpException {
      // 复用的空闲连接可能刚被对端关闭，而且可能不止一条
      if (!fetch.isCancelled && retries > 0) {
        return _open(buffer, fetch, from, to, retries: retries - 1);
      }
    } catch (_) {
      request?.abort();
    }
    if (!fetch.isCancelled) {
      fetch.cancel();
      _drop(fetch.url);
    }
    return false;
  }
}

/// 一段数据，分成几片取，按顺序放进 [_buffer]。
///
/// 每台主机同时只取一片，平时只取第一片，取完再取下一片，所以只有一台主机在取；
/// 第一片取得比码率还慢时，才允许同时取两片。
class _Segment {
  _Segment(this._track, this._buffer, this.end, {required this._isFirst}) {
    final from = _buffer.end;
    final count = _track._sliceCount(isFirst: _isFirst);
    final length = ((end - from) / count).ceil();
    for (int i = from; i < end; i += length) {
      _slices.add(_Slice(i, min(i + length, end)));
    }
  }

  final _Track _track;
  final _Buffer _buffer;

  /// 播放器正等着的开头一段
  final bool _isFirst;

  /// 开头一段可能超出文件末尾，收到响应后才知道
  int end;

  /// 还没取完的，第一片收到多少放多少，后面的等轮到它
  final _slices = <_Slice>[];

  /// 同时取前几片
  int _permits = 1;

  Completer<void> _stopped = Completer();
  bool _isClosed = false;

  /// 能不能派活：竞速时要等选定，没有主机可用时要等重新请求
  bool _canAssign = false;

  bool get isCompleted => _slices.isEmpty;

  /// 取到全部完成、主机都失败，或者 [close]。没完成的可以再次调用，接着取
  Future<void> run() async {
    // 没有主机可用、等着重新请求时，改成了只取到前面
    if (isCompleted) return;
    _stopped = Completer();
    if (!_track._competed) {
      final slice = _slices.first;
      final fetch = await _track._compete(_buffer, slice.position, slice.end);
      if (fetch != null) {
        _isClosed || !_slices.contains(slice)
            ? fetch.cancel()
            : _receive(slice, fetch);
      }
    }
    _canAssign = true;
    _assign();
    final timer = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => _hedge(),
    );
    await _stopped.future;
    timer.cancel();
    _canAssign = false;
  }

  /// 播放器不再需要
  void close() {
    _isClosed = true;
    _slices.forEach(_release);
    _stop();
  }

  /// 只取到 [limit] 为止，空出来的主机去取前面没人取的
  void truncate(int limit) {
    if (limit >= end) return;
    end = limit;
    for (final slice in _slices.toList()) {
      if (slice.start >= limit) {
        _release(slice);
        _slices.remove(slice);
      } else if (slice.position >= limit) {
        _release(slice);
        slice.end = slice.position;
      } else {
        slice.end = min(slice.end, limit);
      }
    }
    _advance();
    if (_canAssign) _assign();
  }

  /// 不再取 [slice]，已经收到的留着
  void _release(_Slice slice) {
    final fetch = slice.fetch;
    if (fetch == null) return;
    _track._record(fetch, isCompleted: false);
    fetch.cancel();
    slice.fetch = null;
  }

  void _stop() {
    if (!_stopped.isCompleted) _stopped.complete();
  }

  /// 给空闲的主机派活：前 [_permits] 片里没人取的，或者取得慢、应该接手的
  void _assign() {
    if (!_isClosed && !_track._session.stale) {
      bool isIdle(Uri host) => _slices.every((e) => e.fetch?.url != host);
      final idle = _track._ranked(isFirst: _isFirst).where(isIdle).toList();
      for (int i = 0; i < idle.length; i++) {
        for (final slice in _slices.where((e) => !e.isDone).take(_permits)) {
          final fetch = slice.fetch;
          if (fetch != null) {
            if (!_track._canTakeOver(idle[i], fetch)) continue;
            _release(slice);
            // 被接手的去取后面的
            idle.add(fetch.url);
          }
          _start(idle[i], slice);
          break;
        }
      }
    }
    if (_slices.every((e) => e.fetch == null)) _stop();
  }

  /// 有取得慢的就多取一片，让空闲的主机也开工
  void _hedge() {
    if (_permits >= _track._hosts.length) return;
    for (final slice in _slices) {
      final fetch = slice.fetch;
      if (fetch == null || !_track._isLagging(fetch)) continue;
      _track._trials.putIfAbsent(fetch.url.authority, () => fetch.speed);
      _permits++;
      return _assign();
    }
  }

  Future<void> _start(Uri host, _Slice slice) async {
    final fetch = slice.fetch = _Fetch(host);
    _watchSpeed(slice, fetch);
    if (await _track._open(_buffer, fetch, slice.position, slice.end)) {
      _receive(slice, fetch);
    } else if (slice.fetch == fetch) {
      slice.fetch = null;
      _assign();
    }
  }

  void _receive(_Slice slice, _Fetch fetch) {
    if (slice.fetch != fetch) {
      slice.fetch = fetch;
      _watchSpeed(slice, fetch);
    }
    if (slice == _slices.first) _track._onSource(fetch.url);
    end = min(end, _buffer.size);
    slice.end = min(slice.end, end);
    fetch.receive(
      _track._fetcher._timeout,
      onData: (chunk) {
        _track.isConnected = true;
        _track._session.onData();
        slice.position += chunk.length;
        slice == _slices.first ? _buffer.add(chunk) : slice.chunks.add(chunk);
        // 中途改成了只取到前面
        if (slice.isDone && slice.end < fetch.end) _complete(slice, fetch);
      },
      onDone: () =>
          slice.isDone ? _complete(slice, fetch) : _fail(slice, fetch),
    );
  }

  void _complete(_Slice slice, _Fetch fetch) {
    _track._record(fetch, isCompleted: true);
    fetch.cancel();
    slice.fetch = null;
    _advance();
    _assign();
  }

  /// 取完的去掉，轮到下一片
  void _advance() {
    while (_slices.isNotEmpty && _slices.first.isDone) {
      _slices.removeAt(0);
      if (_slices.firstOrNull case final next?) {
        next.chunks
          ..forEach(_buffer.add)
          ..clear();
        if (next.fetch case final fetch?) _track._onSource(fetch.url);
      }
    }
  }

  void _fail(_Slice slice, _Fetch fetch) {
    fetch.cancel();
    slice.fetch = null;
    _track._drop(fetch.url);
    _assign();
  }

  /// 一秒内没跑到码率，而用户的网络正常，说明是主机的问题，当作失败处理
  void _watchSpeed(_Slice slice, _Fetch fetch) {
    if (!_track._canDropSlow) return;
    fetch.onSecond = (received) async {
      if (received * 8 >= _track._bitrate) return;
      final isNormal = await _track._fetcher._network.isNormal;
      if (!isNormal || fetch.isCancelled) return;
      _track._onSlow();
      _fail(slice, fetch);
    };
  }
}

/// 一段里的一片
class _Slice {
  _Slice(this.start, this.end) : position = start;

  final int start;

  /// 收到哪里了
  int position;
  int end;

  /// 轮到它之前收到的数据
  final chunks = <List<int>>[];

  /// 正在取它的请求
  _Fetch? fetch;

  bool get isDone => position >= end;
}

/// 向一台主机发出的一次请求
class _Fetch {
  _Fetch(this.url);

  final Uri url;

  /// 请求到哪里为止
  late int end;

  /// 从发出请求开始计时：算出的速度包含等待响应的时间，不含建立连接的时间
  final clock = Stopwatch();
  int received = 0;

  /// 竞速用掉的时间。竞速比的是谁先响应，等响应的时间已经比过了，
  /// 再算进去会把刚选定的主机当成慢的换掉。
  Duration raced = Duration.zero;

  /// 发出请求后每秒调用一次，参数是这一秒收到的字节数
  void Function(int received)? onSecond;

  bool isCancelled = false;
  late HttpClientResponse _response;
  Timer? _timer;
  void Function()? _abort;

  /// bit/s
  double get speed => received * 8e6 / max(clock.elapsedMicroseconds, 1);

  /// 等到响应头
  Future<HttpClientResponse> send(HttpClientRequest request) async {
    _abort = request.abort;
    if (isCancelled) {
      request.abort();
    } else {
      clock
        ..reset()
        ..start();
      int before = 0;
      _timer?.cancel();
      _timer = Timer.periodic(const Duration(seconds: 1), (_) {
        onSecond?.call(received - before);
        before = received;
      });
    }
    final response = _response = await request.close();
    _abort = () => response.listen(null).cancel();
    if (isCancelled) _abort!();
    return response;
  }

  /// 开始接收，断开、[timeout] 内没有新数据也算结束
  void receive(
    Duration timeout, {
    required void Function(List<int> chunk) onData,
    required void Function() onDone,
  }) {
    _abort = _response
        .timeout(timeout, onTimeout: (sink) => sink.close())
        .listen(
          (chunk) {
            received += chunk.length;
            onData(chunk);
          },
          onError: (_) => onDone(),
          onDone: onDone,
          cancelOnError: true,
        )
        .cancel;
  }

  /// 结束。没收完的数据会丢弃，连接随之关闭
  void cancel() {
    if (isCancelled) return;
    isCancelled = true;
    clock.stop();
    _timer?.cancel();
    _abort?.call();
  }
}
