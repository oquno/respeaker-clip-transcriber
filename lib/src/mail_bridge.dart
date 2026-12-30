import 'package:enough_mail/enough_mail.dart';
import 'package:mailer/mailer.dart';
import 'package:mailer/smtp_server/gmail.dart';

/// Optional Gmail SMTP/IMAP bridge for sending transcripts and polling replies.
/// Subject `[Clip Transcriber] <uuid>`, body ends with `ref: <uuid>`.
class MailBridge {
  final String gmailAddress;
  final String gmailAppPassword;
  final String recipientEmail;

  MailBridge({
    required this.gmailAddress,
    required this.gmailAppPassword,
    required this.recipientEmail,
  });

  Future<void> sendTranscript(String transcript, String refUuid,
      {String sessionId = ''}) async {
    final body = StringBuffer(transcript.trim());
    if (sessionId.isNotEmpty) {
      body.write('\n\n(reSpeaker Clip session $sessionId)');
    }
    body.write('\nref: $refUuid\n');
    final message = Message()
      ..from = Address(gmailAddress)
      ..recipients.add(recipientEmail)
      ..subject = '[Clip Transcriber] $refUuid'
      ..text = body.toString();
    await send(message, gmail(gmailAddress, gmailAppPassword));
  }

  /// Search INBOX for a reply mentioning [refUuid] (not our own sent copy).
  /// Returns plain-text body or null. API usage follows enough_mail docs;
  /// verify against the installed version on first build (untested in VM).
  Future<String?> findReply(String refUuid) async {
    final client = ImapClient(isLogEnabled: false);
    try {
      await client.connectToServer('imap.gmail.com', 993, isSecure: true);
      await client.login(gmailAddress, gmailAppPassword);
      await client.selectInbox();
      final result = await client.searchMessages(
        searchCriteria: 'TEXT "$refUuid"',
      );
      final messages = result.matchingSequence;
      if (messages == null || messages.isEmpty) return null;
      final fetch = await client.fetchMessages(
        messages,
        '(BODY.PEEK[])',
      );
      for (final message in fetch.messages.reversed) {
        final from = (message.from != null && message.from!.isNotEmpty)
            ? message.from!.first.email
            : '';
        if (from.toLowerCase() == gmailAddress.toLowerCase()) continue;
        final text = message.decodeTextPlainPart();
        if (text != null && text.trim().isNotEmpty) return text.trim();
      }
      return null;
    } finally {
      try {
        await client.logout();
      } catch (_) {}
    }
  }

  Future<String?> waitForReply(
    String refUuid, {
    Duration pollInterval = const Duration(seconds: 30),
    Duration timeout = const Duration(minutes: 30),
  }) async {
    final deadline = DateTime.now().add(timeout);
    while (true) {
      final reply = await findReply(refUuid);
      if (reply != null) return reply;
      if (DateTime.now().isAfter(deadline)) return null;
      await Future<void>.delayed(pollInterval);
    }
  }
}
