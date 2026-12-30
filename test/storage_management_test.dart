import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:respeaker_clip_transcriber/src/clip_link.dart';
import 'package:respeaker_clip_transcriber/src/google_drive_sync.dart';
import 'package:respeaker_clip_transcriber/src/history.dart';
import 'package:respeaker_clip_transcriber/src/local_storage.dart';
import 'package:respeaker_clip_transcriber/src/pipeline.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';
import 'package:respeaker_clip_transcriber/src/transcriber.dart';
import 'package:respeaker_clip_transcriber/src/tts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:path/path.dart' as p;

class _FakeStorageClipLink extends ClipLink {
  final Map<String, Directory> dirs;
  final List<String> deletedRemoteSessions = [];

  _FakeStorageClipLink(this.dirs);

  @override
  bool get isConnected => true;

  @override
  Future<Directory> downloadSession(String sessionId) async => dirs[sessionId]!;

  @override
  Future<bool> deleteRemoteSession(
    String sessionId, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    deletedRemoteSessions.add(sessionId);
    return true;
  }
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

  group('ClipLink storage AT parsers', () {
    test('parseStorageResponse parses firmware data payload', () {
      final info = ClipLink.parseStorageResponse({
        'ok': true,
        'data': {
          'total_mb': 30720,
          'free_mb': 28500,
          'used_mb': 2220,
          'used_pct': 7,
          'recorded_mb': 142,
          'unsynced': true,
        },
      });
      expect(info.mounted, isTrue);
      expect(info.totalMb, 30720);
      expect(info.freeMb, 28500);
      expect(info.usedMb, 2220);
      expect(info.usedPercent, 7);
      expect(info.recordedMb, 142);
      expect(info.unsynced, isTrue);

      final unmounted = ClipLink.parseStorageResponse({
        'ok': true,
        'data': {'mounted': false, 'total_mb': 30720, 'free_mb': 30720},
      });
      expect(unmounted.mounted, isFalse);
    });

    test('summarizeSessions totals non-empty sessions with byte-accurate formatting', () {
      final stats = ClipLink.summarizeSessions(const [
        ClipSessionSummary(id: '20261228100000', files: 1, sizeBytes: 42000),
        ClipSessionSummary(id: '20261228110000', files: 2, sizeBytes: 183400),
        ClipSessionSummary(id: '20261228120000', files: 0, sizeBytes: 0),
      ]);
      expect(stats.sessionCount, 2);
      expect(stats.fileCount, 3);
      expect(stats.totalBytes, 225400);
      expect(stats.formatSize(), '220.1 KB');
    });

    test('parseAutoDeleteResponse handles off and integer days', () {
      expect(
        ClipLink.parseAutoDeleteResponse({
          'ok': true,
          'data': {'autodel': 'off'},
        }),
        isNull,
      );
      expect(
        ClipLink.parseAutoDeleteResponse({
          'ok': true,
          'data': {'autodel': 7},
        }),
        7,
      );
      expect(
        ClipLink.parseAutoDeleteResponse({
          'ok': true,
          'data': {'autodel': '14'},
        }),
        14,
      );
      expect(
        ClipLink.parseAutoDeleteResponse({'ok': true, 'data': {}}),
        isNull,
      );
    });

    test('parseGcResponse parses removed, empty, and synced counts', () {
      final res = ClipLink.parseGcResponse({
        'ok': true,
        'data': {'removed': 5, 'empty': 2, 'synced': 3},
      });
      expect(res.removed, 5);
      expect(res.empty, 2);
      expect(res.synced, 3);
    });
  });

  group('LocalRecordingStorage', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_storage_test_');
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('inspects, deletes single session, and clears audio without touching history.jsonl', () async {
      final historyFile = File(p.join(tmpDir.path, 'history.jsonl'));
      await historyFile.writeAsString('{"uuid":"keep-me"}\n');

      final s1 = Directory(p.join(tmpDir.path, 'recordings', '20261228100000'))
        ..createSync(recursive: true);
      final s2 = Directory(p.join(tmpDir.path, 'recordings', '20261228110000'))
        ..createSync(recursive: true);
      await File(p.join(s1.path, '0000.opus')).writeAsBytes(Uint8List(1024));
      await File(p.join(s1.path, '20261228100000.ogg'))
          .writeAsBytes(Uint8List(2048));
      await File(p.join(s2.path, '0000.opus')).writeAsBytes(Uint8List(512));

      final storage = LocalRecordingStorage(baseDir: tmpDir);
      final stats = await storage.inspect();
      expect(stats.sessionDirs, 2);
      expect(stats.fileCount, 3);
      expect(stats.totalBytes, 3584);
      expect(stats.formatSize(), '3.5 KB');

      await storage.deleteSessionAudio('20261228100000');
      final afterOne = await storage.inspect();
      expect(afterOne.sessionDirs, 1);
      expect(afterOne.fileCount, 1);
      expect(afterOne.totalBytes, 512);
      expect(afterOne.formatSize(), '512 B');

      final freed = await storage.clearAllAudio();
      expect(freed, 512);
      final afterClear = await storage.inspect();
      expect(afterClear.sessionDirs, 0);
      expect(afterClear.fileCount, 0);
      expect(afterClear.totalBytes, 0);

      // history.jsonl outside recordings/ must remain intact.
      expect(await historyFile.exists(), isTrue);
      expect(await historyFile.readAsString(), '{"uuid":"keep-me"}\n');
    });
  });

  group('Pipeline auto-cleanup safety guards', () {
    late Directory tmpDir;

    Directory makeSessionDir(String id) {
      final d = Directory(p.join(tmpDir.path, 'recordings', id))
        ..createSync(recursive: true);
      File(p.join(d.path, '0000.opus')).writeAsBytesSync(_rawOpus(100));
      return d;
    }

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_cleanup_test_');
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('auto-cleanup settings default to false', () {
      final s = Settings();
      expect(s.autoDeleteRemoteAfterSync, isFalse);
      expect(s.autoDeleteLocalAudioAfterTranscribe, isFalse);
    });

    test('deletes local downloaded audio after transcription when enabled, keeping transcript history', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228170000';
      final sessionDir = makeSessionDir(sessionId);
      final clip = _FakeStorageClipLink({sessionId: sessionDir});
      final settings = Settings()..autoDeleteLocalAudioAfterTranscribe = true;

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('音声だけ自動削除テスト'),
      );

      await pipeline.handleStoppedSession(sessionId);

      expect(await sessionDir.exists(), isFalse);
      expect(clip.deletedRemoteSessions, isEmpty);
      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.transcript, '音声だけ自動削除テスト');
    });

    test('deletes Clip remote session when autoDeleteRemoteAfterSync is on and Drive sync succeeds', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228170500';
      final sessionDir = makeSessionDir(sessionId);
      final clip = _FakeStorageClipLink({sessionId: sessionDir});

      final settings = Settings()
        ..autoDeleteRemoteAfterSync = true
        ..driveAutoSyncEnabled = true
        ..driveSyncMode = DriveSyncMode.appsScript
        ..driveScriptUrl = 'https://script.google.com/macros/s/test/exec';

      final mockClient = MockClient((req) async {
        return http.Response(
          jsonEncode({'ok': true, 'fileId': 'drv_123', 'fileUrl': 'https://drive.google.com/file/d/drv_123/view'}),
          200,
        );
      });

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('Drive成功後にClipから削除'),
        driveSync: GoogleDriveSync(client: mockClient),
      );

      await pipeline.handleStoppedSession(sessionId);

      expect(clip.deletedRemoteSessions, [sessionId]);
      final entries = await history.all();
      expect(entries.first.driveSyncStatus, 'synced');
      // Local audio was NOT deleted because autoDeleteLocalAudioAfterTranscribe is false.
      expect(await sessionDir.exists(), isTrue);
    });

    test('does NOT delete Clip remote session when Drive sync fails', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228171000';
      final sessionDir = makeSessionDir(sessionId);
      final clip = _FakeStorageClipLink({sessionId: sessionDir});

      final settings = Settings()
        ..autoDeleteRemoteAfterSync = true
        ..driveAutoSyncEnabled = true
        ..driveSyncMode = DriveSyncMode.appsScript
        ..driveScriptUrl = 'https://script.google.com/macros/s/test/exec';

      final mockClient = MockClient((req) async {
        return http.Response('internal error', 500);
      });

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _FakeTranscriber('Drive失敗時はClipに残す'),
        driveSync: GoogleDriveSync(client: mockClient),
      );

      await pipeline.handleStoppedSession(sessionId);

      expect(clip.deletedRemoteSessions, isEmpty);
      final entries = await history.all();
      expect(entries.first.driveSyncStatus, 'error');
    });
  });
}
