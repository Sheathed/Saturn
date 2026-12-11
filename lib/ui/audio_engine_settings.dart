import 'dart:async';

import 'package:flutter/foundation.dart' show kIsWeb;
import 'package:material_ui/material_ui.dart';
import 'package:get_it/get_it.dart';

import '../service/audio_engine/saturn_audio_engine.dart';
import '../service/audio_service.dart';
import '../settings.dart';
import '../translations.i18n.dart';
import 'audio_visualizer.dart';
import 'elements.dart';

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
  final bool asPage;

  const AudioEngineDspSheet({super.key, this.asPage = false});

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
  late bool _visualizer;
  late String _visualizerStyle;
  late int _visualizerDelayMs;
  String? _outputDevice;
  List<AudioOutputDevice> _devices = const [];
  bool _exclusiveActive = false;
  Timer? _saveDebounce;
  Timer? _statusRefreshTimer;

  @override
  void dispose() {
    _statusRefreshTimer?.cancel();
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
    _visualizer = settings.enableVisualizer;
    _visualizerStyle = settings.visualizerStyle;
    _visualizerDelayMs = settings.visualizerDelayMs.clamp(0, 500);
    _outputDevice = settings.audioOutputDevice;
    _exclusiveActive = _handler?.isExclusiveActive ?? false;
    _loadOutputDevices();
  }

  Future<void> _loadOutputDevices() async {
    final handler = _handler;
    if (handler == null) return;
    final list = await handler.listOutputDevices();
    if (!mounted) return;
    setState(() {
      _devices = list;
      _exclusiveActive = handler.isExclusiveActive;
    });
  }

  void _scheduleStatusRefresh() {
    _statusRefreshTimer?.cancel();
    _statusRefreshTimer = Timer(const Duration(milliseconds: 600), () {
      if (!mounted) return;
      final active = _handler?.isExclusiveActive ?? false;
      if (active != _exclusiveActive) {
        setState(() => _exclusiveActive = active);
      }
    });
  }

  void _applyAndSave() {
    settings.enableEqualizer = _eqEnabled;
    settings.equalizerBands = List<double>.from(_bands);
    settings.crossfadeSeconds = _crossfadeSec;
    settings.enableNormalization = _normEnabled;
    settings.normalizationTargetLufs = _targetLufs;
    settings.enableExclusiveMode = _exclusive;
    settings.enableBitPerfectMode = _exclusive;
    settings.audioOutputDevice = _outputDevice;
    settings.enableVisualizer = _visualizer;
    settings.visualizerStyle = _visualizerStyle;
    notifyVisualizerConfigChanged();
    _handler?.applyAudioEngineSettings();
    _scheduleStatusRefresh();
    _saveDebounce?.cancel();
    _saveDebounce = Timer(const Duration(milliseconds: 300), () {
      settings.save();
    });
  }

  @override
  Widget build(BuildContext context) {
    final theme = Theme.of(context);
    final body = SingleChildScrollView(
      padding: EdgeInsets.fromLTRB(
        widget.asPage ? 16 : 20,
        widget.asPage ? 8 : 20,
        widget.asPage ? 16 : 20,
        24,
      ),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          if (!widget.asPage) ...[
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
                  child: Text('Reset EQ'.i18n),
                ),
              ],
            ),
            const SizedBox(height: 12),
          ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: const Icon(Icons.graphic_eq),
              title: Text('Loudness Normalization'.i18n),
              subtitle: Text(
                '${'Target'.i18n} ${_targetLufs.toStringAsFixed(0)} LUFS ${'across platforms'.i18n}',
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
              leading: const Icon(Icons.compare_arrows),
              title: Text('Crossfade'.i18n),
              subtitle: Text(
                _crossfadeSec <= 0.05
                    ? 'Off (Gapless)'.i18n
                    : '${_crossfadeSec.toStringAsFixed(1)}s ${'equal-power crossfade'.i18n}',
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
            if (!kIsWeb)
              SwitchListTile(
                contentPadding: EdgeInsets.zero,
                secondary: const Icon(Icons.settings_input_component),
                title: Text('Exclusive / Bit-Perfect Output'.i18n),
                subtitle: Text(
                  _exclusive
                      ? (_exclusiveActive
                          ? 'Active — direct hardware DAC access, bypassing mixer & DSP'
                              .i18n
                          : 'Requested — locks hardware device and bypasses EQ, normalization & crossfade'
                              .i18n)
                      : 'Direct hardware DAC access (bypasses system mixer, EQ, normalization & crossfade)'
                          .i18n,
                ),
                value: _exclusive,
                onChanged: (v) {
                  setState(() => _exclusive = v);
                  _applyAndSave();
                },
              ),
            if (_devices.isNotEmpty) ...[
              const SizedBox(height: 4),
              Row(
                children: [
                  const Icon(Icons.speaker),
                  const SizedBox(width: 16),
                  Text('Output Device'.i18n, style: theme.textTheme.titleSmall),
                  const Spacer(),
                  IconButton(
                    tooltip: 'Refresh audio devices'.i18n,
                    icon: const Icon(Icons.refresh, size: 18),
                    visualDensity: VisualDensity.compact,
                    onPressed: _loadOutputDevices,
                  ),
                ],
              ),
              const SizedBox(height: 4),
              DropdownButtonFormField<String?>(
                key: ValueKey('${_outputDevice ?? ''}:${_devices.length}'),
                initialValue:
                    _devices.any((d) => d.id == _outputDevice)
                        ? _outputDevice
                        : null,
                isExpanded: true,
                decoration: const InputDecoration(
                  isDense: true,
                  border: OutlineInputBorder(),
                  contentPadding: EdgeInsets.symmetric(
                    horizontal: 12,
                    vertical: 10,
                  ),
                ),
                items: [
                  DropdownMenuItem<String?>(
                    value: null,
                    child: Text(
                      'System Default'.i18n,
                      overflow: TextOverflow.ellipsis,
                    ),
                  ),
                  ..._devices.map(
                    (d) => DropdownMenuItem<String?>(
                      value: d.id,
                      child: Text(d.name, overflow: TextOverflow.ellipsis),
                    ),
                  ),
                ],
                onChanged: (val) {
                  setState(() => _outputDevice = val);
                  _applyAndSave();
                },
              ),
              const SizedBox(height: 8),
            ],
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: const Icon(Icons.bar_chart),
              title: Text('Audio Visualizer'.i18n),
              value: _visualizer,
              onChanged: (v) {
                setState(() => _visualizer = v);
                _applyAndSave();
              },
            ),
            if (_visualizer) ...[
              ListTile(
                contentPadding: EdgeInsets.zero,
                title: Text('Visualizer timing'.i18n),
                subtitle: Text('Add delay if the visuals lead your Bluetooth audio.'.i18n),
                trailing: Text('$_visualizerDelayMs ms'),
              ),
              Slider(
                value: _visualizerDelayMs.toDouble(),
                min: 0, max: 500, divisions: 50,
                label: '$_visualizerDelayMs ms',
                onChanged: (value) {
                  setState(() => _visualizerDelayMs = value.round());
                  settings.visualizerDelayMs = _visualizerDelayMs;
                  _saveDebounce?.cancel();
                  _saveDebounce = Timer(const Duration(milliseconds: 300), () {
                    settings.save();
                  });
                },
              ),
              Padding(
                padding: const EdgeInsets.only(bottom: 6),
                child: Text('Style'.i18n, style: theme.textTheme.labelMedium),
              ),
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: VisualizerStyle.values.map((s) {
                  final selected = _visualizerStyle == s.id;
                  return ChoiceChip(
                    label: Text(s.label.i18n),
                    selected: selected,
                    onSelected: (_) {
                      setState(() => _visualizerStyle = s.id);
                      _applyAndSave();
                    },
                  );
                }).toList(),
              ),
              const SizedBox(height: 8),
            ],
            const FreezerDivider(),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              secondary: const Icon(Icons.equalizer),
              title: Text('10-Band Equalizer'.i18n),
              value: _eqEnabled,
              onChanged: (v) {
                setState(() => _eqEnabled = v);
                _applyAndSave();
              },
            ),
            Opacity(
              opacity: _eqEnabled && !_exclusive ? 1.0 : 0.45,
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
                                    _eqEnabled && !_exclusive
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
      );
    if (widget.asPage) {
      return Scaffold(
        appBar: FreezerAppBar(
          'Player'.i18n,
          actions: [
            TextButton(
              onPressed: () {
                setState(() {
                  _bands = List<double>.filled(10, 0.0);
                });
                _applyAndSave();
              },
              child: Text('Reset EQ'.i18n),
            ),
          ],
        ),
        body: body,
      );
    }
    return SafeArea(child: body);
  }
}
