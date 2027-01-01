import 'dart:async';

import 'package:PiliPlus/plugin/pl_player/utils/hdr_layer.dart';
import 'package:PiliPlus/plugin/pl_player/widgets/hdr_hole.dart';
import 'package:flutter/widgets.dart';
import 'package:media_kit_video/media_kit_video.dart';

// ignore: camel_case_types
typedef simpleVideo = SimpleVideo;

class SimpleVideo extends StatefulWidget {
  final VideoController controller;
  final double? aspectRatio;
  final FilterQuality filterQuality;

  /// 画面可能在界面下面单独的一层，见 [HdrLayer]
  final bool hasHole;

  const SimpleVideo({
    super.key,
    required this.controller,
    this.aspectRatio,
    this.filterQuality = FilterQuality.low,
    this.hasHole = false,
  });

  @override
  State<SimpleVideo> createState() => SimpleVideoState();
}

class SimpleVideoState extends State<SimpleVideo> {
  late double _devicePixelRatio;
  late bool _visible =
      widget.controller.player.state.width > 0 &&
      widget.controller.player.state.height > 0;

  /// 播放中画面大小变了时，Android 上 [VideoController.rect] 会先变成空的，等调整好才给出新的。
  /// 期间沿用之前的，不然会黑一下
  Rect? _rect;

  late final StreamSubscription<(int, int)> _subscription;

  @override
  void initState() {
    super.initState();
    // --------------------------------------------------
    // Do not show the video frame until width & height are available.
    // Since [ValueNotifier<Rect?>] inside [VideoController] only gets updated by the render loop (i.e. it will not fire when video's width & height are not available etc.), it's important to handle this separately here.
    _subscription = widget.controller.player.stream.size.listen((value) {
      final visible = value.$1 > 0 && value.$2 > 0;
      if (_visible != visible) {
        _visible = visible;
        // ignore: invalid_use_of_visible_for_testing_member, invalid_use_of_protected_member
        widget.controller.rect.notifyListeners();
      }
    });
  }

  @override
  void dispose() {
    _subscription.cancel();
    super.dispose();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
  }

  @override
  Widget build(BuildContext context) {
    final ctr = widget.controller;
    return ListenableBuilder(
      listenable: Listenable.merge([ctr.id, ctr.rect]),
      builder: (context, _) {
        final id = ctr.id.value;
        if (!_visible) {
          _rect = null;
        } else if (ctr.rect.value case final rect? when !rect.isEmpty) {
          _rect = rect;
        }
        if (_rect case final rect? when id != null) {
          return SizedBox(
            width: widget.aspectRatio == null
                ? rect.width / _devicePixelRatio
                : rect.height / _devicePixelRatio * widget.aspectRatio!,
            height: rect.height / _devicePixelRatio,
            // 输出到那一层时，纹理是透明的。互换时盖住它，到换成的画面出来为止
            child: Stack(
              fit: .expand,
              children: [
                if (widget.hasHole) const HdrHole(HdrLayer.moveTo),
                Texture(textureId: id, filterQuality: widget.filterQuality),
              ],
            ),
          );
        }
        return const SizedBox();
      },
    );
  }
}
