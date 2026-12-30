import 'dart:io';

import 'package:respeaker_clip_transcriber/src/google_drive_sync.dart';
import 'package:respeaker_clip_transcriber/src/history.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';
import 'package:respeaker_clip_transcriber/src/transcriber.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Settings transcriber and auto-send defaults', () {
    test('defaults to local transcriber and sendAll=false so it works without credentials', () {
      final settings = Settings();
      expect(settings.recipientEmail, isEmpty);
      expect(settings.driveSyncMode, DriveSyncMode.appsScript);
      expect(DriveSyncMode.fromStorage(null), DriveSyncMode.appsScript);
      expect(
        DriveSyncMode.fromStorage('google_account'),
        DriveSyncMode.googleAccount,
      );
      expect(DriveSyncMode.fromStorage('oauth_api'), DriveSyncMode.oauthApi);
      expect(settings.transcriberBackend, TranscriberBackend.local);
      expect(settings.localPaced, isFalse);
      expect(settings.sendAll, isFalse);
      expect(settings.isTranscriberConfigured, isTrue);
      expect(settings.isMailConfigured, isFalse);
      expect(settings.isConfigured, isTrue);
    });

    test('requires Gmail credentials AND recipient email when sendAll is enabled', () {
      final settings = Settings()..sendAll = true;
      expect(settings.isConfigured, isFalse);

      settings.gmailAddress = 'user@gmail.com';
      settings.gmailAppPassword = 'app-password';
      expect(settings.isMailConfigured, isFalse);
      expect(settings.isConfigured, isFalse);

      settings.recipientEmail = 'recipient@example.com';
      expect(settings.isMailConfigured, isTrue);
      expect(settings.isConfigured, isTrue);
    });

    test('requires OpenAI key only when OpenAI Whisper backend is selected', () {
      final settings = Settings()
        ..transcriberBackend = TranscriberBackend.openai;
      expect(settings.isTranscriberConfigured, isFalse);
      expect(settings.isConfigured, isFalse);

      settings.openaiApiKey = 'sk-test';
      expect(settings.isTranscriberConfigured, isTrue);
      expect(settings.isConfigured, isTrue);
    });

    test('fromStorage defaults unknown or null values to local', () {
      expect(TranscriberBackend.fromStorage(null), TranscriberBackend.local);
      expect(TranscriberBackend.fromStorage('local'), TranscriberBackend.local);
      expect(TranscriberBackend.fromStorage('unknown'), TranscriberBackend.local);
      expect(TranscriberBackend.fromStorage('openai'), TranscriberBackend.openai);
    });
  });

  group('LocalOnDeviceTranscriber MethodChannel', () {
    const channel = MethodChannel('com.oquno.respeaker_clip_transcriber/local_transcriber_test');

    tearDown(() {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, null);
    });

    test('transcribe sends path, language, paced and trims result text', () async {
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        captured = call;
        return <String, Object?>{
          'text': '  明日の天気を教えて  \n',
          'complete': true,
          'segmentCount': 1,
        };
      });

      final transcriber = LocalOnDeviceTranscriber(
        language: 'ja-JP',
        paced: true,
        channel: channel,
      );
      final text = await transcriber.transcribe(File('/tmp/sample.ogg'));
      expect(text, '明日の天気を教えて');
      expect(captured?.method, 'transcribe');
      expect(captured?.arguments, <String, Object?>{
        'path': '/tmp/sample.ogg',
        'language': 'ja-JP',
        'paced': true,
      });
    });

    test('transcribe surfaces PlatformException message as StateError', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        throw PlatformException(
          code: 'UNAVAILABLE',
          message: 'オンデバイス音声認識が利用できません',
        );
      });

      final transcriber = LocalOnDeviceTranscriber(channel: channel);
      await expectLater(
        () => transcriber.transcribe(File('/tmp/sample.ogg')),
        throwsA(
          isA<StateError>().having(
            (e) => e.message,
            'message',
            contains('オンデバイス音声認識が利用できません'),
          ),
        ),
      );
    });

    test('checkSupport parses native capability map', () async {
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        expect(call.method, 'checkSupport');
        return <String, Object?>{
          'sdkInt': 35,
          'supportedApi': true,
          'available': true,
          'hasRecordAudioPermission': true,
          'installedLanguages': <String>['ja-JP', 'en-US'],
          'supportedLanguages': <String>['ja-JP'],
          'pendingLanguages': <String>[],
          'message': 'ja-JP 導入済み',
        };
      });

      final support = await LocalOnDeviceTranscriber(channel: channel).checkSupport();
      expect(support.sdkInt, 35);
      expect(support.supportedApi, isTrue);
      expect(support.available, isTrue);
      expect(support.hasRecordAudioPermission, isTrue);
      expect(support.installedLanguages, ['ja-JP', 'en-US']);
      expect(support.message, 'ja-JP 導入済み');
    });
  });

  group('HistoryEntry timestamp formatting', () {
    test('parses UTC sessionId and formats short/full timestamps', () {
      final expectedLocal = DateTime.utc(2026, 12, 28, 6, 15, 30).toLocal();
      final entry = HistoryEntry(
        uuid: 'u-ts-1',
        sessionId: '20261228_061530',
        transcript: 'テスト',
        sentAt: expectedLocal.add(const Duration(minutes: 5)).toIso8601String(),
      );
      expect(entry.recordedAt, expectedLocal);
      final mm = expectedLocal.month.toString().padLeft(2, '0');
      final dd = expectedLocal.day.toString().padLeft(2, '0');
      final hh = expectedLocal.hour.toString().padLeft(2, '0');
      final mi = expectedLocal.minute.toString().padLeft(2, '0');
      expect(
        entry.formatShortTimestamp(now: DateTime(2026, 12, 28)),
        '$mm/$dd $hh:$mi',
      );
      expect(
        entry.formatShortTimestamp(now: DateTime(2027, 1, 1)),
        '2026/$mm/$dd $hh:$mi',
      );
    });

    test('falls back to processedAt when sessionId is not a valid date', () {
      final entry = HistoryEntry(
        uuid: 'u-ts-2',
        sessionId: '19700101000012',
        transcript: 'RTC未設定',
        sentAt: '2026-12-28T17:14:32',
      );
      expect(entry.recordedAt, isNull);
      expect(
        entry.formatShortTimestamp(now: DateTime(2026, 12, 28)),
        '12/28 17:14',
      );
      expect(
        HistoryEntry.formatFullDateTime(entry.displayTime!),
        '2026/12/28 17:14:32',
      );
    });
  });
}
