import 'dart:async';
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

class _ProgressClipLink extends ClipLink {
  final Directory sessionDir;
  final Completer<void>? gate;
  final List<ClipDownloadProgress> simulatedProgress;
  final List<ClipSessionSummary> remoteSessions;

  _ProgressClipLink({
    required this.sessionDir,
    this.gate,
    this.simulatedProgress = const [],
    this.remoteSessions = const [],
  });

  @override
  bool get isConnected => true;

  @override
  Future<String?> getActiveRecordingSessionId() async => null;

  @override
  Future<List<ClipSessionSummary>> listAllSessions({
    int perPage = 10,
    int maxPages = 100,
    Duration timeout = const Duration(seconds: 10),
  }) async =>
      remoteSessions;

  @override
  Future<Directory> downloadSessionWithProgress(
    String sessionId, {
    void Function(ClipDownloadProgress progress)? onProgress,
    ClipWifiSyncConfig? wifiSync,
    Duration inactivityTimeout = const Duration(seconds: 60),
    int maxConsecutiveNoProgress = 3,
    int maxTotalSegments = 24,
  }) async {
    for (final p in simulatedProgress) {
      onProgress?.call(p);
    }
    if (gate != null) {
      await gate!.future;
    }
    return sessionDir;
  }
}

class _ProgressTranscriber implements ProgressTranscriber {
  final String text;
  final List<(String, double?)> updates;

  _ProgressTranscriber(this.text, {this.updates = const []});

  @override
  Future<String> transcribe(File oggFile) => transcribeWithProgress(oggFile);

  @override
  Future<String> transcribeWithProgress(
    File oggFile, {
    void Function(String statusText, double? progress)? onProgress,
  }) async {
    for (final u in updates) {
      onProgress?.call(u.$1, u.$2);
    }
    return text;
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

  group('ClipDownloadProgress', () {
    test('formats file count, bytes, and percentage', () {
      const p = ClipDownloadProgress(
        completedFiles: 3,
        totalFiles: 8,
        receivedBytes: 3 * 1024 * 1024,
        totalBytes: 8 * 1024 * 1024,
      );
      expect(p.fraction, closeTo(0.375, 0.001));
      expect(p.formatMessage(), 'ダウンロード中 3/8ファイル・3.0 MB / 8.0 MB (38%)');
    });

    test('falls back cleanly when totals are unknown', () {
      const p = ClipDownloadProgress(
        completedFiles: 1,
        receivedBytes: 512 * 1024,
      );
      expect(p.fraction, isNull);
      expect(p.formatMessage(), 'ダウンロード中 1ファイル済・512.0 KB');
    });
  });

  group('Pipeline long-recording visibility and recovery', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('clip_longrec_test_');
    });

    tearDown(() async {
      if (tmpDir.existsSync()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('shows downloading entry immediately, streams download & STT progress, and updates same UUID', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);

      final sessionId = '20261228190000';
      final sessionDir = Directory(p.join(tmpDir.path, sessionId))..createSync();
      File(p.join(sessionDir.path, '0001.opus'))
          .writeAsBytesSync(_rawOpus(100));

      final downloadGate = Completer<void>();
      final clip = _ProgressClipLink(
        sessionDir: sessionDir,
        gate: downloadGate,
        simulatedProgress: const [
          ClipDownloadProgress(
            completedFiles: 4,
            totalFiles: 8,
            receivedBytes: 4 * 1024 * 1024,
            totalBytes: 8 * 1024 * 1024,
          ),
        ],
      );

      final progressEvents = <(String, String, double?)>[];
      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        onEntryProgress: (uuid, status, text, frac) {
          progressEvents.add((status, text, frac));
        },
        transcriberFactory: (_) => _ProgressTranscriber(
          '40分の長い会議の文字起こし結果',
          updates: const [
            ('端末内で文字起こし中… (50%) (500文字)', 0.5),
          ],
        ),
      );

      final future = pipeline.handleStoppedSession(sessionId);
      // Let it reach the download gate.
      await Future<void>.delayed(const Duration(milliseconds: 30));

      final midEntries = await history.all();
      expect(midEntries.length, 1);
      expect(midEntries.first.status, 'downloading');
      expect(midEntries.first.sessionId, sessionId);
      final initialUuid = midEntries.first.uuid;

      downloadGate.complete();
      await future;

      final finalEntries = await history.all();
      expect(finalEntries.length, 1);
      expect(finalEntries.first.uuid, initialUuid);
      expect(finalEntries.first.status, 'transcribed');
      expect(finalEntries.first.transcript, '40分の長い会議の文字起こし結果');

      expect(
        progressEvents.any((e) => e.$1 == 'downloading' && e.$2.contains('4/8ファイル')),
        isTrue,
      );
      expect(
        progressEvents.any((e) => e.$1 == 'transcribing' && e.$3 == 0.5),
        isTrue,
      );
    });

    test('recovers interrupted downloading card in-place on retry without duplicating', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228191000';
      await history.upsert(HistoryEntry(
        uuid: 'interrupted-uuid',
        sessionId: sessionId,
        transcript: '',
        sentAt: '2026-12-28T10:10:00Z',
        status: 'downloading',
        progressText: 'ダウンロード中 2/8ファイル',
      ));

      final sessionDir = Directory(p.join(tmpDir.path, sessionId))..createSync();
      File(p.join(sessionDir.path, '0001.opus'))
          .writeAsBytesSync(_rawOpus(100));

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: _ProgressClipLink(sessionDir: sessionDir),
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _ProgressTranscriber('再開して完了'),
      );

      await pipeline.handleStoppedSession(sessionId);

      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.uuid, 'interrupted-uuid');
      expect(entries.first.status, 'transcribed');
      expect(entries.first.transcript, '再開して完了');
    });

    test('treats empty downloaded dir as error instead of marking processed', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228192000';
      final emptyDir = Directory(p.join(tmpDir.path, sessionId))..createSync();

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: _ProgressClipLink(sessionDir: emptyDir),
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _ProgressTranscriber('unused'),
      );

      await pipeline.handleStoppedSession(sessionId);

      expect(history.isProcessed(sessionId), isFalse);
      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.status, 'error');
      expect(entries.first.progressText, contains('音声ファイルがありません'));
    });

    test('removes temporary card when recording is genuinely shorter than 1 second', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      final sessionId = '20261228193000';
      final shortDir = Directory(p.join(tmpDir.path, sessionId))..createSync();
      // 10 frames = 0.2s (< 1.0s)
      File(p.join(shortDir.path, '0001.opus')).writeAsBytesSync(_rawOpus(10));

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: _ProgressClipLink(sessionDir: shortDir),
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _ProgressTranscriber('unused'),
      );

      await pipeline.handleStoppedSession(sessionId);

      expect(history.isProcessed(sessionId), isTrue);
      expect(await history.all(), isEmpty);
    });

    test('auto-recovers large phantom-processed session missing from history.jsonl', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);

      const phantom40m = '20261228194000';
      const alreadyInHistory = '20261228193500';
      await history.markProcessed(phantom40m);
      await history.markProcessed(alreadyInHistory);
      await history.upsert(HistoryEntry(
        uuid: 'existing-ok',
        sessionId: alreadyInHistory,
        transcript: 'これはすでに一覧にある',
        sentAt: '2026-12-28T10:35:00Z',
        status: 'transcribed',
      ));

      final sessionDir = Directory(p.join(tmpDir.path, phantom40m))
        ..createSync();
      File(p.join(sessionDir.path, '0001.opus'))
          .writeAsBytesSync(_rawOpus(100));

      final clip = _ProgressClipLink(
        sessionDir: sessionDir,
        remoteSessions: const [
          ClipSessionSummary(
            id: phantom40m,
            files: 8,
            sizeBytes: 8 * 1024 * 1024,
          ),
          ClipSessionSummary(
            id: alreadyInHistory,
            files: 2,
            sizeBytes: 256 * 1024,
          ),
        ],
      );

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: clip,
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _ProgressTranscriber('自動復旧された40分録音'),
      );

      final count = await pipeline.syncRecordedSessions();
      expect(count, 1);

      final entries = await history.all();
      expect(entries.length, 2);
      expect(
        entries.any((e) =>
            e.sessionId == phantom40m && e.transcript == '自動復旧された40分録音'),
        isTrue,
      );
    });

    test('enqueueSession with force=true clears processed flag and re-transcribes', () async {
      final history = HistoryStore();
      await history.init(directory: tmpDir);
      const sid = '20261228195000';
      await history.markProcessed(sid);

      final sessionDir = Directory(p.join(tmpDir.path, sid))..createSync();
      File(p.join(sessionDir.path, '0001.opus'))
          .writeAsBytesSync(_rawOpus(100));

      final pipeline = Pipeline(
        settings: Settings(),
        history: history,
        clip: _ProgressClipLink(sessionDir: sessionDir),
        speaker: _NoopSpeaker(),
        onStatus: (_) {},
        transcriberFactory: (_) => _ProgressTranscriber('強制再取得テキスト'),
      );

      await pipeline.enqueueSession(sid, force: true);
      final entries = await history.all();
      expect(entries.length, 1);
      expect(entries.first.transcript, '強制再取得テキスト');
    });
  });
}
