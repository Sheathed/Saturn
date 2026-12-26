import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:ffi/ffi.dart';

/// Native C struct matching `SaturnEngineStateC` in `native/saturn_audio_core/src/lib.rs`.
final class SaturnEngineStateC extends Struct {
  @Uint32()
  external int processingState;

  @Uint8()
  external int playing;

  @Uint64()
  external int positionMs;

  @Uint64()
  external int bufferedMs;

  @Uint64()
  external int durationMs;

  @Uint32()
  external int sampleRate;

  @Uint64()
  external int trackCompletedSeq;

  @Uint64()
  external int nextTransitionSeq;

  @Uint64()
  external int errorSeq;
}

/// Native C struct matching `SaturnOsControlEventC` in `native/saturn_audio_core/src/lib.rs`.
final class SaturnOsControlEventC extends Struct {
  @Uint32()
  external int code;

  @Int64()
  external int seekMs;
}

/// Direct `dart:ffi` loader & bindings for `saturn_audio_core`.
class SaturnAudioCoreFfi {
  static SaturnAudioCoreFfi? _instance;
  static bool _loadAttempted = false;

  final DynamicLibrary _lib;

  void Function(Pointer<Void>, int)? setVisualizerActive;

  // Engine lifecycle
  late final Pointer<Void> Function() engineCreate;
  late final void Function(Pointer<Void>) engineDestroy;

  // OS media controls (souvlaki)
  late final int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)
      osControlsInit;
  late final void Function(
    Pointer<Void>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    int,
  ) osControlsSetMetadata;
  late final void Function(Pointer<Void>, int, int) osControlsSetPlayback;
  late final void Function(Pointer<Void>, int, int, double) osControlsSetModes;
  late final int Function(Pointer<Void>, Pointer<SaturnOsControlEventC>)
      osControlsPollEvent;

  // Playback & deck control
  late final int Function(
    Pointer<Void>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Uint8>,
    int,
    double,
    int,
    int,
    int,
    int,
  ) setTrack;
  late final int Function(
    Pointer<Void>,
    Pointer<Utf8>,
    Pointer<Utf8>,
    Pointer<Uint8>,
    int,
    double,
    int,
    int,
  ) setNextTrack;
  late final void Function(Pointer<Void>) play;
  late final void Function(Pointer<Void>) pause;
  late final void Function(Pointer<Void>) stop;
  late final void Function(Pointer<Void>, int) seekMs;
  late final void Function(Pointer<Void>, double) setVolume;
  late final void Function(Pointer<Void>, double) setSpeed;

  // DSP & exclusive mode
  late final void Function(Pointer<Void>, double) setCrossfadeSec;
  late final void Function(Pointer<Void>, int, double) setNormalization;
  late final void Function(Pointer<Void>, double, int) setActiveTrackLoudness;
  late final void Function(Pointer<Void>, int, Pointer<Float>, int)
      setEqualizer;
  late final int Function(Pointer<Void>, int) setExclusiveMode;
  late final void Function(Pointer<Void>, int) setBitPerfectMode;
  late final int Function(Pointer<Utf8>, int) listOutputDevices;
  late final int Function(Pointer<Void>, Pointer<Utf8>) setOutputDevice;
  late final int Function(Pointer<Void>) isExclusiveActive;

  // State & visualizer
  late final int Function(Pointer<Void>, Pointer<SaturnEngineStateC>) getState;
  late final Pointer<Utf8> Function(Pointer<Void>) getLastError;
  late final int Function(Pointer<Void>, Pointer<Float>, int)
      getVisualizerBands;

  // Native Blowfish-CBC stripe decryptor
  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
    int,
    Pointer<Uint8>,
  ) blowfishStripeDecryptChunk;
  late final int Function(
    Pointer<Uint8>,
    int,
    Pointer<Utf8>,
    Pointer<Utf8>,
  ) blowfishStripeDecryptFile;

  // Native Desktop Discord IPC
  late final int Function(Pointer<Utf8>) discordConnect;
  late final int Function() discordIsConnected;
  late final int Function(Pointer<Utf8>) discordSetActivity;
  late final int Function() discordClearActivity;
  late final void Function() discordDisconnect;
  int Function(Pointer<Utf8>, int)? discordPollJoinSecret;
  int Function(Pointer<Utf8>, int)? discordPollJoinRequest;
  int Function(Pointer<Utf8>)? discordSendJoinInvite;
  int Function(Pointer<Utf8>)? discordCloseJoinRequest;

  // Embedded QuickJS-NG JavaScript runtime
  late final Pointer<Void> Function() jsCreate;
  late final int Function(
    Pointer<Void>,
    Pointer<Utf8>,
    Pointer<Pointer<Utf8>>,
    Pointer<Pointer<Utf8>>,
  ) jsEval;
  late final void Function(Pointer<Utf8>) jsFreeString;
  late final void Function(Pointer<Void>) jsDestroy;
  late final void Function(Pointer<Utf8>)? setHttpProxy;
  void Function(Pointer<Utf8>)? setRelayBypassHost;

  // Native desktop microphone & loopback capture (16 kHz mono s16le PCM via cpal)
  int Function()? micStart;
  int Function(Pointer<Utf8>, int)? micStartDevice;
  int Function(Pointer<Utf8>, int)? micListDevices;
  double Function()? micGetAmplitude;
  int Function(Pointer<Uint8>, int)? micSnapshot;
  int Function()? micStop;
  void Function()? micClear;

  SaturnAudioCoreFfi._(this._lib) {
    engineCreate = _lib
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'saturn_engine_create',
        );
    engineDestroy = _lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('saturn_engine_destroy');

    osControlsInit = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>),
          int Function(Pointer<Void>, Pointer<Utf8>, Pointer<Utf8>)
        >('saturn_engine_os_controls_init');
    osControlsSetMetadata = _lib
        .lookupFunction<
          Void Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Uint64,
          ),
          void Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            int,
          )
        >('saturn_engine_os_controls_set_metadata');
    osControlsSetPlayback = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint8, Uint64),
          void Function(Pointer<Void>, int, int)
        >('saturn_engine_os_controls_set_playback');
    osControlsSetModes = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint8, Uint32, Double),
          void Function(Pointer<Void>, int, int, double)
        >('saturn_engine_os_controls_set_modes');
    osControlsPollEvent = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<SaturnOsControlEventC>),
          int Function(Pointer<Void>, Pointer<SaturnOsControlEventC>)
        >('saturn_engine_os_controls_poll_event');

    setTrack = _lib
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Uint8>,
            IntPtr,
            Float,
            Uint8,
            Uint64,
            Uint8,
            Uint8,
          ),
          int Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Uint8>,
            int,
            double,
            int,
            int,
            int,
            int,
          )
        >('saturn_engine_set_track');
    setNextTrack = _lib
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Uint8>,
            IntPtr,
            Float,
            Uint8,
            Uint8,
          ),
          int Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Utf8>,
            Pointer<Uint8>,
            int,
            double,
            int,
            int,
          )
        >('saturn_engine_set_next_track');
    play = _lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('saturn_engine_play');
    pause = _lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('saturn_engine_pause');
    stop = _lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('saturn_engine_stop');
    seekMs = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint64),
          void Function(Pointer<Void>, int)
        >('saturn_engine_seek_ms');
    setVolume = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Float),
          void Function(Pointer<Void>, double)
        >('saturn_engine_set_volume');
    setSpeed = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Float),
          void Function(Pointer<Void>, double)
        >('saturn_engine_set_speed');

    setCrossfadeSec = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Float),
          void Function(Pointer<Void>, double)
        >('saturn_engine_set_crossfade_sec');
    setNormalization = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint8, Float),
          void Function(Pointer<Void>, int, double)
        >('saturn_engine_set_normalization');
    setActiveTrackLoudness = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Float, Uint8),
          void Function(Pointer<Void>, double, int)
        >('saturn_engine_set_active_track_loudness');
    setEqualizer = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint8, Pointer<Float>, IntPtr),
          void Function(Pointer<Void>, int, Pointer<Float>, int)
        >('saturn_engine_set_equalizer');
    setExclusiveMode = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Uint8),
          int Function(Pointer<Void>, int)
        >('saturn_engine_set_exclusive_mode');
    setBitPerfectMode = _lib
        .lookupFunction<
          Void Function(Pointer<Void>, Uint8),
          void Function(Pointer<Void>, int)
        >('saturn_engine_set_bit_perfect_mode');
    listOutputDevices = _lib
        .lookupFunction<
          IntPtr Function(Pointer<Utf8>, IntPtr),
          int Function(Pointer<Utf8>, int)
        >('saturn_engine_list_output_devices');
    setOutputDevice = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Utf8>),
          int Function(Pointer<Void>, Pointer<Utf8>)
        >('saturn_engine_set_output_device');
    isExclusiveActive = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>),
          int Function(Pointer<Void>)
        >('saturn_engine_is_exclusive_active');

    getState = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<SaturnEngineStateC>),
          int Function(Pointer<Void>, Pointer<SaturnEngineStateC>)
        >('saturn_engine_get_state');
    getLastError = _lib
        .lookupFunction<
          Pointer<Utf8> Function(Pointer<Void>),
          Pointer<Utf8> Function(Pointer<Void>)
        >('saturn_engine_get_last_error');
    if (_lib.providesSymbol('saturn_engine_set_visualizer_active')) {
      setVisualizerActive = _lib.lookupFunction<
          Void Function(Pointer<Void>, Uint8),
          void Function(Pointer<Void>, int)
        >('saturn_engine_set_visualizer_active');
    }
    getVisualizerBands = _lib
        .lookupFunction<
          Int32 Function(Pointer<Void>, Pointer<Float>, IntPtr),
          int Function(Pointer<Void>, Pointer<Float>, int)
        >('saturn_engine_get_visualizer_bands');

    blowfishStripeDecryptChunk = _lib
        .lookupFunction<
          Int32 Function(
            Pointer<Uint8>,
            IntPtr,
            Pointer<Uint8>,
            IntPtr,
            Pointer<Uint8>,
          ),
          int Function(Pointer<Uint8>, int, Pointer<Uint8>, int, Pointer<Uint8>)
        >('saturn_blowfish_stripe_decrypt_chunk');
    blowfishStripeDecryptFile = _lib
        .lookupFunction<
          Int32 Function(
            Pointer<Uint8>,
            IntPtr,
            Pointer<Utf8>,
            Pointer<Utf8>,
          ),
          int Function(Pointer<Uint8>, int, Pointer<Utf8>, Pointer<Utf8>)
        >('saturn_blowfish_stripe_decrypt_file');

    discordConnect = _lib
        .lookupFunction<
          Int32 Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)
        >('saturn_discord_connect');
    discordIsConnected = _lib.lookupFunction<Int32 Function(), int Function()>(
      'saturn_discord_is_connected',
    );
    discordSetActivity = _lib
        .lookupFunction<
          Int32 Function(Pointer<Utf8>),
          int Function(Pointer<Utf8>)
        >('saturn_discord_set_activity');
    discordClearActivity = _lib
        .lookupFunction<Int32 Function(), int Function()>(
          'saturn_discord_clear_activity',
        );
    discordDisconnect = _lib.lookupFunction<Void Function(), void Function()>(
      'saturn_discord_disconnect',
    );
    if (_lib.providesSymbol('saturn_discord_poll_join_secret')) {
      discordPollJoinSecret = _lib.lookupFunction<
        IntPtr Function(Pointer<Utf8>, IntPtr),
        int Function(Pointer<Utf8>, int)
      >('saturn_discord_poll_join_secret');
    }
    if (_lib.providesSymbol('saturn_discord_poll_join_request')) {
      discordPollJoinRequest = _lib.lookupFunction<
        IntPtr Function(Pointer<Utf8>, IntPtr),
        int Function(Pointer<Utf8>, int)
      >('saturn_discord_poll_join_request');
    }
    if (_lib.providesSymbol('saturn_discord_send_join_invite')) {
      discordSendJoinInvite = _lib.lookupFunction<
        Int32 Function(Pointer<Utf8>),
        int Function(Pointer<Utf8>)
      >('saturn_discord_send_join_invite');
    }
    if (_lib.providesSymbol('saturn_discord_close_join_request')) {
      discordCloseJoinRequest = _lib.lookupFunction<
        Int32 Function(Pointer<Utf8>),
        int Function(Pointer<Utf8>)
      >('saturn_discord_close_join_request');
    }

    jsCreate = _lib
        .lookupFunction<Pointer<Void> Function(), Pointer<Void> Function()>(
          'saturn_js_create',
        );
    jsEval = _lib
        .lookupFunction<
          Int32 Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Pointer<Utf8>>,
            Pointer<Pointer<Utf8>>,
          ),
          int Function(
            Pointer<Void>,
            Pointer<Utf8>,
            Pointer<Pointer<Utf8>>,
            Pointer<Pointer<Utf8>>,
          )
        >('saturn_js_eval');
    jsFreeString = _lib
        .lookupFunction<
          Void Function(Pointer<Utf8>),
          void Function(Pointer<Utf8>)
        >('saturn_js_free_string');
    jsDestroy = _lib
        .lookupFunction<
          Void Function(Pointer<Void>),
          void Function(Pointer<Void>)
        >('saturn_js_destroy');
    if (_lib.providesSymbol('saturn_set_relay_bypass_host')) {
      setRelayBypassHost = _lib.lookupFunction<Void Function(Pointer<Utf8>), void Function(Pointer<Utf8>)>('saturn_set_relay_bypass_host');
    }
    try {
      setHttpProxy = _lib
          .lookupFunction<
            Void Function(Pointer<Utf8>),
            void Function(Pointer<Utf8>)
          >('saturn_set_http_proxy');
    } catch (_) {
      setHttpProxy = null;
    }
    if (_lib.providesSymbol('saturn_mic_start') &&
        _lib.providesSymbol('saturn_mic_get_amplitude') &&
        _lib.providesSymbol('saturn_mic_snapshot') &&
        _lib.providesSymbol('saturn_mic_stop') &&
        _lib.providesSymbol('saturn_mic_clear')) {
      micStart = _lib.lookupFunction<Int32 Function(), int Function()>(
        'saturn_mic_start',
      );
      micGetAmplitude = _lib.lookupFunction<Float Function(), double Function()>(
        'saturn_mic_get_amplitude',
      );
      micSnapshot = _lib.lookupFunction<
        IntPtr Function(Pointer<Uint8>, IntPtr),
        int Function(Pointer<Uint8>, int)
      >('saturn_mic_snapshot');
      micStop = _lib.lookupFunction<IntPtr Function(), int Function()>(
        'saturn_mic_stop',
      );
      micClear = _lib.lookupFunction<Void Function(), void Function()>(
        'saturn_mic_clear',
      );
      if (_lib.providesSymbol('saturn_mic_start_device')) {
        micStartDevice = _lib.lookupFunction<
          Int32 Function(Pointer<Utf8>, Uint8),
          int Function(Pointer<Utf8>, int)
        >('saturn_mic_start_device');
      }
      if (_lib.providesSymbol('saturn_mic_list_devices')) {
        micListDevices = _lib.lookupFunction<
          IntPtr Function(Pointer<Utf8>, IntPtr),
          int Function(Pointer<Utf8>, int)
        >('saturn_mic_list_devices');
      }
    }
  }

  /// Try to load `saturn_audio_core` dynamically. Returns `null` if the native
  /// library is not present (e.g. in pure Dart unit tests).
  static SaturnAudioCoreFfi? tryLoad() {
    if (_instance != null) return _instance;
    if (_loadAttempted) return null;
    _loadAttempted = true;

    // On iOS, libsaturn_audio_core.a is linked statically into the app binary.
    if (Platform.isIOS) {
      try {
        final lib = DynamicLibrary.process();
        _instance = SaturnAudioCoreFfi._(lib);
        return _instance;
      } catch (_) {
        return null;
      }
    }

    final candidates = _librarySearchPaths();
    final errors = <String>[];
    for (final path in candidates) {
      try {
        final lib = DynamicLibrary.open(path);
        _instance = SaturnAudioCoreFfi._(lib);
        return _instance;
      } catch (e) {
        errors.add('$path: $e');
      }
    }
    if (Platform.isAndroid) {
      try {
        final lib = DynamicLibrary.process();
        _instance = SaturnAudioCoreFfi._(lib);
        return _instance;
      } catch (e) {
        errors.add('DynamicLibrary.process(): $e');
      }
    }
    if (errors.isNotEmpty) {
      // ignore: avoid_print
      print('SaturnAudioCoreFfi.tryLoad failed: ${errors.join(' | ')}');
    }
    return null;
  }

  static List<String> _librarySearchPaths() {
    if (Platform.isLinux) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      return [
        '$exeDir/lib/libsaturn_audio_core.so',
        'libsaturn_audio_core.so',
        'native/saturn_audio_core/target/release/libsaturn_audio_core.so',
        'native/saturn_audio_core/target/debug/libsaturn_audio_core.so',
      ];
    }
    if (Platform.isWindows) {
      final exeDir = File(Platform.resolvedExecutable).parent.path;
      return [
        '$exeDir\\saturn_audio_core.dll',
        'saturn_audio_core.dll',
        'native\\saturn_audio_core\\target\\release\\saturn_audio_core.dll',
      ];
    }
    if (Platform.isMacOS) {
      return [
        'libsaturn_audio_core.dylib',
        'native/saturn_audio_core/target/release/libsaturn_audio_core.dylib',
      ];
    }
    if (Platform.isAndroid) {
      return ['libsaturn_audio_core.so'];
    }
    return const [];
  }

  /// High-level helper to decrypt a 2048-byte Blowfish-CBC stripe in native Rust.
  Uint8List decryptBlowfishStripe(List<int> key, List<int> data) {
    final keyPtr = calloc<Uint8>(key.length);
    final dataPtr = calloc<Uint8>(data.length);
    final outPtr = calloc<Uint8>(data.length);
    try {
      keyPtr.asTypedList(key.length).setAll(0, key);
      dataPtr.asTypedList(data.length).setAll(0, data);
      final ok = blowfishStripeDecryptChunk(
        keyPtr,
        key.length,
        dataPtr,
        data.length,
        outPtr,
      );
      if (ok == 0) {
        throw StateError('Native Rust Blowfish stripe decryption failed');
      }
      return Uint8List.fromList(outPtr.asTypedList(data.length));
    } finally {
      calloc.free(keyPtr);
      calloc.free(dataPtr);
      calloc.free(outPtr);
    }
  }

  /// High-level helper to decrypt an entire Blowfish-stripe-encrypted file in native Rust.
  bool decryptBlowfishStripeFile(
    List<int> key,
    String inputPath,
    String outputPath,
  ) {
    final keyPtr = calloc<Uint8>(key.length);
    final inPtr = inputPath.toNativeUtf8();
    final outPtr = outputPath.toNativeUtf8();
    try {
      keyPtr.asTypedList(key.length).setAll(0, key);
      return blowfishStripeDecryptFile(keyPtr, key.length, inPtr, outPtr) != 0;
    } finally {
      calloc.free(keyPtr);
      calloc.free(inPtr);
      calloc.free(outPtr);
    }
  }

  void configureRelayBypassHost(String? host) {
    final fn = setRelayBypassHost;
    if (fn == null) return;
    if (host == null) {fn(nullptr);return;}
    final ptr = host.toNativeUtf8();
    try {fn(ptr);} finally {calloc.free(ptr);}
  }

  /// Configures (or clears when null/empty) the HTTP proxy URL used by Rust
  /// `saturn_audio_core` for all non-loopback audio stream & HLS requests.
  void configureHttpProxy(String? proxyUrl) {
    final fn = setHttpProxy;
    if (fn == null) return;
    if (proxyUrl == null || proxyUrl.trim().isEmpty) {
      fn(nullptr);
      return;
    }
    final ptr = proxyUrl.toNativeUtf8();
    try {
      fn(ptr);
    } finally {
      calloc.free(ptr);
    }
  }

  /// Evaluates [code] in a QuickJS-NG runtime created by [jsCreate].
  /// Throws a [StateError] containing the JS error message on failure.
  String evalJs(Pointer<Void> handle, String code) {
    final codePtr = code.toNativeUtf8();
    final outResultPtr = calloc<Pointer<Utf8>>();
    final outErrorPtr = calloc<Pointer<Utf8>>();
    try {
      final ok = jsEval(handle, codePtr, outResultPtr, outErrorPtr);
      final resPtr = outResultPtr.value;
      final errPtr = outErrorPtr.value;
      try {
        if (ok != 0) {
          return resPtr == nullptr ? '' : resPtr.toDartString();
        }
        final errMsg = errPtr == nullptr
            ? 'Unknown QuickJS execution error'
            : errPtr.toDartString();
        throw StateError(errMsg);
      } finally {
        if (resPtr != nullptr) jsFreeString(resPtr);
        if (errPtr != nullptr) jsFreeString(errPtr);
      }
    } finally {
      calloc.free(codePtr);
      calloc.free(outResultPtr);
      calloc.free(outErrorPtr);
    }
  }
}
