import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:shared_preferences/shared_preferences.dart';

import 'google_drive_sync.dart';
import 'webhook.dart';

enum TranscriberBackend {
  local,
  tinyasr,
  openai;

  String get storageKey => switch (this) {
        TranscriberBackend.local => 'local',
        TranscriberBackend.tinyasr => 'tinyasr',
        TranscriberBackend.openai => 'openai',
      };

  static TranscriberBackend fromStorage(String? value) {
    return switch (value) {
      'tinyasr' => TranscriberBackend.tinyasr,
      'openai' => TranscriberBackend.openai,
      _ => TranscriberBackend.local,
    };
  }
}

/// Secrets live in Android Keystore-backed secure storage; toggles in prefs.
class Settings {
  static const _secure = FlutterSecureStorage();

  String gmailAddress = '';
  String gmailAppPassword = '';
  String openaiApiKey = '';
  String recipientEmail = '';
  TranscriberBackend transcriberBackend = TranscriberBackend.local;
  bool localPaced = false;
  bool autoTts = true;

  /// Automatically sync and transcribe unprocessed recordings stored on the Clip
  /// whenever BLE connects or reconnects.
  bool autoSyncOnConnect = true;

  /// When true, deletes the session from the Clip after transcription (and Drive/folder
  /// auto-sync if enabled) succeeds. Default OFF for safety.
  bool autoDeleteRemoteAfterSync = false;

  /// When true, deletes the phone's cached `.opus`/`.ogg` audio files after transcription.
  /// Transcripts in `history.jsonl` are always preserved. Default OFF.
  bool autoDeleteLocalAudioAfterTranscribe = false;

  /// When false (default), recordings are transcribed locally and stored in history
  /// without automatically sending email. Users can send individual entries manually.
  bool sendAll = false;

  bool webhookEnabled = false;
  String webhookUrl = '';
  String webhookHeaders = '';
  WebhookFormat webhookFormat = WebhookFormat.json;

  bool autoSaveEnabled = false;
  String autoSaveTreeUri = '';
  String autoSaveFolderLabel = '';
  bool exportMarkdown = false;

  bool driveAutoSyncEnabled = false;
  DriveSyncMode driveSyncMode = DriveSyncMode.appsScript;
  bool driveAccountAuthorized = false;
  String driveFolderName = 'reSpeaker-Clip';
  String driveScriptUrl = '';
  String driveScriptToken = '';
  String driveOAuthClientId = '';
  String driveOAuthClientSecret = '';
  String driveOAuthRefreshToken = '';
  String driveFolderId = '';

  String? clipDeviceId;

  /// Enable Clip low-battery / predicted-empty Android notifications.
  bool batteryAlertEnabled = true;

  /// Notify when Clip battery falls to or below this percent (0 = OFF).
  int batteryAlertLowPercent = 20;

  /// Notify when predicted remaining time falls to or below this many hours (0 = OFF).
  int batteryAlertRemainingHours = 2;

  /// Automatically switch large recordings to Wi-Fi (UDP) transfer with BLE fallback.
  bool wifiSyncEnabled = true;

  /// Minimum remaining recording size (KB) to trigger Wi-Fi fast sync (0 = always Wi-Fi).
  int wifiSyncThresholdKb = 1024;

  /// When Clip router mode is unavailable on the current LAN, allow falling back
  /// to Clip's built-in Wi-Fi hotspot AP (before falling back to BLE).
  bool wifiHotspotFallbackEnabled = true;

  bool get isTranscriberConfigured =>
      transcriberBackend != TranscriberBackend.openai ||
      openaiApiKey.isNotEmpty;

  bool get isMailConfigured =>
      gmailAddress.trim().isNotEmpty &&
      gmailAppPassword.trim().isNotEmpty &&
      recipientEmail.trim().isNotEmpty;

  bool get isWebhookConfigured => webhookUrl.trim().isNotEmpty;

  bool get isAutoSaveConfigured => autoSaveTreeUri.trim().isNotEmpty;

  bool get isDriveSyncConfigured => switch (driveSyncMode) {
        DriveSyncMode.googleAccount => driveAccountAuthorized,
        DriveSyncMode.appsScript => driveScriptUrl.trim().isNotEmpty,
        DriveSyncMode.oauthApi => driveOAuthClientId.trim().isNotEmpty &&
            driveOAuthRefreshToken.trim().isNotEmpty,
      };

  /// Ready to start listening to Clip recordings.
  /// Local transcription works without Gmail or OpenAI credentials when auto-send is OFF.
  bool get isConfigured =>
      isTranscriberConfigured && (!sendAll || isMailConfigured);

  Future<void> load() async {
    gmailAddress = await _secure.read(key: 'gmail_address') ?? '';
    gmailAppPassword = await _secure.read(key: 'gmail_app_password') ?? '';
    openaiApiKey = await _secure.read(key: 'openai_api_key') ?? '';
    webhookUrl = await _secure.read(key: 'webhook_url') ?? '';
    webhookHeaders = await _secure.read(key: 'webhook_headers') ?? '';
    driveScriptUrl = await _secure.read(key: 'drive_script_url') ?? '';
    driveScriptToken = await _secure.read(key: 'drive_script_token') ?? '';
    driveOAuthClientId = await _secure.read(key: 'drive_oauth_client_id') ?? '';
    driveOAuthClientSecret =
        await _secure.read(key: 'drive_oauth_client_secret') ?? '';
    driveOAuthRefreshToken =
        await _secure.read(key: 'drive_oauth_refresh_token') ?? '';
    final prefs = await SharedPreferences.getInstance();
    recipientEmail = prefs.getString('recipient_email') ?? '';
    transcriberBackend =
        TranscriberBackend.fromStorage(prefs.getString('transcriber_backend'));
    localPaced = prefs.getBool('local_paced') ?? false;
    autoTts = prefs.getBool('auto_tts') ?? true;
    autoSyncOnConnect = prefs.getBool('auto_sync_on_connect') ?? true;
    autoDeleteRemoteAfterSync =
        prefs.getBool('auto_delete_remote_after_sync') ?? false;
    autoDeleteLocalAudioAfterTranscribe =
        prefs.getBool('auto_delete_local_audio_after_transcribe') ?? false;
    sendAll = prefs.getBool('send_all') ?? false;
    webhookEnabled = prefs.getBool('webhook_enabled') ?? false;
    webhookFormat =
        WebhookFormat.fromStorage(prefs.getString('webhook_format'));
    autoSaveEnabled = prefs.getBool('auto_save_enabled') ?? false;
    autoSaveTreeUri = prefs.getString('auto_save_tree_uri') ?? '';
    autoSaveFolderLabel = prefs.getString('auto_save_folder_label') ?? '';
    exportMarkdown = prefs.getBool('export_markdown') ?? false;
    driveAutoSyncEnabled = prefs.getBool('drive_auto_sync_enabled') ?? false;
    driveSyncMode =
        DriveSyncMode.fromStorage(prefs.getString('drive_sync_mode'));
    driveAccountAuthorized =
        prefs.getBool('drive_account_authorized') ?? false;
    driveFolderName = prefs.getString('drive_folder_name') ?? 'reSpeaker-Clip';
    driveFolderId = prefs.getString('drive_folder_id') ?? '';
    clipDeviceId = prefs.getString('clip_device_id');
    batteryAlertEnabled = prefs.getBool('battery_alert_enabled') ?? true;
    batteryAlertLowPercent = prefs.getInt('battery_alert_low_percent') ?? 20;
    batteryAlertRemainingHours =
        prefs.getInt('battery_alert_remaining_hours') ?? 2;
    wifiSyncEnabled = prefs.getBool('wifi_sync_enabled') ?? true;
    wifiSyncThresholdKb = prefs.getInt('wifi_sync_threshold_kb') ?? 1024;
    wifiHotspotFallbackEnabled =
        prefs.getBool('wifi_hotspot_fallback_enabled') ?? true;
  }

  Future<void> save() async {
    await _secure.write(key: 'gmail_address', value: gmailAddress);
    await _secure.write(key: 'gmail_app_password', value: gmailAppPassword);
    await _secure.write(key: 'openai_api_key', value: openaiApiKey);
    await _secure.write(key: 'webhook_url', value: webhookUrl);
    await _secure.write(key: 'webhook_headers', value: webhookHeaders);
    await _secure.write(key: 'drive_script_url', value: driveScriptUrl);
    await _secure.write(key: 'drive_script_token', value: driveScriptToken);
    await _secure.write(key: 'drive_oauth_client_id', value: driveOAuthClientId);
    await _secure.write(
        key: 'drive_oauth_client_secret', value: driveOAuthClientSecret);
    await _secure.write(
        key: 'drive_oauth_refresh_token', value: driveOAuthRefreshToken);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('recipient_email', recipientEmail);
    await prefs.setString('transcriber_backend', transcriberBackend.storageKey);
    await prefs.setBool('local_paced', localPaced);
    await prefs.setBool('auto_tts', autoTts);
    await prefs.setBool('auto_sync_on_connect', autoSyncOnConnect);
    await prefs.setBool(
        'auto_delete_remote_after_sync', autoDeleteRemoteAfterSync);
    await prefs.setBool('auto_delete_local_audio_after_transcribe',
        autoDeleteLocalAudioAfterTranscribe);
    await prefs.setBool('send_all', sendAll);
    await prefs.setBool('webhook_enabled', webhookEnabled);
    await prefs.setString('webhook_format', webhookFormat.storageKey);
    await prefs.setBool('auto_save_enabled', autoSaveEnabled);
    await prefs.setString('auto_save_tree_uri', autoSaveTreeUri);
    await prefs.setString('auto_save_folder_label', autoSaveFolderLabel);
    await prefs.setBool('export_markdown', exportMarkdown);
    await prefs.setBool('drive_auto_sync_enabled', driveAutoSyncEnabled);
    await prefs.setString('drive_sync_mode', driveSyncMode.storageKey);
    await prefs.setBool('drive_account_authorized', driveAccountAuthorized);
    await prefs.setString('drive_folder_name', driveFolderName);
    await prefs.setString('drive_folder_id', driveFolderId);
    if (clipDeviceId != null) {
      await prefs.setString('clip_device_id', clipDeviceId!);
    }
    await prefs.setBool('battery_alert_enabled', batteryAlertEnabled);
    await prefs.setInt('battery_alert_low_percent', batteryAlertLowPercent);
    await prefs.setInt(
        'battery_alert_remaining_hours', batteryAlertRemainingHours);
    await prefs.setBool('wifi_sync_enabled', wifiSyncEnabled);
    await prefs.setInt('wifi_sync_threshold_kb', wifiSyncThresholdKb);
    await prefs.setBool(
        'wifi_hotspot_fallback_enabled', wifiHotspotFallbackEnabled);
  }
}
