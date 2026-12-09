import 'package:flutter_test/flutter_test.dart';
import 'package:saturn/platform/youtube_music/js_runtime_bridge.dart';
import 'package:saturn/platform/youtube_music/youtube_music_javascript.dart';
import 'package:youtube_explode_dart/js_challenge.dart';

void main() {
  test('PlatformJsRuntime initializes and evaluates EJS modules cleanly', () async {
    final rt = PlatformJsRuntime();
    try {
      expect(await rt.eval('1 + 2'), '3');
      final modules = await EJSBuilder.getJSModules();
      expect(modules, isNotEmpty);
    } finally {
      await rt.close();
    }
  });

  test('YouTubeMusicSignatureSolver initializes EJS jsc in QuickJS-NG', () async {
    final solver = YouTubeMusicSignatureSolver();
    try {
      final res = await solver.executeJavaScript(
        'JSON.stringify({ ready: typeof jsc === "function", hasUrl: typeof URL === "function" })',
      );
      expect(res, '{"ready":true,"hasUrl":true}');
    } finally {
      solver.dispose();
    }
  });
}
