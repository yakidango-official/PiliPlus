import 'dart:typed_data';

import 'package:PiliPlus/plugin/pl_player/widgets/hdr_hole.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  /// 界面是 400x800，每个单位 2 个像素
  Future<void> pump(WidgetTester tester, Widget child) {
    tester.view
      ..physicalSize = const Size(800, 1600)
      ..devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    return tester.pumpWidget(
      Directionality(textDirection: .ltr, child: child),
    );
  }

  testWidgets('留空的地方是透明的，盖在上面的照常显示', (tester) async {
    final key = GlobalKey();
    await pump(
      tester,
      RepaintBoundary(
        key: key,
        child: ColoredBox(
          color: const Color(0xFF00FF00),
          child: Padding(
            padding: const EdgeInsets.only(top: 100, bottom: 500),
            child: Stack(
              children: [
                Positioned.fill(child: HdrHole((_) {})),
                const SizedBox(
                  width: 50,
                  height: 50,
                  child: ColoredBox(color: Color(0xFFFF0000)),
                ),
              ],
            ),
          ),
        ),
      ),
    );
    final pixels = (await tester.runAsync(() async {
      final boundary =
          key.currentContext!.findRenderObject()! as RenderRepaintBoundary;
      final image = await boundary.toImage();
      final data = await image.toByteData();
      image.dispose();
      return data;
    }))!;
    int at(int x, int y) => pixels.getUint32((y * 400 + x) * 4, Endian.big);
    expect(at(200, 50), 0x00FF00FF);
    expect(at(200, 200), 0);
    expect(at(25, 125), 0xFF0000FF);
    expect(at(200, 400), 0x00FF00FF);
  });

  testWidgets('位置是屏幕上的像素', (tester) async {
    Rect? bounds;
    await pump(
      tester,
      Align(
        alignment: .topLeft,
        child: Padding(
          padding: const EdgeInsets.only(left: 10, top: 20),
          child: Transform.scale(
            scale: 1.5,
            alignment: .topLeft,
            child: SizedBox(
              width: 160,
              height: 90,
              child: HdrHole((e) => bounds = e),
            ),
          ),
        ),
      ),
    );
    expect(bounds, const Rect.fromLTWH(20, 40, 480, 270));
  });

  testWidgets('上层滚动后，不用重画也跟着移动', (tester) async {
    Rect? bounds;
    final controller = ScrollController();
    addTearDown(controller.dispose);
    await pump(
      tester,
      SingleChildScrollView(
        controller: controller,
        child: Column(
          children: [
            SizedBox(
              height: 200,
              child: RepaintBoundary(child: HdrHole((e) => bounds = e)),
            ),
            const SizedBox(height: 2000),
          ],
        ),
      ),
    );
    expect(bounds, const Rect.fromLTWH(0, 0, 800, 400));

    controller.jumpTo(50);
    await tester.pump();
    expect(bounds, const Rect.fromLTWH(0, -100, 800, 400));
  });
}
