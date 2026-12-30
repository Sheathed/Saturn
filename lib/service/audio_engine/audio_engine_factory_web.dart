import 'saturn_audio_engine.dart';
import 'web_audio_engine.dart';

SaturnAudioEngine createPlatformAudioEngine() => WebAudioEngine();
