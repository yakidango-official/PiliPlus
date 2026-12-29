import 'dart:io';

import 'package:PiliPlus/models/common/audio_normalization.dart';
import 'package:PiliPlus/models/video/play/url.dart';
import 'package:PiliPlus/utils/storage.dart';
import 'package:PiliPlus/utils/storage_key.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:hive_ce/hive.dart';

void main() {
  late Directory tempDir;

  setUpAll(() async {
    tempDir = await Directory.systemTemp.createTemp('piliplus-audio-test-');
    Hive.init(tempDir.path);
    GStorage.setting = await Hive.openBox('setting');
  });

  tearDownAll(() async {
    await Hive.close();
    await tempDir.delete(recursive: true);
  });

  final dynaudnorm = AudioNormalization.dynaudnorm.param;
  final loudnorm = AudioNormalization.loudnorm.param;

  Volume volume(num measuredI, num measuredTp) => Volume(
    measuredI: measuredI,
    measuredLra: 6.2,
    measuredTp: measuredTp,
    measuredThreshold: measuredI - 10,
    targetOffset: 0,
    targetI: -14,
    targetTp: -1,
  );

  test('接口给出响度时，用固定的增益调到目标', () {
    for (final (measuredI, measuredTp, levelIn) in [
      (-10.5, 4.1, '0.5309'), // 调小 5.5 dB
      (-18, -2, '1.2589'), // 调大 2 dB
      (-21, 0.3, '1.3646'), // 真峰值最多到 +3，只能调大 2.7 dB
      (-18, 6.9, '1.0000'), // 真峰值已经超过，不调大，也不调小
      (-27.9, -20, '3.1623'), // 最多 10 dB
      (-35, -20, '1.0000'), // 本来就该这么轻
    ]) {
      expect(
        AudioNormalization.parse(volume(measuredI, measuredTp), loudnorm),
        'alimiter=level_in=$levelIn:limit=0.8414:level=0',
      );
    }
  });

  test('自定义参数里的目标照用，其余滤镜不动', () {
    final v = volume(-16, -1);
    expect(
      AudioNormalization.parse(
        v,
        'equalizer=f=100,loudnorm=i=-22:tp=0:linear=true,aresample=96000',
      ),
      'equalizer=f=100,alimiter=level_in=0.5012:limit=1.0000:level=0,aresample=96000',
    );
    // 没写的用接口给的
    expect(
      AudioNormalization.parse(v, 'loudnorm=LRA=7'),
      'alimiter=level_in=1.2589:limit=0.8913:level=0',
    );
    expect(AudioNormalization.parse(v, dynaudnorm), dynaudnorm);
  });

  test('接口没有给出响度时用备用的设置，是 loudnorm 时指定输出采样率', () async {
    for (final (config, param, inChain) in [
      ('0', '', 'equalizer=f=100'),
      ('1', dynaudnorm, 'equalizer=f=100,$dynaudnorm'),
      (
        loudnorm,
        '$loudnorm,aresample=48000',
        'equalizer=f=100,$loudnorm,aresample=48000',
      ),
    ]) {
      await GStorage.setting.put(SettingBoxKey.fallbackNormalization, config);
      expect(AudioNormalization.parse(null, loudnorm), param);
      expect(
        AudioNormalization.parse(null, 'equalizer=f=100,$loudnorm'),
        inChain,
      );
    }
    expect(
      AudioNormalization.parse(null, 'loudnorm'),
      'loudnorm,aresample=48000',
    );
  });
}
