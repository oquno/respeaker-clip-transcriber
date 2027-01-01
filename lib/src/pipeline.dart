import 'dart:async';
import 'dart:io';
import 'dart:isolate';
import 'dart:typed_data';

import 'package:path/path.dart' as p;
import 'package:uuid/uuid.dart';

import 'clip_link.dart';
import 'exporter.dart';
import 'google_drive_sync.dart';
import 'history.dart';
import 'mail_bridge.dart';
import 'ogg_muxer.dart';
import 'settings.dart';
import 'transcriber.dart';
import 'tts.dart';
import 'webhook.dart';

({int frameCount, Uint8List? oggBytes}) _parseAndMuxChunkPaths(
  List<String> chunkPaths,
) {
  final frames = <Uint8List>[];
  for (final path in chunkPaths) {
    final bytes = File(path).readAsBytesSync();
    frames.addAll(parseRawFrames(bytes));
  }
  if (frames.length * 0.02 < 1.0) {
    return (frameCount: frames.length, oggBytes: null);
  }
  return (frameCount: frames.length, oggBytes: muxOggOpus(frames));
}

Future<({int frameCount, Uint8List? oggBytes})> _muxChunkPathsInIsolate(
  List<String> chunkPaths,
) =>
    Isolate.run(() => _parseAndMuxChunkPaths(chunkPaths));

/// download -> Ogg mux -> transcribe -> optional auto-save/webhook/email -> TTS.
/// Also provides serialized FIFO session processing and post-connect sync of
/// previously recorded sessions on the Clip.
class Pipeline {
  final Settings settings;
  final HistoryStore history;
  final ClipLink clip;
  final Speaker speaker;
  final void Function(String) onStatus;
  final Future<void> Function()? onHistoryChanged;
  final void Function(
    String uuid,
    String status,
    String progressText,
    double? fraction,
  )? onEntryProgress;
  final Transcriber Function(Settings)? transcriberFactory;
  final MailBridge Function(Settings)? mailFactory;
  final WebhookClient webhookClient;
  final TranscriptExporter exporter;
  final GoogleDriveSync driveSync;

  final List<String> _pendingQueue = <String>[];
  final Set<String> _queuedOrActive = <String>{};
  Future<void>? _drainFuture;
  bool _syncingList = false;
  bool _syncingDrive = false;
  int _batchTotal = 0;
  int _batchIndex = 0;

  Pipeline({
    required this.settings,
    required this.history,
    required this.clip,
    required this.speaker,
    required this.onStatus,
    this.onHistoryChanged,
    this.onEntryProgress,
    this.transcriberFactory,
    this.mailFactory,
    WebhookClient? webhookClient,
    TranscriptExporter? exporter,
    GoogleDriveSync? driveSync,
  })  : webhookClient = webhookClient ?? WebhookClient(),
        exporter = exporter ?? TranscriptExporter(),
        driveSync = driveSync ?? GoogleDriveSync();

  bool get isBusy => _syncingList || _queuedOrActive.isNotEmpty;

  Transcriber _buildTranscriber() {
    if (transcriberFactory != null) return transcriberFactory!(settings);
    return switch (settings.transcriberBackend) {
      TranscriberBackend.local =>
        LocalOnDeviceTranscriber(paced: settings.localPaced),
      TranscriberBackend.tinyasr => TinyAsrTranscriber(),
      TranscriberBackend.openai => WhisperTranscriber(settings.openaiApiKey),
    };
  }

  MailBridge _buildMail() {
    if (mailFactory != null) return mailFactory!(settings);
    return MailBridge(
      gmailAddress: settings.gmailAddress,
      gmailAppPassword: settings.gmailAppPassword,
      recipientEmail: settings.recipientEmail,
    );
  }

  Future<void> _notifyHistory() async {
    await onHistoryChanged?.call();
  }

  /// Enqueues a single session for serialized download + transcription.
  /// When [force] is true, clears any stale processed flag so the session can
  /// be re-downloaded / re-transcribed.
  Future<void> enqueueSession(String sessionId, {bool force = false}) async {
    if (sessionId.isEmpty) return;
    if (force) {
      await history.unmarkProcessed(sessionId);
    }
    if (history.isProcessed(sessionId) ||
        _queuedOrActive.contains(sessionId)) {
      final existing = _drainFuture;
      if (existing != null) await existing;
      return;
    }
    _queuedOrActive.add(sessionId);
    _pendingQueue.add(sessionId);
    if (_drainFuture != null) {
      _batchTotal++;
      await _drainFuture!;
      return;
    }
    _batchTotal = _pendingQueue.length;
    _batchIndex = 0;
    _drainFuture = _drainQueue();
    await _drainFuture!;
  }

  /// Minimum Clip session size (bytes) that clearly exceeds a <1s accidental
  /// button tap (~2-3 KB). If such a session was marked processed without any
  /// transcript in `history.jsonl` (e.g. from pre-v0.8.0 empty download skips),
  /// auto-recover it during sync.
  static const int phantomProcessedRecoverThresholdBytes = 10 * 1024;

  /// Lists all sessions stored on the connected Clip, filters out processed and
  /// currently-recording sessions, and downloads + transcribes them in order.
  /// Returns the number of newly queued sessions.
  Future<int> syncRecordedSessions({bool silentIfNone = false}) async {
    if (_syncingList) return 0;
    if (!clip.isConnected) {
      if (!silentIfNone) onStatus('Clipに未接続です');
      return 0;
    }
    _syncingList = true;
    final toSync = <ClipSessionSummary>[];
    try {
      onStatus('録音済みデータを確認中…');
      final activeId = await clip.getActiveRecordingSessionId();
      final sessions = await clip.listAllSessions();
      final transcribedIds = await history.transcribedSessionIds();
      for (final s in sessions) {
        if (s.id.isEmpty) continue;
        if (activeId != null && s.id == activeId) continue;
        if (s.isExplicitlyEmpty) continue;
        if (_queuedOrActive.contains(s.id)) continue;
        if (history.isProcessed(s.id)) {
          final missingFromHistory = !transcribedIds.contains(s.id);
          final clearlyNotShort = (s.sizeBytes ?? 0) >=
              phantomProcessedRecoverThresholdBytes;
          if (missingFromHistory && clearlyNotShort) {
            await history.unmarkProcessed(s.id);
          } else {
            continue;
          }
        }
        toSync.add(s);
      }
      // Process oldest first (Clip session IDs are chronological timestamps).
      toSync.sort((a, b) => a.id.compareTo(b.id));
    } catch (e) {
      onStatus('同期リスト取得エラー: $e');
      return 0;
    } finally {
      _syncingList = false;
    }

    if (toSync.isEmpty) {
      if (!silentIfNone) {
        onStatus('未処理の録音はありません');
      } else {
        onStatus('接続中（ボタン長押しで録音）');
      }
      return 0;
    }

    onStatus('未処理の録音 ${toSync.length}件を同期します…');
    Future<void>? wait;
    for (final s in toSync) {
      wait = enqueueSession(s.id);
    }
    if (wait != null) {
      await wait;
    }
    return toSync.length;
  }

  Future<void> _drainQueue() async {
    try {
      while (_pendingQueue.isNotEmpty) {
        final sessionId = _pendingQueue.removeAt(0);
        _batchIndex++;
        final prefix = _batchTotal > 1 ? '[$_batchIndex/$_batchTotal] ' : '';
        try {
          await handleStoppedSession(sessionId, statusPrefix: prefix);
        } finally {
          _queuedOrActive.remove(sessionId);
        }
      }
    } finally {
      _batchTotal = 0;
      _batchIndex = 0;
      _drainFuture = null;
    }
  }

  Future<void> handleStoppedSession(
    String sessionId, {
    String statusPrefix = '',
  }) async {
    if (history.isProcessed(sessionId)) return;
    void report(String msg) => onStatus('$statusPrefix$msg');

    final existingErrorUuid = await history.findFailedUuidForSession(sessionId);
    final ref = existingErrorUuid ?? const Uuid().v4();
    var entry = HistoryEntry(
      uuid: ref,
      sessionId: sessionId,
      transcript: '',
      sentAt: DateTime.now().toIso8601String(),
      status: 'downloading',
      progressText: '録音をダウンロード中…',
    );
    void reportProgress(String phaseStatus, String msg, {double? fraction}) {
      entry.status = phaseStatus;
      entry.progressText = msg;
      report(msg);
      onEntryProgress?.call(ref, phaseStatus, msg, fraction);
    }

    await history.upsert(entry);
    await _notifyHistory();
    reportProgress('downloading', '録音をダウンロード中…');

    try {
      final dir = await clip.downloadSessionWithProgress(
        sessionId,
        wifiSync: settings.wifiSyncEnabled
            ? ClipWifiSyncConfig(
                enabled: true,
                thresholdBytes: settings.wifiSyncThresholdKb * 1024,
                allowHotspotFallback: settings.wifiHotspotFallbackEnabled,
              )
            : null,
        onProgress: (p) => reportProgress(
          'downloading',
          p.formatMessage(),
          fraction: p.fraction,
        ),
      );
      final chunks = dir
          .listSync()
          .whereType<File>()
          .where((f) => f.path.toLowerCase().endsWith('.opus'))
          .toList()
        ..sort((a, b) => a.path.compareTo(b.path));
      if (chunks.isEmpty) {
        throw StateError('ダウンロードされた音声ファイルがありません');
      }

      entry.status = 'transcribing';
      entry.progressText = '音声データを結合中… (${chunks.length}ファイル)';
      await history.upsert(entry);
      await _notifyHistory();
      reportProgress('transcribing', entry.progressText!);

      final chunkPaths = chunks.map((f) => f.path).toList();
      final muxed = await _muxChunkPathsInIsolate(chunkPaths);
      if (muxed.oggBytes == null) {
        report('短すぎる録音をスキップ');
        await history.deleteByUuid(ref);
        await history.markProcessed(sessionId);
        await _notifyHistory();
        return;
      }
      final oggFile = File(p.join(dir.path, '$sessionId.ogg'));
      await oggFile.writeAsBytes(muxed.oggBytes!, flush: true);

      final startTranscribeMsg = switch (settings.transcriberBackend) {
        TranscriberBackend.local => '端末内で文字起こし中…',
        TranscriberBackend.tinyasr => 'TinyASR で文字起こし中…',
        TranscriberBackend.openai => 'Whisper APIで文字起こし中…',
      };
      reportProgress('transcribing', startTranscribeMsg);

      final transcriber = _buildTranscriber();
      final transcript = transcriber is ProgressTranscriber
          ? await transcriber.transcribeWithProgress(
              oggFile,
              onProgress: (text, frac) => reportProgress(
                'transcribing',
                text,
                fraction: frac,
              ),
            )
          : await transcriber.transcribe(oggFile);
      if (transcript.isEmpty) throw StateError('empty transcript');

      entry = HistoryEntry(
        uuid: ref,
        sessionId: sessionId,
        transcript: transcript,
        sentAt: entry.sentAt,
        status: 'transcribed',
      );
      await history.upsert(entry);
      await history.markProcessed(sessionId);
      await _notifyHistory();
      if (settings.autoDeleteLocalAudioAfterTranscribe) {
        try {
          if (await dir.exists()) {
            await dir.delete(recursive: true);
          }
        } catch (_) {}
      }
    } catch (e) {
      entry.status = 'error';
      entry.progressText = '$e';
      report('エラー: $e');
      await history.upsert(entry);
      await _notifyHistory();
      return;
    }

    // Run non-blocking auto destinations first (folder save, Google Drive, webhook).
    if (settings.autoSaveEnabled && settings.isAutoSaveConfigured) {
      try {
        report('指定フォルダへ保存中…');
        entry.savedUri = await exporter.saveEntryToFolder(
          entry,
          treeUri: settings.autoSaveTreeUri,
          markdown: settings.exportMarkdown,
        );
        await history.upsert(entry);
        await _notifyHistory();
      } catch (e) {
        report('フォルダ自動保存エラー: $e');
      }
    }

    if (settings.driveAutoSyncEnabled && settings.isDriveSyncConfigured) {
      await syncAllToGoogleDrive(silentIfNone: true);
    }

    if (settings.webhookEnabled && settings.isWebhookConfigured) {
      await sendEntryToWebhook(entry, silentOnSuccess: true);
    }

    if (settings.autoDeleteRemoteAfterSync) {
      final latest = await history.findByUuid(entry.uuid) ?? entry;
      final driveOk = !(settings.driveAutoSyncEnabled &&
              settings.isDriveSyncConfigured) ||
          latest.driveSyncStatus == 'synced';
      final folderOk = !(settings.autoSaveEnabled &&
              settings.isAutoSaveConfigured) ||
          (latest.savedUri != null && latest.savedUri!.isNotEmpty);
      if (driveOk && folderOk) {
        try {
          await clip.deleteRemoteSession(sessionId);
        } catch (_) {}
      }
    }

    if (settings.sendAll) {
      if (settings.isMailConfigured) {
        await sendEntryToEmail(entry);
      } else {
        report('文字起こし完了（メール設定が未入力のため送信スキップ）');
      }
    } else {
      report('文字起こし完了（履歴から送信・共有できます）');
    }
  }

  /// Sends an already-transcribed entry via email and waits for a reply.
  Future<void> sendEntryToEmail(HistoryEntry entry) async {
    if (!settings.isMailConfigured) {
      onStatus('Gmailアドレス・アプリパスワード・送信先アドレスを設定してください');
      throw StateError('メール送信設定（Gmail・送信先）が未設定です');
    }
    try {
      final mail = _buildMail();
      onStatus('メール送信中…');
      await mail.sendTranscript(
        entry.transcript,
        entry.uuid,
        sessionId: entry.sessionId,
      );
      entry.status = 'sent';
      await history.upsert(entry);
      await _notifyHistory();

      onStatus('返信待ち…');
      final reply = await mail.waitForReply(entry.uuid);
      if (reply == null) {
        entry.status = 'timeout';
        onStatus('返信タイムアウト');
      } else {
        entry.reply = reply;
        entry.status = 'replied';
        if (settings.driveAutoSyncEnabled && settings.isDriveSyncConfigured) {
          // Mark dirty so the Drive file is updated with the reply too.
          entry.driveSyncStatus = null;
        }
        onStatus('返信あり');
        if (settings.autoTts) await speaker.speak(reply);
      }
    } catch (e) {
      entry.status = 'error';
      onStatus('送信エラー: $e');
    }
    await history.upsert(entry);
    await _notifyHistory();
    if (entry.status == 'replied' &&
        settings.driveAutoSyncEnabled &&
        settings.isDriveSyncConfigured) {
      await syncAllToGoogleDrive(silentIfNone: true);
    }
  }

  /// Automatically uploads ALL unsynced transcripts in history to Google Drive.
  /// Returns the number of entries synced in this sweep.
  Future<int> syncAllToGoogleDrive({bool silentIfNone = false}) async {
    if (_syncingDrive) return 0;
    if (!settings.isDriveSyncConfigured) {
      if (!silentIfNone) onStatus('Google Drive同期設定が未入力です');
      return 0;
    }
    _syncingDrive = true;
    var syncedCount = 0;
    try {
      final all = (await history.all()).reversed.toList();
      final pending = all
          .where((e) =>
              e.transcript.trim().isNotEmpty && e.driveSyncStatus != 'synced')
          .toList();
      if (pending.isEmpty) {
        if (!silentIfNone) onStatus('Google Driveに未同期の文字起こしはありません');
        return 0;
      }
      for (var i = 0; i < pending.length; i++) {
        final item = pending[i];
        final prefix =
            pending.length > 1 ? '[${i + 1}/${pending.length}] ' : '';
        onStatus('${prefix}Google Driveへ自動同期中…');
        try {
          final result = await driveSync.uploadEntry(
            mode: settings.driveSyncMode,
            entry: item,
            markdown: settings.exportMarkdown,
            folderName: settings.driveFolderName,
            scriptUrl: settings.driveScriptUrl,
            scriptToken: settings.driveScriptToken,
            oauthClientId: settings.driveOAuthClientId,
            oauthClientSecret: settings.driveOAuthClientSecret,
            oauthRefreshToken: settings.driveOAuthRefreshToken,
            folderId: settings.driveFolderId,
          );
          item.driveSyncStatus = 'synced';
          item.driveFileId = result.fileId;
          item.driveFileUrl = result.fileUrl;
          syncedCount++;
        } catch (e) {
          item.driveSyncStatus = 'error';
          onStatus('Google Drive同期エラー: $e');
        }
        await history.upsert(item);
        await _notifyHistory();
      }
      if (!silentIfNone || syncedCount > 0) {
        onStatus('Google Driveへ $syncedCount件 同期しました');
      }
      return syncedCount;
    } finally {
      _syncingDrive = false;
    }
  }

  /// Sends an entry's transcript to the configured arbitrary Webhook URL.
  Future<void> sendEntryToWebhook(
    HistoryEntry entry, {
    bool silentOnSuccess = false,
  }) async {
    if (!settings.isWebhookConfigured) {
      onStatus('Webhook URL が未設定です');
      throw StateError('Webhook URL が設定されていません');
    }
    try {
      onStatus('Webhookへ送信中…');
      await webhookClient.send(
        url: settings.webhookUrl,
        entry: entry,
        format: settings.webhookFormat,
        customHeadersRaw: settings.webhookHeaders,
      );
      entry.webhookStatus = 'sent';
      if (!silentOnSuccess) onStatus('Webhookへ送信しました');
    } catch (e) {
      entry.webhookStatus = 'error';
      onStatus('Webhook送信エラー: $e');
      await history.upsert(entry);
      await _notifyHistory();
      if (!silentOnSuccess) rethrow;
      return;
    }
    await history.upsert(entry);
    await _notifyHistory();
  }
}
