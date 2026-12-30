import 'dart:async';

import 'background_run_io.dart'
    if (dart.library.js_interop) 'background_run_web.dart' as impl;

/// Runs [computation] on a background Isolate on native platforms, or inline on Web.
Future<T> runInBackground<T>(FutureOr<T> Function() computation) =>
    impl.runInBackground(computation);
