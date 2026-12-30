import 'dart:convert';
import 'dart:io';

import 'package:http/http.dart' as http;

import 'history.dart';

enum WebhookFormat {
  json,
  slack,
  discord;

  String get storageKey => switch (this) {
        WebhookFormat.json => 'json',
        WebhookFormat.slack => 'slack',
        WebhookFormat.discord => 'discord',
      };

  static WebhookFormat fromStorage(String? value) {
    return switch (value) {
      'slack' => WebhookFormat.slack,
      'discord' => WebhookFormat.discord,
      _ => WebhookFormat.json,
    };
  }
}

/// Sends transcripts to an arbitrary HTTP webhook (generic JSON, Slack, Discord,
/// Google Apps Script, n8n, Zapier, custom server, etc.).
class WebhookClient {
  final http.Client _http;

  WebhookClient({http.Client? client}) : _http = client ?? http.Client();

  static Map<String, String> parseHeaders(String raw) {
    final headers = <String, String>{};
    for (final line in raw.split('\n')) {
      final trimmed = line.trim();
      if (trimmed.isEmpty || trimmed.startsWith('#')) continue;
      final idx = trimmed.indexOf(':');
      if (idx <= 0) continue;
      final key = trimmed.substring(0, idx).trim();
      final value = trimmed.substring(idx + 1).trim();
      if (key.isNotEmpty) {
        headers[key] = value;
      }
    }
    return headers;
  }

  static Map<String, Object?> buildPayload(
    HistoryEntry entry, {
    required WebhookFormat format,
  }) {
    return switch (format) {
      WebhookFormat.slack => <String, Object?>{'text': entry.transcript},
      WebhookFormat.discord => <String, Object?>{'content': entry.transcript},
      WebhookFormat.json => <String, Object?>{
          'event': 'transcript',
          'source': 'respeaker-clip-transcriber',
          'uuid': entry.uuid,
          'session_id': entry.sessionId,
          'transcript': entry.transcript,
          'text': entry.transcript,
          'created_at': entry.sentAt,
          if (entry.reply != null) 'reply': entry.reply,
        },
    };
  }

  Future<void> send({
    required String url,
    required HistoryEntry entry,
    WebhookFormat format = WebhookFormat.json,
    String customHeadersRaw = '',
    Duration timeout = const Duration(seconds: 20),
  }) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme || !uri.hasAuthority) {
      throw ArgumentError('Webhook URL が不正です: $url');
    }
    final headers = <String, String>{
      'Content-Type': 'application/json; charset=utf-8',
      ...parseHeaders(customHeadersRaw),
    };
    final body = jsonEncode(buildPayload(entry, format: format));
    final response =
        await _http.post(uri, headers: headers, body: body).timeout(timeout);
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw HttpException(
        'Webhook HTTP ${response.statusCode}: ${response.body}',
        uri: uri,
      );
    }
  }

  Future<void> sendTest({
    required String url,
    WebhookFormat format = WebhookFormat.json,
    String customHeadersRaw = '',
  }) {
    final sample = HistoryEntry(
      uuid: 'test-webhook',
      sessionId: 'test',
      transcript: 'reSpeaker Clip Transcriber Webhook テスト送信',
      sentAt: DateTime.now().toIso8601String(),
      status: 'transcribed',
    );
    return send(
      url: url,
      entry: sample,
      format: format,
      customHeadersRaw: customHeadersRaw,
    );
  }
}
