import 'dart:typed_data';

import 'package:PiliPlus/services/cdn_source/segment_index.dart';
import 'package:flutter_test/flutter_test.dart';

import 'fake_cdn.dart';

void main() {
  SegmentIndex parse({
    int segments = 4,
    double seconds = 5,
    int version = 0,
  }) => SegmentIndex.parse(
    dashFile(
      segments: segments,
      segmentSize: 100,
      seconds: seconds,
      version: version,
    ).data,
  )!;

  test('各段开始的时刻和位置，最后多一项是结尾', () {
    for (final version in [0, 1]) {
      final index = parse(version: version);
      final start = 32 + 900 + 24 + (version == 0 ? 8 : 16) + 4 * 12;
      expect(index.length, 4);
      expect(index.starts.map((e) => e.inMilliseconds), [
        0,
        5000,
        10000,
        15000,
        20000,
      ]);
      expect(index.offsets, [for (int i = 0; i <= 4; i++) start + i * 100]);
    }
  });

  test('某个时刻在第几段', () {
    final index = parse(seconds: 5.013);
    int at(int milliseconds) => index.at(Duration(milliseconds: milliseconds));
    expect([0, 5012, 5013, 10025, 10026].map(at), [0, 0, 1, 1, 2]);
    expect([-1000, 20051, 20052, 100000].map(at), [0, 3, 3, 3]);
  });

  test('某个时刻大约在文件的哪里', () {
    final index = parse();
    int offsetAt(int milliseconds) =>
        index.offsetAt(Duration(milliseconds: milliseconds)) -
        index.offsets.first;
    expect([0, 1000, 5000, 7500, 19999].map(offsetAt), [0, 20, 100, 150, 399]);
    expect(offsetAt(20000), 400);
  });

  test('从某个时刻所在的一段的开头，到某个时刻为止', () {
    final index = parse();
    (int, int) range(double from, double to) {
      final (start, end) = index.range(
        Duration(milliseconds: (from * 1000).round()),
        Duration(milliseconds: (to * 1000).round()),
      );
      return (start - index.offsets.first, end - index.offsets.first);
    }

    expect(range(5, 8), (100, 160));
    expect(range(4.999, 5), (0, 100));
    expect(range(-0.3, 2.7), (0, 54));
    // 到结尾为止
    expect(range(19, 23), (300, 400));
    expect(
      [0, 4999, 5000, 19999, 23000].map(
        (e) => index.endOf(Duration(milliseconds: e)).inSeconds,
      ),
      [5, 5, 10, 20, 20],
    );
  });

  test('去掉前几段后，开头仍是完整的索引，各段的时刻不变', () {
    for (final version in [0, 1]) {
      final (:data, :start) = dashFile(
        segments: 4,
        segmentSize: 100,
        seconds: 5.013,
        version: version,
      );
      final index = SegmentIndex.parse(data)!;
      expect(index.headFrom(0), data.sublist(0, start));
      for (int first = 1; first < 4; first++) {
        final head = index.headFrom(first);
        final bytes = ByteData.sublistView(head, 32 + 900);
        final list = version == 0 ? 32 : 40;
        expect(head.length, start - first * 12);
        expect(head.sublist(0, 32 + 900), data.sublist(0, 32 + 900));
        expect(bytes.getUint32(0), bytes.lengthInBytes);
        // 从什么时刻、隔多少字节开始
        final (time, skipped) = version == 0
            ? (bytes.getUint32(20), bytes.getUint32(24))
            : (bytes.getUint64(20), bytes.getUint64(28));
        expect(time, first * (5.013 * 16000).round());
        expect(skipped, 0);
        expect(bytes.getUint16(list - 2), 4 - first);
        expect(
          head.sublist(32 + 900 + list),
          data.sublist(32 + 900 + list + first * 12, start),
        );
      }
    }
  });

  test('索引不完整、没有索引时用不了', () {
    final (:data, :start) = dashFile(segments: 4, segmentSize: 100);
    expect(
      SegmentIndex.parse(Uint8List.sublistView(data, 0, start)),
      isNotNull,
    );
    for (int length = 0; length < start; length++) {
      final head = Uint8List.sublistView(data, 0, length);
      expect(SegmentIndex.parse(head), isNull, reason: '$length');
    }
    expect(SegmentIndex.parse(randomBytes(100000)), isNull);
    expect(SegmentIndex.parse(Uint8List(100000)), isNull);
  });

  test('没有内容、不是从 0 秒开始、有下一级索引时用不了', () {
    expect(
      SegmentIndex.parse(dashFile(segments: 0, segmentSize: 0).data),
      isNull,
    );
    expect(
      SegmentIndex.parse(
        dashFile(segments: 4, segmentSize: 100, startTime: 1).data,
      ),
      isNull,
    );
    final (:data, :start) = dashFile(segments: 4, segmentSize: 100);
    data[start - 12] |= 0x80;
    expect(SegmentIndex.parse(data), isNull);
  });
}
