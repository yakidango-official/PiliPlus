import 'dart:math';
import 'dart:typed_data';

import 'package:collection/collection.dart';

/// DASH 文件（fMP4）的开头：怎样解码，和各段的索引（sidx）。后面是一段段内容，
/// 画面每段都以关键帧开头，可以从那里开始播。
///
/// 换画质时要让解码器不停，播放器就得一直读同一个文件。所以画面另排一个文件给它：
/// 每段占一样大的位置（[slot]），读到哪段才决定放哪个画质的，见 [headFrom]、[fit]
class SegmentIndex {
  SegmentIndex._(this._head, this._first, this.starts, this.offsets);

  /// 文件开头到索引为止
  final Uint8List _head;

  /// 第一段的开头 [sample] 字节
  final Uint8List _first;

  /// 各段从什么时刻开始，最后多一项是结尾
  final List<Duration> starts;

  /// 各段在文件里的位置，最后多一项是结尾
  final List<int> offsets;

  int get length => starts.length - 1;

  /// 够放下一段里各帧的说明，和第一帧之前的解码参数
  static const sample = 16 * 1024;

  /// 重排后每段占这么大。索引一开始就要写好，所以留得比哪一段都大
  static const slot = 1 << 28;

  /// [data] 是文件的开头，里面没有索引、不到第一段的 [sample] 字节时返回 null
  static SegmentIndex? parse(Uint8List data) {
    final index = _Box.find(data, 'sidx');
    if (index == null || index.end > data.length) return null;
    final isLong = index.isLong;
    final timescale = index.uint32(16);
    int time = isLong ? index.uint64(20) : index.uint32(20);
    int offset = index.end + (isLong ? index.uint64(28) : index.uint32(24));
    Duration start() => Duration(microseconds: time * 1000000 ~/ timescale);
    final starts = [start()];
    final offsets = [offset];
    for (int i = isLong ? 40 : 32; i < index.length; i += 12) {
      final reference = index.uint32(i);
      // 指向的是下一级索引，不是一段数据
      if (reference >> 31 == 1) return null;
      time += index.uint32(i + 4);
      starts.add(start());
      offsets.add(offset += reference);
    }
    if (starts.length == 1) return null;
    final end = min(offsets[0] + sample, offsets[1]);
    return end <= data.length
        ? SegmentIndex._(
            Uint8List.sublistView(data, 0, index.end),
            Uint8List.sublistView(data, offsets[0], end),
            starts,
            offsets,
          )
        : null;
  }

  /// [time] 在第几段，超出时取第一段或最后一段
  int at(Duration time) => _last(starts, (e) => e <= time);

  /// 文件的 [offset] 处大约是什么时刻。一段里按大小均分，画面的关键帧在开头，占的字节多，算得不准
  Duration timeAt(int offset) {
    final i = _last(offsets, (e) => e <= offset);
    final part = (offset - offsets[i]) / max(offsets[i + 1] - offsets[i], 1);
    return starts[i] + (starts[i + 1] - starts[i]) * part.clamp(0, 1);
  }

  /// 开头符合 [test] 的最后一段，都不符合时为第一段
  int _last<T>(List<T> list, bool Function(T) test) {
    int i = length - 1;
    while (i > 0 && !test(list[i])) {
      i--;
    }
    return i;
  }

  late final _format = _Format.parse(_head);

  /// 能不能重排。各段的格式一样，看第一段就知道
  late final bool canArrange = () {
    final traf = _Box.find(_first, 'moof')?.list('traf').firstOrNull;
    final sizes = Iterable.generate(length, (i) => offsets[i + 1] - offsets[i]);
    return _format != null &&
        traf != null &&
        _Box.find(_first, 'mdat')?.end == sizes.first &&
        sizes.max < slot &&
        // 数据的位置都从这段的开头算
        traf.list('tfhd').every((e) => e.flags & 0x1 == 0) &&
        traf.list('trun').every((e) => e.flags & 0x1 != 0);
  }();

  /// 重排后文件的开头。从第 [first] 段开始，每段占 [slot]，时刻不变。
  ///
  /// [size] 不为 null 时，画面的宽高写成它。硬件解码器按写的宽高准备输入缓冲，
  /// 换成更大的画面时，关键帧要放得下；实际多大在解码参数里，不看这里
  Uint8List headFrom(int first, {(int, int)? size}) {
    final index = _Box.find(_head, 'sidx')!;
    final list = index.start + (index.isLong ? 40 : 32);
    final removed = first * 12;
    final head = Uint8List(_head.length - removed)
      ..setRange(0, list, _head)
      ..setRange(list, _head.length - removed, _head, list + removed);
    int time = index.isLong ? index.uint64(20) : index.uint32(20);
    for (int i = 0; i < first; i++) {
      time += index.uint32(list - index.start + i * 12 + 4);
    }
    final bytes = ByteData.sublistView(head)
      ..setUint32(index.start, index.length - removed)
      ..setUint16(list - 2, length - first);
    if (index.isLong) {
      bytes
        ..setUint64(index.start + 20, time)
        ..setUint64(index.start + 28, 0);
    } else {
      bytes
        ..setUint32(index.start + 20, time)
        ..setUint32(index.start + 24, 0);
    }
    for (int i = list; i < head.length; i += 12) {
      bytes.setUint32(i, slot);
    }
    if (size case (final width, final height)) {
      final _Format(:display, :picture) = _format!;
      bytes
        ..setUint32(display, width << 16)
        ..setUint32(display + 4, height << 16)
        ..setUint16(picture, width)
        ..setUint16(picture + 2, height);
    }
    return head;
  }

  /// 解码器按 [size] 准备的话，播放中能不能换成它
  bool fitsIn((int, int)? size) {
    final format = _format;
    if (size == null || format?.decoder == null) return false;
    final bytes = ByteData.sublistView(_head, format!.picture);
    return bytes.getUint16(0) <= size.$1 && bytes.getUint16(2) <= size.$2;
  }

  /// 一段分成两部分，先是各帧的说明，后面是各帧的数据。[segment] 是它的开头，
  /// 返回数据从哪里开始，还没有时返回 null
  static int? dataOf(Uint8List segment) {
    final data = _Box.find(segment, 'mdat');
    return data == null ? null : data.start + 8;
  }

  /// 把一段放进以 [file] 的开头为开头的文件里时，数据之前的 [head]（见 [dataOf]）改成什么：
  /// * 时刻是从各个文件的起点算的，改成从 [file] 的起点算；
  /// * 没有写明的按文件开头的默认值，都写明；
  /// * 数据到 [slot] 的末尾为止。播放器读完各帧后从那里读下一段，空着的不会读
  Uint8List fit(Uint8List head, SegmentIndex file) {
    final format = _format!;
    final moof = _Box.find(head, 'moof')!;
    final traf = moof['traf'];
    final tfhd = traf['tfhd'];

    // tfhd 写全时，各项和默认值（trex）里的位置一样
    final defaults = Uint8List.fromList(format.defaults);
    final values = ByteData.sublistView(defaults)
      ..setUint32(4, 0x74666864)
      ..setUint32(8, tfhd.uint32(8) | 0x3a);
    int at = 16;
    for (final (i, flag) in const [0x2, 0x8, 0x10, 0x20].indexed) {
      if (tfhd.flags & flag == 0) continue;
      values.setUint32(16 + i * 4, tfhd.uint32(at));
      at += 4;
    }

    final result =
        (BytesBuilder(copy: false)
              ..add(Uint8List.sublistView(head, moof.start, tfhd.start))
              ..add(defaults)
              ..add(Uint8List.sublistView(head, tfhd.end, moof.end))
              ..add(Uint8List(8)))
            .takeBytes();
    final growth = defaults.length - tfhd.length;
    final length = moof.length + growth;
    final bytes = ByteData.sublistView(result)
      ..setUint32(0, length)
      ..setUint32(traf.start - moof.start, traf.length + growth)
      ..setUint32(length, slot - length)
      ..setUint32(length + 4, 0x6d646174);
    // 数据比原来往后移了多少
    final moved = result.length - (head.length - moof.start);
    for (final box in _Box.find(result, 'moof')!['traf'].children()) {
      if (box.type == 'trun') {
        bytes.setInt32(box.start + 16, box.uint32(16) + moved);
      } else if (box.type == 'tfdt') {
        final shift = format.offset - file._format!.offset;
        box.isLong
            ? bytes.setUint64(box.start + 12, box.uint64(12) + shift)
            : bytes.setUint32(box.start + 12, box.uint32(12) + shift);
      }
    }
    return result;
  }

  /// 能不能和 [other] 的各段混在一个文件里，让一个解码器接连解下去：
  /// 解码参数只能差在画面的大小，每段要自带解码参数，各段还要一一对应
  bool canMix(SegmentIndex other) {
    final decoder = _format?.decoder;
    return canArrange &&
        other.canArrange &&
        decoder != null &&
        decoder == other._format!.decoder &&
        _hasParameters &&
        other._hasParameters &&
        length == other.length &&
        starts.indexed.every(
          // 帧率不同时差一点，不到一帧
          (e) => (e.$2 - other.starts[e.$1]).inMilliseconds.abs() < 50,
        );
  }

  /// HEVC 的一段是不是以 VPS、SPS、PPS 开头，接着是 IDR 帧
  late final bool _hasParameters = () {
    final bytes = ByteData.sublistView(_first);
    final types = <int>{};
    int at = dataOf(_first)!;
    while (at + 5 <= _first.length) {
      final type = _first[at + 4] >> 1 & 0x3f;
      if (type < 32) {
        return const [19, 20].contains(type) &&
            types.containsAll(const [32, 33, 34]);
      }
      types.add(type);
      at += 4 + bytes.getUint32(at);
    }
    return false;
  }();
}

/// 文件开头里，重排时要用到的
class _Format {
  const _Format._({
    required this.offset,
    required this.defaults,
    required this.display,
    required this.picture,
    required this.decoder,
  });

  /// 各帧的时刻加上它，才是播放时的时刻。单位同各帧的时刻
  final int offset;

  /// 各段没有写明时用的值（trex）
  final Uint8List defaults;

  /// 画面的宽高写在哪里，有两处
  final int display;
  final int picture;

  /// HEVC 的解码参数里，变了就要重建解码器的部分。
  ///
  /// 其他编码的总是重建，为 null：AVC 有的文件只在开头写了解码参数，各段里没有；
  /// AV1 的硬解不一定支持中途改变大小，Android 只要求 AVC、HEVC、VP8、VP9 支持
  final String? decoder;

  static _Format? parse(Uint8List head) {
    try {
      final moov = _Box.find(head, 'moov')!;
      final track = moov['trak'];
      final media = track['mdia'];
      final defaults = moov['mvex']['trex'];
      final display = track['tkhd'];
      final samples = media['minf']['stbl']['stsd'];
      // 前面还有版本、标志和个数
      final picture = samples.children(16).first;

      final movieScale = _timescaleOf(moov['mvhd']);
      final scale = _timescaleOf(media['mdhd']);
      int offset = 0;
      if (track.list('edts').firstOrNull?['elst'] case final edits?) {
        final size = edits.isLong ? 20 : 12;
        for (int i = 16; i < edits.length; i += size) {
          final time = edits.isLong ? edits.uint64(i + 8) : edits.int32(i + 4);
          // 不为 -1 时从这里开始播，-1 时是空着的，先等这么久
          if (time != -1) {
            offset -= time;
            break;
          }
          final length = edits.isLong ? edits.uint64(i) : edits.uint32(i);
          offset += length * scale ~/ movieScale;
        }
      }

      String? decoder;
      if (picture.type == 'hev1') {
        final config = picture.children(86).firstWhere((e) => e.type == 'hvcC');
        decoder = [
          scale,
          defaults.uint32(12), // 哪一路
          config.uint8(9) & 0x1f, // profile
          config.uint8(24), // 色度抽样
          config.uint8(25), // 位深
          config.uint8(26),
          config.uint8(29) & 0x3, // 每个 NAL 的长度占几个字节
          // 其余的说明，如颜色、HDR、杜比视界的。码率、像素的宽高比（取整造成的）不同没关系
          for (final box in picture.children(86))
            if (!const ['hvcC', 'btrt', 'pasp'].contains(box.type))
              box.toString(),
        ].join(',');
      }
      return _Format._(
        offset: offset,
        defaults: Uint8List.sublistView(head, defaults.start, defaults.end),
        display: display.end - 8,
        picture: picture.start + 32,
        decoder: decoder,
      );
    } catch (_) {
      return null;
    }
  }

  static int _timescaleOf(_Box box) => box.uint32(box.isLong ? 28 : 20);
}

/// MP4 的一个盒子：开头 8 字节是长度和类型，后面是内容，有的又是一个个盒子
class _Box {
  const _Box._(this._bytes, this.start, this.end);

  /// [data] 里第一个类型是 [type] 的盒子，可能还不完整
  static _Box? find(Uint8List data, String type) => _list(
    ByteData.sublistView(data),
    0,
    data.length,
  ).firstWhereOrNull((e) => e.type == type);

  static Iterable<_Box> _list(ByteData bytes, int start, int end) sync* {
    end = min(end, bytes.lengthInBytes);
    while (start + 12 <= end) {
      final length = bytes.getUint32(start);
      if (length < 8) return;
      yield _Box._(bytes, start, start += length);
    }
  }

  final ByteData _bytes;
  final int start;
  final int end;

  int get length => end - start;
  String get type => String.fromCharCodes(
    Uint8List.sublistView(_bytes, start + 4, start + 8),
  );

  /// 前 [skipped] 字节以后，里面的各个盒子
  Iterable<_Box> children([int skipped = 8]) =>
      _list(_bytes, start + skipped, end);
  Iterable<_Box> list(String type) => children().where((e) => e.type == type);
  _Box operator [](String type) => list(type).first;

  /// 有些内容的开头是版本和标志，时刻、时长在版本 1 里是 64 位
  bool get isLong => _bytes.getUint8(start + 8) == 1;
  int get flags => uint32(8) & 0xffffff;

  @override
  String toString() => '$type${Uint8List.sublistView(_bytes, start, end)}';

  int uint8(int offset) => _bytes.getUint8(start + offset);
  int uint32(int offset) => _bytes.getUint32(start + offset);
  int uint64(int offset) => _bytes.getUint64(start + offset);
  int int32(int offset) => _bytes.getInt32(start + offset);
}
