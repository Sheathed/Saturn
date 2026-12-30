import 'package:material_ui/material_ui.dart';
import 'cached_image.dart';

class MosaicImage extends StatelessWidget {
  final List<String> urls;
  final List<String?>? captions;
  final double? width;
  final double? height;
  final bool rounded;
  final bool circular;

  final bool zoomOnTap;
  final String? caption;

  const MosaicImage({
    super.key,
    required this.urls,
    this.captions,
    this.width,
    this.height,
    this.rounded = false,
    this.circular = false,
    this.zoomOnTap = false,
    this.caption,
  });

  @override
  Widget build(BuildContext context) {
    String? captionAt(int index) =>
        captions != null && index < captions!.length ? captions![index] : caption;

    if (urls.isEmpty) {
      return ZoomableImage(
        url: '', // This will trigger the fallback placeholder in CachedImage
        width: width,
        height: height,
        rounded: rounded,
        circular: circular,
        enabled: zoomOnTap,
        caption: captionAt(0),
      );
    }

    if (urls.length == 1) {
      return ZoomableImage(
        url: urls.first,
        width: width,
        height: height,
        rounded: rounded,
        circular: circular,
        enabled: zoomOnTap,
        caption: captionAt(0),
      );
    }

    final displayUrls = urls.take(4).toList();

    Widget buildTile(int index, double? tileWidth, double? tileHeight) {
      return ZoomableImage(
        url: displayUrls[index],
        width: tileWidth,
        height: tileHeight,
        rounded: false,
        circular: false,
        fit: BoxFit.cover,
        enabled: zoomOnTap,
        caption: captionAt(index),
      );
    }

    Widget buildGrid(double? resolvedWidth, double? resolvedHeight) {
      // Pass finite quadrant sizes so CachedImage can set memCacheWidth
      // instead of decoding 4 full-resolution images per mosaic.
      final halfW =
          resolvedWidth != null && resolvedWidth.isFinite && resolvedWidth > 0
              ? resolvedWidth / 2
              : null;
      final halfH =
          resolvedHeight != null && resolvedHeight.isFinite && resolvedHeight > 0
              ? resolvedHeight / 2
              : null;
      final fullW =
          resolvedWidth != null && resolvedWidth.isFinite && resolvedWidth > 0
              ? resolvedWidth
              : null;
      final fullH =
          resolvedHeight != null && resolvedHeight.isFinite && resolvedHeight > 0
              ? resolvedHeight
              : null;

      if (displayUrls.length == 2) {
        return Row(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(child: buildTile(0, halfW, fullH)),
            Expanded(child: buildTile(1, halfW, fullH)),
          ],
        );
      }
      if (displayUrls.length == 3) {
        return Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Expanded(
              child: Row(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  Expanded(child: buildTile(0, halfW, halfH)),
                  Expanded(child: buildTile(1, halfW, halfH)),
                ],
              ),
            ),
            Expanded(child: buildTile(2, fullW, halfH)),
          ],
        );
      }
      return Column(
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: buildTile(0, halfW, halfH)),
                Expanded(child: buildTile(1, halfW, halfH)),
              ],
            ),
          ),
          Expanded(
            child: Row(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Expanded(child: buildTile(2, halfW, halfH)),
                Expanded(child: buildTile(3, halfW, halfH)),
              ],
            ),
          ),
        ],
      );
    }

    final hasFiniteSize =
        width != null && width!.isFinite && height != null && height!.isFinite;

    Widget grid = hasFiniteSize
        ? SizedBox(
            width: width,
            height: height,
            child: buildGrid(width, height),
          )
        : LayoutBuilder(
            builder: (context, constraints) {
              final w = width != null && width!.isFinite
                  ? width
                  : (constraints.maxWidth.isFinite
                        ? constraints.maxWidth
                        : null);
              final h = height != null && height!.isFinite
                  ? height
                  : (constraints.maxHeight.isFinite
                        ? constraints.maxHeight
                        : w);
              return SizedBox(
                width: width,
                height: height,
                child: buildGrid(w, h),
              );
            },
          );

    if (rounded) {
      grid = ClipRRect(
        borderRadius: BorderRadius.circular(8.0),
        child: grid,
      );
    } else if (circular) {
      grid = ClipOval(
        child: Container(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: grid,
        ),
      );
    }

    return RepaintBoundary(child: grid);
  }
}
