import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

import 'exporter.dart';
import 'history.dart';

enum DriveSyncMode {
  googleAccount,
  appsScript,
  oauthApi;

  String get storageKey => switch (this) {
        DriveSyncMode.googleAccount => 'google_account',
        DriveSyncMode.appsScript => 'apps_script',
        DriveSyncMode.oauthApi => 'oauth_api',
      };

  static DriveSyncMode fromStorage(String? value) {
    return switch (value) {
      'google_account' => DriveSyncMode.googleAccount,
      'oauth_api' => DriveSyncMode.oauthApi,
      _ => DriveSyncMode.appsScript,
    };
  }
}

class DriveUploadResult {
  final String fileId;
  final String? fileUrl;

  const DriveUploadResult({required this.fileId, this.fileUrl});
}

class DriveAuthRequiredException implements Exception {
  final String message;
  const DriveAuthRequiredException(this.message);

  @override
  String toString() => message;
}

class DriveAuthException implements Exception {
  final String message;
  const DriveAuthException(this.message);

  @override
  String toString() => message;
}

/// Bridge to Android Play Services `AuthorizationClient` (`drive.file` scope).
class GoogleDriveAuth {
  static const MethodChannel defaultChannel =
      MethodChannel('com.oquno.respeaker_clip_transcriber/google_drive_auth');

  final MethodChannel _channel;

  GoogleDriveAuth({MethodChannel? channel})
      : _channel = channel ?? defaultChannel;

  Future<String> authorize({bool interactive = false}) async {
    try {
      final token = await _channel.invokeMethod<String>(
        'authorize',
        <String, Object?>{'interactive': interactive},
      );
      if (token == null || token.trim().isEmpty) {
        throw const DriveAuthException('Googleアクセストークンが空でした');
      }
      return token.trim();
    } on PlatformException catch (e) {
      if (e.code == 'AUTH_REQUIRED') {
        throw DriveAuthRequiredException(
          e.message ?? 'Google Driveの再ログインが必要です',
        );
      }
      throw DriveAuthException(e.message ?? 'Google認証エラー (${e.code})');
    }
  }

  Future<void> clearToken(String token) async {
    if (token.trim().isEmpty) return;
    await _channel.invokeMethod<void>(
      'clearToken',
      <String, Object?>{'token': token.trim()},
    );
  }
}

class _UnauthorizedDriveException implements Exception {
  final String detail;
  const _UnauthorizedDriveException(this.detail);
  @override
  String toString() => detail;
}

/// Automatically uploads transcripts to Google Drive without per-item manual prompts.
/// Supports:
/// - [DriveSyncMode.googleAccount]: 1-tap Android Play Services login (`drive.file` scope, default).
/// - [DriveSyncMode.appsScript]: Personal Google Apps Script Web App (no GCP required).
/// - [DriveSyncMode.oauthApi]: Direct Google Drive REST API v3 via OAuth refresh token.
class GoogleDriveSync {
  final http.Client _http;
  final GoogleDriveAuth _auth;
  String? _cachedAccessToken;
  DateTime? _cachedAccessTokenExpiry;
  String? _cachedRefreshKey;

  GoogleDriveSync({http.Client? client, GoogleDriveAuth? auth})
      : _http = client ?? http.Client(),
        _auth = auth ?? GoogleDriveAuth();

  /// Ready-to-deploy Google Apps Script (`Code.gs`) for automatic Drive sync.
  static const String appsScriptTemplate = '''
const SECRET_TOKEN = ''; // 任意: アプリ側と同じトークンを設定すると認証チェックします

function doPost(e) {
  try {
    const data = JSON.parse(e.postData.contents);
    if (SECRET_TOKEN && data.token !== SECRET_TOKEN) {
      return jsonOut({ ok: false, error: 'unauthorized' });
    }
    const folderName = (data.folder || 'reSpeaker-Clip').trim();
    const folders = DriveApp.getFoldersByName(folderName);
    const folder = folders.hasNext() ? folders.next() : DriveApp.createFolder(folderName);
    const filename = data.filename || ('clip_' + (data.session_id || Date.now()) + '.txt');
    const mimeType = data.mime_type || 'text/plain';
    const content = data.content || data.transcript || '';

    const existing = folder.getFilesByName(filename);
    let file;
    if (existing.hasNext()) {
      file = existing.next();
      file.setContent(content);
    } else {
      file = folder.createFile(filename, content, mimeType);
    }
    return jsonOut({ ok: true, fileId: file.getId(), fileUrl: file.getUrl() });
  } catch (err) {
    return jsonOut({ ok: false, error: String(err) });
  }
}

function jsonOut(obj) {
  return ContentService.createTextOutput(JSON.stringify(obj))
    .setMimeType(ContentService.MimeType.JSON);
}
''';

  Future<DriveUploadResult> uploadEntry({
    required DriveSyncMode mode,
    required HistoryEntry entry,
    bool markdown = false,
    String folderName = 'reSpeaker-Clip',
    bool interactiveAuth = false,
    // Apps Script mode
    String scriptUrl = '',
    String scriptToken = '',
    // OAuth Drive API v3 mode
    String oauthClientId = '',
    String oauthClientSecret = '',
    String oauthRefreshToken = '',
    String folderId = '',
    Duration timeout = const Duration(seconds: 30),
  }) {
    final filename =
        TranscriptExporter.suggestedFileName(entry, markdown: markdown);
    final content = TranscriptExporter.formatEntry(entry, markdown: markdown);
    final mimeType = markdown ? 'text/markdown' : 'text/plain';

    return switch (mode) {
      DriveSyncMode.googleAccount => _uploadViaGoogleAccount(
          interactiveAuth: interactiveAuth,
          folderName: folderName,
          folderId: folderId,
          filename: filename,
          mimeType: mimeType,
          content: content,
          timeout: timeout,
        ),
      DriveSyncMode.appsScript => _uploadViaAppsScript(
          scriptUrl: scriptUrl,
          scriptToken: scriptToken,
          folderName: folderName,
          filename: filename,
          mimeType: mimeType,
          content: content,
          entry: entry,
          timeout: timeout,
        ),
      DriveSyncMode.oauthApi => _uploadViaOAuthApi(
          clientId: oauthClientId,
          clientSecret: oauthClientSecret,
          refreshToken: oauthRefreshToken,
          folderName: folderName,
          folderId: folderId,
          filename: filename,
          mimeType: mimeType,
          content: content,
          timeout: timeout,
        ),
    };
  }

  Future<DriveUploadResult> testConnection({
    required DriveSyncMode mode,
    bool markdown = false,
    String folderName = 'reSpeaker-Clip',
    bool interactiveAuth = true,
    String scriptUrl = '',
    String scriptToken = '',
    String oauthClientId = '',
    String oauthClientSecret = '',
    String oauthRefreshToken = '',
    String folderId = '',
  }) {
    final sample = HistoryEntry(
      uuid: 'drive-sync-test',
      sessionId: 'connection_test',
      transcript: 'reSpeaker Clip Transcriber Google Drive 自動同期テスト',
      sentAt: DateTime.now().toIso8601String(),
      status: 'transcribed',
    );
    return uploadEntry(
      mode: mode,
      entry: sample,
      markdown: markdown,
      folderName: folderName,
      interactiveAuth: interactiveAuth,
      scriptUrl: scriptUrl,
      scriptToken: scriptToken,
      oauthClientId: oauthClientId,
      oauthClientSecret: oauthClientSecret,
      oauthRefreshToken: oauthRefreshToken,
      folderId: folderId,
    );
  }

  Future<DriveUploadResult> _uploadViaGoogleAccount({
    required bool interactiveAuth,
    required String folderName,
    required String folderId,
    required String filename,
    required String mimeType,
    required String content,
    required Duration timeout,
  }) async {
    var token = await _auth.authorize(interactive: interactiveAuth);
    try {
      return await _uploadViaDriveApiWithToken(
        accessToken: token,
        folderName: folderName,
        folderId: folderId,
        filename: filename,
        mimeType: mimeType,
        content: content,
        timeout: timeout,
      );
    } on _UnauthorizedDriveException {
      // Cached token expired: clear in Play Services and retry once.
      await _auth.clearToken(token);
      token = await _auth.authorize(interactive: interactiveAuth);
      return _uploadViaDriveApiWithToken(
        accessToken: token,
        folderName: folderName,
        folderId: folderId,
        filename: filename,
        mimeType: mimeType,
        content: content,
        timeout: timeout,
      );
    }
  }

  Future<DriveUploadResult> _uploadViaAppsScript({
    required String scriptUrl,
    required String scriptToken,
    required String folderName,
    required String filename,
    required String mimeType,
    required String content,
    required HistoryEntry entry,
    required Duration timeout,
  }) async {
    final uri = Uri.tryParse(scriptUrl.trim());
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      throw ArgumentError('Google Apps Script URL が不正です');
    }
    final payload = <String, Object?>{
      if (scriptToken.trim().isNotEmpty) 'token': scriptToken.trim(),
      'folder':
          folderName.trim().isNotEmpty ? folderName.trim() : 'reSpeaker-Clip',
      'filename': filename,
      'mime_type': mimeType,
      'content': content,
      'transcript': entry.transcript,
      'uuid': entry.uuid,
      'session_id': entry.sessionId,
      'created_at': entry.sentAt,
    };

    var response = await _http
        .post(
          uri,
          headers: const {'Content-Type': 'application/json; charset=utf-8'},
          body: jsonEncode(payload),
        )
        .timeout(timeout);

    var redirects = 0;
    while ((response.statusCode == 301 ||
            response.statusCode == 302 ||
            response.statusCode == 303) &&
        redirects < 4) {
      final location = response.headers['location'];
      if (location == null || location.isEmpty) break;
      final nextUri = uri.resolve(location);
      response = await _http.get(nextUri).timeout(timeout);
      redirects++;
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        'Google Drive同期 HTTP ${response.statusCode}: ${response.body}',
        uri: uri,
      );
    }

    final decoded = _tryDecodeJsonMap(response.body);
    if (decoded != null) {
      if (decoded['ok'] == false) {
        throw StateError('Google Drive同期エラー: ${decoded['error'] ?? decoded}');
      }
      final fileId = (decoded['fileId'] ?? decoded['id'] ?? '').toString();
      final fileUrl = decoded['fileUrl']?.toString();
      return DriveUploadResult(
        fileId: fileId.isNotEmpty ? fileId : filename,
        fileUrl: fileUrl,
      );
    }
    if (response.body.contains('accounts.google.com') ||
        response.body.contains('ServiceLogin')) {
      throw StateError(
        'Googleログイン画面が返されました。Apps Scriptのデプロイ設定で「アクセスできるユーザー: 全員」にしてください。',
      );
    }
    return DriveUploadResult(fileId: filename);
  }

  Future<DriveUploadResult> _uploadViaOAuthApi({
    required String clientId,
    required String clientSecret,
    required String refreshToken,
    required String folderName,
    required String folderId,
    required String filename,
    required String mimeType,
    required String content,
    required Duration timeout,
  }) async {
    final accessToken = await _getOAuthAccessToken(
      clientId: clientId,
      clientSecret: clientSecret,
      refreshToken: refreshToken,
      timeout: timeout,
    );
    return _uploadViaDriveApiWithToken(
      accessToken: accessToken,
      folderName: folderName,
      folderId: folderId,
      filename: filename,
      mimeType: mimeType,
      content: content,
      timeout: timeout,
    );
  }

  Future<DriveUploadResult> _uploadViaDriveApiWithToken({
    required String accessToken,
    required String folderName,
    required String folderId,
    required String filename,
    required String mimeType,
    required String content,
    required Duration timeout,
  }) async {
    final targetFolderId = folderId.trim().isNotEmpty
        ? folderId.trim()
        : await _findOrCreateFolder(
            accessToken: accessToken,
            folderName: folderName.trim().isNotEmpty
                ? folderName.trim()
                : 'reSpeaker-Clip',
            timeout: timeout,
          );

    final existingFileId = await _findFileInFolder(
      accessToken: accessToken,
      folderId: targetFolderId,
      filename: filename,
      timeout: timeout,
    );

    if (existingFileId != null) {
      final patchUri = Uri.parse(
        'https://www.googleapis.com/upload/drive/v3/files/$existingFileId?uploadType=media&fields=id,webViewLink',
      );
      final resp = await _http
          .patch(
            patchUri,
            headers: {
              'Authorization': 'Bearer $accessToken',
              'Content-Type': '$mimeType; charset=utf-8',
            },
            body: utf8.encode(content),
          )
          .timeout(timeout);
      if (resp.statusCode == 401) {
        throw _UnauthorizedDriveException('Drive API 401: ${resp.body}');
      }
      if (resp.statusCode < 200 || resp.statusCode >= 300) {
        throw HttpException(
          'Drive API更新エラー ${resp.statusCode}: ${resp.body}',
          uri: patchUri,
        );
      }
      final map = _tryDecodeJsonMap(resp.body) ?? const <String, dynamic>{};
      return DriveUploadResult(
        fileId: (map['id'] ?? existingFileId).toString(),
        fileUrl: map['webViewLink']?.toString(),
      );
    }

    final boundary = 'respeaker_clip_${DateTime.now().microsecondsSinceEpoch}';
    final metadataJson = jsonEncode({
      'name': filename,
      'mimeType': mimeType,
      'parents': [targetFolderId],
    });
    final multipartBody = StringBuffer()
      ..write('--$boundary\r\n')
      ..write('Content-Type: application/json; charset=UTF-8\r\n\r\n')
      ..write('$metadataJson\r\n')
      ..write('--$boundary\r\n')
      ..write('Content-Type: $mimeType; charset=UTF-8\r\n\r\n')
      ..write('$content\r\n')
      ..write('--$boundary--\r\n');

    final createUri = Uri.parse(
      'https://www.googleapis.com/upload/drive/v3/files?uploadType=multipart&fields=id,webViewLink',
    );
    final resp = await _http
        .post(
          createUri,
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Type': 'multipart/related; boundary=$boundary',
          },
          body: utf8.encode(multipartBody.toString()),
        )
        .timeout(timeout);
    if (resp.statusCode == 401) {
      throw _UnauthorizedDriveException('Drive API 401: ${resp.body}');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException(
        'Drive API作成エラー ${resp.statusCode}: ${resp.body}',
        uri: createUri,
      );
    }
    final map = _tryDecodeJsonMap(resp.body) ?? const <String, dynamic>{};
    return DriveUploadResult(
      fileId: (map['id'] ?? filename).toString(),
      fileUrl: map['webViewLink']?.toString(),
    );
  }

  Future<String> _getOAuthAccessToken({
    required String clientId,
    required String clientSecret,
    required String refreshToken,
    required Duration timeout,
  }) async {
    final key = '$clientId|$clientSecret|$refreshToken';
    final now = DateTime.now();
    if (_cachedAccessToken != null &&
        _cachedRefreshKey == key &&
        _cachedAccessTokenExpiry != null &&
        now.isBefore(_cachedAccessTokenExpiry!)) {
      return _cachedAccessToken!;
    }
    if (clientId.trim().isEmpty || refreshToken.trim().isEmpty) {
      throw ArgumentError('OAuth Client ID と Refresh Token を入力してください');
    }
    final tokenUri = Uri.parse('https://oauth2.googleapis.com/token');
    final resp = await _http.post(
      tokenUri,
      body: {
        'client_id': clientId.trim(),
        if (clientSecret.trim().isNotEmpty)
          'client_secret': clientSecret.trim(),
        'refresh_token': refreshToken.trim(),
        'grant_type': 'refresh_token',
      },
    ).timeout(timeout);
    if (resp.statusCode < 200 || resp.statusCode >= 300) {
      throw HttpException(
        'OAuthトークン更新エラー ${resp.statusCode}: ${resp.body}',
        uri: tokenUri,
      );
    }
    final map = jsonDecode(resp.body) as Map<String, dynamic>;
    final token = (map['access_token'] as String? ?? '').trim();
    if (token.isEmpty) {
      throw StateError('OAuth access_token が取得できませんでした');
    }
    final expiresIn = (map['expires_in'] as num?)?.toInt() ?? 3600;
    _cachedAccessToken = token;
    _cachedRefreshKey = key;
    _cachedAccessTokenExpiry =
        now.add(Duration(seconds: (expiresIn - 60).clamp(30, 3540)));
    return token;
  }

  Future<String> _findOrCreateFolder({
    required String accessToken,
    required String folderName,
    required Duration timeout,
  }) async {
    final escaped = folderName.replaceAll("'", r"\'");
    final q =
        "mimeType = 'application/vnd.google-apps.folder' and name = '$escaped' and trashed = false";
    final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': q,
      'fields': 'files(id,name)',
      'pageSize': '1',
    });
    final searchResp = await _http.get(
      searchUri,
      headers: {'Authorization': 'Bearer $accessToken'},
    ).timeout(timeout);
    if (searchResp.statusCode == 401) {
      throw _UnauthorizedDriveException('Drive API 401: ${searchResp.body}');
    }
    if (searchResp.statusCode >= 200 && searchResp.statusCode < 300) {
      final map = jsonDecode(searchResp.body) as Map<String, dynamic>;
      final files = map['files'] as List?;
      if (files != null && files.isNotEmpty) {
        final id = (files.first as Map)['id']?.toString();
        if (id != null && id.isNotEmpty) return id;
      }
    }

    final createUri =
        Uri.parse('https://www.googleapis.com/drive/v3/files?fields=id');
    final createResp = await _http
        .post(
          createUri,
          headers: {
            'Authorization': 'Bearer $accessToken',
            'Content-Type': 'application/json; charset=utf-8',
          },
          body: jsonEncode({
            'name': folderName,
            'mimeType': 'application/vnd.google-apps.folder',
          }),
        )
        .timeout(timeout);
    if (createResp.statusCode == 401) {
      throw _UnauthorizedDriveException('Drive API 401: ${createResp.body}');
    }
    if (createResp.statusCode < 200 || createResp.statusCode >= 300) {
      throw HttpException(
        'Driveフォルダ作成エラー ${createResp.statusCode}: ${createResp.body}',
        uri: createUri,
      );
    }
    final map = jsonDecode(createResp.body) as Map<String, dynamic>;
    return (map['id'] as String).trim();
  }

  Future<String?> _findFileInFolder({
    required String accessToken,
    required String folderId,
    required String filename,
    required Duration timeout,
  }) async {
    final escapedName = filename.replaceAll("'", r"\'");
    final escapedFolder = folderId.replaceAll("'", r"\'");
    final q =
        "name = '$escapedName' and '$escapedFolder' in parents and trashed = false";
    final searchUri = Uri.https('www.googleapis.com', '/drive/v3/files', {
      'q': q,
      'fields': 'files(id)',
      'pageSize': '1',
    });
    final resp = await _http.get(
      searchUri,
      headers: {'Authorization': 'Bearer $accessToken'},
    ).timeout(timeout);
    if (resp.statusCode == 401) {
      throw _UnauthorizedDriveException('Drive API 401: ${resp.body}');
    }
    if (resp.statusCode < 200 || resp.statusCode >= 300) return null;
    final map = _tryDecodeJsonMap(resp.body);
    final files = map?['files'] as List?;
    if (files == null || files.isEmpty) return null;
    return (files.first as Map)['id']?.toString();
  }

  static Map<String, dynamic>? _tryDecodeJsonMap(String raw) {
    try {
      final decoded = jsonDecode(raw);
      return decoded is Map<String, dynamic> ? decoded : null;
    } catch (_) {
      return null;
    }
  }
}
