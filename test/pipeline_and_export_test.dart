import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:respeaker_clip_transcriber/src/clip_link.dart';
import 'package:respeaker_clip_transcriber/src/exporter.dart';
import 'package:respeaker_clip_transcriber/src/history.dart';
import 'package:respeaker_clip_transcriber/src/mail_bridge.dart';
import 'package:respeaker_clip_transcriber/src/pipeline.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';
import 'package:respeaker_clip_transcriber/src/transcriber.dart';
import 'package:respeaker_clip_transcriber/src/tts.dart';
import 'package:respeaker_clip_transcriber/src/webhook.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

class _FakeClipLink extends ClipLink {
  final Directory sessionDir;
  _FakeClipLink(this.sessionDir);

  @override
  Future<Directory> downloadSession(String sessionId) async => sessionDir;
}

class _FakeTranscriber implements Transcriber {
  final String text;
  _FakeTranscriber(this.text);

  @override
  Future<String> transcribe(File oggFile) async => text;
}

class _FakeMailBridge extends MailBridge {
  final List<String> sentTranscripts = [];
  final String? replyText;

  _FakeMailBridge({this.replyText = '了解したよ'})
      : super(
          gmailAddress: 'me@gmail.com',
          gmailAppPassword: 'pass',
          recipientEmail: 'recipient@example.com',
        );

  @override
  Future<void> sendTranscript(String transcript, String refUuid,
      {String sessionId = ''}) async {
    sentTranscripts.add(transcript);
  }

  @override
  Future<String?> waitForReply(
    String refUuid, {
    Duration pollInterval = const Duration(seconds: 30),
    Duration timeout = const Duration(minutes: 30),
  }) async =>
      replyText;
}

class _FakeSpeaker extends Speaker {
  final List<String> spoken = [];

  @override
  Future<void> speak(String text) async {
    spoken.add(text);
  }
}

Uint8List _makeRawOpus(int frames) {
  final raw = BytesBuilder();
  for (var i = 0; i < frames; i++) {
    final pkt = Uint8List(80)..[0] = 0xfc;
    raw.addByte(pkt.length & 0xff);
    raw.addByte(pkt.length >> 8);
    raw.add(pkt);
  }
  return raw.toBytes();
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Pipeline selective send, manual send, webhook, and auto-save', () {
    late Directory tmpDir;
    late Directory sessionDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_pipe_test_');
      sessionDir = Directory(p.join(tmpDir.path, 'session_01'))..createSync();
      File(p.join(sessionDir.path, '0000.opus'))
          .writeAsBytesSync(_makeRawOpus(100)); // 2 seconds
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('when sendAll is false, transcribes locally and does NOT auto-send email', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final settings = Settings()
        ..gmailAddress = 'me@gmail.com'
        ..gmailAppPassword = 'pass'
        ..recipientEmail = 'recipient@example.com'
        ..sendAll = false;
      final mail = _FakeMailBridge();
      final speaker = _FakeSpeaker();
      final statuses = <String>[];

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: _FakeClipLink(sessionDir),
        speaker: speaker,
        onStatus: statuses.add,
        transcriberFactory: (_) => _FakeTranscriber('メモだけ残しておきたい'),
        mailFactory: (_) => mail,
      );

      await pipeline.handleStoppedSession('session_01');

      expect(mail.sentTranscripts, isEmpty);
      expect(speaker.spoken, isEmpty);
      expect(history.isProcessed('session_01'), isTrue);

      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.transcript, 'メモだけ残しておきたい');
      expect(entries.first.status, 'transcribed');

      // Manual send later updates the existing entry in-place (no duplicate).
      await pipeline.sendEntryToEmail(entries.first);
      expect(mail.sentTranscripts, ['メモだけ残しておきたい']);
      expect(speaker.spoken, ['了解したよ']);

      final after = await history.all();
      expect(after.length, 1);
      expect(after.first.status, 'replied');
      expect(after.first.reply, '了解したよ');
    });

    test('when sendAll is true, auto-sends email and speaks reply', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final settings = Settings()
        ..gmailAddress = 'me@gmail.com'
        ..gmailAppPassword = 'pass'
        ..recipientEmail = 'recipient@example.com'
        ..sendAll = true;
      final mail = _FakeMailBridge(replyText: '今日の予定は2件だよ');
      final speaker = _FakeSpeaker();

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: _FakeClipLink(sessionDir),
        speaker: speaker,
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('今日の予定は？'),
        mailFactory: (_) => mail,
      );

      await pipeline.handleStoppedSession('session_01');

      expect(mail.sentTranscripts, ['今日の予定は？']);
      expect(speaker.spoken, ['今日の予定は2件だよ']);
      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.status, 'replied');
    });

    test('runs auto-save and auto-webhook even when sendAll is false', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final mail = _FakeMailBridge();
      final speaker = _FakeSpeaker();

      http.Request? capturedWebhook;
      final mockHttp = MockClient((req) async {
        capturedWebhook = req;
        return http.Response('{"ok":true}', 200);
      });

      const exportChannel = MethodChannel('com.oquno.respeaker_clip_transcriber/export_test_pipe');
      MethodCall? capturedSave;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(exportChannel, (call) async {
        capturedSave = call;
        return 'content://tree/doc/clip_session_01.md';
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(exportChannel, null);
      });

      final settings = Settings()
        ..sendAll = false
        ..webhookEnabled = true
        ..webhookUrl = 'https://hooks.example.com/clip'
        ..webhookHeaders = 'Authorization: Bearer secret-token\nX-Custom: yes'
        ..webhookFormat = WebhookFormat.json
        ..autoSaveEnabled = true
        ..autoSaveTreeUri = 'content://com.android.externalstorage.documents/tree/primary%3AClip'
        ..exportMarkdown = true;

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: _FakeClipLink(sessionDir),
        speaker: speaker,
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('買い物リスト牛乳と卵'),
        mailFactory: (_) => mail,
        webhookClient: WebhookClient(client: mockHttp),
        exporter: TranscriptExporter(channel: exportChannel),
      );

      await pipeline.handleStoppedSession('session_01');

      expect(mail.sentTranscripts, isEmpty);
      expect(capturedWebhook, isNotNull);
      expect(capturedWebhook!.headers['Authorization'], 'Bearer secret-token');
      expect(capturedWebhook!.headers['X-Custom'], 'yes');
      final payload = jsonDecode(capturedWebhook!.body) as Map<String, dynamic>;
      expect(payload['transcript'], '買い物リスト牛乳と卵');
      expect(payload['text'], '買い物リスト牛乳と卵');
      expect(capturedSave?.method, 'saveToFolder');

      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.status, 'transcribed');
      expect(entries.first.webhookStatus, 'sent');
      expect(entries.first.savedUri, 'content://tree/doc/clip_session_01.md');
    });
  });

  group('WebhookClient and TranscriptExporter formatting', () {
    test('builds Slack and Discord payloads and parses headers safely', () {
      final entry = HistoryEntry(
        uuid: 'u-1',
        sessionId: '20261228_120000',
        transcript: 'テスト発話',
        sentAt: '2026-12-28T12:00:00Z',
      );
      expect(
        WebhookClient.buildPayload(entry, format: WebhookFormat.slack),
        {'text': 'テスト発話'},
      );
      expect(
        WebhookClient.buildPayload(entry, format: WebhookFormat.discord),
        {'content': 'テスト発話'},
      );
      expect(
        WebhookClient.parseHeaders(
            '# comment\nAuthorization: Bearer abc:def\n\nInvalidLine\nX-Test: 1'),
        {'Authorization': 'Bearer abc:def', 'X-Test': '1'},
      );
    });

    test('formats plain text and markdown export files', () {
      final entry = HistoryEntry(
        uuid: 'u-2',
        sessionId: '20261228/01',
        transcript: 'メモ内容',
        reply: '返信内容',
        sentAt: '2026-12-28T12:00:00Z',
      );
      expect(TranscriptExporter.suggestedFileName(entry), 'clip_20261228_01.txt');
      expect(
        TranscriptExporter.suggestedFileName(entry, markdown: true),
        'clip_20261228_01.md',
      );
      final md = TranscriptExporter.formatEntry(entry, markdown: true);
      expect(md, contains('# reSpeaker Clip'));
      expect(md, contains('メモ内容'));
      expect(md, contains('返信内容'));
    });

    test('TranscriptExporter forwards shareFileToGoogleDrive with Drive package', () async {
      const channel = MethodChannel('com.oquno.respeaker_clip_transcriber/export_drive_test');
      MethodCall? captured;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(channel, (call) async {
        captured = call;
        return true;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(channel, null);
      });

      final exporter = TranscriptExporter(channel: channel);
      final entry = HistoryEntry(
        uuid: 'u-3',
        sessionId: 'clip_03',
        transcript: 'ドライブに保存したいメモ',
        sentAt: '2026-12-28T12:00:00Z',
      );
      await exporter.shareFileToGoogleDrive(entry);
      expect(captured?.method, 'shareFile');
      final args = captured?.arguments as Map<Object?, Object?>;
      expect(args['targetPackage'], TranscriptExporter.googleDrivePackage);
      expect(args['fileName'], 'clip_clip_03.txt');
    });
  });
}
