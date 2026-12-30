import 'saturn_audio_engine.dart';
import 'audio_engine_factory_io.dart'
    if (dart.library.js_interop) 'audio_engine_factory_web.dart' as impl;

SaturnAudioEngine createPlatformAudioEngine() =>
    impl.createPlatformAudioEngine();
