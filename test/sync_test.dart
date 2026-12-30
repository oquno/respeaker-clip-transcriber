import 'dart:io';
import 'dart:typed_data';

import 'package:respeaker_clip_transcriber/src/clip_link.dart';
import 'package:respeaker_clip_transcriber/src/history.dart';
import 'package:respeaker_clip_transcriber/src/pipeline.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';
import 'package:respeaker_clip_transcriber/src/transcriber.dart';
import 'package:respeaker_clip_transcriber/src/tts.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;

class _FakeSyncClipLink extends ClipLink {
  final Map<String, Directory> dirs;
  final List<ClipSessionSummary> remoteSessions;
  final String? activeRecordingId;
  final List<String> downloadLog = [];
  int activeDownloads = 0;
  int maxConcurrentDownloads = 0;
  String? failOnceForSession;

  _FakeSyncClipLink({
    required this.dirs,
    required this.remoteSessions,
    this.activeRecordingId,
  });

  @override
  bool get isConnected => true;

  @override
  Future<String?> getActiveRecordingSessionId() async => activeRecordingId;

  @override
  Future<List<ClipSessionSummary>> listAllSessions({
    int perPage = 10,
    int maxPages = 100,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      remoteSessions;

  @override
  Future<Directory> downloadSession(String sessionId) async {
    activeDownloads++;
    if (activeDownloads > maxConcurrentDownloads) {
      maxConcurrentDownloads = activeDownloads;
    }
    downloadLog.add(sessionId);
    try {
      await Future<void>.delayed(const Duration(milliseconds: 10));
      if (failOnceForSession == sessionId) {
        failOnceForSession = null;
        throw StateError('transient BLE drop');
      }
      return dirs[sessionId]!;
    } finally {
      activeDownloads--;
    }
  }
}

class _MapTranscriber implements Transcriber {
  final Map<String, String> bySession;
  _MapTranscriber(this.bySession);

  @override
  Future<String> transcribe(File oggFile) async {
    final base = p.basenameWithoutExtension(oggFile.path);
    return bySession[base] ?? 'text:$base';
  }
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

  group('ClipLink.parseSessionListResponse', () {
    test('parses current Clip firmware data.sessions format', () {
      final parsed = ClipLink.parseSessionListResponse({
        'ok': true,
        'data': {
          'sessions': [
            {'id': '20261228100000', 'files': 2, 'size': 12000, 'bookmarks': 1},
            {'id': '20261228110000', 'files': 0, 'size': 0, 'bookmarks': 0},
          ],
          'total': 2,
        },
      });
      expect(parsed.total, 2);
      expect(parsed.sessions.map((s) => s.id).toList(), [
        '20261228100000',
        '20261228110000',
      ]);
      expect(parsed.sessions[0].isExplicitlyEmpty, isFalse);
      expect(parsed.sessions[1].isExplicitlyEmpty, isTrue);
    });

    test('parses fallback data.items / REC path format and deduplicates', () {
      final parsed = ClipLink.parseSessionListResponse({
        'ok': true,
        'data': {
          'items': [
            {'path': 'REC/20261228_090000.opus', 'size': 8000},
            {'path': 'REC/20261228_090000/0001.opus', 'size': 8000},
            {'session': '20261228_091500', 'bytes': 4000},
          ],
          'count': 2,
        },
      });
      expect(parsed.total, 2);
      expect(parsed.sessions.map((s) => s.id).toList(), [
        '20261228_090000',
        '20261228_091500',
      ]);
    });
  });

  group('Pipeline.syncRecordedSessions', () {
    late Directory tmpDir;
    late Map<String, Directory> dirs;

    Directory makeSessionDir(String id) {
      final d = Directory(p.join(tmpDir.path, id))..createSync();
      File(p.join(d.path, '0000.opus')).writeAsBytesSync(_rawOpus(100));
      return d;
    }

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_sync_test_');
      dirs = {
        '20261228100000': makeSessionDir('20261228100000'),
        '20261228110000': makeSessionDir('20261228110000'),
        '20261228120000': makeSessionDir('20261228120000'),
      };
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('syncs unprocessed sessions oldest-first, skips processed, active, and empty', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      await history.markProcessed('20261228100000'); // already done

      final clip = _FakeSyncClipLink(
        dirs: dirs,
        activeRecordingId: '20261228120000', // currently recording
        remoteSessions: const [
          ClipSessionSummary(id: '20261228120000', files: 1, sizeBytes: 5000),
          ClipSessionSummary(id: '20261228110000', files: 2, sizeBytes: 9000),
          ClipSessionSummary(id: '20261228100000', files: 2, sizeBytes: 9000),
          ClipSessionSummary(id: '20261228090000', files: 0, sizeBytes: 0), // empty
        ],
      );
      final settings = Settings();
      expect(settings.autoSyncOnConnect, isTrue);

      final pipeline = Pipeline(
        settings: settings,
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _MapTranscriber({
          '20261228110000': 'オフライン中に録音したメモ',
        }),
      );

      final count = await pipeline.syncRecordedSessions();
      expect(count, 1);
      expect(clip.downloadLog, ['20261228110000']);
      expect(clip.maxConcurrentDownloads, 1);

      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.sessionId, '20261228110000');
      expect(entries.first.transcript, 'オフライン中に録音したメモ');
      expect(entries.first.status, 'transcribed');
    });

    test('serializes concurrent sync and stop-event enqueue and retries failed sessions cleanly', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);

      final clip = _FakeSyncClipLink(
        dirs: dirs,
        remoteSessions: const [
          ClipSessionSummary(id: '20261228110000', files: 1, sizeBytes: 5000),
          ClipSessionSummary(id: '20261228100000', files: 1, sizeBytes: 5000),
        ],
      )..failOnceForSession = '20261228100000';

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _MapTranscriber({
          '20261228100000': '1件目',
          '20261228110000': '2件目',
          '20261228120000': '3件目',
        }),
      );

      // First sync: 100000 fails transiently, 110000 succeeds; live 120000 enqueued concurrently.
      final f1 = pipeline.syncRecordedSessions();
      final f2 = pipeline.enqueueSession('20261228120000');
      await Future.wait([f1, f2]);

      expect(clip.maxConcurrentDownloads, 1);
      expect(history.isProcessed('20261228100000'), isFalse);
      expect(history.isProcessed('20261228110000'), isTrue);
      expect(history.isProcessed('20261228120000'), isTrue);

      // Second sync retries 100000 and replaces the earlier error entry (no duplicate!).
      final retried = await pipeline.syncRecordedSessions();
      expect(retried, 1);
      expect(history.isProcessed('20261228100000'), isTrue);

      final entries = await history.all();
      expect(entries.length, 3);
      final retriedEntry =
          entries.firstWhere((e) => e.sessionId == '20261228100000');
      expect(retriedEntry.status, 'transcribed');
      expect(retriedEntry.transcript, '1件目');
    });
  });
}
