import 'dart:async';
import 'dart:convert';
import 'dart:ffi';
import 'dart:io';
import 'dart:math' as math;
import 'dart:typed_data';

import 'package:ffi/ffi.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import '../platform/song_recognition.dart';
import 'audio_engine/saturn_audio_core_ffi.dart';

/// Represents a selectable desktop audio capture source (microphone or audio
/// output loopback/monitor).
class AudioCaptureDevice {
  final String id;
  final String name;
  final bool isOutput;
  final bool isDefault;

  const AudioCaptureDevice({
    required this.id,
    required this.name,
    required this.isOutput,
    this.isDefault = false,
  });

  @override
  bool operator ==(Object other) =>
      identical(this, other) ||
      other is AudioCaptureDevice &&
          id == other.id &&
          isOutput == other.isOutput;

  @override
  int get hashCode => Object.hash(id, isOutput);
}

/// Cross-platform 16 kHz mono signed 16-bit LE PCM audio capture for
/// song recognition (Android, iOS, Linux, Windows, macOS).
class AudioCaptureService {
  static const _micChannel = MethodChannel('s.s.saturn/mic_capture');
  static const int sampleRate = 16000;

  bool _usingNativeDesktopMic = false;
  Process? _linuxProcess;
  StreamSubscription<List<int>>? _linuxSub;
  final BytesBuilder _linuxBuffer = BytesBuilder(copy: false);
  double _linuxAmplitude = 0.0;
  bool _capturing = false;

  bool get isCapturing => _capturing;

  static bool get isSupported {
    return Platform.isAndroid ||
        Platform.isIOS ||
        Platform.isLinux ||
        Platform.isWindows ||
        Platform.isMacOS;
  }

  static bool get _isDesktop =>
      Platform.isLinux || Platform.isWindows || Platform.isMacOS;

  /// Lists selectable audio inputs and (on Linux/Windows) audio output
  /// loopback/monitor devices on desktop. Returns empty on mobile.
  static Future<List<AudioCaptureDevice>> listDevices() async {
    if (!_isDesktop) return const [];

    if (Platform.isLinux) {
      final linuxDevices = await _listLinuxPactlDevices();
      if (linuxDevices.isNotEmpty) return linuxDevices;
    }

    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null || ffi.micListDevices == null) return const [];
    const bufSize = 16384;
    final buf = calloc<Uint8>(bufSize);
    try {
      final written = ffi.micListDevices!(buf.cast<Utf8>(), bufSize);
      if (written <= 0) return const [];
      final rawJson = buf.cast<Utf8>().toDartString(length: written);
      final parsed = jsonDecode(rawJson);
      if (parsed is! List) return const [];
      final devices = <AudioCaptureDevice>[];
      for (final item in parsed) {
        if (item is! Map) continue;
        final id = item['id']?.toString() ?? '';
        final name = item['name']?.toString() ?? id;
        if (id.isEmpty) continue;
        devices.add(
          AudioCaptureDevice(
            id: id,
            name: name,
            isOutput: item['isOutput'] == true,
            isDefault: item['isDefault'] == true,
          ),
        );
      }
      return devices;
    } catch (_) {
      return const [];
    } finally {
      calloc.free(buf);
    }
  }

  static Future<List<AudioCaptureDevice>> _listLinuxPactlDevices() async {
    try {
      final results = await Future.wait([
        Process.run('pactl', ['list', 'sources']),
        Process.run('pactl', ['get-default-source']),
        Process.run('pactl', ['get-default-sink']),
      ]);
      final listRes = results[0];
      if (listRes.exitCode != 0) return const [];

      final defaultSource = (results[1].stdout as String).trim();
      final defaultSink = (results[2].stdout as String).trim();
      final defaultMonitor = defaultSink.isNotEmpty ? '$defaultSink.monitor' : '';

      final stdout = listRes.stdout as String;
      final blocks = stdout.split(RegExp(r'(?=^Source #\d+)', multiLine: true));
      final inputs = <AudioCaptureDevice>[];
      final outputs = <AudioCaptureDevice>[];

      for (final block in blocks) {
        final nameMatch = RegExp(
          r'^\s*Name:\s*(.+)$',
          multiLine: true,
        ).firstMatch(block);
        if (nameMatch == null) continue;
        final id = nameMatch.group(1)!.trim();
        if (id.isEmpty) continue;

        final descMatch = RegExp(
          r'^\s*Description:\s*(.+)$',
          multiLine: true,
        ).firstMatch(block);
        final monitorMatch = RegExp(
          r'^\s*Monitor of Sink:\s*(.+)$',
          multiLine: true,
        ).firstMatch(block);

        final monitorSink = monitorMatch?.group(1)?.trim();
        final isOutput =
            (monitorSink != null &&
                monitorSink.isNotEmpty &&
                monitorSink != 'n/a') ||
            id.endsWith('.monitor');

        String displayName = descMatch?.group(1)?.trim() ?? id;
        if (isOutput && displayName.startsWith('Monitor of ')) {
          displayName = displayName.substring('Monitor of '.length).trim();
        }

        final isDefault = isOutput
            ? (defaultMonitor.isNotEmpty && id == defaultMonitor)
            : (defaultSource.isNotEmpty && id == defaultSource);

        final dev = AudioCaptureDevice(
          id: id,
          name: displayName,
          isOutput: isOutput,
          isDefault: isDefault,
        );
        if (isOutput) {
          outputs.add(dev);
        } else {
          inputs.add(dev);
        }
      }

      inputs.sort((a, b) => (b.isDefault ? 1 : 0) - (a.isDefault ? 1 : 0));
      outputs.sort((a, b) => (b.isDefault ? 1 : 0) - (a.isDefault ? 1 : 0));
      return [...inputs, ...outputs];
    } catch (_) {
      return const [];
    }
  }

  /// Request microphone permission (on mobile) and begin capturing 16 kHz mono PCM.
  /// On desktop, pass [device] to capture from a specific input or audio output
  /// loopback/monitor device.
  Future<void> start({AudioCaptureDevice? device}) async {
    await stop();

    if (Platform.isAndroid || Platform.isIOS) {
      if (Platform.isAndroid) {
        final status = await Permission.microphone.request();
        if (!status.isGranted) {
          throw const SongRecognitionException(
            'Microphone permission is required to recognize songs.',
          );
        }
      }
      try {
        await _micChannel.invokeMethod('start');
        _capturing = true;
        return;
      } on PlatformException catch (e) {
        throw SongRecognitionException(
          e.message ?? 'Could not access microphone.',
        );
      }
    }

    if (_isDesktop) {
      // On Linux, capturing a specific PulseAudio/PipeWire source or output
      // monitor goes directly through `parec -d <source>` for reliable routing.
      if (Platform.isLinux && device != null) {
        await _startLinuxCliCapture(sourceId: device.id);
        return;
      }

      final ffi = SaturnAudioCoreFfi.tryLoad();
      if (ffi != null &&
          ffi.micStart != null &&
          ffi.micGetAmplitude != null &&
          ffi.micSnapshot != null &&
          ffi.micStop != null &&
          ffi.micClear != null) {
        int rc = -1;
        if (device != null && ffi.micStartDevice != null) {
          final idPtr = device.id.toNativeUtf8();
          try {
            rc = ffi.micStartDevice!(idPtr, device.isOutput ? 1 : 0);
          } finally {
            calloc.free(idPtr);
          }
        } else if (device == null) {
          rc = ffi.micStart!();
        }
        if (rc == 0) {
          _usingNativeDesktopMic = true;
          _capturing = true;
          return;
        }
        if (!Platform.isLinux) {
          throw SongRecognitionException(
            device?.isOutput == true
                ? 'Could not capture audio from that output device.'
                : 'Could not access microphone. Check OS microphone permissions.',
          );
        }
      }

      if (Platform.isLinux) {
        await _startLinuxCliCapture(sourceId: device?.id);
        return;
      }

      throw const SongRecognitionException(
        'Native audio capture is unavailable. Rebuild saturn_audio_core to enable it.',
      );
    }

    throw const SongRecognitionException(
      'Audio song recognition is not supported on this platform.',
    );
  }

  Future<void> _startLinuxCliCapture({String? sourceId}) async {
    _linuxBuffer.clear();
    _linuxAmplitude = 0.0;
    final candidates = <(String, List<String>)>[
      if (sourceId != null && sourceId.isNotEmpty) ...[
        ('parec', [
          '--format=s16le',
          '--rate=16000',
          '--channels=1',
          '-d',
          sourceId,
        ]),
        ('pw-record', [
          '--format=s16',
          '--rate=16000',
          '--channels=1',
          '--target',
          sourceId,
          '-',
        ]),
      ] else ...[
        ('pw-record', ['--format=s16', '--rate=16000', '--channels=1', '-']),
        ('parec', ['--format=s16le', '--rate=16000', '--channels=1']),
        (
          'arecord',
          ['-q', '-f', 'S16_LE', '-r', '16000', '-c', '1', '-t', 'raw', '-'],
        ),
      ],
    ];

    Process? proc;
    for (final (cmd, args) in candidates) {
      try {
        proc = await Process.start(cmd, args);
        break;
      } catch (_) {}
    }
    if (proc == null) {
      throw const SongRecognitionException(
        'No Linux audio recorder found (install pipewire, pulseaudio-utils, or alsa-utils).',
      );
    }
    _linuxProcess = proc;
    _usingNativeDesktopMic = false;
    _capturing = true;
    const maxBytes = sampleRate * 2 * 14;
    _linuxSub = proc.stdout.listen((chunk) {
      if (!_capturing || chunk.isEmpty) return;
      if (_linuxBuffer.length < maxBytes) {
        _linuxBuffer.add(chunk);
      }
      double sumSq = 0.0;
      final samples = chunk.length ~/ 2;
      for (int i = 0; i + 1 < chunk.length; i += 2) {
        int s = (chunk[i] & 0xff) | ((chunk[i + 1] & 0xff) << 8);
        if (s >= 0x8000) s -= 0x10000;
        final norm = s / 32768.0;
        sumSq += norm * norm;
      }
      if (samples > 0) {
        _linuxAmplitude = (math.sqrt(sumSq / samples) * 4.5).clamp(0.0, 1.0);
      }
    });
  }

  /// Current normalized audio amplitude in `[0.0, 1.0]` for UI feedback.
  Future<double> getAmplitude() async {
    if (!_capturing) return 0.0;
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final raw = await _micChannel.invokeMethod<dynamic>('getAmplitude');
        if (raw is num && raw.isFinite) return raw.toDouble().clamp(0.0, 1.0);
      } catch (_) {}
      return 0.0;
    }
    if (_usingNativeDesktopMic) {
      final amp = SaturnAudioCoreFfi.tryLoad()?.micGetAmplitude?.call() ?? 0.0;
      return amp.isFinite ? amp.clamp(0.0, 1.0) : 0.0;
    }
    if (Platform.isLinux) {
      return _linuxAmplitude;
    }
    return 0.0;
  }

  /// Returns a snapshot of PCM captured so far without stopping capture.
  Future<Uint8List> snapshot() async {
    if (!_capturing) return Uint8List(0);
    if (Platform.isAndroid || Platform.isIOS) {
      try {
        final raw = await _micChannel.invokeMethod<Uint8List>('snapshot');
        return raw ?? Uint8List(0);
      } catch (_) {
        return Uint8List(0);
      }
    }
    if (_usingNativeDesktopMic) {
      return _readNativeDesktopBuffer(clearAfter: false);
    }
    if (Platform.isLinux) {
      final bytes = _linuxBuffer.toBytes();
      final evenLen = bytes.length & ~1;
      return evenLen == bytes.length ? bytes : bytes.sublist(0, evenLen);
    }
    return Uint8List(0);
  }

  /// Stops capturing and returns the full recorded 16 kHz mono 16-bit LE PCM.
  Future<Uint8List> stop() async {
    final wasCapturing = _capturing;
    final wasNativeDesktop = _usingNativeDesktopMic;
    _capturing = false;
    _usingNativeDesktopMic = false;

    if (Platform.isAndroid || Platform.isIOS) {
      if (!wasCapturing) return Uint8List(0);
      try {
        final raw = await _micChannel.invokeMethod<Uint8List>('stop');
        return raw ?? Uint8List(0);
      } catch (_) {
        return Uint8List(0);
      }
    }

    if (wasNativeDesktop) {
      final ffi = SaturnAudioCoreFfi.tryLoad();
      if (ffi == null || ffi.micStop == null) return Uint8List(0);
      final totalLen = ffi.micStop!();
      if (totalLen <= 0) {
        ffi.micClear?.call();
        return Uint8List(0);
      }
      return _readNativeDesktopBuffer(clearAfter: true, knownLen: totalLen);
    }

    if (Platform.isLinux) {
      await _linuxSub?.cancel();
      _linuxSub = null;
      _linuxProcess?.kill();
      _linuxProcess = null;
      _linuxAmplitude = 0.0;
      final bytes = _linuxBuffer.takeBytes();
      final evenLen = bytes.length & ~1;
      return evenLen == bytes.length ? bytes : bytes.sublist(0, evenLen);
    }

    return Uint8List(0);
  }

  Uint8List _readNativeDesktopBuffer({
    required bool clearAfter,
    int? knownLen,
  }) {
    final ffi = SaturnAudioCoreFfi.tryLoad();
    if (ffi == null || ffi.micSnapshot == null) return Uint8List(0);
    final len = knownLen ?? ffi.micSnapshot!(nullptr, 0);
    if (len <= 0) {
      if (clearAfter) ffi.micClear?.call();
      return Uint8List(0);
    }
    final buf = calloc<Uint8>(len);
    try {
      final copied = ffi.micSnapshot!(buf, len);
      final evenLen = copied & ~1;
      final out = Uint8List.fromList(buf.asTypedList(evenLen));
      if (clearAfter) ffi.micClear?.call();
      return out;
    } finally {
      calloc.free(buf);
    }
  }
}
