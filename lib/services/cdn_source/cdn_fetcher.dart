import 'dart:async';
import 'dart:io';
import 'dart:math' show max, min;

/// 一路流（视频或音频）的候选地址
class CdnTrack {
  const CdnTrack(
    this.urls, {
    required this.headers,
    this.file,
    this.bitrate = 0,
    this.isAudio = false,
    this.race = false,
  });

  /// 依次使用的地址
  final List<String> urls;

  /// 这些地址要求的请求头
  final (String userAgent, String? referer) headers;

  /// 文件名，相同的就是同一个文件，用于提前取，见 [CdnFetcher.preload]、[CdnFetcher.prepare]
  final String? file;

  /// bit/s，未知为 0
  final int bitrate;

  final bool isAudio;

  /// 是否竞速、按测速切换。否则一直用第一个，失败才换下一个
  final bool race;
}

/// 播放器打开后从某个位置开始的一次读取，seek 之后是新的一次
abstract class CdnReader {
  CdnReader([this._size = 0]);

  /// 文件大小，收到第一个响应后才知道，之前为 0。
  /// seek 后沿用，不接受大小不同的文件；重新打开时不沿用，文件可能已经换了
  int get size => _size;
  int _size;

  final _closed = Completer<void>();
  void Function()? _onClosed;

  bool get isClosed => _closed.isCompleted;

  /// 播放器不再需要：seek、退出
  void close() {
    if (isClosed) return;
    _closed.complete();
    _onClosed?.call();
  }

  /// 接下来的数据
  void add(List<int> data);

  /// 等播放器读完已有的数据
  Future<void> flush();

  /// 后面没有数据了
  void end();

  Future<void> _orClosed(Future<void> future) =>
      Future.any([future, _closed.future]);
}

/// 从 position 开始取数据交给 reader，直到文件末尾或 reader 关闭
typedef CdnServe = Future<void> Function(CdnReader reader, int position);

/// 从 CDN 取在线点播的数据交给播放器。
///
/// mpv 自己连 CDN 时只认一个地址，断开、过期时重连几次就当成播放结束，不会告诉外面。
/// 所以不让它连，由这里取好交给它，换地址时它感觉不到。
///
/// 所有的流（各项数值参考 B 站 Android 客户端 9.24.0）：
/// * 数据一段一段地取，见 [_Track._segmentLength]；
/// * 主机失败就从断点换下一个地址，见 [_Track._open]、[_Segment._fail]；
/// * 地址都用尽后重新请求 playurl，见 [_Session.renew]；
/// * 播放器打开之前就取开头，见 [prepare]、[preload]。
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

  /// 重新请求会话的 playurl，返回各路流，失败时返回 null
  final Future<List<CdnTrack>?> Function(int id) _onRenew;

  /// 会话的第 index 路流改从 url 取数据
  final void Function(int id, int index, String url) _onSource;

  /// 等待响应头、等待后续数据的超时
  final Duration _timeout;

  /// 见 [renewDelays]
  final List<Duration> _renewDelays;

  late HttpClient _client = _createClient();
  final _speeds = _SpeedHistory();
  final _network = _NetworkProbe();
  final _sessions = <int, _Session>{};

  /// 提前取的开头，按文件名
  final _heads = <String, _Head>{};
  int? _preloadId;

  /// 播放器的各次读取里，还有数据要取的个数，变成 0 时 [_idle] 完成
  int _reading = 0;
  Completer<void> _idle = Completer()..complete();

  void open(int id, List<CdnTrack> tracks) {
    final session = _sessions[id] = _Session(this, id, tracks);
    for (final (index, track) in tracks.indexed) {
      session.tracks[index]._head = _heads.remove(track.file);
    }
    _cancelPreload();
  }

  /// 播放器已经打开的不受影响，它可能还在用，这时结束会被当成播放结束
  void close(int id) {
    if (id == _preloadId) return _cancelPreload();
    _sessions.remove(id)?.tracks.forEach((track) => track._head?.close());
  }

  /// 播放器马上要打开会话的各路流。它打开一路才打开下一路，这里先一起取开头，不让后面的排队。
  /// 分段的 FLV/MP4 一段接一段地播，不提前取
  void prepare(int id) {
    final session = _sessions[id];
    if (session == null) return;
    session.restart();
    for (final track in session.tracks) {
      if (track._file == null || track._head != null) continue;
      track.restart();
      track._head = _Head(this).._start(track);
    }
  }

  /// 提前取 [tracks] 各自的开头 [length]，至少一段。之后 [open] 同一个文件时交给播放器，
  /// 还在取的接着取，不重复。只留最近一次的，换网络、[open] 别的文件时放弃。
  ///
  /// [whenIdle] 时不与播放器抢网速：它要的都取完了才取。
  void preload(
    int id,
    List<CdnTrack> tracks, {
    Duration length = Duration.zero,
    bool whenIdle = false,
  }) {
    _cancelPreload();
    _preloadId = id;
    final session = _Session(this, id, tracks);
    for (final (index, track) in tracks.indexed) {
      if (track.file case final file?) {
        _heads[file] = _Head(
          this,
          limit: track.bitrate * length.inSeconds ~/ 8,
          whenIdle: whenIdle,
        ).._start(session.tracks[index]);
      }
    }
  }

  void _cancelPreload() {
    _preloadId = null;
    for (final head in _heads.values) {
      head.close();
    }
    _heads.clear();
  }

  /// 播放器打开会话的第 index 路流时调用，没有登记过或已经关闭时返回 null。
  /// 重新打开时从头开始选路
  CdnServe? openTrack(int id, int index) {
    final session = _sessions[id];
    if (session == null) return null;
    session.restart();
    final track = session.tracks[index];
    // [prepare] 已经替它开始取了，接着用选好的主机
    if (track._head?._track != track) track.restart();
    return (reader, position) {
      if (_reading++ == 0) _idle = Completer();
      return track.serve(reader, position).whenComplete(() {
        if (--_reading == 0) _idle.complete();
      });
    };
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
}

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

/// 提前取的一路流的开头，见 [CdnFetcher.prepare]、[CdnFetcher.preload]
class _Head extends CdnReader {
  _Head(this._fetcher, {this._limit = 0, this._whenIdle = false});

  final CdnFetcher _fetcher;

  /// 取够这么多字节就停，至少一段
  final int _limit;
  final bool _whenIdle;

  /// 用谁的选路状态来取
  _Track? _track;

  final _chunks = <List<int>>[];
  int _length = 0;

  /// 接着用它的播放器
  CdnReader? _target;
  bool _isWaiting = false;
  final _ended = Completer<void>();

  Future<void> _start(_Track track) async {
    _track = track;
    await _waitIdle();
    await track.serve(this, 0);
  }

  Future<void> _waitIdle() async {
    if (!_whenIdle) return;
    _isWaiting = true;
    await _orClosed(_fetcher._idle.future);
    _isWaiting = false;
  }

  @override
  void add(List<int> data) {
    _length += data.length;
    if (_target case final target?) {
      target
        .._size = size
        ..add(data);
    } else {
      _chunks.add(data);
    }
  }

  @override
  Future<void> flush() async {
    if (_target != null || _length >= _limit) return close();
    await _waitIdle();
  }

  @override
  void end() => _ended.complete();

  /// 把取到的交给 [target]，正在取的一段也取完交给它。返回交到了哪里
  Future<int> moveTo(CdnReader target) async {
    _target = target
      .._size = size
      .._onClosed = close;
    _chunks
      ..forEach(target.add)
      ..clear();
    if (_isWaiting) close();
    await _ended.future;
    return _length;
  }
}

/// 一次 playurl 请求得到的各路流，地址一起过期、一起更新
class _Session {
  _Session(this.fetcher, this.id, List<CdnTrack> tracks) {
    this.tracks = [
      for (final (index, track) in tracks.indexed) _Track(this, index, track),
    ];
  }

  final CdnFetcher fetcher;
  final int id;
  late final List<_Track> tracks;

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
      track.reset(renewed?[index]);
    }
  }
}

/// 一路流的选路状态
class _Track {
  _Track(this._session, this._index, CdnTrack track)
    : _urls = track.urls,
      _headers = track.headers,
      _file = track.file,
      _bitrate = track.bitrate,
      _isAudio = track.isAudio,
      _race = track.race {
    reset();
  }

  /// 先连上的主机再等这么久，好让有测速记录的主机也有机会入选
  static const _competeWait = Duration(milliseconds: 20);

  static const _maxSegment = 8 * 1024 * 1024;

  static final _contentRange = RegExp(r'^bytes (\d+)-(\d+)/(\d+)$');

  final _Session _session;
  final int _index;
  final String? _file;
  final int _bitrate;
  final bool _isAudio;
  final bool _race;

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

  /// 提前取的开头，播放器从头开始读时用一次
  _Head? _head;

  CdnFetcher get _fetcher => _session.fetcher;

  /// 播放器重新打开时，不沿用上次播放的选路状态，历史测速仍在 [_SpeedHistory] 里
  void restart() {
    reset();
    _trials.clear();
    _speed = null;
    _slowCount = 0;
    isConnected = true;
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

  /// 见 [CdnServe]
  Future<void> serve(CdnReader reader, int position) async {
    bool started = false;
    void onData(List<int> chunk) {
      if (reader.isClosed) return;
      started = true;
      reader.add(chunk);
    }

    if (_head case final head? when position == 0 && reader != head) {
      _head = null;
      position = await head.moveTo(reader);
      started = position > 0;
      if (position < reader.size) await reader._orClosed(reader.flush());
    }

    _Segment? segment;
    reader._onClosed = () => segment?.close();
    while (!reader.isClosed && (reader.size == 0 || position < reader.size)) {
      if (_session.stale) {
        await reader._orClosed(_session.renew());
        continue;
      }
      final next = position + _segmentLength(isFirst: !started);
      final current = segment ??= _Segment(
        this,
        reader,
        position,
        reader.size == 0 ? next : min(next, reader.size),
        isFirst: !started,
        onData: onData,
      );
      await current.run();
      if (current.isCompleted) {
        position = current.end;
        segment = null;
        if (position < reader.size) await reader._orClosed(reader.flush());
      } else if (!reader.isClosed && !_session.stale && !_useDeferred()) {
        // 播放器打开后会自己重试
        if (reader is _Head) break;
        // 一直重试到播放器关闭
        await reader._orClosed(_session.renew());
      }
    }
    reader.end();
  }

  /// [_hosts] 同时请求 [from, to)，先响应的再等 [_competeWait]，从已经响应的里面选
  /// 历史测速最快的，都没有记录就用最先响应的。没赶上的只要连得上，之后也参与选路。
  Future<_Fetch?> _compete(CdnReader reader, int from, int to) async {
    if (_hosts.isEmpty) return null;
    final opened = <_Fetch>[];
    final first = Completer<void>();
    final all = Completer<void>();
    int pending = _hosts.length;
    bool decided = false;

    Future<void> open(Uri url) async {
      final fetch = _Fetch(url);
      reader._closed.future.then((_) => fetch.cancel());
      final isOpened = await _open(reader, fetch, from, to);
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
    CdnReader reader,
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
        // 大小不同说明不是同一个文件，不能接着播
        if (start == from &&
            end == min(to, size) &&
            (reader.size == 0 || reader.size == size)) {
          reader._size = size;
          _reachable.add(fetch.url);
          return true;
        }
      }
    } on HttpException {
      // 复用的空闲连接可能刚被对端关闭，而且可能不止一条
      if (!fetch.isCancelled && retries > 0) {
        return _open(reader, fetch, from, to, retries: retries - 1);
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

/// 一段数据，分成几片取，按顺序交给播放器。
///
/// 每台主机同时只取一片，平时只取第一片，取完再取下一片，所以只有一台主机在取；
/// 第一片取得比码率还慢时，才允许同时取两片。
class _Segment {
  _Segment(
    this._track,
    this._reader,
    int from,
    this.end, {
    required this._isFirst,
    required this._onData,
  }) {
    final count = _track._sliceCount(isFirst: _isFirst);
    final length = ((end - from) / count).ceil();
    for (int i = from; i < end; i += length) {
      _slices.add(_Slice(i, min(i + length, end)));
    }
  }

  final _Track _track;
  final CdnReader _reader;

  /// 播放器正等着的开头一段
  final bool _isFirst;
  final void Function(List<int> chunk) _onData;

  /// 开头一段可能超出文件末尾，收到响应后才知道
  int end;

  /// 还没交给播放器的，第一片收到多少交多少
  final _slices = <_Slice>[];

  /// 同时取前几片
  int _permits = 1;

  Completer<void> _stopped = Completer();
  bool _isClosed = false;

  bool get isCompleted => _slices.isEmpty;

  /// 取到全部完成、主机都失败，或者 [close]。没完成的可以再次调用，接着取
  Future<void> run() async {
    _stopped = Completer();
    if (!_track._competed) {
      final slice = _slices.first;
      final fetch = await _track._compete(_reader, slice.position, slice.end);
      if (fetch != null) {
        _isClosed ? fetch.cancel() : _receive(slice, fetch);
      }
    }
    _assign();
    final timer = Timer.periodic(
      const Duration(milliseconds: 100),
      (_) => _hedge(),
    );
    await _stopped.future;
    timer.cancel();
  }

  /// 播放器不再需要
  void close() {
    _isClosed = true;
    for (final slice in _slices) {
      final fetch = slice.fetch;
      if (fetch == null) continue;
      _track._record(fetch, isCompleted: false);
      fetch.cancel();
    }
    _stop();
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
            _track._record(fetch, isCompleted: false);
            fetch.cancel();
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
    if (await _track._open(_reader, fetch, slice.position, slice.end)) {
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
    end = min(end, _reader.size);
    slice.end = min(slice.end, end);
    fetch.receive(
      _track._fetcher._timeout,
      onData: (chunk) {
        _track.isConnected = true;
        _track._session.onData();
        slice.position += chunk.length;
        slice == _slices.first ? _onData(chunk) : slice.buffer.add(chunk);
      },
      onDone: () =>
          slice.isDone ? _complete(slice, fetch) : _fail(slice, fetch),
    );
  }

  void _complete(_Slice slice, _Fetch fetch) {
    _track._record(fetch, isCompleted: true);
    fetch.cancel();
    slice.fetch = null;
    while (_slices.isNotEmpty && _slices.first.isDone) {
      _slices.removeAt(0);
      if (_slices.firstOrNull case final next?) {
        next.buffer
          ..forEach(_onData)
          ..clear();
        if (next.fetch case final fetch?) _track._onSource(fetch.url);
      }
    }
    _assign();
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
  _Slice(this.position, this.end);

  /// 收到哪里了
  int position;
  int end;

  /// 轮到它之前收到的数据
  final buffer = <List<int>>[];

  /// 正在取它的请求
  _Fetch? fetch;

  bool get isDone => position >= end;
}

/// 向一台主机发出的一次请求
class _Fetch {
  _Fetch(this.url);

  final Uri url;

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
