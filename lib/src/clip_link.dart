import 'dart:async';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:sensecraft_voice/sensecraft_voice.dart';

/// Metadata for a recording session stored on the reSpeaker Clip SD card.
class ClipSessionSummary {
  final String id;
  final int? files;
  final int? sizeBytes;
  final int? bookmarks;

  const ClipSessionSummary({
    required this.id,
    this.files,
    this.sizeBytes,
    this.bookmarks,
  });

  bool get isExplicitlyEmpty =>
      files != null && sizeBytes != null && files == 0 && sizeBytes == 0;
}

class ClipStorageInfo {
  final bool mounted;
  final int totalMb;
  final int freeMb;
  final int usedMb;
  final int usedPercent;
  final int recordedMb;
  final bool unsynced;

  const ClipStorageInfo({
    this.mounted = true,
    required this.totalMb,
    required this.freeMb,
    required this.usedMb,
    required this.usedPercent,
    required this.recordedMb,
    required this.unsynced,
  });
}

class ClipRemoteSessionStats {
  final int sessionCount;
  final int fileCount;
  final int totalBytes;

  const ClipRemoteSessionStats({
    required this.sessionCount,
    required this.fileCount,
    required this.totalBytes,
  });

  String formatSize() {
    if (totalBytes >= 1024 * 1024 * 1024) {
      return '${(totalBytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (totalBytes >= 1024 * 1024) {
      return '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (totalBytes >= 1024) {
      return '${(totalBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$totalBytes B';
  }
}

class ClipGcResult {
  final int removed;
  final int empty;
  final int synced;

  const ClipGcResult({
    required this.removed,
    required this.empty,
    required this.synced,
  });
}

class ClipBatteryStatus {
  final int battery;
  final int? socRaw;
  final bool charging;
  final bool vbus;
  final int? voltageMv;
  final int? tempC;
  final bool complete;
  final bool recording;
  final DateTime timestamp;

  const ClipBatteryStatus({
    required this.battery,
    this.socRaw,
    required this.charging,
    this.vbus = false,
    this.voltageMv,
    this.tempC,
    this.complete = false,
    this.recording = false,
    required this.timestamp,
  });
}

class ClipDownloadProgress {
  final int completedFiles;
  final int? totalFiles;
  final int receivedBytes;
  final int? totalBytes;
  final String? currentFile;

  const ClipDownloadProgress({
    required this.completedFiles,
    this.totalFiles,
    required this.receivedBytes,
    this.totalBytes,
    this.currentFile,
  });

  double? get fraction {
    final total = totalBytes;
    if (total != null && total > 0) {
      return (receivedBytes / total).clamp(0.0, 1.0);
    }
    final files = totalFiles;
    if (files != null && files > 0) {
      return (completedFiles / files).clamp(0.0, 1.0);
    }
    return null;
  }

  static String formatBytes(int bytes) {
    if (bytes >= 1024 * 1024 * 1024) {
      return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
    }
    if (bytes >= 1024 * 1024) {
      return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (bytes >= 1024) {
      return '${(bytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$bytes B';
  }

  String formatMessage() {
    final parts = <String>[];
    if (totalFiles != null && totalFiles! > 0) {
      final shownFiles =
          completedFiles < totalFiles! ? completedFiles : totalFiles!;
      parts.add('$shownFiles/$totalFilesファイル');
    } else if (completedFiles > 0) {
      parts.add('$completedFilesファイル済');
    }
    if (totalBytes != null && totalBytes! > 0) {
      final pct = ((receivedBytes / totalBytes!).clamp(0.0, 1.0) * 100).round();
      parts.add(
        '${formatBytes(receivedBytes)} / ${formatBytes(totalBytes!)} ($pct%)',
      );
    } else if (receivedBytes > 0) {
      parts.add(formatBytes(receivedBytes));
    }
    if (parts.isEmpty) {
      return '録音をダウンロード中…';
    }
    return 'ダウンロード中 ${parts.join('・')}';
  }
}

/// BLE link to the Clip: scan/connect, auto-reconnect with backoff,
/// enumerate existing sessions for post-connect sync, and emit session ids
/// when a recording stops (physical button included).
class ClipLink {
  final SenseCraftVoiceClient _sdk = SenseCraftVoiceClient();
  final _stoppedSessions = StreamController<String>.broadcast();
  final _connected = StreamController<void>.broadcast();
  final _status = StreamController<String>.broadcast();
  final _batteryUpdates = StreamController<ClipBatteryStatus>.broadcast();
  final _batteryLowEvents = StreamController<int?>.broadcast();

  SenseCraftVoiceConnection? _connection;
  AtTransport? _at;
  RecordingSession? _session;
  StreamSubscription<DeviceEvent>? _eventSub;
  StreamSubscription<int>? _batterySub;
  Timer? _batteryPollTimer;
  DateTime? _lastBatteryAtQuery;
  ClipBatteryStatus? _lastBattery;
  bool _isRecording = false;
  bool _isDownloading = false;
  bool _running = false;
  String? deviceId;

  Stream<String> get stoppedSessions => _stoppedSessions.stream;
  Stream<void> get connected => _connected.stream;
  Stream<String> get status => _status.stream;
  Stream<ClipBatteryStatus> get batteryUpdates => _batteryUpdates.stream;
  Stream<int?> get batteryLowEvents => _batteryLowEvents.stream;
  ClipBatteryStatus? get lastBattery => _lastBattery;
  bool get isConnected => _connection != null && _session != null;

  Future<void> start({String? preferredDeviceId}) async {
    _running = true;
    var backoff = const Duration(seconds: 2);
    while (_running) {
      try {
        _status.add('Clipを探しています…');
        final connection = await _connect(preferredDeviceId);
        if (connection == null) {
          await Future<void>.delayed(backoff);
          continue;
        }
        _connection = connection;
        deviceId = connection.device.remoteId.str;
        final at = connection.createAtTransport();
        _at = at;
        _session = RecordingSession(connection: connection, at: at);
        _status.add('接続中（ボタン長押しで録音）');
        backoff = const Duration(seconds: 2);
        _eventSub = _session!.deviceEvents.listen(_onEvent);

        // Subscribe to BLE Battery Service (0x2A19) push notifications when supported.
        _batterySub = connection.batteryLevelStream?.listen((pct) {
          final clamped = pct.clamp(0, 100);
          final prev = _lastBattery;
          if (prev == null || prev.battery != clamped) {
            final quick = ClipBatteryStatus(
              battery: clamped,
              socRaw: prev?.socRaw,
              charging: prev?.charging ?? false,
              vbus: prev?.vbus ?? false,
              voltageMv: prev?.voltageMv,
              tempC: prev?.tempC,
              complete: prev?.complete ?? false,
              recording: _isRecording,
              timestamp: DateTime.now(),
            );
            _lastBattery = quick;
            _batteryUpdates.add(quick);
            final now = DateTime.now();
            if (!_isDownloading &&
                (_lastBatteryAtQuery == null ||
                    now.difference(_lastBatteryAtQuery!) >=
                        const Duration(seconds: 30))) {
              unawaited(_refreshBatterySafe());
            }
          }
        });

        // Periodic AT+BATT poll (every 10 min) for charging/voltage/temp and smooth trend points.
        _batteryPollTimer = Timer.periodic(
          const Duration(minutes: 10),
          (_) {
            if (!_isDownloading) {
              unawaited(_refreshBatterySafe());
            }
          },
        );

        // Best-effort RTC sync & initial battery read on connect.
        unawaited(_session!.syncDeviceTime());
        unawaited(_refreshBatterySafe());
        _connected.add(null);

        // Wait until disconnect.
        await connection.device.connectionState
            .firstWhere((s) => s == BluetoothConnectionState.disconnected);
        _status.add('切断されました。再接続します');
      } catch (e) {
        _status.add('接続エラー: $e');
        await Future<void>.delayed(backoff);
        backoff = backoff * 2 > const Duration(seconds: 60)
            ? const Duration(seconds: 60)
            : backoff * 2;
      } finally {
        _batteryPollTimer?.cancel();
        _batteryPollTimer = null;
        await _batterySub?.cancel();
        _batterySub = null;
        await _eventSub?.cancel();
        _eventSub = null;
        _isRecording = false;
        _session = null;
        _at = null;
        _connection = null;
      }
    }
  }

  Future<SenseCraftVoiceConnection?> _connect(String? preferredDeviceId) async {
    if (preferredDeviceId != null) {
      final conn = await _sdk.connectByDeviceId(preferredDeviceId);
      if (conn != null) return conn;
    }
    await _sdk.startScan(timeout: const Duration(seconds: 10));
    final results = await _sdk.scanResults
        .firstWhere((r) => r.isNotEmpty)
        .timeout(const Duration(seconds: 12), onTimeout: () => const []);
    await _sdk.stopScan();
    if (results.isEmpty) return null;
    return _sdk.connect(results.first);
  }

  void _onEvent(DeviceEvent event) {
    if (event is DeviceRecordingStateEvent) {
      _isRecording = event.state == DeviceRecordingState.recording;
      if (event.state == DeviceRecordingState.idle && event.sessionId != null) {
        _stoppedSessions.add(event.sessionId!);
      }
      return;
    }
    if (event is DeviceBatteryLowEvent) {
      _batteryLowEvents.add(event.level);
      if (!_isDownloading) {
        unawaited(_refreshBatterySafe());
      }
    }
  }

  Future<void> _refreshBatterySafe() async {
    try {
      await getBatteryStatus();
    } catch (_) {}
  }

  /// Queries Clip battery telemetry (`AT+BATT`), falling back to `AT+GSTAT`
  /// on older firmware that lacks `AT+BATT`.
  Future<ClipBatteryStatus?> getBatteryStatus({
    Duration timeout = const Duration(seconds: 6),
  }) async {
    final at = _at;
    final session = _session;
    if (at == null && session == null) return null;
    _lastBatteryAtQuery = DateTime.now();
    if (at != null) {
      try {
        final resp = await at.send('AT+BATT', timeout: timeout);
        if (resp['ok'] == true) {
          final parsed = parseBatteryResponse(
            resp,
            recording: _isRecording,
          );
          if (parsed != null) {
            _lastBattery = parsed;
            _batteryUpdates.add(parsed);
            return parsed;
          }
        }
      } catch (_) {}
    }
    if (session != null) {
      try {
        final st = await session.getStatus(timeout: timeout);
        final pct = st.batteryPercent;
        if (pct != null) {
          final status = ClipBatteryStatus(
            battery: pct.clamp(0, 100),
            charging: st.isCharging ?? false,
            recording: st.isRecording || _isRecording,
            timestamp: DateTime.now(),
          );
          _lastBattery = status;
          _batteryUpdates.add(status);
          return status;
        }
      } catch (_) {}
    }
    return null;
  }

  /// Returns the currently active recording/paused session ID on the Clip,
  /// or null if idle / unavailable.
  Future<String?> getActiveRecordingSessionId() async {
    final session = _session;
    if (session == null) return null;
    try {
      final st = await session.getStatus(timeout: const Duration(seconds: 5));
      if ((st.isRecording || st.state == 'paused') &&
          st.sessionId != null &&
          st.sessionId!.isNotEmpty) {
        return st.sessionId;
      }
      return null;
    } catch (_) {
      return null;
    }
  }

  /// Enumerate all recording sessions currently stored on the Clip via
  /// paginated `AT+LIST` commands.
  Future<List<ClipSessionSummary>> listAllSessions({
    int perPage = 10,
    int maxPages = 100,
    Duration timeout = const Duration(seconds: 10),
  }) async {
    final at = _at;
    if (at == null) throw StateError('Clip not connected');
    final seen = <String>{};
    final out = <ClipSessionSummary>[];
    for (var page = 1; page <= maxPages; page++) {
      final cmd = page == 1 ? 'AT+LIST' : 'AT+LIST?$page&$perPage';
      final resp = await at.send(cmd, timeout: timeout);
      if (resp['ok'] != true) {
        throw RecordingException(
          'AT+LIST failed: ${resp['error'] ?? resp['msg'] ?? resp}',
          raw: resp,
        );
      }
      final parsed = parseSessionListResponse(resp);
      var addedThisPage = 0;
      for (final item in parsed.sessions) {
        if (seen.add(item.id)) {
          out.add(item);
          addedThisPage++;
        }
      }
      if (parsed.sessions.isEmpty || addedThisPage == 0) break;
      if (parsed.total != null && out.length >= parsed.total!) break;
    }
    return out;
  }

  /// Query metadata for a single session (`AT+LIST=<sessionId>`).
  Future<({int? files, int? sizeBytes})?> getSessionDetails(
    String sessionId, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final at = _at;
    if (at == null) return null;
    try {
      final resp = await at.send('AT+LIST=$sessionId', timeout: timeout);
      if (resp['ok'] != true) return null;
      final data = resp['data'];
      final m = data is Map ? Map<String, dynamic>.from(data) : resp;
      return (
        files: _asInt(m['files'] ?? m['file_count']),
        sizeBytes: _asInt(m['size'] ?? m['bytes']),
      );
    } catch (_) {
      return null;
    }
  }

  /// Download a session's raw .opus chunks with resume/retry; returns the session directory.
  Future<Directory> downloadSession(String sessionId) =>
      downloadSessionWithProgress(sessionId);

  /// Resumable download with inactivity watchdog (no fixed 10-min wall-clock cap),
  /// local completeness skip, atomic per-file CRC32 verification, and progress reporting.
  Future<Directory> downloadSessionWithProgress(
    String sessionId, {
    void Function(ClipDownloadProgress progress)? onProgress,
    Duration inactivityTimeout = const Duration(seconds: 60),
    int maxConsecutiveNoProgress = 3,
    int maxTotalSegments = 24,
  }) async {
    final session = _session;
    if (session == null) {
      // Allow test fakes overriding `downloadSession` to keep working.
      if (runtimeType != ClipLink) {
        return downloadSession(sessionId);
      }
      throw StateError('Clip not connected');
    }

    final docs = await getApplicationDocumentsDirectory();
    final dir = Directory(p.join(docs.path, 'recordings', sessionId));
    if (!await dir.exists()) {
      await dir.create(recursive: true);
    }

    _isDownloading = true;
    try {
      final details = await getSessionDetails(sessionId);
      int? expectedFiles = details?.files;
      int? expectedBytes = details?.sizeBytes;

      var consecutiveNoProgress = 0;
      Object? lastError;
      StackTrace? lastStack;

      for (var seg = 0; seg < maxTotalSegments; seg++) {
        final diskState = await _inspectLocalOpusSlices(dir);
        final expFilesBefore = expectedFiles;
        if (expFilesBefore != null &&
            expFilesBefore > 0 &&
            diskState.completeCount >= expFilesBefore &&
            diskState.missingIndices.isEmpty) {
          onProgress?.call(ClipDownloadProgress(
            completedFiles: diskState.completeCount,
            totalFiles: expectedFiles,
            receivedBytes: diskState.completeBytes,
            totalBytes: expectedBytes ?? diskState.completeBytes,
          ));
          return dir;
        }

        final startFile = await resolveSessionResumeStartFile(
          sessionDirPath: dir.path,
        );
        final beforeCount = diskState.completeCount;
        final beforeBytes = diskState.completeBytes;
        var completedThisSeg = 0;
        var completedBytesThisSeg = 0;
        var inFlightBytes = 0;
        String? currentFile;
        var lastEmitMs = 0;

        void emitProgress({bool force = false}) {
          if (onProgress == null) return;
          final now = DateTime.now().millisecondsSinceEpoch;
          if (!force && now - lastEmitMs < 500) return;
          lastEmitMs = now;
          onProgress(ClipDownloadProgress(
            completedFiles: beforeCount + completedThisSeg,
            totalFiles: expectedFiles,
            receivedBytes: beforeBytes + completedBytesThisSeg + inFlightBytes,
            totalBytes: expectedBytes,
            currentFile: currentFile,
          ));
        }

        emitProgress(force: true);

        try {
          final transferDone = await _runDownloadSegment(
            session: session,
            sessionId: sessionId,
            dir: dir,
            startFile: startFile,
            inactivityTimeout: inactivityTimeout,
            onStarted: (files, bytes) {
              if (expectedFiles == null && files != null && files > 0) {
                expectedFiles = beforeCount + files;
              }
              if (expectedBytes == null && bytes != null && bytes > 0) {
                expectedBytes = beforeBytes + bytes;
              }
              emitProgress(force: true);
            },
            onFileStarted: (filename) {
              currentFile = filename;
              inFlightBytes = 0;
              emitProgress(force: true);
            },
            onFileProgress: (received) {
              inFlightBytes = received;
              emitProgress();
            },
            onFileCompleted: (bytesLen) {
              completedThisSeg++;
              completedBytesThisSeg += bytesLen;
              inFlightBytes = 0;
              emitProgress(force: true);
            },
          );

          final afterState = await _inspectLocalOpusSlices(dir);
          final allExpectedPresent = expectedFiles != null &&
              expectedFiles! > 0 &&
              afterState.completeCount >= expectedFiles! &&
              afterState.missingIndices.isEmpty;

          if (allExpectedPresent ||
              (transferDone &&
                  (expectedFiles == null ||
                      afterState.completeCount >= expectedFiles!) &&
                  afterState.completeCount > 0)) {
            onProgress?.call(ClipDownloadProgress(
              completedFiles: afterState.completeCount,
              totalFiles: expectedFiles ?? afterState.completeCount,
              receivedBytes: afterState.completeBytes,
              totalBytes: expectedBytes ?? afterState.completeBytes,
            ));
            return dir;
          }

          if (afterState.completeCount > beforeCount) {
            consecutiveNoProgress = 0;
          } else {
            consecutiveNoProgress++;
            lastError = const RecordingException(
              '転送が途中で終了しました（再試行します）',
            );
            if (consecutiveNoProgress >= maxConsecutiveNoProgress) {
              throw lastError;
            }
          }
        } catch (e, st) {
          lastError = e;
          lastStack = st;
          // If resume asked for a file past the end because all chunks are already on disk,
          // verify local chunks before treating as fatal.
          final afterState = await _inspectLocalOpusSlices(dir);
          if (expectedFiles != null &&
              expectedFiles! > 0 &&
              afterState.completeCount >= expectedFiles! &&
              afterState.missingIndices.isEmpty) {
            return dir;
          }
          if (afterState.completeCount > beforeCount) {
            consecutiveNoProgress = 0;
          } else {
            consecutiveNoProgress++;
          }
          try {
            await session.cancel();
          } catch (_) {}
          if (!isConnected ||
              consecutiveNoProgress >= maxConsecutiveNoProgress) {
            Error.throwWithStackTrace(e, st);
          }
        }

        await Future<void>.delayed(const Duration(milliseconds: 800));
      }

      if (lastError != null) {
        Error.throwWithStackTrace(lastError, lastStack ?? StackTrace.current);
      }
      throw const RecordingException('ダウンロードが完了しませんでした');
    } finally {
      _isDownloading = false;
    }
  }

  Future<({int completeCount, int completeBytes, List<int> missingIndices})>
      _inspectLocalOpusSlices(Directory dir) async {
    if (!await dir.exists()) {
      return (completeCount: 0, completeBytes: 0, missingIndices: const <int>[]);
    }
    final nonEmpty = <File>[];
    for (final entry in dir.listSync()) {
      if (entry is! File) continue;
      final lower = p.basename(entry.path).toLowerCase();
      if (!lower.endsWith('.opus') && !lower.endsWith('.opus.part')) continue;
      try {
        if (await entry.length() > 0) nonEmpty.add(entry);
      } catch (_) {}
    }
    final inv = inventorySessionOpusParts(nonEmpty);
    var bytes = 0;
    for (final f in inv.orderedCompleteSlices) {
      try {
        bytes += await f.length();
      } catch (_) {}
    }
    return (
      completeCount: inv.orderedCompleteSlices.length,
      completeBytes: bytes,
      missingIndices: inv.missingIndices,
    );
  }

  Future<bool> _runDownloadSegment({
    required RecordingSession session,
    required String sessionId,
    required Directory dir,
    required String? startFile,
    required Duration inactivityTimeout,
    required void Function(int? files, int? bytes) onStarted,
    required void Function(String filename) onFileStarted,
    required void Function(int received) onFileProgress,
    required void Function(int bytesLen) onFileCompleted,
  }) async {
    final completer = Completer<bool>();
    var transferDone = false;
    var fallbackIdx = 0;
    StreamSubscription<DownloadEvent>? sub;
    Timer? watchdog;

    void resetWatchdog() {
      watchdog?.cancel();
      watchdog = Timer(inactivityTimeout, () {
        if (!completer.isCompleted) {
          completer.completeError(
            TimeoutException(
              'Clipからのデータ受信が${inactivityTimeout.inSeconds}秒間停止しました',
              inactivityTimeout,
            ),
          );
        }
      });
    }

    resetWatchdog();
    final stream = session.download(
      sessionId: sessionId,
      startFile: startFile,
      // Outer hard timeout is 2h; inactivity watchdog handles real stalls.
      timeout: const Duration(hours: 2),
      retryPolicy: const DownloadStartRetryPolicy.resilient(),
    );

    sub = stream.listen(
      (event) async {
        resetWatchdog();
        switch (event) {
          case DownloadStarted(:final totalFiles, :final totalBytes):
            onStarted(totalFiles, totalBytes);
            break;
          case DownloadFileStarted(:final filename):
            onFileStarted(filename);
            break;
          case DownloadFileProgress(:final received):
            onFileProgress(received);
            break;
          case DownloadFileCompleted(:final filename, :final bytes, :final crc32):
            sub?.pause();
            try {
              fallbackIdx++;
              final base = p.basename(filename).trim();
              final safe = (base.isEmpty || base == '.' || base == '..')
                  ? '${fallbackIdx.toString().padLeft(4, '0')}.opus'
                  : base;
              final localCrc = crc32Ieee(bytes);
              if (localCrc != crc32) {
                throw RecordingException(
                  'CRC不一致: $safe (local=0x${localCrc.toRadixString(16)}, device=0x${crc32.toRadixString(16)})',
                );
              }
              final finalPath = p.join(dir.path, safe);
              final partFile = File('$finalPath.part');
              await partFile.writeAsBytes(bytes, flush: true);
              await partFile.rename(finalPath);
              onFileCompleted(bytes.length);
            } catch (e, st) {
              if (!completer.isCompleted) completer.completeError(e, st);
            } finally {
              sub?.resume();
            }
            break;
          case DownloadTransferDone():
            transferDone = true;
            break;
        }
      },
      onError: (Object e, StackTrace st) {
        if (!completer.isCompleted) completer.completeError(e, st);
      },
      onDone: () {
        if (!completer.isCompleted) completer.complete(transferDone);
      },
      cancelOnError: true,
    );

    try {
      return await completer.future;
    } catch (_) {
      await sub.cancel();
      try {
        await session.cancel();
      } catch (_) {}
      rethrow;
    } finally {
      watchdog?.cancel();
      await sub.cancel();
    }
  }

  /// Query Clip SD storage usage (`AT+STORAGE?`).
  Future<ClipStorageInfo> getStorageInfo({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final at = _at;
    if (at == null) throw StateError('Clip not connected');
    final resp = await at.send('AT+STORAGE?', timeout: timeout);
    if (resp['ok'] != true) {
      throw RecordingException(
        'AT+STORAGE? failed: ${resp['error'] ?? resp['msg'] ?? resp}',
        raw: resp,
      );
    }
    return parseStorageResponse(resp);
  }

  /// Query Clip firmware auto-delete days (`AT+AUTODEL?`); returns null when `off`.
  Future<int?> getAutoDeleteDays({
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final at = _at;
    if (at == null) throw StateError('Clip not connected');
    final resp = await at.send('AT+AUTODEL?', timeout: timeout);
    if (resp['ok'] != true) {
      throw RecordingException(
        'AT+AUTODEL? failed: ${resp['error'] ?? resp['msg'] ?? resp}',
        raw: resp,
      );
    }
    return parseAutoDeleteResponse(resp);
  }

  /// Configure Clip firmware auto-delete days (`AT+AUTODEL=off` or `0..30`).
  Future<int?> setAutoDeleteDays(
    int? days, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final at = _at;
    if (at == null) throw StateError('Clip not connected');
    if (days != null && (days < 0 || days > 30)) {
      throw ArgumentError.value(days, 'days', '0〜30日の範囲で指定してください');
    }
    final cmd = days == null ? 'AT+AUTODEL=off' : 'AT+AUTODEL=$days';
    final resp = await at.send(cmd, timeout: timeout);
    if (resp['ok'] != true) {
      throw RecordingException(
        '$cmd failed: ${resp['error'] ?? resp['msg'] ?? resp}',
        raw: resp,
      );
    }
    return parseAutoDeleteResponse(resp);
  }

  /// Clean up downloaded and empty sessions on the Clip (`AT+GC`).
  /// Undownloaded recordings are preserved by firmware.
  Future<ClipGcResult> cleanupStorage({
    Duration timeout = const Duration(seconds: 120),
  }) async {
    final at = _at;
    if (at == null) throw StateError('Clip not connected');
    final resp = await at.send('AT+GC', timeout: timeout);
    if (resp['ok'] != true) {
      throw RecordingException(
        'AT+GC failed: ${resp['error'] ?? resp['msg'] ?? resp}',
        raw: resp,
      );
    }
    return parseGcResponse(resp);
  }

  /// Delete a single completed session from the Clip (`AT+DELETE=<sessionId>`).
  /// Never deletes the currently active recording session.
  Future<bool> deleteRemoteSession(
    String sessionId, {
    Duration timeout = const Duration(seconds: 8),
  }) async {
    final session = _session;
    if (session == null) return false;
    final activeId = await getActiveRecordingSessionId();
    if (activeId != null && activeId == sessionId) return false;
    return session.deleteSession(sessionId: sessionId, timeout: timeout);
  }

  Future<void> stop() async {
    _running = false;
    _batteryPollTimer?.cancel();
    _batteryPollTimer = null;
    await _batterySub?.cancel();
    _batterySub = null;
    await _eventSub?.cancel();
    final conn = _connection;
    if (conn != null) await _sdk.disconnect(conn);
  }

  /// Parses an `AT+LIST` JSON response from current Clip firmware
  /// (`data.sessions`) as well as fallback shapes (`data.items` / `data.files`).
  static ({List<ClipSessionSummary> sessions, int? total})
      parseSessionListResponse(Map<String, dynamic> resp) {
    final data = resp['data'];
    final dataMap =
        data is Map ? Map<String, dynamic>.from(data) : <String, dynamic>{};
    final total = _asInt(
      dataMap['total'] ?? resp['total'] ?? dataMap['count'] ?? resp['count'],
    );
    final rawList = dataMap['sessions'] ??
        resp['sessions'] ??
        dataMap['items'] ??
        dataMap['files'];
    if (rawList is! List) {
      return (sessions: const [], total: total);
    }
    final seen = <String>{};
    final out = <ClipSessionSummary>[];
    for (final raw in rawList) {
      if (raw is String) {
        final id = _normalizeSessionId(raw);
        if (id.isNotEmpty && seen.add(id)) {
          out.add(ClipSessionSummary(id: id));
        }
        continue;
      }
      if (raw is! Map) continue;
      final m = Map<String, dynamic>.from(raw);
      final rawId = (m['id'] ??
              m['session'] ??
              m['session_id'] ??
              m['path'] ??
              m['file'] ??
              m['name'] ??
              '')
          .toString();
      final id = _normalizeSessionId(rawId);
      if (id.isEmpty || !seen.add(id)) continue;
      out.add(ClipSessionSummary(
        id: id,
        files: _asInt(m['files'] ?? m['file_count']),
        sizeBytes: _asInt(m['size'] ?? m['bytes']),
        bookmarks: _asInt(m['bookmarks'] ?? m['bookmark_count']),
      ));
    }
    return (sessions: out, total: total);
  }

  static String _normalizeSessionId(String raw) {
    var s = raw.trim();
    if (s.isEmpty) return '';
    // Strip leading "REC/" or trailing filename in fallback path formats.
    if (s.contains('/')) {
      final parts = s.split('/').where((seg) => seg.isNotEmpty).toList();
      if (parts.isEmpty) return '';
      if (parts.length >= 2 && parts.first.toUpperCase() == 'REC') {
        s = parts[1];
      } else {
        s = parts.first;
      }
    }
    if (s.toLowerCase().endsWith('.opus')) {
      s = s.substring(0, s.length - 5);
    }
    return s.trim();
  }

  static int? _asInt(Object? v) {
    if (v is int) return v;
    if (v is double) return v.toInt();
    if (v is String) return int.tryParse(v);
    return null;
  }

  static ClipStorageInfo parseStorageResponse(Map<String, dynamic> resp) {
    final data = resp['data'];
    final m = data is Map ? Map<String, dynamic>.from(data) : resp;
    return ClipStorageInfo(
      mounted: m['mounted'] != false,
      totalMb: _asInt(m['total_mb']) ?? 0,
      freeMb: _asInt(m['free_mb']) ?? 0,
      usedMb: _asInt(m['used_mb']) ?? 0,
      usedPercent: _asInt(m['used_pct']) ?? 0,
      recordedMb: _asInt(m['recorded_mb']) ?? 0,
      unsynced: m['unsynced'] == true,
    );
  }

  /// Aggregates exact session count, file count, and byte size from `AT+LIST`.
  static ClipRemoteSessionStats summarizeSessions(
    List<ClipSessionSummary> sessions,
  ) {
    var count = 0;
    var files = 0;
    var bytes = 0;
    for (final s in sessions) {
      if (s.isExplicitlyEmpty) continue;
      count++;
      files += s.files ?? 0;
      bytes += s.sizeBytes ?? 0;
    }
    return ClipRemoteSessionStats(
      sessionCount: count,
      fileCount: files,
      totalBytes: bytes,
    );
  }

  static int? parseAutoDeleteResponse(Map<String, dynamic> resp) {
    final data = resp['data'];
    final m = data is Map ? Map<String, dynamic>.from(data) : resp;
    final raw = m['autodel'];
    if (raw == null) return null;
    if (raw is String && raw.trim().toLowerCase() == 'off') return null;
    return _asInt(raw);
  }

  static ClipGcResult parseGcResponse(Map<String, dynamic> resp) {
    final data = resp['data'];
    final m = data is Map ? Map<String, dynamic>.from(data) : resp;
    return ClipGcResult(
      removed: _asInt(m['removed']) ?? 0,
      empty: _asInt(m['empty']) ?? 0,
      synced: _asInt(m['synced']) ?? 0,
    );
  }

  /// Parses an `AT+BATT` JSON response from Clip firmware.
  static ClipBatteryStatus? parseBatteryResponse(
    Map<String, dynamic> resp, {
    bool recording = false,
    DateTime? timestamp,
  }) {
    final data = resp['data'];
    final m = data is Map ? Map<String, dynamic>.from(data) : resp;
    final rawBattery = _asInt(m['battery'] ?? m['level'] ?? m['soc']);
    if (rawBattery == null) return null;
    return ClipBatteryStatus(
      battery: rawBattery.clamp(0, 100),
      socRaw: _asInt(m['soc_raw'])?.clamp(0, 100),
      charging: m['charging'] == true,
      vbus: m['vbus'] == true,
      voltageMv: _asInt(m['voltage']),
      tempC: _asInt(m['temp']),
      complete: m['complete'] == true,
      recording: recording,
      timestamp: timestamp ?? DateTime.now(),
    );
  }
}
