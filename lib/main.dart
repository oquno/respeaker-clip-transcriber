import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';

import 'src/battery_sheet.dart';
import 'src/battery_tracker.dart';
import 'src/clip_link.dart';
import 'src/exporter.dart';
import 'src/foreground.dart';
import 'src/history.dart';
import 'src/pipeline.dart';
import 'src/settings.dart';
import 'src/settings_page.dart';
import 'src/tts.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const RespeakerClipTranscriberApp());
}

class RespeakerClipTranscriberApp extends StatelessWidget {
  const RespeakerClipTranscriberApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      title: 'reSpeaker Clip Transcriber',
      theme: ThemeData(useMaterial3: true, colorSchemeSeed: Colors.teal),
      home: const HomePage(),
    );
  }
}

class HomePage extends StatefulWidget {
  const HomePage({super.key});

  @override
  State<HomePage> createState() => _HomePageState();
}

class _HomePageState extends State<HomePage> {
  final _settings = Settings();
  final _history = HistoryStore();
  final _clip = ClipLink();
  final _batteryTracker = BatteryTracker();
  final _batteryAlertEvaluator = BatteryAlertEvaluator();
  final _batteryAlertNotifier = BatteryAlertNotifier();
  final _speaker = Speaker();
  final _exporter = TranscriptExporter();
  late final Pipeline _pipeline;

  String _status = '初期化中…';
  List<HistoryEntry> _entries = [];
  bool _started = false;
  bool _syncing = false;
  final Set<String> _sendingUuids = {};
  final Map<String, ({String status, String text, double? fraction})>
      _liveProgress = {};
  int _lastNotifUpdateMs = 0;

  @override
  void initState() {
    super.initState();
    _pipeline = Pipeline(
      settings: _settings,
      history: _history,
      clip: _clip,
      speaker: _speaker,
      exporter: _exporter,
      onStatus: (s) {
        if (mounted) setState(() => _status = s);
        final now = DateTime.now().millisecondsSinceEpoch;
        if (now - _lastNotifUpdateMs >= 3000) {
          _lastNotifUpdateMs = now;
          unawaited(updateForegroundNotification(s));
        }
      },
      onEntryProgress: (uuid, status, text, fraction) {
        if (!mounted) return;
        setState(() {
          _liveProgress[uuid] =
              (status: status, text: text, fraction: fraction);
        });
      },
      onHistoryChanged: _refresh,
    );
    _init();
  }

  Future<void> _init() async {
    await _settings.load();
    await _history.init();
    await _batteryTracker.init();
    await _refresh();
    _clip.status.listen((s) {
      // Do not overwrite active download/transcription progress on BLE status updates.
      if (mounted && !_pipeline.isBusy) setState(() => _status = s);
    });
    _clip.batteryUpdates.listen((st) async {
      await _batteryTracker.record(st);
      final prediction = _batteryTracker.predict();
      final decision = _batteryAlertEvaluator.evaluate(
        prediction,
        enabled: _settings.batteryAlertEnabled,
        lowPercentThreshold: _settings.batteryAlertLowPercent,
        remainingHoursThreshold: _settings.batteryAlertRemainingHours,
      );
      if (decision.cancelExistingAlerts) {
        unawaited(_batteryAlertNotifier.cancelAlerts());
      } else if (decision.alert != null) {
        unawaited(_batteryAlertNotifier.showAlert(decision.alert!));
      }
      if (mounted) setState(() {});
    });
    _clip.batteryLowEvents.listen((level) {
      final alert = _batteryAlertEvaluator.evaluateFirmwareLow(
        level,
        enabled: _settings.batteryAlertEnabled,
      );
      if (alert != null) {
        unawaited(_batteryAlertNotifier.showAlert(alert));
      }
    });
    if (!_settings.isConfigured) {
      setState(() => _status = _unconfiguredMessage());
      return;
    }
    if (_settings.driveAutoSyncEnabled && _settings.isDriveSyncConfigured) {
      unawaited(_pipeline.syncAllToGoogleDrive(silentIfNone: true));
    }
    await _startLink();
  }

  String _unconfiguredMessage() {
    if (!_settings.isTranscriberConfigured) {
      return '設定画面でOpenAI APIキーを入れるか、ローカル文字起こしを選んでください';
    }
    if (_settings.sendAll && !_settings.isMailConfigured) {
      return 'メール自動送信がONです。設定画面でGmailと送信先メールアドレスを入れてください';
    }
    return '設定を確認してください';
  }

  Future<void> _requestPermissions() async {
    final permissions = <Permission>[
      Permission.bluetoothScan,
      Permission.bluetoothConnect,
      Permission.locationWhenInUse,
      Permission.notification,
      if (_settings.wifiSyncEnabled && _settings.wifiHotspotFallbackEnabled)
        Permission.nearbyWifiDevices,
      if (_settings.transcriberBackend == TranscriberBackend.local)
        Permission.microphone,
    ];
    await permissions.request();
  }

  Future<void> _startLink() async {
    if (_started) {
      if (_settings.transcriberBackend == TranscriberBackend.local) {
        await Permission.microphone.request();
      }
      return;
    }
    _started = true;
    await _requestPermissions();
    await initForegroundService();
    await startForegroundService();
    _clip.stoppedSessions.listen((sessionId) async {
      await _pipeline.enqueueSession(sessionId);
      await _refresh();
    });
    _clip.connected.listen((_) async {
      if (mounted) setState(() {});
      if (_settings.autoSyncOnConnect) {
        await _syncRecordedSessions(silentIfNone: true);
      }
    });
    unawaited(_clip.start(preferredDeviceId: _settings.clipDeviceId).then((_) {
      _settings.clipDeviceId = _clip.deviceId;
      _settings.save();
    }));
  }

  Future<void> _syncRecordedSessions({bool silentIfNone = false}) async {
    if (_syncing) return;
    final canSyncClip = _clip.isConnected;
    final canSyncDrive =
        _settings.driveAutoSyncEnabled && _settings.isDriveSyncConfigured;
    if (!canSyncClip && !canSyncDrive) {
      if (!silentIfNone) _showSnack('Clipに未接続です');
      return;
    }
    if (mounted) setState(() => _syncing = true);
    try {
      var clipCount = 0;
      if (canSyncClip) {
        clipCount = await _pipeline.syncRecordedSessions(
          silentIfNone: silentIfNone,
        );
      }
      var driveCount = 0;
      if (canSyncDrive) {
        driveCount = await _pipeline.syncAllToGoogleDrive(
          silentIfNone: silentIfNone,
        );
      }
      await _refresh();
      if (!silentIfNone) {
        if (clipCount > 0 || driveCount > 0) {
          final parts = <String>[
            if (clipCount > 0) 'Clip録音 $clipCount件',
            if (driveCount > 0) 'Google Drive $driveCount件',
          ];
          _showSnack('同期しました（${parts.join(' / ')}）');
        } else {
          _showSnack('未処理のデータはありませんでした');
        }
      }
    } finally {
      if (mounted) setState(() => _syncing = false);
    }
  }

  Future<void> _refresh() async {
    final entries = await _history.all();
    final activeIds = entries
        .where((e) => e.status == 'downloading' || e.status == 'transcribing')
        .map((e) => e.uuid)
        .toSet();
    _liveProgress.removeWhere((k, _) => !activeIds.contains(k));
    if (mounted) setState(() => _entries = entries);
  }

  void _showSnack(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  Future<void> _copyText(String text, {String label = '文字起こし'}) async {
    await Clipboard.setData(ClipboardData(text: text));
    _showSnack('$labelをコピーしました');
  }

  Future<void> _shareText(HistoryEntry entry) async {
    try {
      await _exporter.shareText(
        entry.transcript,
        subject: 'reSpeaker Clip (${entry.sessionId})',
      );
    } catch (e) {
      _showSnack('共有エラー: $e');
    }
  }

  Future<void> _shareFile(HistoryEntry entry) async {
    try {
      await _exporter.shareFile(
        TranscriptExporter.formatEntry(entry,
            markdown: _settings.exportMarkdown),
        fileName: TranscriptExporter.suggestedFileName(entry,
            markdown: _settings.exportMarkdown),
        mimeType: _settings.exportMarkdown ? 'text/markdown' : 'text/plain',
      );
    } catch (e) {
      _showSnack('ファイル共有エラー: $e');
    }
  }

  Future<void> _saveToDrive(HistoryEntry entry) async {
    try {
      await _exporter.shareFileToGoogleDrive(
        entry,
        markdown: _settings.exportMarkdown,
      );
    } catch (e) {
      _showSnack('Google Drive 送信エラー: $e');
    }
  }

  Future<void> _saveDocument(HistoryEntry entry) async {
    try {
      final uri = await _exporter.saveEntryDocument(
        entry,
        markdown: _settings.exportMarkdown,
      );
      if (uri != null) {
        entry.savedUri = uri;
        await _history.upsert(entry);
        await _refresh();
        _showSnack('ファイルに保存しました');
      }
    } catch (e) {
      _showSnack('ファイル保存エラー: $e');
    }
  }

  Future<void> _sendToEmail(HistoryEntry entry) async {
    if (!_settings.isMailConfigured) {
      _showSnack('設定画面でGmailアドレス・アプリパスワード・送信先アドレスを入力してください');
      return;
    }
    if (_sendingUuids.contains(entry.uuid)) return;
    setState(() => _sendingUuids.add(entry.uuid));
    try {
      await _pipeline.sendEntryToEmail(entry);
    } catch (e) {
      _showSnack('送信エラー: $e');
    } finally {
      if (mounted) setState(() => _sendingUuids.remove(entry.uuid));
    }
  }

  Future<void> _sendToWebhook(HistoryEntry entry) async {
    if (!_settings.isWebhookConfigured) {
      _showSnack('設定画面で Webhook URL を入力してください');
      return;
    }
    try {
      await _pipeline.sendEntryToWebhook(entry);
      _showSnack('Webhookへ送信しました');
    } catch (e) {
      _showSnack('Webhook送信エラー: $e');
    }
  }

  String _statusLabel(String status) {
    return switch (status) {
      'downloading' => 'ダウンロード中',
      'transcribing' => '文字起こし中',
      'transcribed' => '文字起こし済み',
      'sent' => '返信待ち',
      'replied' => '返信あり',
      'timeout' => 'タイムアウト',
      'error' => 'エラー',
      _ => status,
    };
  }

  Future<void> _retrySession(HistoryEntry entry) async {
    if (!_clip.isConnected) {
      _showSnack('Clipに未接続です（接続後に再試行できます）');
      return;
    }
    unawaited(_pipeline.enqueueSession(entry.sessionId, force: true));
  }

  Future<void> _openClipSessionsSheet() async {
    if (!_clip.isConnected) {
      _showSnack('Clipに未接続です（接続後に本体内の録音一覧を確認できます）');
      return;
    }
    List<ClipSessionSummary> sessions;
    String? activeId;
    Set<String> transcribedIds;
    try {
      _showSnack('Clip内の録音一覧を取得中…');
      activeId = await _clip.getActiveRecordingSessionId();
      sessions = (await _clip.listAllSessions())
          .where((s) => s.id.isNotEmpty && !s.isExplicitlyEmpty)
          .toList()
        ..sort((a, b) => b.id.compareTo(a.id));
      transcribedIds = await _history.transcribedSessionIds();
    } catch (e) {
      _showSnack('Clip一覧取得エラー: $e');
      return;
    }
    if (!mounted) return;
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.65,
          minChildSize: 0.35,
          maxChildSize: 0.92,
          builder: (_, scrollController) {
            if (sessions.isEmpty) {
              return const Center(
                child: Padding(
                  padding: EdgeInsets.all(24),
                  child: Text('Clip本体に保存されている録音はありません。'),
                ),
              );
            }
            return Column(
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                Padding(
                  padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
                  child: Text(
                    'Clip 本体の録音一覧（${sessions.length}件）',
                    style: Theme.of(sheetCtx).textTheme.titleMedium,
                  ),
                ),
                const Divider(height: 1),
                Expanded(
                  child: ListView.separated(
                    controller: scrollController,
                    itemCount: sessions.length,
                    separatorBuilder: (_, __) => const Divider(height: 1),
                    itemBuilder: (_, idx) {
                      final s = sessions[idx];
                      final isRecording = activeId == s.id;
                      final inHistory = transcribedIds.contains(s.id);
                      final markedProcessed = _history.isProcessed(s.id);
                      final pseudo = HistoryEntry(
                        uuid: s.id,
                        sessionId: s.id,
                        transcript: '',
                        sentAt: DateTime.now().toIso8601String(),
                      );
                      final sizeStr = s.sizeBytes != null
                          ? ClipDownloadProgress.formatBytes(s.sizeBytes!)
                          : 'サイズ不明';
                      final filesStr =
                          s.files != null ? '${s.files}ファイル・' : '';
                      final stateText = isRecording
                          ? '録音中'
                          : inHistory
                              ? '一覧にあり'
                              : markedProcessed
                                  ? '処理済み扱い（一覧にない）'
                                  : '未同期';
                      return ListTile(
                        title: Text(pseudo.formatShortTimestamp()),
                        subtitle: Text(
                          '$filesStr$sizeStr / $stateText\nID: ${s.id}',
                        ),
                        isThreeLine: true,
                        trailing: isRecording
                            ? const Chip(label: Text('録音中'))
                            : FilledButton.tonal(
                                onPressed: () {
                                  Navigator.of(sheetCtx).pop();
                                  unawaited(
                                    _pipeline.enqueueSession(
                                      s.id,
                                      force: true,
                                    ),
                                  );
                                },
                                child: Text(inHistory ? '再文字起こし' : '取得・文字起こし'),
                              ),
                      );
                    },
                  ),
                ),
              ],
            );
          },
        );
      },
    );
  }

  Future<void> _openDetailSheet(HistoryEntry entry) async {
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      showDragHandle: true,
      builder: (sheetCtx) {
        return DraggableScrollableSheet(
          expand: false,
          initialChildSize: 0.7,
          minChildSize: 0.4,
          maxChildSize: 0.95,
          builder: (_, scrollController) {
            return ListView(
              controller: scrollController,
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
              children: [
                Row(
                  children: [
                    Chip(label: Text(_statusLabel(entry.status))),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Column(
                        crossAxisAlignment: CrossAxisAlignment.start,
                        children: [
                          if (entry.displayTime != null)
                            Text(
                              HistoryEntry.formatFullDateTime(
                                  entry.displayTime!),
                              style: Theme.of(sheetCtx).textTheme.titleSmall,
                            ),
                          if (entry.recordedAt != null &&
                              entry.processedAt != null &&
                              entry.processedAt!
                                      .difference(entry.recordedAt!)
                                      .abs() >=
                                  const Duration(minutes: 2))
                            Text(
                              '同期: ${HistoryEntry.formatFullDateTime(entry.processedAt!)}',
                              style: Theme.of(sheetCtx).textTheme.bodySmall,
                            ),
                          Text(
                            'ID: ${entry.sessionId}',
                            style: Theme.of(sheetCtx).textTheme.bodySmall,
                            overflow: TextOverflow.ellipsis,
                          ),
                        ],
                      ),
                    ),
                  ],
                ),
                const SizedBox(height: 12),
                Text(
                  '文字起こし（長押しで部分選択・コピー可能）',
                  style: Theme.of(sheetCtx).textTheme.labelMedium,
                ),
                const SizedBox(height: 6),
                Container(
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: Theme.of(sheetCtx)
                        .colorScheme
                        .surfaceContainerHighest,
                    borderRadius: BorderRadius.circular(12),
                  ),
                  child: SelectableText(
                    entry.transcript.isEmpty
                        ? (entry.progressText?.isNotEmpty == true
                            ? entry.progressText!
                            : '(文字起こしなし)')
                        : entry.transcript,
                    style: Theme.of(sheetCtx).textTheme.bodyLarge,
                  ),
                ),
                const SizedBox(height: 12),
                Wrap(
                  spacing: 8,
                  runSpacing: 8,
                  children: [
                    FilledButton.tonalIcon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _copyText(entry.transcript),
                      icon: const Icon(Icons.copy),
                      label: const Text('コピー'),
                    ),
                    FilledButton.tonalIcon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _shareText(entry),
                      icon: const Icon(Icons.share),
                      label: const Text('共有'),
                    ),
                    OutlinedButton.icon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _saveToDrive(entry),
                      icon: const Icon(Icons.add_to_drive),
                      label: const Text('Google Driveへ'),
                    ),
                    OutlinedButton.icon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _saveDocument(entry),
                      icon: const Icon(Icons.save_alt),
                      label: const Text('ファイルに保存'),
                    ),
                    OutlinedButton.icon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _shareFile(entry),
                      icon: const Icon(Icons.attach_file),
                      label: const Text('ファイル共有'),
                    ),
                    if (_settings.isMailConfigured)
                      FilledButton.icon(
                        onPressed: entry.transcript.isEmpty ||
                                _sendingUuids.contains(entry.uuid)
                            ? null
                            : () {
                                Navigator.of(sheetCtx).pop();
                                _sendToEmail(entry);
                              },
                        icon: const Icon(Icons.send),
                        label: Text(
                          entry.status == 'replied' ? 'メール再送' : 'メール送信',
                        ),
                      ),
                    OutlinedButton.icon(
                      onPressed: entry.transcript.isEmpty
                          ? null
                          : () => _sendToWebhook(entry),
                      icon: const Icon(Icons.webhook),
                      label: const Text('Webhook送信'),
                    ),
                  ],
                ),
                if (entry.reply != null && entry.reply!.isNotEmpty) ...[
                  const Divider(height: 28),
                  Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        'メール返信',
                        style: Theme.of(sheetCtx).textTheme.labelMedium,
                      ),
                      Row(
                        children: [
                          IconButton(
                            tooltip: '返信をコピー',
                            icon: const Icon(Icons.copy),
                            onPressed: () =>
                                _copyText(entry.reply!, label: '返信'),
                          ),
                          IconButton(
                            tooltip: '返信を読み上げ',
                            icon: const Icon(Icons.volume_up),
                            onPressed: () => _speaker.speak(entry.reply!),
                          ),
                        ],
                      ),
                    ],
                  ),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(
                      color: Theme.of(sheetCtx)
                          .colorScheme
                          .secondaryContainer
                          .withValues(alpha: 0.4),
                      borderRadius: BorderRadius.circular(12),
                    ),
                    child: SelectableText(
                      entry.reply!,
                      style: Theme.of(sheetCtx).textTheme.bodyMedium,
                    ),
                  ),
                ],
              ],
            );
          },
        );
      },
    );
  }

  Widget _buildModeSummary() {
    final unsyncedDrive = _entries
        .where((e) =>
            e.transcript.trim().isNotEmpty && e.driveSyncStatus != 'synced')
        .length;
    final badges = <String>[
      switch (_settings.transcriberBackend) {
        TranscriberBackend.local => 'OS標準ローカル文字起こし',
        TranscriberBackend.tinyasr => 'TinyASR (端末内)',
        TranscriberBackend.openai => 'Whisper API',
      },
      if (_settings.autoSyncOnConnect) '接続時自動同期 ON',
      if (_settings.wifiSyncEnabled) 'Wi-Fi高速同期 ON',
      if (_settings.driveAutoSyncEnabled && _settings.isDriveSyncConfigured)
        unsyncedDrive > 0
            ? 'Drive自動同期 ON (未同期$unsyncedDrive)'
            : 'Drive自動同期 ON',
      if (_settings.sendAll) 'メール自動送信 ON',
      if (_settings.webhookEnabled && _settings.isWebhookConfigured)
        'Webhook自動 ON',
      if (_settings.autoSaveEnabled && _settings.isAutoSaveConfigured)
        'フォルダ自動保存 ON',
    ];
    final batteryPrediction = _batteryTracker.predict();
    final showBatteryPill =
        batteryPrediction.latest != null || _clip.isConnected;
    return Padding(
      padding: const EdgeInsets.fromLTRB(16, 0, 16, 8),
      child: Wrap(
        spacing: 6,
        runSpacing: 4,
        children: [
          if (showBatteryPill)
            BatteryStatusPill(
              prediction: batteryPrediction,
              isConnected: _clip.isConnected,
              settings: _settings,
              onTap: () => showBatteryDetailSheet(
                context: context,
                tracker: _batteryTracker,
                clip: _clip,
                settings: _settings,
              ),
            ),
          ...badges.map((b) => Chip(
                label: Text(b, style: const TextStyle(fontSize: 11)),
                visualDensity: VisualDensity.compact,
                materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
              )),
        ],
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('reSpeaker Clip Transcriber'),
        actions: [
          IconButton(
            tooltip: 'Clip本体の録音一覧',
            icon: const Icon(Icons.sd_storage_outlined),
            onPressed: _openClipSessionsSheet,
          ),
          IconButton(
            tooltip: '録音済みデータを同期',
            icon: _syncing
                ? const SizedBox(
                    width: 20,
                    height: 20,
                    child: CircularProgressIndicator(strokeWidth: 2),
                  )
                : const Icon(Icons.sync),
            onPressed: _syncing ? null : () => _syncRecordedSessions(),
          ),
          IconButton(
            icon: const Icon(Icons.settings),
            onPressed: () async {
              await Navigator.of(context).push(
                MaterialPageRoute(
                  builder: (_) =>
                      SettingsPage(settings: _settings, clip: _clip),
                ),
              );
              if (mounted) setState(() {});
              if (_settings.driveAutoSyncEnabled &&
                  _settings.isDriveSyncConfigured) {
                unawaited(_pipeline.syncAllToGoogleDrive(silentIfNone: true));
              }
              if (_settings.isConfigured) {
                await _startLink();
              } else if (mounted) {
                setState(() => _status = _unconfiguredMessage());
              }
            },
          ),
        ],
      ),
      body: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 12, 16, 8),
            child: Text(_status, style: Theme.of(context).textTheme.titleMedium),
          ),
          _buildModeSummary(),
          const Divider(height: 1),
          Expanded(
            child: _entries.isEmpty
                ? const Center(
                    child: Padding(
                      padding: EdgeInsets.all(24),
                      child: Text(
                        'まだ履歴がありません。Clipのボタンを長押しして話しかけてみてください。',
                        textAlign: TextAlign.center,
                      ),
                    ),
                  )
                : ListView.builder(
                    padding: const EdgeInsets.symmetric(vertical: 8),
                    itemCount: _entries.length,
                    itemBuilder: (context, i) {
                      final e = _entries[i];
                      final isSending = _sendingUuids.contains(e.uuid);
                      final live = _liveProgress[e.uuid];
                      final isInProgress =
                          e.status == 'downloading' || e.status == 'transcribing';
                      final isRunningThis = isInProgress &&
                          (live != null || _pipeline.isBusy);
                      final effectiveStatus = live?.status ?? e.status;
                      final effectiveProgressText = live?.text ?? e.progressText;
                      final canRetry = e.transcript.isEmpty &&
                          !isRunningThis &&
                          (e.status == 'error' || isInProgress);
                      return Card(
                        margin: const EdgeInsets.symmetric(
                          horizontal: 12,
                          vertical: 4,
                        ),
                        child: InkWell(
                          borderRadius: BorderRadius.circular(12),
                          onTap: () => _openDetailSheet(e),
                          child: Padding(
                            padding: const EdgeInsets.fromLTRB(12, 10, 8, 6),
                            child: Column(
                              crossAxisAlignment: CrossAxisAlignment.start,
                              children: [
                                Row(
                                  children: [
                                    Icon(
                                      Icons.schedule,
                                      size: 14,
                                      color: Theme.of(context)
                                          .colorScheme
                                          .onSurfaceVariant,
                                    ),
                                    const SizedBox(width: 4),
                                    Text(
                                      e.formatShortTimestamp(),
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall
                                          ?.copyWith(
                                            color: Theme.of(context)
                                                .colorScheme
                                                .onSurfaceVariant,
                                          ),
                                    ),
                                  ],
                                ),
                                const SizedBox(height: 4),
                                if (isRunningThis) ...[
                                  Text(
                                    effectiveProgressText ??
                                        '${_statusLabel(effectiveStatus)}…',
                                    style:
                                        Theme.of(context).textTheme.bodyMedium,
                                  ),
                                  const SizedBox(height: 6),
                                  LinearProgressIndicator(
                                    value: live?.fraction,
                                  ),
                                ] else
                                  Text(
                                    e.transcript.isEmpty
                                        ? (effectiveProgressText?.isNotEmpty ==
                                                true
                                            ? '${_statusLabel(e.status)}: $effectiveProgressText'
                                            : '(${_statusLabel(e.status)})')
                                        : e.transcript,
                                    maxLines: 4,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Theme.of(context).textTheme.bodyLarge,
                                  ),
                                if (e.reply != null && e.reply!.isNotEmpty) ...[
                                  const SizedBox(height: 6),
                                  Text(
                                    e.reply!,
                                    maxLines: 3,
                                    overflow: TextOverflow.ellipsis,
                                    style:
                                        Theme.of(context).textTheme.bodySmall,
                                  ),
                                ],
                                const SizedBox(height: 6),
                                Row(
                                  children: [
                                    Text(
                                      [
                                        isInProgress && !isRunningThis
                                            ? '中断（再試行可）'
                                            : _statusLabel(effectiveStatus),
                                        if (e.driveSyncStatus == 'synced')
                                          'Drive済'
                                        else if (e.driveSyncStatus == 'error')
                                          'Drive再試行待ち',
                                        if (e.webhookStatus == 'sent')
                                          'Webhook済',
                                        if (e.savedUri != null) '保存済',
                                      ].join('・'),
                                      style: Theme.of(context)
                                          .textTheme
                                          .labelSmall,
                                    ),
                                    const Spacer(),
                                    if (canRetry)
                                      TextButton.icon(
                                        onPressed: () => _retrySession(e),
                                        icon: const Icon(Icons.refresh,
                                            size: 18),
                                        label: const Text('再試行'),
                                      ),
                                    if (e.transcript.isNotEmpty) ...[
                                      IconButton(
                                        tooltip: 'コピー',
                                        icon: const Icon(Icons.copy, size: 20),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: () =>
                                            _copyText(e.transcript),
                                      ),
                                      IconButton(
                                        tooltip: '共有',
                                        icon: const Icon(Icons.share, size: 20),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: () => _shareText(e),
                                      ),
                                      if (_settings.isMailConfigured &&
                                          e.status != 'replied')
                                        IconButton(
                                          tooltip: 'メール送信',
                                          icon: isSending
                                              ? const SizedBox(
                                                  width: 18,
                                                  height: 18,
                                                  child:
                                                      CircularProgressIndicator(
                                                    strokeWidth: 2,
                                                  ),
                                                )
                                              : const Icon(Icons.send,
                                                  size: 20),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: isSending
                                              ? null
                                              : () => _sendToEmail(e),
                                        ),
                                      if (_settings.isWebhookConfigured)
                                        IconButton(
                                          tooltip: 'Webhook送信',
                                          icon: const Icon(Icons.webhook,
                                              size: 20),
                                          visualDensity: VisualDensity.compact,
                                          onPressed: () => _sendToWebhook(e),
                                        ),
                                    ],
                                    if (e.reply != null && e.reply!.isNotEmpty)
                                      IconButton(
                                        tooltip: '返信を読み上げ',
                                        icon: const Icon(Icons.volume_up,
                                            size: 20),
                                        visualDensity: VisualDensity.compact,
                                        onPressed: () =>
                                            _speaker.speak(e.reply!),
                                      ),
                                  ],
                                ),
                              ],
                            ),
                          ),
                        ),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }
}
