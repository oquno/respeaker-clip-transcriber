import 'package:flutter/services.dart';

import 'history.dart';

class PickedFolder {
  final String uri;
  final String label;

  const PickedFolder({required this.uri, required this.label});
}

/// Bridge to Android native sharing, Google Drive upload, SAF document creation,
/// and persisted SAF folder auto-saving.
class TranscriptExporter {
  static const MethodChannel defaultChannel =
      MethodChannel('com.oquno.respeaker_clip_transcriber/export');
  static const String googleDrivePackage = 'com.google.android.apps.docs';

  final MethodChannel _channel;

  TranscriptExporter({MethodChannel? channel})
      : _channel = channel ?? defaultChannel;

  Future<void> shareText(String text, {String? subject}) async {
    await _channel.invokeMethod<void>('shareText', <String, Object?>{
      'text': text,
      'subject': subject,
    });
  }

  Future<void> shareFile(
    String text, {
    required String fileName,
    String mimeType = 'text/plain',
    String? targetPackage,
  }) async {
    await _channel.invokeMethod<void>('shareFile', <String, Object?>{
      'text': text,
      'fileName': fileName,
      'mimeType': mimeType,
      'targetPackage': targetPackage,
    });
  }

  /// Opens Google Drive's "Save to Drive" upload screen directly if installed,
  /// otherwise opens the Android file share chooser.
  Future<void> shareFileToGoogleDrive(
    HistoryEntry entry, {
    bool markdown = false,
  }) async {
    await shareFile(
      formatEntry(entry, markdown: markdown),
      fileName: suggestedFileName(entry, markdown: markdown),
      mimeType: markdown ? 'text/markdown' : 'text/plain',
      targetPackage: googleDrivePackage,
    );
  }

  /// Opens Android SAF document creation picker (supports Google Drive, local storage, etc.).
  /// Returns the created document URI, or null if the user cancelled.
  Future<String?> saveDocument(
    String text, {
    required String suggestedName,
    String mimeType = 'text/plain',
  }) async {
    return _channel.invokeMethod<String>('saveDocument', <String, Object?>{
      'text': text,
      'suggestedName': suggestedName,
      'mimeType': mimeType,
    });
  }

  Future<String?> saveEntryDocument(
    HistoryEntry entry, {
    bool markdown = false,
  }) {
    return saveDocument(
      formatEntry(entry, markdown: markdown),
      suggestedName: suggestedFileName(entry, markdown: markdown),
      mimeType: markdown ? 'text/markdown' : 'text/plain',
    );
  }

  Future<PickedFolder?> pickFolder() async {
    final res = await _channel.invokeMapMethod<Object?, Object?>('pickFolder');
    if (res == null) return null;
    final uri = res['uri'] as String? ?? '';
    if (uri.isEmpty) return null;
    final label = res['label'] as String? ?? uri;
    return PickedFolder(uri: uri, label: label);
  }

  Future<String> saveToFolder({
    required String treeUri,
    required String fileName,
    required String text,
    String mimeType = 'text/plain',
  }) async {
    final created =
        await _channel.invokeMethod<String>('saveToFolder', <String, Object?>{
      'treeUri': treeUri,
      'fileName': fileName,
      'text': text,
      'mimeType': mimeType,
    });
    return created ?? '';
  }

  Future<String> saveEntryToFolder(
    HistoryEntry entry, {
    required String treeUri,
    bool markdown = false,
  }) {
    return saveToFolder(
      treeUri: treeUri,
      fileName: suggestedFileName(entry, markdown: markdown),
      text: formatEntry(entry, markdown: markdown),
      mimeType: markdown ? 'text/markdown' : 'text/plain',
    );
  }

  static String suggestedFileName(
    HistoryEntry entry, {
    bool markdown = false,
  }) {
    final safeSession = entry.sessionId
        .replaceAll(RegExp(r'[^A-Za-z0-9_\-]'), '_')
        .replaceAll(RegExp(r'^_+|_+$'), '');
    final base = safeSession.isNotEmpty ? safeSession : entry.uuid;
    final ext = markdown ? 'md' : 'txt';
    return 'clip_$base.$ext';
  }

  static String formatEntry(
    HistoryEntry entry, {
    bool markdown = false,
  }) {
    if (markdown) {
      final buf = StringBuffer()
        ..writeln('# reSpeaker Clip (${entry.sessionId})')
        ..writeln()
        ..writeln('- Recorded: ${entry.sentAt}')
        ..writeln('- UUID: `${entry.uuid}`')
        ..writeln()
        ..writeln('## Transcript')
        ..writeln()
        ..writeln(entry.transcript.trim());
      if (entry.reply != null && entry.reply!.trim().isNotEmpty) {
        buf
          ..writeln()
          ..writeln('## Reply')
          ..writeln()
          ..writeln(entry.reply!.trim());
      }
      return buf.toString();
    }
    final buf = StringBuffer(entry.transcript.trim());
    if (entry.reply != null && entry.reply!.trim().isNotEmpty) {
      buf
        ..writeln()
        ..writeln()
        ..writeln('--- 返信 ---')
        ..writeln(entry.reply!.trim());
    } else {
      buf.writeln();
    }
    return buf.toString();
  }
}
