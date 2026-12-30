import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:respeaker_clip_transcriber/src/clip_link.dart';
import 'package:respeaker_clip_transcriber/src/google_drive_sync.dart';
import 'package:respeaker_clip_transcriber/src/history.dart';
import 'package:respeaker_clip_transcriber/src/pipeline.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';
import 'package:respeaker_clip_transcriber/src/transcriber.dart';
import 'package:respeaker_clip_transcriber/src/tts.dart';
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

class _NoopSpeaker extends Speaker {
  @override
  Future<void> speak(String text) async {}
}

Uint8List _rawOpus(int frames) {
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

  group('GoogleDriveSync', () {
    test('Google Account mode uses Play Services token and retries once on 401', () async {
      const authChannel = MethodChannel('com.oquno.respeaker_clip_transcriber/google_drive_auth_test');
      var authCalls = 0;
      final clearedTokens = <String>[];
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(authChannel, (call) async {
        if (call.method == 'authorize') {
          authCalls++;
          return authCalls == 1 ? 'expired-tok' : 'fresh-tok';
        }
        if (call.method == 'clearToken') {
          clearedTokens.add((call.arguments as Map)['token'] as String);
          return null;
        }
        return null;
      });
      addTearDown(() {
        TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
            .setMockMethodCallHandler(authChannel, null);
      });

      final client = MockClient((req) async {
        if (req.headers['Authorization'] == 'Bearer expired-tok') {
          return http.Response('Unauthorized', 401);
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files') {
          final q = req.url.queryParameters['q'] ?? '';
          if (q.contains('application/vnd.google-apps.folder')) {
            return http.Response(jsonEncode({'files': [{'id': 'fld_1'}]}), 200);
          }
          return http.Response(jsonEncode({'files': []}), 200);
        }
        if (req.method == 'POST' && req.url.path == '/upload/drive/v3/files') {
          expect(req.headers['Authorization'], 'Bearer fresh-tok');
          return http.Response(jsonEncode({'id': 'file_ok'}), 200);
        }
        return http.Response('unexpected', 500);
      });

      final sync = GoogleDriveSync(
        client: client,
        auth: GoogleDriveAuth(channel: authChannel),
      );
      final entry = HistoryEntry(
        uuid: 'u-g1',
        sessionId: '20261228160000',
        transcript: 'Googleログイン自動保存',
        sentAt: '2026-12-28T16:00:00Z',
      );
      final res = await sync.uploadEntry(
        mode: DriveSyncMode.googleAccount,
        entry: entry,
      );
      expect(res.fileId, 'file_ok');
      expect(authCalls, 2);
      expect(clearedTokens, ['expired-tok']);
    });

    test('Apps Script mode follows 302 redirect with GET and parses fileId', () async {
      final calls = <String>[];
      Map<String, dynamic>? postedBody;
      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url}');
        if (req.method == 'POST') {
          postedBody = jsonDecode(req.body) as Map<String, dynamic>;
          return http.Response(
            '',
            302,
            headers: {
              'location': 'https://script.googleusercontent.com/macros/echo?id=1',
            },
          );
        }
        return http.Response(
          jsonEncode({
            'ok': true,
            'fileId': 'drv_file_123',
            'fileUrl': 'https://drive.google.com/file/d/drv_file_123/view',
          }),
          200,
        );
      });

      final sync = GoogleDriveSync(client: client);
      final entry = HistoryEntry(
        uuid: 'u-1',
        sessionId: '20261228150000',
        transcript: 'ドライブ自動同期テスト',
        sentAt: '2026-12-28T15:00:00Z',
      );
      final result = await sync.uploadEntry(
        mode: DriveSyncMode.appsScript,
        entry: entry,
        markdown: true,
        folderName: 'ClipNotes',
        scriptUrl: 'https://script.google.com/macros/s/abc/exec',
        scriptToken: 'my-secret',
      );

      expect(result.fileId, 'drv_file_123');
      expect(calls, [
        'POST https://script.google.com/macros/s/abc/exec',
        'GET https://script.googleusercontent.com/macros/echo?id=1',
      ]);
      expect(postedBody?['token'], 'my-secret');
      expect(postedBody?['folder'], 'ClipNotes');
      expect(postedBody?['filename'], 'clip_20261228150000.md');
    });

    test('OAuth Drive API mode refreshes token, creates folder, and uploads multipart', () async {
      final calls = <String>[];
      final client = MockClient((req) async {
        calls.add('${req.method} ${req.url.host}${req.url.path}');
        if (req.url.host == 'oauth2.googleapis.com') {
          return http.Response(
            jsonEncode({'access_token': 'ya29.test', 'expires_in': 3600}),
            200,
          );
        }
        if (req.method == 'GET' && req.url.path == '/drive/v3/files') {
          return http.Response(jsonEncode({'files': []}), 200);
        }
        if (req.method == 'POST' && req.url.path == '/drive/v3/files') {
          return http.Response(jsonEncode({'id': 'folder_99'}), 200);
        }
        if (req.method == 'POST' && req.url.path == '/upload/drive/v3/files') {
          expect(req.headers['Authorization'], 'Bearer ya29.test');
          expect(req.body, contains('folder_99'));
          expect(req.body, contains('OAuth直接保存'));
          return http.Response(
            jsonEncode({'id': 'file_77', 'webViewLink': 'https://drive/77'}),
            200,
          );
        }
        return http.Response('unexpected', 500);
      });

      final sync = GoogleDriveSync(client: client);
      final entry = HistoryEntry(
        uuid: 'u-2',
        sessionId: '20261228150500',
        transcript: 'OAuth直接保存',
        sentAt: '2026-12-28T15:05:00Z',
      );
      final res = await sync.uploadEntry(
        mode: DriveSyncMode.oauthApi,
        entry: entry,
        folderName: 'reSpeaker-Clip',
        oauthClientId: 'cid',
        oauthClientSecret: 'csec',
        oauthRefreshToken: 'rtok',
      );
      expect(res.fileId, 'file_77');
      expect(res.fileUrl, 'https://drive/77');
      expect(calls, [
        'POST oauth2.googleapis.com/token',
        'GET www.googleapis.com/drive/v3/files',
        'POST www.googleapis.com/drive/v3/files',
        'GET www.googleapis.com/drive/v3/files',
        'POST www.googleapis.com/upload/drive/v3/files',
      ]);
    });
  });

  group('Pipeline automatic Google Drive sync for all transcripts', () {
    late Directory tmpDir;
    late Directory sessionDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_drive_pipe_');
      sessionDir = Directory(p.join(tmpDir.path, 'session_new'))..createSync();
      File(p.join(sessionDir.path, '0000.opus'))
          .writeAsBytesSync(_rawOpus(100));
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('automatically syncs both older unsynced transcripts and newly transcribed session', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      // Seed an older unsynced transcript and an already-synced one.
      await history.upsert(HistoryEntry(
        uuid: 'old-synced',
        sessionId: '20261228100000',
        transcript: 'すでに同期済み',
        sentAt: '2026-12-28T10:00:00Z',
        status: 'transcribed',
        driveSyncStatus: 'synced',
        driveFileId: 'id-0',
      ));
      await history.upsert(HistoryEntry(
        uuid: 'old-pending',
        sessionId: '20261228110000',
        transcript: 'オフラインで未同期だったメモ',
        sentAt: '2026-12-28T11:00:00Z',
        status: 'transcribed',
      ));

      final uploadedSessions = <String>[];
      final mockHttp = MockClient((req) async {
        final body = jsonDecode(req.body) as Map<String, dynamic>;
        uploadedSessions.add(body['session_id'] as String);
        return http.Response(
          jsonEncode({'ok': true, 'fileId': 'f_${body['session_id']}'}),
          200,
        );
      });

      final settings = Settings()
        ..driveAutoSyncEnabled = true
        ..driveSyncMode = DriveSyncMode.appsScript
        ..driveScriptUrl = 'https://script.google.com/macros/s/demo/exec';

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: _FakeClipLink(sessionDir),
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('新しい文字起こし'),
        driveSync: GoogleDriveSync(client: mockHttp),
      );

      await pipeline.handleStoppedSession('session_new');

      // Both old unsynced and new session were uploaded automatically; already-synced skipped.
      expect(uploadedSessions, ['20261228110000', 'session_new']);
      final all = await history.all();
      expect(all.every((e) => e.driveSyncStatus == 'synced'), isTrue);
    });
  });
}
