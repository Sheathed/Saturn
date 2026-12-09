import 'dart:async';

import 'package:material_ui/material_ui.dart';
import 'package:get_it/get_it.dart';

import '../service/audio_service.dart';
import '../settings.dart';

const List<String> kEqBandLabels = [
  '31',
  '62',
  '125',
  '250',
  '500',
  '1k',
  '2k',
  '4k',
  '8k',
  '16k',
];

/// Cross-platform 10-band Equalizer & Audio Engine DSP dialog/sheet.
/// Works identically on Linux, Windows, macOS, and Android via `saturn_audio_core`.
class AudioEngineDspSheet extends StatefulWidget {
  const AudioEngineDspSheet({super.key});

  @override
  State<AudioEngineDspSheet> createState() => _AudioEngineDspSheetState();
}

class _AudioEngineDspSheetState extends State<AudioEngineDspSheet> {
  late bool _eqEnabled;
  late List<double> _bands;
  late double _crossfadeSec;
  late bool _normEnabled;
  late double _targetLufs;
  late bool _exclusive;
  late bool _bitPerfect;
  late bool _visualizer;
  Timer? _saveDebounce;

  @override
  void dispose() {
    if (_saveDebounce?.isActive == true) {
      _saveDebounce?.cancel();
      settings.save();
    }
    super.dispose();
  }

  AudioPlayerHandler? get _handler =>
      GetIt.I.isRegistered<AudioPlayerHandler>()
          ? GetIt.I<AudioPlayerHandler>()
          : null;

  @override
  void initState() {
    super.initState();
    _eqEnabled = settings.enableEqualizer;
    _bands =
        settings.equalizerBands.length == 10
            ? List<double>.from(settings.equalizerBands)
            : List<double>.filled(10, 0.0);
    _crossfadeSec = settings.crossfadeSeconds;
    _normEnabled = settings.enableNormalization;
    _targetLufs = settings.normalizationTargetLufs;
    _exclusive = settings.enableExclusiveMode;
    _bitPerfect = settings.enableBitPerfectMode;
    _visualizer = settings.enableVisualizer;
  }

  void _applyAndSave() {
    settings.enableEqualizer = _eqEnabled;
    settings.equalizerBands = List<double>.from(_bands);
    settings.crossfadeSeconds = _crossfadeSec;
    settings.enableNormalization = _normEnabled;
    settings.normalizationTargetLufs = _targetLufs;
    settings.enableExclusiveMode = _exclusive;
    settings.enableBitPerfectMode = _bitPerfect;
    settings.enableVisualizer = _visualizer;
    _handler?.applyAudioEngineSettings();
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 300), () {
      settings.save();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    return SafeArea(
      child: SingleChildScrollView(
        padding: const EdgeInsets.all(20),
        child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                Text(
                  'Audio Engine & DSP',
                  style: theme.textTheme.titleLarge?.copyWith(
                    fontWeight: FontWeight.bold,
                  ),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () {
                    setState(() {
                      _bands = List<double>.filled(10, 0.0);
                    });
                    _applyAndSave();
                  },
                  child: const Text('Reset EQ'),
                ),
              ],
            ),
            const SizedBox(height: 12),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Loudness Normalization'),
              subtitle: Text(
                'Target ${_targetLufs.toStringAsFixed(0)} LUFS across platforms',
              ),
              value: _normEnabled,
              onChanged: (v) {
                setState(() => _normEnabled = v);
                _applyAndSave();
              },
            ),
            if (_normEnabled)
              Slider(
                min: -18,
                max: -11,
                divisions: 7,
                label: '${_targetLufs.toStringAsFixed(0)} LUFS',
                value: _targetLufs.clamp(-18.0, -11.0),
                onChanged: (v) {
                  setState(() => _targetLufs = v);
                  _applyAndSave();
                },
              ),
            ListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Crossfade'),
              subtitle: Text(
                _crossfadeSec <= 0.05
                    ? 'Off (Gapless)'
                    : '${_crossfadeSec.toStringAsFixed(1)}s equal-power crossfade',
              ),
            ),
            Slider(
              min: 0,
              max: 12,
              divisions: 24,
              label: '${_crossfadeSec.toStringAsFixed(1)}s',
              value: _crossfadeSec.clamp(0.0, 12.0),
              onChanged: (v) {
                setState(() => _crossfadeSec = v);
                _applyAndSave();
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Exclusive Audio Output'),
              subtitle: const Text(
                'Direct hardware DAC access (ALSA hw / WASAPI Exclusive / Android 14+ USB DAC)',
              ),
              value: _exclusive,
              onChanged: (v) {
                setState(() => _exclusive = v);
                _applyAndSave();
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Bit-Perfect Bypass'),
              subtitle: const Text(
                'Bypasses EQ, normalization, and crossfade to preserve raw source PCM',
              ),
              value: _bitPerfect,
              onChanged: (v) {
                setState(() => _bitPerfect = v);
                _applyAndSave();
              },
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Audio Visualizer'),
              subtitle: const Text('60fps real-time FFT spectrum in player'),
              value: _visualizer,
              onChanged: (v) {
                setState(() => _visualizer = v);
                _applyAndSave();
              },
            ),
            const Divider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('10-Band Equalizer'),
              value: _eqEnabled,
              onChanged: (v) {
                setState(() => _eqEnabled = v);
                _applyAndSave();
              },
            ),
            Opacity(
              opacity: _eqEnabled && !_bitPerfect ? 1.0 : 0.45,
              child: SizedBox(
                height: 180,
                child: Row(
                  mainAxisAlignment: MainAxisAlignment.spaceEvenly,
                  children: List.generate(10, (i) {
                    return Expanded(
                      child: Column(
                        children: [
                          Text(
                            _bands[i].toStringAsFixed(0),
                            style: theme.textTheme.labelSmall,
                          ),
                          Expanded(
                            child: RotatedBox(
                              quarterTurns: 3,
                              child: Slider(
                                min: -12,
                                max: 12,
                                value: _bands[i].clamp(-12.0, 12.0),
                                onChanged:
                                    _eqEnabled && !_bitPerfect
                                        ? (v) {
                                          setState(() => _bands[i] = v);
                                          _applyAndSave();
                                        }
                                        : null,
                              ),
                            ),
                          ),
                          Text(
                            kEqBandLabels[i],
                            style: theme.textTheme.labelSmall,
                          ),
                        ],
                      ),
                    );
                  }),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
