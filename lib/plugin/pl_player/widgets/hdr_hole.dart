import 'dart:ui' as ui;

import 'package:flutter/rendering.dart';
import 'package:flutter/widgets.dart';

/// 界面上留空的地方，露出界面下面单独的一层画面，见 [HdrLayer]
class HdrHole extends LeafRenderObjectWidget {
  const HdrHole(this.onFrame, {super.key});

  /// 每一帧都告诉它留空的地方在哪里，单位是像素
  final ValueChanged<Rect> onFrame;

  @override
  RenderObject createRenderObject(BuildContext context) =>
      _RenderHdrHole(onFrame);

  @override
  void updateRenderObject(BuildContext context, _RenderHdrHole renderObject) {
    renderObject
      ..onFrame = onFrame
      ..markNeedsPaint();
  }
}

class _RenderHdrHole extends RenderBox {
  _RenderHdrHole(this.onFrame);

  ValueChanged<Rect> onFrame;

  @override
  bool get sizedByParent => true;

  @override
  bool get alwaysNeedsCompositing => true;

  @override
  Size computeDryLayout(BoxConstraints constraints) => constraints.biggest;

  @override
  void paint(PaintingContext context, Offset offset) {
    context.addLayer(_HdrHoleLayer(offset & size, onFrame));
  }
}

class _HdrHoleLayer extends Layer {
  _HdrHoleLayer(this.bounds, this.onFrame) {
    final recorder = ui.PictureRecorder();
    Canvas(recorder).drawRect(bounds, Paint()..blendMode = .clear);
    _picture = recorder.endRecording();
  }

  final Rect bounds;
  final ValueChanged<Rect> onFrame;
  late final ui.Picture _picture;

  /// 上层滚动、缩放时这里不会重画，每一帧都要看位置变了没有
  @override
  bool get alwaysNeedsAddToScene => true;

  @override
  void addToScene(ui.SceneBuilder builder) {
    // 缓存成图片的话，留空就没有用了
    builder.addPicture(.zero, _picture, willChangeHint: true);
    final transform = Matrix4.identity();
    _applyAncestors(this, transform);
    onFrame(MatrixUtils.transformRect(transform, bounds));
  }

  @override
  void dispose() {
    _picture.dispose();
    super.dispose();
  }

  /// 最上层把单位换成了像素
  static void _applyAncestors(Layer layer, Matrix4 transform) {
    final parent = layer.parent;
    if (parent == null) return;
    _applyAncestors(parent, transform);
    parent.applyTransform(layer, transform);
  }
}
