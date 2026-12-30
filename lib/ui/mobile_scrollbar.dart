import 'package:draggable_scrollbar/draggable_scrollbar.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:material_ui/material_ui.dart';
import 'package:silky_scroll/silky_scroll.dart';

import 'smooth_scroll_config.dart';

class MobileScrollbar extends StatelessWidget {
  final ScrollController controller;
  final Color backgroundColor;
  final BoxScrollView Function(
    ScrollController controller,
    ScrollPhysics? physics,
  )
  childBuilder;

  const MobileScrollbar({
    required this.controller,
    required this.backgroundColor,
    required this.childBuilder,
    super.key,
  });

  @override
  Widget build(BuildContext context) {
    final isDesktop =
        defaultTargetPlatform == TargetPlatform.macOS ||
        defaultTargetPlatform == TargetPlatform.windows ||
        defaultTargetPlatform == TargetPlatform.linux;
    if (isDesktop) {
      return SilkyScroll.fromConfig(
        config: silkyScrollConfig,
        controller: controller,
        builder: (context, smoothController, physics, _) =>
            childBuilder(smoothController, physics),
      );
    }

    return DraggableScrollbar(
      controller: controller,
      backgroundColor: backgroundColor,
      heightScrollThumb: 56,
      scrollbarTimeToFade: const Duration(milliseconds: 1200),
      scrollThumbBuilder: _buildBufferedScrollThumb,
      child: childBuilder(controller, null),
    );
  }
}

Widget _buildBufferedScrollThumb(
  Color backgroundColor,
  Animation<double> thumbAnimation,
  Animation<double> labelAnimation,
  double height, {
  Text? labelText,
  BoxConstraints? labelConstraints,
}) {
  // Keep the visible bar slim, but give touch input a much wider target.
  final touchTarget = Material(
    color: Colors.transparent,
    child: SizedBox(
      width: 44,
      height: height,
      child: Align(
        alignment: Alignment.centerRight,
        child: Material(
          color: backgroundColor,
          elevation: 4,
          borderRadius: BorderRadius.circular(7),
          child: SizedBox(width: 16, height: height - 8),
        ),
      ),
    ),
  );

  return DraggableScrollbar.buildScrollThumbAndLabel(
    scrollThumb: touchTarget,
    backgroundColor: backgroundColor,
    thumbAnimation: thumbAnimation,
    labelAnimation: labelAnimation,
    labelText: labelText,
    labelConstraints: labelConstraints,
    alwaysVisibleScrollThumb: false,
  );
}
