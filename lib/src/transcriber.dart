import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

abstract interface class Transcriber {
  Future<String> transcribe(File oggFile);
}

abstract interface class ProgressTranscriber implements Transcriber {
  Future<String> transcribeWithProgress(
    File oggFile, {
    void Function(String statusText, double? progress)? onProgress,
  });
}

class LocalTranscriberSupport {
  final int sdkInt;
  final bool supportedApi;
  final bool available;
  final bool hasRecordAudioPermission;
  final List<String> installedLanguages;
  final List<String> supportedLanguages;
  final List<String> pendingLanguages;
  final String message;

  const LocalTranscriberSupport({
    required this.sdkInt,
    required this.supportedApi,
    required this.available,
    required this.hasRecordAudioPermission,
    required this.installedLanguages,
    required this.supportedLanguages,
    required this.pendingLanguages,
    required this.message,
  });

  factory LocalTranscriberSupport.fromMap(Map<Object?, Object?> map) {
    List<String> strList(Object? raw) =>
        raw is List ? raw.map((e) => e.toString()).toList() : const [];
    return LocalTranscriberSupport(
      sdkInt: (map['sdkInt'] as num?)?.toInt() ?? 0,
      supportedApi: map['supportedApi'] as bool? ?? false,
      available: map['available'] as bool? ?? false,
      hasRecordAudioPermission:
          map['hasRecordAudioPermission'] as bool? ?? false,
      installedLanguages: strList(map['installedLanguages']),
      supportedLanguages: strList(map['supportedLanguages']),
      pendingLanguages: strList(map['pendingLanguages']),
      message: map['message'] as String? ?? '',
    );
  }
}

/// On-device Android 13+ transcription powered by the embedded
/// oquno/local-transcriber engine (MediaExtractor/MediaCodec -> PCM16 16kHz ->
/// SpeechRecognizer.createOnDeviceSpeechRecognizer with EXTRA_AUDIO_SOURCE).
class LocalOnDeviceTranscriber implements ProgressTranscriber {
  static const MethodChannel defaultChannel =
      MethodChannel('com.oquno.respeaker_clip_transcriber/local_transcriber');

  final String language;
  final bool paced;
  final MethodChannel _channel;

  LocalOnDeviceTranscriber({
    this.language = 'ja-JP',
    this.paced = false,
    MethodChannel? channel,
  }) : _channel = channel ?? defaultChannel;

  @override
  Future<String> transcribe(File oggFile) => transcribeWithProgress(oggFile);

  @override
  Future<String> transcribeWithProgress(
    File oggFile, {
    void Function(String statusText, double? progress)? onProgress,
  }) async {
    if (onProgress != null) {
      _channel.setMethodCallHandler((call) async {
        if (call.method == 'onProgress' && call.arguments is Map) {
          final m = Map<Object?, Object?>.from(call.arguments as Map);
          final text = (m['statusText'] as String? ?? '').trim();
          final pct = (m['progressPercent'] as num?)?.toDouble();
          if (text.isNotEmpty) {
            onProgress(text, pct != null ? (pct / 100.0).clamp(0.0, 1.0) : null);
          }
        }
        return null;
      });
    }
    try {
      final result = await _channel.invokeMapMethod<Object?, Object?>(
        'transcribe',
        <String, Object?>{
          'path': oggFile.path,
          'language': language,
          'paced': paced,
        },
      );
      return (result?['text'] as String? ?? '').trim();
    } on PlatformException catch (e) {
      throw StateError(e.message ?? 'ローカル文字起こし失敗 (${e.code})');
    } finally {
      if (onProgress != null) {
        _channel.setMethodCallHandler(null);
      }
    }
  }

  Future<LocalTranscriberSupport> checkSupport() async {
    final result = await _channel.invokeMapMethod<Object?, Object?>(
      'checkSupport',
      <String, Object?>{'language': language},
    );
    return LocalTranscriberSupport.fromMap(result ?? const {});
  }

  Future<void> cancel() async {
    await _channel.invokeMethod<void>('cancel');
  }
}

/// OpenAI Whisper API transcription (BYOK).
class WhisperTranscriber implements Transcriber {
  final String apiKey;
  final String model;
  final String language;

  WhisperTranscriber(
    this.apiKey, {
    this.model = 'whisper-1',
    this.language = 'ja',
  });

  @override
  Future<String> transcribe(File oggFile) async {
    final request = http.MultipartRequest(
      'POST',
      Uri.parse('https://api.openai.com/v1/audio/transcriptions'),
    )
      ..headers['Authorization'] = 'Bearer $apiKey'
      ..fields['model'] = model
      ..fields['language'] = language
      ..fields['response_format'] = 'json'
      ..files.add(await http.MultipartFile.fromPath('file', oggFile.path));
    final response = await http.Response.fromStream(await request.send());
    if (response.statusCode != 200) {
      throw HttpException(
          'Whisper API ${response.statusCode}: ${response.body}');
    }
    final payload = jsonDecode(response.body) as Map<String, dynamic>;
    return (payload['text'] as String? ?? '').trim();
  }
}
