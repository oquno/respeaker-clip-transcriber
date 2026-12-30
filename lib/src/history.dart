import 'dart:convert';
import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';
import 'package:shared_preferences/shared_preferences.dart';

class HistoryEntry {
  final String uuid;
  final String sessionId;
  final String transcript;
  String? reply;
  final String sentAt;
  String status; // downloading | transcribing | transcribed | sent | replied | timeout | error
  String? progressText;
  String? webhookStatus; // null | sent | error
  String? savedUri;
  String? driveSyncStatus; // null | synced | error
  String? driveFileId;
  String? driveFileUrl;

  HistoryEntry({
    required this.uuid,
    required this.sessionId,
    required this.transcript,
    this.reply,
    required this.sentAt,
    this.status = 'transcribed',
    this.progressText,
    this.webhookStatus,
    this.savedUri,
    this.driveSyncStatus,
    this.driveFileId,
    this.driveFileUrl,
  });

  Map<String, dynamic> toJson() => {
        'uuid': uuid,
        'session_id': sessionId,
        'transcript': transcript,
        'reply': reply,
        'sent_at': sentAt,
        'status': status,
        if (progressText != null) 'progress_text': progressText,
        if (webhookStatus != null) 'webhook_status': webhookStatus,
        if (savedUri != null) 'saved_uri': savedUri,
        if (driveSyncStatus != null) 'drive_sync_status': driveSyncStatus,
        if (driveFileId != null) 'drive_file_id': driveFileId,
        if (driveFileUrl != null) 'drive_file_url': driveFileUrl,
      };

  factory HistoryEntry.fromJson(Map<String, dynamic> j) => HistoryEntry(
        uuid: j['uuid'] as String,
        sessionId: j['session_id'] as String,
        transcript: j['transcript'] as String,
        reply: j['reply'] as String?,
        sentAt: j['sent_at'] as String,
        status: j['status'] as String? ?? 'sent',
        progressText: j['progress_text'] as String?,
        webhookStatus: j['webhook_status'] as String?,
        savedUri: j['saved_uri'] as String?,
        driveSyncStatus: j['drive_sync_status'] as String?,
        driveFileId: j['drive_file_id'] as String?,
        driveFileUrl: j['drive_file_url'] as String?,
      );

  DateTime? get processedAt => DateTime.tryParse(sentAt)?.toLocal();

  /// Best-effort recording timestamp parsed from Clip `sessionId`
  /// (`YYYYMMDDHHMMSS` or `YYYYMMDD_HHMMSS`), converted to local time.
  DateTime? get recordedAt {
    final m = RegExp(
      r'^(\d{4})(\d{2})(\d{2})[_-]?(\d{2})(\d{2})(\d{2})(?:\D|$)',
    ).firstMatch(sessionId.trim());
    if (m == null) return null;
    final y = int.parse(m.group(1)!);
    final mo = int.parse(m.group(2)!);
    final d = int.parse(m.group(3)!);
    final h = int.parse(m.group(4)!);
    final mi = int.parse(m.group(5)!);
    final s = int.parse(m.group(6)!);
    if (y < 2024 || y > 2100 || mo < 1 || mo > 12 || d < 1 || d > 31) {
      return null;
    }
    if (h > 23 || mi > 59 || s > 59) return null;

    final asUtcLocal = DateTime.utc(y, mo, d, h, mi, s).toLocal();
    final ref = processedAt;
    // Clip RTC runs in UTC; if UTC interpretation lands >10m after processedAt,
    // treat sessionId as already in local time.
    if (ref != null &&
        asUtcLocal.isAfter(ref.add(const Duration(minutes: 10)))) {
      final asLocal = DateTime(y, mo, d, h, mi, s);
      if (!asLocal.isAfter(ref.add(const Duration(minutes: 10)))) {
        return asLocal;
      }
    }
    return asUtcLocal;
  }

  DateTime? get displayTime => recordedAt ?? processedAt;

  String formatShortTimestamp({DateTime? now}) {
    final dt = displayTime;
    if (dt == null) return sessionId;
    final currentYear = (now ?? DateTime.now()).year;
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    if (dt.year != currentYear) {
      return '${dt.year}/$mm/$dd $hh:$mi';
    }
    return '$mm/$dd $hh:$mi';
  }

  static String formatFullDateTime(DateTime dt) {
    final mm = dt.month.toString().padLeft(2, '0');
    final dd = dt.day.toString().padLeft(2, '0');
    final hh = dt.hour.toString().padLeft(2, '0');
    final mi = dt.minute.toString().padLeft(2, '0');
    final ss = dt.second.toString().padLeft(2, '0');
    return '${dt.year}/$mm/$dd $hh:$mi:$ss';
  }
}

/// JSONL history + processed-session dedupe (mirrors the Python version).
class HistoryStore {
  File? _file;
  final Set<String> _processed = {};
  bool _usePrefs = true;

  Future<void> init({Directory? directory}) async {
    final dir = directory ?? await getApplicationDocumentsDirectory();
    _file = File(p.join(dir.path, 'history.jsonl'));
    _usePrefs = directory == null;
    if (_usePrefs) {
      final prefs = await SharedPreferences.getInstance();
      _processed.addAll(prefs.getStringList('processed_sessions') ?? const []);
    }
  }

  bool isProcessed(String sessionId) => _processed.contains(sessionId);

  Future<void> markProcessed(String sessionId) async {
    _processed.add(sessionId);
    if (_usePrefs) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('processed_sessions', _processed.toList());
    }
  }

  Future<void> unmarkProcessed(String sessionId) async {
    if (!_processed.remove(sessionId)) return;
    if (_usePrefs) {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setStringList('processed_sessions', _processed.toList());
    }
  }

  /// Returns all session IDs that have a non-empty transcript in `history.jsonl`.
  Future<Set<String>> transcribedSessionIds() async {
    final entries = await _readChronological();
    return entries
        .where((e) => e.transcript.trim().isNotEmpty)
        .map((e) => e.sessionId)
        .toSet();
  }

  Future<void> append(HistoryEntry entry) => upsert(entry);

  /// Inserts [entry] or updates an existing entry with the same [HistoryEntry.uuid].
  Future<void> upsert(HistoryEntry entry) async {
    final file = _file;
    if (file == null) return;
    final existing = await _readChronological();
    final idx = existing.indexWhere((e) => e.uuid == entry.uuid);
    if (idx >= 0) {
      existing[idx] = entry;
      final tmp = File('${file.path}.tmp');
      final content = existing.map((e) => jsonEncode(e.toJson())).join('\n');
      await tmp.writeAsString('$content\n', flush: true);
      await tmp.rename(file.path);
    } else {
      await file.writeAsString(
        '${jsonEncode(entry.toJson())}\n',
        mode: FileMode.append,
        flush: true,
      );
    }
  }

  Future<List<HistoryEntry>> all() async {
    final entries = await _readChronological();
    return entries.reversed.toList();
  }

  Future<HistoryEntry?> findByUuid(String uuid) async {
    final entries = await _readChronological();
    for (final e in entries.reversed) {
      if (e.uuid == uuid) return e;
    }
    return null;
  }

  /// Removes an entry by [uuid] (e.g. when skipping an accidental <1s tap).
  Future<void> deleteByUuid(String uuid) async {
    final file = _file;
    if (file == null || !await file.exists()) return;
    final existing = await _readChronological();
    final filtered = existing.where((e) => e.uuid != uuid).toList();
    if (filtered.length == existing.length) return;
    if (filtered.isEmpty) {
      await file.writeAsString('', flush: true);
      return;
    }
    final tmp = File('${file.path}.tmp');
    final content = filtered.map((e) => jsonEncode(e.toJson())).join('\n');
    await tmp.writeAsString('$content\n', flush: true);
    await tmp.rename(file.path);
  }

  /// Returns an earlier failed or interrupted empty-transcript entry UUID for
  /// [sessionId], so a subsequent retry replaces the card in-place instead of
  /// duplicating it.
  Future<String?> findFailedUuidForSession(String sessionId) async {
    final entries = await _readChronological();
    for (final e in entries.reversed) {
      if (e.sessionId == sessionId &&
          e.transcript.isEmpty &&
          (e.status == 'error' ||
              e.status == 'downloading' ||
              e.status == 'transcribing')) {
        return e.uuid;
      }
    }
    return null;
  }

  Future<List<HistoryEntry>> _readChronological() async {
    final file = _file;
    if (file == null || !await file.exists()) return [];
    final lines = await file.readAsLines();
    return lines
        .where((l) => l.trim().isNotEmpty)
        .map((l) => HistoryEntry.fromJson(jsonDecode(l) as Map<String, dynamic>))
        .toList();
  }
}
