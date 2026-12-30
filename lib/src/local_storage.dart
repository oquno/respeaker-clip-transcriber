import 'dart:io';

import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

class LocalAudioStats {
  final int sessionDirs;
  final int fileCount;
  final int totalBytes;

  const LocalAudioStats({
    required this.sessionDirs,
    required this.fileCount,
    required this.totalBytes,
  });

  String formatSize() {
    if (totalBytes >= 1024 * 1024) {
      return '${(totalBytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    }
    if (totalBytes >= 1024) {
      return '${(totalBytes / 1024).toStringAsFixed(1)} KB';
    }
    return '$totalBytes B';
  }
}

/// Manages downloaded `.opus` / `.ogg` audio files under `<appDocs>/recordings/`.
/// Never touches `history.jsonl`.
class LocalRecordingStorage {
  final Directory? _overrideBaseDir;

  const LocalRecordingStorage({Directory? baseDir})
      : _overrideBaseDir = baseDir;

  Future<Directory> _recordingsDir() async {
    final base = _overrideBaseDir ?? await getApplicationDocumentsDirectory();
    return Directory(p.join(base.path, 'recordings'));
  }

  Future<LocalAudioStats> inspect() async {
    final dir = await _recordingsDir();
    if (!await dir.exists()) {
      return const LocalAudioStats(sessionDirs: 0, fileCount: 0, totalBytes: 0);
    }
    var sessions = 0;
    var files = 0;
    var bytes = 0;
    await for (final entity in dir.list(followLinks: false)) {
      if (entity is Directory) {
        sessions++;
        await for (final child in entity.list(recursive: true, followLinks: false)) {
          if (child is File) {
            files++;
            bytes += await child.length();
          }
        }
      } else if (entity is File) {
        files++;
        bytes += await entity.length();
      }
    }
    return LocalAudioStats(
      sessionDirs: sessions,
      fileCount: files,
      totalBytes: bytes,
    );
  }

  Future<void> deleteSessionAudio(String sessionId) async {
    final dir = await _recordingsDir();
    final target = Directory(p.join(dir.path, sessionId));
    if (await target.exists()) {
      await target.delete(recursive: true);
    }
  }

  Future<int> clearAllAudio() async {
    final stats = await inspect();
    final dir = await _recordingsDir();
    if (await dir.exists()) {
      await dir.delete(recursive: true);
    }
    return stats.totalBytes;
  }
}
