import 'dart:async';
import 'dart:ffi';
import 'dart:isolate';

import '../../service/audio_engine/saturn_audio_core_ffi.dart';

String _evalInWorkerIsolate(int handleAddress, String code) {
  final ffi = SaturnAudioCoreFfi.tryLoad();
  if (ffi == null) {
    throw StateError('saturn_audio_core native library is unavailable');
  }
  return ffi.evalJs(Pointer<Void>.fromAddress(handleAddress), code);
}

/// Top-level helper so the closure passed to [Isolate.run] captures only
/// sendable primitives (`int` and `String`), never `this`.
Future<String> _runEvalInIsolate(int handleAddress, String code) {
  return Isolate.run(() => _evalInWorkerIsolate(handleAddress, code));
}

/// Embedded ES2023 JavaScript runtime backed by QuickJS-NG in `saturn_audio_core`.
///
/// Runs evaluation off the Flutter UI isolate via [Isolate.run] while keeping
/// the underlying QuickJS context persistent on its dedicated 8 MB-stack Rust
/// worker thread.
class PlatformJsRuntime {
  Pointer<Void>? _handle;
  Future<void> _tail = Future.value();
  bool _closed = false;

  Pointer<Void> _ensureHandle() {
    final existing = _handle;
    if (existing != null) return existing;
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null) {
      throw StateError('saturn_audio_core native library is unavailable');
    }
    final created = ffi.jsCreate();
    if (created == nullptr) {
      throw StateError('Failed to initialize embedded QuickJS-NG runtime');
    }
    _handle = created;
    return created;
  }

  Future<String> eval(String code) {
    final result = _tail.then((_) async {
      if (_closed) throw StateError('JavaScript runtime is closed');
      final handle = _ensureHandle();
      final address = handle.address;
      return _runEvalInIsolate(
        address,
        code,
      ).timeout(const Duration(seconds: 22));
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> reset() {
    final result = _tail.then((_) async {
      final handle = _handle;
      _handle = null;
      if (handle != null && handle != nullptr) {
        SaturnAudioCoreFfi.tryLoad()?.jsDestroy(handle);
      }
    });
    _tail = result.then<void>((_) {}, onError: (Object _, StackTrace _) {});
    return result;
  }

  Future<void> close() {
    _closed = true;
    return reset();
  }
}
