import 'package:universal_io/io.dart';

import 'package:material_ui/material_ui.dart';
import 'package:cached_network_image/cached_network_image.dart';
import 'package:file_picker/file_picker.dart';
import 'package:flutter_cache_manager/flutter_cache_manager.dart';
import 'toast.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:palette_generator_master/palette_generator_master.dart';
import '../translations.i18n.dart';
import '../utils/web_backend.dart';

/// `flutter_cache_manager` throws on non-200/304 responses without draining
/// `response.stream`, which leaves dart:io sockets stuck in `CLOSE-WAIT`
/// forever and can eventually exhaust the OS file descriptor limit (`EMFILE`).
class _DrainingHttpClient extends http.BaseClient {
  final http.Client _inner = http.Client();

  @override
  Future<http.StreamedResponse> send(http.BaseRequest request) async {
    final response = await _inner.send(request);
    if (response.statusCode != 200 && response.statusCode != 304) {
      await response.stream.drain<void>().catchError((_) {});
      return http.StreamedResponse(
        const Stream<List<int>>.empty(),
        response.statusCode,
        contentLength: 0,
        request: response.request,
        headers: response.headers,
        isRedirect: response.isRedirect,
        persistentConnection: response.persistentConnection,
        reasonPhrase: response.reasonPhrase,
      );
    }
    return response;
  }

  @override
  void close() => _inner.close();
}

final CacheManager saturnImageCacheManager = CacheManager(
  Config(
    DefaultCacheManager.key,
    fileService: HttpFileService(httpClient: _DrainingHttpClient()),
  ),
);

ImagesDatabase imagesDatabase = ImagesDatabase();

ImageProvider<Object> imageProviderForSource(String source) {
  final uri = Uri.tryParse(source);
  if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
    final resolved = kIsWeb ? WebBackend.proxyImageUrl(source) : source;
    return CachedNetworkImageProvider(
      resolved,
      cacheManager: saturnImageCacheManager,
    );
  }
  if (!kIsWeb && uri != null && uri.scheme == 'file') {
    return FileImage(File.fromUri(uri));
  }
  return AssetImage(source);
}

class ImagesDatabase {
  static const _paletteSize = Size(24, 24);
  final Map<String, Future<PaletteGeneratorMaster>> _paletteRequests = {};
  /*
  !!! Using the wrappers so i don't have to rewrite most of the code, because of migration to cached network image
  */

  void saveImage(String url) {
    CachedNetworkImageProvider(url, cacheManager: saturnImageCacheManager);
  }

  Future<PaletteGeneratorMaster> getPaletteGenerator(String url) {
    return _paletteRequests.putIfAbsent(url, () async {
      try {
        final palette = await PaletteGeneratorMaster.fromImageProvider(
          ResizeImage(
            imageProviderForSource(url),
            width: _paletteSize.width.toInt(),
            height: _paletteSize.height.toInt(),
          ),
          size: _paletteSize,
          maximumColorCount: 8,
          generateHarmony: false,
          timeout: const Duration(seconds: 6),
        );
        if (_paletteRequests.length > 256) {
          _paletteRequests.remove(_paletteRequests.keys.first);
        }
        return palette;
      } catch (_) {
        _paletteRequests.remove(url);
        rethrow;
      }
    });
  }

  Future<Color> getPrimaryColor(String url) async {
    PaletteGeneratorMaster paletteGenerator = await getPaletteGenerator(url);
    return paletteGenerator.colors.first;
  }

  Future<bool> isDark(String url) async {
    PaletteGeneratorMaster paletteGenerator = await getPaletteGenerator(url);
    return paletteGenerator.colors.first.computeLuminance() > 0.5
        ? false
        : true;
  }
}

class CachedImage extends StatefulWidget {
  final String url;
  final double? width;
  final double? height;
  final bool circular;
  final bool fullThumb;
  final bool rounded;
  final BoxFit? fit;
  final IconData? placeholderIcon;

  const CachedImage({
    super.key,
    required this.url,
    this.height,
    this.width,
    this.circular = false,
    this.fullThumb = false,
    this.rounded = false,
    this.fit,
    this.placeholderIcon,
  });

  @override
  _CachedImageState createState() => _CachedImageState();
}

class _CachedImageState extends State<CachedImage> {
  @override
  Widget build(BuildContext context) {
    if (widget.rounded) {
      return ClipRRect(
        borderRadius: BorderRadius.circular(8.0),
        child: CachedImage(
          url: widget.url,
          height: widget.height,
          width: widget.width,
          circular: false,
          rounded: false,
          fullThumb: widget.fullThumb,
          fit: widget.fit,
          placeholderIcon: widget.placeholderIcon,
        ),
      );
    }

    if (widget.circular) {
      return ClipOval(
        child: Container(
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: CachedImage(
            url: widget.url,
            height: widget.height,
            width: widget.width,
            circular: false,
            rounded: false,
            fullThumb: widget.fullThumb,
            fit: widget.fit,
            placeholderIcon: widget.placeholderIcon,
          ),
        ),
      );
    }

    final effectiveWidth = widget.width ?? widget.height;
    final effectiveHeight = widget.height ?? widget.width;
    final devicePixelRatio = MediaQuery.devicePixelRatioOf(context);
    int? decodeSize(double? logicalSize) {
      if (logicalSize == null || !logicalSize.isFinite || logicalSize <= 0) {
        return null;
      }
      // Decode at 2.0x physical width so wide 16:9 / 2:1 landscape covers
      // (e.g. YouTube / NeuroKaraoke banners) still have full 1:1 vertical
      // resolution after BoxFit.cover crops them into a square box.
      const oversampling = 2.0;
      return (logicalSize * devicePixelRatio * oversampling)
          .round()
          .clamp(1, 2048)
          .toInt();
    }

    // Decode to a single target dimension. Supplying both dimensions to the
    // image decoder can force non-square source art into the widget's box
    // before BoxFit.cover gets a chance to crop it, which visibly stretches
    // portrait and landscape covers in tiles and the player bar.
    final cacheWidth = decodeSize(effectiveWidth);

    const filterQuality = FilterQuality.high;

    Widget placeholder() {
      if (widget.placeholderIcon != null) {
        return Container(
          width: effectiveWidth,
          height: effectiveHeight,
          alignment: Alignment.center,
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: Icon(
            widget.placeholderIcon,
            size: effectiveWidth == null
                ? 24
                : (effectiveWidth * 0.56).clamp(18, 32),
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        );
      }
      return Image.asset(
        'assets/cover_thumb.jpg',
        width: effectiveWidth,
        height: effectiveHeight,
        fit: widget.fit ?? BoxFit.cover,
        filterQuality: filterQuality,
      );
    }

    final uri = Uri.tryParse(widget.url);
    if (uri?.scheme == 'file') {
      return Image.file(
        File.fromUri(uri!),
        width: effectiveWidth,
        height: effectiveHeight,
        cacheWidth: cacheWidth,
        fit: widget.fit ?? BoxFit.cover,
        filterQuality: filterQuality,
        errorBuilder: (context, error, stackTrace) => placeholder(),
      );
    }

    if (uri?.scheme != 'http' && uri?.scheme != 'https') {
      if (widget.url.isEmpty) {
        if (widget.fullThumb && widget.placeholderIcon == null) {
          return Image.asset(
            'assets/cover.jpg',
            width: effectiveWidth,
            height: effectiveHeight,
            fit: widget.fit ?? BoxFit.cover,
            filterQuality: filterQuality,
          );
        }
        return Container(
          width: effectiveWidth,
          height: effectiveHeight,
          color: Theme.of(context).colorScheme.surfaceContainerHighest,
          child: Icon(
            widget.placeholderIcon ?? Icons.music_note,
            size: widget.placeholderIcon != null && effectiveWidth != null
                ? (effectiveWidth * 0.56).clamp(18, 32)
                : null,
            color: Theme.of(context).colorScheme.onSurfaceVariant,
          ),
        );
      }
      return Image.asset(
        widget.url,
        width: effectiveWidth,
        height: effectiveHeight,
        fit: widget.fit ?? BoxFit.cover,
        filterQuality: filterQuality,
      );
    }

    return CachedNetworkImage(
      cacheManager: saturnImageCacheManager,
      imageUrl: kIsWeb ? WebBackend.proxyImageUrl(widget.url) : widget.url,
      width: effectiveWidth,
      height: effectiveHeight,
      memCacheWidth: cacheWidth,
      fit: widget.fit ?? BoxFit.cover,
      filterQuality: filterQuality,
      placeholder: (context, url) {
        if (widget.placeholderIcon != null) return placeholder();
        if (widget.fullThumb) {
          return Image.asset(
            'assets/cover.jpg',
            width: effectiveWidth,
            height: effectiveHeight,
          );
        }
        return Image.asset(
          'assets/cover_thumb.jpg',
          width: effectiveWidth,
          height: effectiveHeight,
        );
      },
      errorWidget: (context, url, error) => placeholder(),
    );
  }
}

class ZoomableImage extends StatefulWidget {
  final String url;
  final bool rounded;
  final double? width;
  final double? height;
  final bool? enabled;
  final String? caption;
  final String? downloadFileName;
  final BoxFit? fit;
  final bool circular;

  const ZoomableImage({
    super.key,
    required this.url,
    this.rounded = false,
    this.width,
    this.height,
    this.enabled = true,
    this.caption,
    this.downloadFileName,
    this.fit,
    this.circular = false,
  });

  @override
  _ZoomableImageState createState() => _ZoomableImageState();
}

class _ZoomableImageState extends State<ZoomableImage> {
  final TransformationController _transformationController =
      TransformationController();
  bool photoViewOpened = false;
  bool get enabled => widget.enabled ?? true;

  @override
  void initState() {
    super.initState();
    _transformationController.addListener(_onScaleChanged);
  }

  @override
  void dispose() {
    _transformationController.dispose();
    super.dispose();
  }

  void _onScaleChanged() {
    final scale = _transformationController.value.getMaxScaleOnAxis();
    if (scale < 0.7 && photoViewOpened) {
      photoViewOpened = false;
      if (mounted) {
        Navigator.pop(context);
      }
    }
  }

  String _safeFileName() {
    final name = (widget.downloadFileName ?? 'album_art')
        .replaceAll(RegExp(r'[\\/:*?"<>|]'), '_')
        .trim();
    return name.isEmpty ? 'album_art' : name;
  }

  String _extensionForSource() {
    final uri = Uri.tryParse(widget.url);
    final path = uri?.path ?? widget.url;
    final match = RegExp(r'\.([a-zA-Z0-9]+)$').firstMatch(path);
    final extension = match?.group(1)?.toLowerCase();
    if (extension == 'png' ||
        extension == 'webp' ||
        extension == 'gif' ||
        extension == 'jpeg' ||
        extension == 'jpg') {
      return extension == 'jpeg' ? 'jpg' : extension!;
    }
    return 'jpg';
  }

  Future<Uint8List> _loadImageBytes() async {
    final uri = Uri.tryParse(widget.url);
    if (uri != null && (uri.scheme == 'http' || uri.scheme == 'https')) {
      final response = await http.get(uri);
      if (response.statusCode < 200 || response.statusCode >= 300) {
        throw Exception('Image request failed with ${response.statusCode}');
      }
      return response.bodyBytes;
    }
    if (uri != null && uri.scheme == 'file') {
      return File.fromUri(uri).readAsBytes();
    }
    if (widget.url.isNotEmpty && await File(widget.url).exists()) {
      return File(widget.url).readAsBytes();
    }
    return (await rootBundle.load(widget.url)).buffer.asUint8List();
  }

  Future<void> _saveImage(BuildContext context) async {
    try {
      final bytes = await _loadImageBytes();
      final extension = _extensionForSource();
      final path = await FilePicker.saveFile(
        dialogTitle: 'Save album art'.i18n,
        fileName: '${_safeFileName()}.$extension',
        bytes: bytes,
      );
      if (!context.mounted || path == null) return;
      await Fluttertoast.showToast(msg: 'Album art saved'.i18n);
    } catch (error) {
      if (!context.mounted) return;
      await Fluttertoast.showToast(
        msg: '${'Could not save album art'.i18n}: $error',
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    Widget imageContent = Semantics(
      button: enabled,
      label: 'Album art'.i18n,
      child: CachedImage(
        url: widget.url,
        rounded: widget.rounded,
        width: widget.width,
        height: widget.height,
        fullThumb: true,
        fit: widget.fit,
        circular: widget.circular,
      ),
    );

    if (!enabled) {
      return imageContent;
    }

    return Material(
      color: Colors.transparent,
      shape: widget.circular ? const CircleBorder() : null,
      borderRadius: widget.circular
          ? null
          : widget.rounded
          ? BorderRadius.circular(8.0)
          : BorderRadius.zero,
      clipBehavior: Clip.antiAlias,
      child: InkWell(
        child: imageContent,
        onTap: () {
          // Reset scale before opening
          _transformationController.value = Matrix4.identity();

          showGeneralDialog(
            context: context,
            useRootNavigator: true,
            barrierDismissible: true,
            barrierLabel: 'Close'.i18n,
            barrierColor: const Color.fromARGB(0x90, 0, 0, 0),
            pageBuilder: (context, a, b) {
              photoViewOpened = true;
              return Stack(
                fit: StackFit.expand,
                children: [
                  GestureDetector(
                    onTap: () {
                      if (photoViewOpened) {
                        Navigator.pop(context);
                        photoViewOpened = false;
                      }
                    },
                    child: InteractiveViewer(
                      minScale: 0.1,
                      maxScale: 8.0,
                      transformationController: _transformationController,
                      child: Center(
                        child: GestureDetector(
                          onTap:
                              () {}, // Consume tap on image so it doesn't close
                          child: CachedImage(
                            url: widget.url,
                            fullThumb: true,
                            fit: BoxFit.contain,
                          ),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 16.0,
                    left: 16.0,
                    child: SafeArea(
                      child: Material(
                        color: Colors.transparent,
                        child: IconButton(
                          icon: const Icon(
                            Icons.download,
                            color: Colors.white,
                            size: 30,
                          ),
                          tooltip: 'Save album art'.i18n,
                          onPressed: () => _saveImage(context),
                        ),
                      ),
                    ),
                  ),
                  Positioned(
                    top: 16.0,
                    right: 16.0,
                    child: SafeArea(
                      child: Material(
                        color: Colors.transparent,
                        child: IconButton(
                          icon: const Icon(
                            Icons.close,
                            color: Colors.white,
                            size: 32,
                          ),
                          tooltip: 'Close'.i18n,
                          onPressed: () {
                            if (photoViewOpened) {
                              Navigator.pop(context);
                              photoViewOpened = false;
                            }
                          },
                        ),
                      ),
                    ),
                  ),
                  if (widget.caption != null)
                    Positioned(
                      top: 16.0,
                      left: 64.0,
                      right: 64.0,
                      child: SafeArea(
                        child: Center(
                          child: Material(
                            type: MaterialType.transparency,
                            child: Container(
                              padding: const EdgeInsets.symmetric(
                                horizontal: 16.0,
                                vertical: 8.0,
                              ),
                              decoration: BoxDecoration(
                                color: Colors.black.withValues(alpha: 0.5),
                                borderRadius: BorderRadius.circular(16.0),
                              ),
                              child: SelectableText(
                                widget.caption!,
                                textAlign: TextAlign.center,
                                style: const TextStyle(
                                  color: Colors.white,
                                  fontSize: 16.0,
                                  fontWeight: FontWeight.w600,
                                ),
                              ),
                            ),
                          ),
                        ),
                      ),
                    ),
                ],
              );
            },
          ).then((_) {
            photoViewOpened = false;
          });
        },
      ),
    );
  }
}
