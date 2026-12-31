import 'dart:math';
import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/segment_index.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_cdn.dart';

int _uint(Uint8List data, int offset, [int bytes = 4]) =>
    data.skip(offset).take(bytes).fold(0, (value, byte) => value << 8 | byte);

/// [data] 里的一个盒子的内容，[path] 是从外到里的各层
Uint8List _find(Uint8List data, String path) {
  for (final type in path.split('/')) {
    int at = 0;
    while (String.fromCharCodes(data, at + 4, at + 8) != type) {
      at += _uint(data, at);
    }
    final end = min(at + _uint(data, at), data.length);
    data = Uint8List.sublistView(data, at + 8, end);
  }
  return data;
}

/// [segment] 里各帧的时刻、时长、标志、内容。没有写明的从文件开头 [head] 里找，
/// [delay] 是写的时刻比播放的时刻晚多少
List<List<Object>> _framesOf(
  Uint8List segment, {
  Uint8List? head,
  int delay = 0,
}) {
  final tfhd = _find(segment, 'moof/traf/tfhd');
  int at = 8;
  int read(int flag, int offset) {
    if (_uint(tfhd, 1, 3) & flag == 0) {
      return _uint(_find(head!, 'moov/mvex/trex'), offset);
    }
    return _uint(tfhd, (at += 4) - 4);
  }

  expect(read(0x2, 8), 1); // 用第几种解码参数
  final duration = read(0x8, 12);
  read(0x10, 16);
  final flags = read(0x20, 20);

  final tfdt = _find(segment, 'moof/traf/tfdt');
  int time = _uint(tfdt, 4, tfdt[0] == 0 ? 4 : 8) - delay;
  final trun = _find(segment, 'moof/traf/trun');
  int start = _uint(trun, 8);
  final frames = <List<Object>>[];
  for (int i = 0; i < _uint(trun, 4); i++) {
    final end = start + _uint(trun, 16 + i * 4);
    frames.add([
      time,
      duration,
      i == 0 ? _uint(trun, 12) : flags,
      segment.sublist(start, end),
    ]);
    start = end;
    time += duration;
  }
  return frames;
}

void main() {
  SegmentIndex parse({
    int segments = 4,
    double seconds = 5,
    int startTime = 0,
    int version = 0,
    String codec = 'hev1',
    (int, int) size = (640, 360),
    int depth = 8,
    bool hasParameters = true,
  }) => SegmentIndex.parse(
    dashFile(
      segments: segments,
      segmentSize: 1000,
      seconds: seconds,
      startTime: startTime,
      version: version,
      codec: codec,
      size: size,
      depth: depth,
      hasParameters: hasParameters,
    ).data,
  )!;

  test('各段开始的时刻和位置，最后多一项是结尾', () {
    for (final version in [0, 1]) {
      final (:data, :start) = dashFile(
        segments: 4,
        segmentSize: 1000,
        startTime: 1600,
        version: version,
      );
      final index = SegmentIndex.parse(data)!;
      expect(index.length, 4);
      expect(index.starts.map((e) => e.inMilliseconds), [
        100,
        5100,
        10100,
        15100,
        20100,
      ]);
      expect(index.offsets, [for (int i = 0; i <= 4; i++) start + i * 1000]);
    }
  });

  test('某个时刻在第几段', () {
    final index = parse(seconds: 5.013);
    int at(int milliseconds) => index.at(Duration(milliseconds: milliseconds));
    expect([0, 5012, 5013, 10025, 10026].map(at), [0, 0, 1, 1, 2]);
    expect([-1000, 20051, 20052, 100000].map(at), [0, 3, 3, 3]);
  });

  test('文件的某处大约是什么时刻，开头的算第一段', () {
    final index = parse();
    int timeAt(int offset) =>
        index.timeAt(index.offsets.first + offset).inMilliseconds;
    expect([0, 200, 1000, 1500, 3999].map(timeAt), [
      0,
      1000,
      5000,
      7500,
      19995,
    ]);
    expect([-100, 4000, 5000].map(timeAt), [0, 20000, 20000]);
  });

  test('重排后的开头：可以去掉前几段，时刻不变，每段占一样大', () {
    for (final version in [0, 1]) {
      final (:data, :start) = dashFile(
        segments: 4,
        segmentSize: 1000,
        seconds: 5.013,
        startTime: 1600,
        version: version,
      );
      final index = SegmentIndex.parse(data)!;
      for (int first = 0; first < 4; first++) {
        final head = index.headFrom(first);
        expect(head.length, start - first * 12);
        final rest = _find(head, 'sidx');
        // 索引之前的不变
        final length = head.length - rest.length - 8;
        expect(head.sublist(0, length), data.sublist(0, length));
        final timeBytes = version == 0 ? 4 : 8;
        final sidx = ByteData.sublistView(rest, 12);
        expect(
          _uint(rest, 12, timeBytes),
          1600 + first * (5.013 * 16000).round(),
        );
        expect(_uint(rest, 12 + timeBytes, timeBytes), 0);
        expect(sidx.getUint32(timeBytes * 2), 4 - first);
        final list = rest.sublist(16 + timeBytes * 2);
        expect(list.length, (4 - first) * 12);
        for (int i = 0; i < list.length; i += 12) {
          expect(_uint(list, i), SegmentIndex.slot);
          expect(_uint(list, i + 4), (5.013 * 16000).round());
        }
      }
    }
  });

  test('重排后的开头里，画面的宽高可以改成最大的', () {
    final (:data, start: _) = dashFile(segments: 4, segmentSize: 1000);
    final index = SegmentIndex.parse(data)!;
    final head = index.headFrom(0, size: (1920, 1080));
    final tkhd = _find(head, 'moov/trak/tkhd');
    expect(_uint(tkhd, 76), 1920 << 16);
    expect(_uint(tkhd, 80), 1080 << 16);
    final entry = _find(head, 'moov/trak/mdia/minf/stbl/stsd').sublist(16);
    expect([_uint(entry, 24, 2), _uint(entry, 26, 2)], [1920, 1080]);
    // 其余的不变
    final original = index.headFrom(0);
    int count = 0;
    for (int i = 0; i < head.length; i++) {
      if (head[i] != original[i]) count++;
    }
    expect(count, lessThanOrEqualTo(8));
  });

  test('放进别的文件里时，各帧的时刻、时长、标志、内容都不变', () {
    for (final version in [0, 1]) {
      ({Uint8List data, int start}) build(int delay, int seed) => dashFile(
        segments: 3,
        segmentSize: 1000 * seed,
        delay: delay,
        version: version,
        seed: seed,
      );
      final file = SegmentIndex.parse(build(640, 1).data)!;
      for (final (delay, seed) in [(640, 1), (1280, 2), (0, 3)]) {
        final (:data, start: _) = build(delay, seed);
        final index = SegmentIndex.parse(data)!;
        expect(file.canMix(index), isTrue);
        for (int i = 0; i < 3; i++) {
          final segment = data.sublist(index.offsets[i], index.offsets[i + 1]);
          final length = SegmentIndex.dataOf(segment)!;
          final part = index.fit(
            Uint8List.sublistView(segment, 0, length),
            file,
          );
          final frames = _framesOf(segment, head: data, delay: delay);
          expect(frames, hasLength(4));
          expect(frames.first.first, i * 80000);
          expect(
            _framesOf(
              Uint8List.fromList([...part, ...segment.skip(length)]),
              delay: 640,
            ),
            frames,
          );
          // 数据到这段占的位置的末尾为止
          final moof = _uint(part, 0);
          expect(moof + _uint(part, moof), SegmentIndex.slot);
          expect(part.length, moof + 8);
        }
      }
    }
  });

  test('一段的说明还不完整时，不知道数据从哪里开始', () {
    final (:data, :start) = dashFile(segments: 1, segmentSize: 1000);
    final segment = data.sublist(start);
    final length = SegmentIndex.dataOf(segment)!;
    expect(String.fromCharCodes(segment, length - 4, length), 'mdat');
    for (int i = 0; i < length - 8; i++) {
      final part = Uint8List.sublistView(segment, 0, i);
      expect(SegmentIndex.dataOf(part), isNull, reason: '$i');
    }
  });

  test('画面大小不同的可以混着放，其余的解码参数、各段的时刻要一样', () {
    final file = parse();
    bool canMix(SegmentIndex other) {
      final result = file.canMix(other);
      expect(other.canMix(file), result);
      return result;
    }

    expect(canMix(file), isTrue);
    expect(canMix(parse(size: (3840, 2160), version: 1)), isTrue);
    // 帧率不同，差不到一帧
    expect(canMix(parse(seconds: 5.01)), isTrue);
    expect(canMix(parse(startTime: 640)), isTrue);

    expect(canMix(parse(depth: 10)), isFalse);
    expect(canMix(parse(segments: 5)), isFalse);
    expect(canMix(parse(seconds: 5.1)), isFalse);
    expect(canMix(parse(startTime: 1600)), isFalse);
    // 解码参数只在文件开头
    expect(canMix(parse(hasParameters: false)), isFalse);
    for (final codec in ['avc1', 'av01', 'hvc1']) {
      expect(canMix(parse(codec: codec)), isFalse);
      // 换成另一种编码、同一种编码的都不行
      expect(parse(codec: codec).canMix(parse(codec: codec)), isFalse);
    }
  });

  test('解码器按最大的画面准备，更大的不能换', () {
    final index = parse(size: (1920, 1080));
    expect(index.fitsIn((1920, 1080)), isTrue);
    expect(index.fitsIn((3840, 2160)), isTrue);
    expect(index.fitsIn((1919, 1080)), isFalse);
    expect(index.fitsIn((1920, 1079)), isFalse);
    expect(index.fitsIn(null), isFalse);
    expect(parse(codec: 'avc1').fitsIn((1920, 1080)), isFalse);
  });

  test('各段的结构不认识时不能重排', () {
    final (:data, :start) = dashFile(segments: 4, segmentSize: 1000);
    int offsetOf(String path) {
      final segment = Uint8List.sublistView(data, start);
      return _find(segment, path).offsetInBytes - data.offsetInBytes;
    }

    bool canArrange(void Function(Uint8List data) change) {
      final copy = Uint8List.fromList(data);
      change(copy);
      return SegmentIndex.parse(copy)!.canArrange;
    }

    expect(canArrange((_) {}), isTrue);
    // 数据的位置不是从这段的开头算的
    final tfhd = offsetOf('moof/traf/tfhd');
    expect(canArrange((data) => data[tfhd + 3] |= 1), isFalse);
    // 没有写数据的位置
    final trun = offsetOf('moof/traf/trun');
    expect(canArrange((data) => data[trun + 3] &= 0xfe), isFalse);
    // 数据不是到这段的末尾为止
    final mdat = offsetOf('mdat');
    expect(canArrange((data) => data[mdat - 5]--), isFalse);
    // 没有各帧的说明，或者没有文件开头的
    expect(canArrange((data) => data[start + 4] = 0), isFalse);
    final moov = _find(data, 'moov').offsetInBytes - data.offsetInBytes;
    expect(canArrange((data) => data[moov - 1] = 0), isFalse);
  });

  test('索引不完整、第一段的开头不够、没有索引时用不了', () {
    final (:data, :start) = dashFile(segments: 4, segmentSize: 1000);
    // 不到 16 KB 时要整个第一段
    for (int length = 0; length < start + 1000; length++) {
      final head = Uint8List.sublistView(data, 0, length);
      expect(SegmentIndex.parse(head), isNull, reason: '$length');
    }
    expect(
      SegmentIndex.parse(Uint8List.sublistView(data, 0, start + 1000)),
      isNotNull,
    );
    final large = dashFile(segments: 4, segmentSize: 100000);
    for (final (length, matcher) in [
      (SegmentIndex.sample - 1, isNull),
      (SegmentIndex.sample, isNotNull),
    ]) {
      final head = large.data.sublist(0, large.start + length);
      expect(SegmentIndex.parse(head), matcher);
    }
    expect(SegmentIndex.parse(randomBytes(100000)), isNull);
    expect(SegmentIndex.parse(Uint8List(100000)), isNull);
  });

  test('没有内容、有下一级索引时用不了', () {
    expect(
      SegmentIndex.parse(dashFile(segments: 0, segmentSize: 1000).data),
      isNull,
    );
    final (:data, :start) = dashFile(segments: 4, segmentSize: 1000);
    data[start - 12] |= 0x80;
    expect(SegmentIndex.parse(data), isNull);
  });
}
