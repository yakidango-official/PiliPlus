import 'dart:math';
import 'dart:typed_data';

/// DASH 文件（fMP4）开头的索引（sidx）。文件由一段段组成，画面每段都以关键帧开头，可以从那里开始播
class SegmentIndex {
  const SegmentIndex._(this._head, this._box, this.starts, this.offsets);

  /// 文件开头到索引为止，索引从 [_box] 开始
  final Uint8List _head;
  final int _box;

  /// 各段从什么时刻开始，最后多一项是结尾
  final List<Duration> starts;

  /// 各段在文件里的位置，最后多一项是结尾
  final List<int> offsets;

  int get length => starts.length - 1;

  /// [head] 是文件开头的一部分。里面没有完整的索引，或者不是从 0 秒开始时返回 null
  static SegmentIndex? parse(Uint8List head) {
    final bytes = ByteData.sublistView(head);
    for (int box = 0; box + 8 <= head.length;) {
      final size = bytes.getUint32(box);
      if (String.fromCharCodes(head, box + 4, box + 8) == 'sidx') {
        return box + size <= head.length
            ? _parse(Uint8List.sublistView(head, 0, box + size), box)
            : null;
      }
      if (size < 8) return null;
      box += size;
    }
    return null;
  }

  static SegmentIndex? _parse(Uint8List head, int box) {
    final bytes = ByteData.sublistView(head);
    final isLong = bytes.getUint8(box + 8) == 1;
    final timescale = bytes.getUint32(box + 16);
    int time = isLong ? bytes.getUint64(box + 20) : bytes.getUint32(box + 20);
    if (time != 0) return null;
    int offset =
        head.length +
        (isLong ? bytes.getUint64(box + 28) : bytes.getUint32(box + 24));
    final list = box + (isLong ? 40 : 32);
    final starts = [Duration.zero];
    final offsets = [offset];
    for (int i = 0; i < bytes.getUint16(list - 2); i++) {
      final reference = bytes.getUint32(list + i * 12);
      // 指向的是下一级索引，不是一段数据
      if (reference >> 31 == 1) return null;
      time += bytes.getUint32(list + i * 12 + 4);
      starts.add(Duration(microseconds: time * 1000000 ~/ timescale));
      offsets.add(offset += reference);
    }
    return starts.length > 1
        ? SegmentIndex._(head, box, starts, offsets)
        : null;
  }

  /// [time] 在第几段，超出时取第一段或最后一段
  int at(Duration time) {
    int i = length - 1;
    while (i > 0 && starts[i] > time) {
      i--;
    }
    return i;
  }

  /// [time] 所在的一段到什么时刻为止
  Duration endOf(Duration time) => starts[at(time) + 1];

  /// 从 [from] 所在的一段的开头到 [to] 为止，在文件里的 [起, 止)
  (int, int) range(Duration from, Duration to) =>
      (offsets[at(from)], min(offsetAt(to), offsets.last));

  /// [time] 在文件的哪里。一段里按时长均分，画面的关键帧在开头，占的字节多，算得不准
  int offsetAt(Duration time) {
    final i = at(time);
    final length = (starts[i + 1] - starts[i]).inMicroseconds;
    return offsets[i] +
        (offsets[i + 1] - offsets[i]) *
            (time - starts[i]).inMicroseconds ~/
            max(length, 1);
  }

  /// 去掉第 [first] 段之前的各段后，文件的开头是什么。后面直接接着第 [first] 段，时刻不变
  Uint8List headFrom(int first) {
    final isLong = _head[_box + 8] == 1;
    final list = _box + (isLong ? 40 : 32);
    final removed = first * 12;
    final head = Uint8List(_head.length - removed)
      ..setRange(0, list, _head)
      ..setRange(list, _head.length - removed, _head, list + removed);
    final references = ByteData.sublistView(_head, list);
    int time = 0;
    for (int i = 0; i < first; i++) {
      time += references.getUint32(i * 12 + 4);
    }
    final bytes = ByteData.sublistView(head)
      ..setUint32(_box, head.length - _box)
      ..setUint16(list - 2, length - first);
    if (isLong) {
      bytes
        ..setUint64(_box + 20, time)
        ..setUint64(_box + 28, 0);
    } else {
      bytes
        ..setUint32(_box + 20, time)
        ..setUint32(_box + 24, 0);
    }
    return head;
  }
}
