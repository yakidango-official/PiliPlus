import 'package:hooks/hooks.dart';
import 'package:native_toolchain_c/native_toolchain_c.dart';

/// 编译 src 里的 C 代码，随 App 打包。flutter 构建、运行、测试时自动执行
void main(List<String> args) => build(
  args,
  (input, output) => CBuilder.library(
    name: 'cdn_stream',
    assetName: 'services/cdn_source/cdn_stream.dart',
    sources: ['src/cdn_stream.c'],
  ).run(input: input, output: output),
);
