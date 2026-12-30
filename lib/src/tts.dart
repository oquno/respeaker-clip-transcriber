import 'package:flutter_tts/flutter_tts.dart';

class Speaker {
  final FlutterTts _tts = FlutterTts();
  bool _ready = false;

  Future<void> speak(String text) async {
    if (!_ready) {
      await _tts.setLanguage('ja-JP');
      await _tts.setSpeechRate(0.55);
      _ready = true;
    }
    await _tts.stop();
    await _tts.speak(text);
  }
}
