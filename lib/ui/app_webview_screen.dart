import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:universal_io/io.dart';

import 'package:material_ui/material_ui.dart';
import 'package:webview_all/webview_all.dart';

import '../translations.i18n.dart';

const _linuxWebViewChannel = MethodChannel('s.s.saturn/webview_proxy');

bool get _isLinuxWayland =>
    !kIsWeb &&
    Platform.isLinux &&
    (Platform.environment['WAYLAND_DISPLAY']?.isNotEmpty ?? false) &&
    Platform.environment['GDK_BACKEND'] != 'x11';

/// Opens a WebView either inside its own screen on mobile (Android/iOS)
/// or inside a centered Dialog on desktop platforms (Linux/Windows/macOS).
///
/// Both presentation modes provide an [AppBar] with the [serviceName],
/// a back button, optional actions, and display the WebView within a [SafeArea].
Future<T?> openAppWebView<T>({
  required BuildContext context,
  required String serviceName,
  Widget? child,
  WebViewController? controller,
  List<Widget>? actions,
  Widget? bottomBar,
  bool barrierDismissible = true,
}) async {
  if (kIsWeb) return null;

  assert(
    child != null || controller != null,
    'Either child or controller must be provided to openAppWebView',
  );

  final webViewWidget = child ?? WebViewWidget(controller: controller!);
  final isDesktop = Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  if (_isLinuxWayland) {
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (dialogContext) => _WaylandWebViewHostDialog(
        serviceName: serviceName,
        child: webViewWidget,
      ),
    );
  }

  if (isDesktop) {
    return showDialog<T>(
      context: context,
      barrierDismissible: barrierDismissible,
      builder: (dialogContext) => AppWebViewDialog(
        serviceName: serviceName,
        actions: actions,
        bottomBar: bottomBar,
        child: webViewWidget,
      ),
    );
  } else {
    return Navigator.of(context).push<T>(
      MaterialPageRoute(
        builder: (routeContext) => AppWebViewScreen(
          serviceName: serviceName,
          actions: actions,
          bottomBar: bottomBar,
          child: webViewWidget,
        ),
      ),
    );
  }
}

/// A full-screen view hosting a WebView with an AppBar (service name, back button)
/// and a SafeArea body container.
class AppWebViewScreen extends StatelessWidget {
  const AppWebViewScreen({
    required this.serviceName,
    required this.child,
    this.actions,
    this.bottomBar,
    super.key,
  });

  final String serviceName;
  final Widget child;
  final List<Widget>? actions;
  final Widget? bottomBar;

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        leading: IconButton(
          icon: const Icon(Icons.arrow_back),
          tooltip: 'Back'.i18n,
          onPressed: () => Navigator.of(context).pop(),
        ),
        title: Text(
          serviceName,
          style: const TextStyle(fontWeight: FontWeight.bold),
        ),
        actions: actions,
      ),
      body: SafeArea(
        child: child,
      ),
      bottomNavigationBar: bottomBar,
    );
  }
}

/// A desktop dialog hosting a WebView with an AppBar (service name, back button)
/// and a SafeArea body container.
class AppWebViewDialog extends StatelessWidget {
  const AppWebViewDialog({
    required this.serviceName,
    required this.child,
    this.actions,
    this.bottomBar,
    super.key,
  });

  final String serviceName;
  final Widget child;
  final List<Widget>? actions;
  final Widget? bottomBar;

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final size = MediaQuery.sizeOf(context);
    final width = (size.width * 0.85).clamp(360.0, 920.0).toDouble();
    final height = (size.height * 0.85).clamp(420.0, 780.0).toDouble();

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      shadowColor: Colors.transparent,
      clipBehavior: Clip.none,
      shape: const RoundedRectangleBorder(
        borderRadius: BorderRadius.zero,
      ),
      insetPadding: const EdgeInsets.symmetric(horizontal: 20, vertical: 20),
      child: ConstrainedBox(
        constraints: BoxConstraints(
          maxWidth: width,
          maxHeight: height,
        ),
        child: Container(
          width: width,
          height: height,
          decoration: BoxDecoration(
            color: theme.scaffoldBackgroundColor,
            borderRadius: BorderRadius.circular(16.0),
            border: Border.all(
              color: theme.colorScheme.outlineVariant.withValues(alpha: 0.5),
              width: 1.0,
            ),
            boxShadow: [
              BoxShadow(
                color: Colors.black.withValues(alpha: 0.35),
                blurRadius: 20,
                offset: const Offset(0, 8),
              ),
            ],
          ),
          child: Scaffold(
            backgroundColor: Colors.transparent,
            appBar: AppBar(
              backgroundColor: Colors.transparent,
              elevation: 0,
              leading: IconButton(
                icon: const Icon(Icons.arrow_back),
                tooltip: 'Back'.i18n,
                onPressed: () => Navigator.of(context).pop(),
              ),
              title: Text(
                serviceName,
                style: const TextStyle(fontWeight: FontWeight.bold),
              ),
              actions: actions,
            ),
            body: SafeArea(
              child: Padding(
                padding: const EdgeInsets.all(10.0),
                child: child,
              ),
            ),
            bottomNavigationBar: bottomBar,
          ),
        ),
      ),
    );
  }
}

/// On Linux Wayland, the native WebKitGTK WebView is hosted in a modal
/// transient GtkWindow so Flutter's wl_subsurface cannot obscure it. Keep a
/// transparent host box mounted so webview_all_linux sizes and owns the
/// WebView lifecycle without showing a duplicate empty dialog behind it.
class _WaylandWebViewHostDialog extends StatefulWidget {
  const _WaylandWebViewHostDialog({
    required this.serviceName,
    required this.child,
  });

  final String serviceName;
  final Widget child;

  @override
  State<_WaylandWebViewHostDialog> createState() =>
      _WaylandWebViewHostDialogState();
}

class _WaylandWebViewHostDialogState extends State<_WaylandWebViewHostDialog> {
  @override
  void initState() {
    super.initState();
    unawaited(
      _linuxWebViewChannel
          .invokeMethod('setWaylandWebViewTitle', {'title': widget.serviceName})
          .catchError((_) {}),
    );
    _linuxWebViewChannel.setMethodCallHandler((call) async {
      if (call.method == 'onWaylandWebViewClosed' && mounted) {
        Navigator.of(context).maybePop();
      }
      return null;
    });
  }

  @override
  void dispose() {
    _linuxWebViewChannel.setMethodCallHandler(null);
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final size = MediaQuery.sizeOf(context);
    final width = (size.width * 0.80).clamp(480.0, 860.0).toDouble();
    final height = (size.height * 0.82).clamp(480.0, 680.0).toDouble();

    return Dialog(
      backgroundColor: Colors.transparent,
      elevation: 0,
      shadowColor: Colors.transparent,
      surfaceTintColor: Colors.transparent,
      insetPadding: EdgeInsets.zero,
      child: Opacity(
        opacity: 0.0,
        child: SizedBox(width: width, height: height, child: widget.child),
      ),
    );
  }
}
