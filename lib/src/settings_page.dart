import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:permission_handler/permission_handler.dart';
import 'package:sensecraft_voice/sensecraft_voice.dart'
    show RouterConnection, WifiNetwork;

import 'clip_link.dart';
import 'exporter.dart';
import 'google_drive_sync.dart';
import 'local_storage.dart';
import 'settings.dart';
import 'transcriber.dart';
import 'webhook.dart';

class SettingsPage extends StatefulWidget {
  final Settings settings;
  final ClipLink? clip;
  const SettingsPage({super.key, required this.settings, this.clip});

  @override
  State<SettingsPage> createState() => _SettingsPageState();
}

class _SettingsPageState extends State<SettingsPage> {
  late final _gmail = TextEditingController(text: widget.settings.gmailAddress);
  late final _appPassword =
      TextEditingController(text: widget.settings.gmailAppPassword);
  late final _recipientEmail =
      TextEditingController(text: widget.settings.recipientEmail);
  late final _openai = TextEditingController(text: widget.settings.openaiApiKey);
  late final _webhookUrl =
      TextEditingController(text: widget.settings.webhookUrl);
  late final _webhookHeaders =
      TextEditingController(text: widget.settings.webhookHeaders);
  late final _driveFolderName =
      TextEditingController(text: widget.settings.driveFolderName);
  late final _driveScriptUrl =
      TextEditingController(text: widget.settings.driveScriptUrl);
  late final _driveScriptToken =
      TextEditingController(text: widget.settings.driveScriptToken);
  late final _driveOAuthClientId =
      TextEditingController(text: widget.settings.driveOAuthClientId);
  late final _driveOAuthClientSecret =
      TextEditingController(text: widget.settings.driveOAuthClientSecret);
  late final _driveOAuthRefreshToken =
      TextEditingController(text: widget.settings.driveOAuthRefreshToken);
  late final _driveFolderId =
      TextEditingController(text: widget.settings.driveFolderId);

  late TranscriberBackend _backend = widget.settings.transcriberBackend;
  late bool _localPaced = widget.settings.localPaced;
  late bool _autoTts = widget.settings.autoTts;
  late bool _autoSyncOnConnect = widget.settings.autoSyncOnConnect;
  late bool _autoDeleteRemoteAfterSync =
      widget.settings.autoDeleteRemoteAfterSync;
  late bool _autoDeleteLocalAudioAfterTranscribe =
      widget.settings.autoDeleteLocalAudioAfterTranscribe;
  late bool _sendAll = widget.settings.sendAll;
  late bool _webhookEnabled = widget.settings.webhookEnabled;
  late WebhookFormat _webhookFormat = widget.settings.webhookFormat;
  late bool _autoSaveEnabled = widget.settings.autoSaveEnabled;
  late String _autoSaveTreeUri = widget.settings.autoSaveTreeUri;
  late String _autoSaveFolderLabel = widget.settings.autoSaveFolderLabel;
  late bool _exportMarkdown = widget.settings.exportMarkdown;
  late bool _driveAutoSyncEnabled = widget.settings.driveAutoSyncEnabled;
  late DriveSyncMode _driveSyncMode = widget.settings.driveSyncMode;
  late bool _driveAccountAuthorized = widget.settings.driveAccountAuthorized;
  late bool _batteryAlertEnabled = widget.settings.batteryAlertEnabled;
  late int _batteryAlertLowPercent = widget.settings.batteryAlertLowPercent;
  late int _batteryAlertRemainingHours =
      widget.settings.batteryAlertRemainingHours;
  late bool _wifiSyncEnabled = widget.settings.wifiSyncEnabled;
  late int _wifiSyncThresholdKb = widget.settings.wifiSyncThresholdKb;
  late bool _wifiHotspotFallbackEnabled =
      widget.settings.wifiHotspotFallbackEnabled;

  RouterConnection? _wifiRouterStatus;
  bool _busyWifiRouter = false;
  String? _wifiRouterMessage;

  String? _supportStatus;
  bool _checkingSupport = false;
  TinyAsrStatus? _tinyAsrStatus;
  String? _tinyAsrDownloadText;
  double? _tinyAsrDownloadFraction;
  bool _busyTinyAsr = false;
  String? _webhookTestStatus;
  bool _testingWebhook = false;
  String? _driveTestStatus;
  bool _testingDrive = false;
  bool _authorizingDrive = false;

  ClipStorageInfo? _clipStorage;
  ClipRemoteSessionStats? _clipSessionStats;
  int? _clipAutoDeleteDays;
  bool _clipAutoDeleteLoaded = false;
  String? _clipStorageStatus;
  bool _loadingClipStorage = false;
  LocalAudioStats? _localAudioStats;

  final _exporter = TranscriptExporter();
  final _driveAuth = GoogleDriveAuth();
  final _localStorage = const LocalRecordingStorage();
  final _tinyAsr = TinyAsrTranscriber();

  @override
  void initState() {
    super.initState();
    _refreshLocalAudioStats();
    if (_backend == TranscriberBackend.tinyasr) {
      _refreshTinyAsrStatus();
    }
    if (widget.clip?.isConnected == true) {
      _refreshClipStorage();
      _refreshWifiRouterStatus();
    }
  }

  @override
  void dispose() {
    _gmail.dispose();
    _appPassword.dispose();
    _recipientEmail.dispose();
    _openai.dispose();
    _webhookUrl.dispose();
    _webhookHeaders.dispose();
    _driveFolderName.dispose();
    _driveScriptUrl.dispose();
    _driveScriptToken.dispose();
    _driveOAuthClientId.dispose();
    _driveOAuthClientSecret.dispose();
    _driveOAuthRefreshToken.dispose();
    _driveFolderId.dispose();
    super.dispose();
  }

  Future<void> _refreshTinyAsrStatus() async {
    setState(() => _busyTinyAsr = true);
    try {
      final st = await _tinyAsr.getStatus();
      if (mounted) {
        setState(() {
          _tinyAsrStatus = st;
          _tinyAsrDownloadText = null;
          _tinyAsrDownloadFraction = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _tinyAsrDownloadText = 'TinyASR 状態確認エラー: $e');
      }
    } finally {
      if (mounted) setState(() => _busyTinyAsr = false);
    }
  }

  Future<void> _downloadTinyAsrModels() async {
    setState(() {
      _busyTinyAsr = true;
      _tinyAsrDownloadText = 'TinyASR モデルをダウンロード開始中…';
      _tinyAsrDownloadFraction = null;
    });
    try {
      final st = await _tinyAsr.downloadModels(
        onProgress: (text, frac) {
          if (mounted) {
            setState(() {
              _tinyAsrDownloadText = text;
              _tinyAsrDownloadFraction = frac;
            });
          }
        },
      );
      if (mounted) {
        setState(() {
          _tinyAsrStatus = st;
          _tinyAsrDownloadText = st.message;
          _tinyAsrDownloadFraction = 1.0;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() {
          _tinyAsrDownloadText = 'ダウンロード失敗: $e';
          _tinyAsrDownloadFraction = null;
        });
      }
    } finally {
      if (mounted) setState(() => _busyTinyAsr = false);
    }
  }

  Future<void> _deleteTinyAsrModels() async {
    setState(() => _busyTinyAsr = true);
    try {
      final st = await _tinyAsr.deleteModels();
      if (mounted) {
        setState(() {
          _tinyAsrStatus = st;
          _tinyAsrDownloadText = 'TinyASR モデルを削除しました';
          _tinyAsrDownloadFraction = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _tinyAsrDownloadText = '削除エラー: $e');
      }
    } finally {
      if (mounted) setState(() => _busyTinyAsr = false);
    }
  }

  Future<void> _checkLocalSupport() async {
    setState(() {
      _checkingSupport = true;
      _supportStatus = '確認中…';
    });
    try {
      await Permission.microphone.request();
      final support = await LocalOnDeviceTranscriber().checkSupport();
      if (mounted) {
        setState(() => _supportStatus = support.message);
      }
    } catch (e) {
      if (mounted) {
        setState(() => _supportStatus = '確認エラー: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _checkingSupport = false);
      }
    }
  }

  Future<void> _authorizeGoogleDrive() async {
    setState(() {
      _authorizingDrive = true;
      _driveTestStatus = 'Googleアカウントで認証中…';
    });
    try {
      await _driveAuth.authorize(interactive: true);
      widget.settings
        ..driveSyncMode = DriveSyncMode.googleAccount
        ..driveAccountAuthorized = true
        ..driveAutoSyncEnabled = true;
      await widget.settings.save();
      if (mounted) {
        setState(() {
          _driveSyncMode = DriveSyncMode.googleAccount;
          _driveAccountAuthorized = true;
          _driveAutoSyncEnabled = true;
          _driveTestStatus = 'Googleアカウントと連携しました（全文字起こしを自動同期します）';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _driveTestStatus = 'Googleログイン失敗: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _authorizingDrive = false);
      }
    }
  }

  Future<void> _disconnectGoogleDrive() async {
    widget.settings
      ..driveAccountAuthorized = false
      ..driveAutoSyncEnabled = false;
    await widget.settings.save();
    if (mounted) {
      setState(() {
        _driveAccountAuthorized = false;
        _driveAutoSyncEnabled = false;
        _driveTestStatus = 'Googleアカウント連携を解除しました';
      });
    }
  }

  Future<void> _copyAppsScript() async {
    await Clipboard.setData(
      const ClipboardData(text: GoogleDriveSync.appsScriptTemplate),
    );
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Google Apps Script コードをコピーしました')),
      );
    }
  }

  Future<void> _testDriveSync() async {
    setState(() {
      _testingDrive = true;
      _driveTestStatus = 'Google Driveへテスト保存中…';
    });
    try {
      final res = await GoogleDriveSync().testConnection(
        mode: _driveSyncMode,
        markdown: _exportMarkdown,
        folderName: _driveFolderName.text.trim().isNotEmpty
            ? _driveFolderName.text.trim()
            : 'reSpeaker-Clip',
        scriptUrl: _driveScriptUrl.text.trim(),
        scriptToken: _driveScriptToken.text.trim(),
        oauthClientId: _driveOAuthClientId.text.trim(),
        oauthClientSecret: _driveOAuthClientSecret.text.trim(),
        oauthRefreshToken: _driveOAuthRefreshToken.text.trim(),
        folderId: _driveFolderId.text.trim(),
      );
      if (mounted) {
        setState(() {
          if (_driveSyncMode == DriveSyncMode.googleAccount) {
            _driveAccountAuthorized = true;
          }
          _driveAutoSyncEnabled = true;
          _driveTestStatus = 'テスト成功！Driveに保存しました (id: ${res.fileId})';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _driveTestStatus = 'テスト失敗: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _testingDrive = false);
      }
    }
  }

  Future<void> _testWebhook() async {
    final url = _webhookUrl.text.trim();
    if (url.isEmpty) {
      setState(() => _webhookTestStatus = 'Webhook URL を入力してください');
      return;
    }
    setState(() {
      _testingWebhook = true;
      _webhookTestStatus = 'テスト送信中…';
    });
    try {
      await WebhookClient().sendTest(
        url: url,
        format: _webhookFormat,
        customHeadersRaw: _webhookHeaders.text,
      );
      if (mounted) {
        setState(() => _webhookTestStatus = 'テスト送信に成功しました');
      }
    } catch (e) {
      if (mounted) {
        setState(() => _webhookTestStatus = 'テスト送信エラー: $e');
      }
    } finally {
      if (mounted) {
        setState(() => _testingWebhook = false);
      }
    }
  }

  Future<void> _pickAutoSaveFolder() async {
    try {
      final folder = await _exporter.pickFolder();
      if (folder != null && mounted) {
        setState(() {
          _autoSaveTreeUri = folder.uri;
          _autoSaveFolderLabel = folder.label;
          _autoSaveEnabled = true;
        });
      }
    } catch (e) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text('フォルダ選択エラー: $e')),
        );
      }
    }
  }

  Future<void> _refreshLocalAudioStats() async {
    try {
      final stats = await _localStorage.inspect();
      if (mounted) setState(() => _localAudioStats = stats);
    } catch (_) {}
  }

  Future<void> _refreshWifiRouterStatus() async {
    final clip = widget.clip;
    if (clip == null || !clip.isConnected) return;
    try {
      final st = await clip.getWifiRouterStatus();
      if (mounted) setState(() => _wifiRouterStatus = st);
    } catch (_) {}
  }

  Future<void> _openWifiRouterSetupDialog() async {
    final clip = widget.clip;
    if (clip == null || !clip.isConnected) {
      setState(() => _wifiRouterMessage = 'Clip に未接続です（接続後に設定できます）');
      return;
    }
    setState(() {
      _busyWifiRouter = true;
      _wifiRouterMessage = 'Clip 周辺の Wi-Fi をスキャン中（数秒かかります）…';
    });
    List<WifiNetwork> networks = const [];
    try {
      networks = await clip.scanWifiNetworks();
      if (mounted) setState(() => _wifiRouterMessage = null);
    } catch (e) {
      if (mounted) {
        setState(() => _wifiRouterMessage = 'Wi-Fi スキャン失敗（SSIDを手入力できます）: $e');
      }
    } finally {
      if (mounted) setState(() => _busyWifiRouter = false);
    }
    if (!mounted) return;

    final joinable = networks.where((n) => n.ssid.isNotEmpty).toList();
    final ssidCtrl = TextEditingController(
      text: _wifiRouterStatus?.ssid ??
          (joinable.isNotEmpty ? joinable.first.ssid : ''),
    );
    final pwCtrl = TextEditingController();
    var obscurePw = true;

    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dlgCtx) {
        return StatefulBuilder(
          builder: (ctx, setDlgState) {
            return AlertDialog(
              title: const Text('Clip に Wi-Fi ルーターを登録'),
              content: SingleChildScrollView(
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text(
                      '登録すると、大きい録音の同期時だけ Clip が自動でこの Wi-Fi に接続し、同じ LAN のスマホへ高速転送します（2.4GHz / WPA2 またはオープン対応）。',
                      style: Theme.of(ctx).textTheme.bodySmall,
                    ),
                    if (joinable.isNotEmpty) ...[
                      const SizedBox(height: 10),
                      Text(
                        '見つかったネットワーク（タップで選択）',
                        style: Theme.of(ctx).textTheme.labelMedium,
                      ),
                      const SizedBox(height: 4),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 180),
                        child: ListView.builder(
                          shrinkWrap: true,
                          itemCount: joinable.length,
                          itemBuilder: (_, idx) {
                            final net = joinable[idx];
                            final selected = ssidCtrl.text == net.ssid;
                            return ListTile(
                              dense: true,
                              contentPadding: EdgeInsets.zero,
                              leading: Icon(
                                net.needsPassword
                                    ? Icons.wifi_lock
                                    : Icons.wifi,
                                size: 20,
                              ),
                              title: Text(net.ssid),
                              subtitle: Text(
                                '${net.band}GHz / ${net.security} / ${net.rssiDbm} dBm'
                                '${net.joinable ? '' : '（非対応）'}',
                              ),
                              selected: selected,
                              enabled: net.joinable,
                              onTap: net.joinable
                                  ? () => setDlgState(() {
                                        ssidCtrl.text = net.ssid;
                                      })
                                  : null,
                            );
                          },
                        ),
                      ),
                    ],
                    const SizedBox(height: 8),
                    TextField(
                      controller: ssidCtrl,
                      decoration: const InputDecoration(
                        labelText: 'SSID（Wi-Fi 名）',
                      ),
                    ),
                    TextField(
                      controller: pwCtrl,
                      obscureText: obscurePw,
                      decoration: InputDecoration(
                        labelText: 'パスワード（オープンWi-Fiは空欄）',
                        suffixIcon: IconButton(
                          icon: Icon(
                            obscurePw
                                ? Icons.visibility_off
                                : Icons.visibility,
                          ),
                          onPressed: () =>
                              setDlgState(() => obscurePw = !obscurePw),
                        ),
                      ),
                    ),
                  ],
                ),
              ),
              actions: [
                TextButton(
                  onPressed: () => Navigator.of(dlgCtx).pop(false),
                  child: const Text('キャンセル'),
                ),
                FilledButton(
                  onPressed: () => Navigator.of(dlgCtx).pop(true),
                  child: const Text('接続テストして保存'),
                ),
              ],
            );
          },
        );
      },
    );

    final ssid = ssidCtrl.text.trim();
    final pw = pwCtrl.text;
    ssidCtrl.dispose();
    pwCtrl.dispose();

    if (confirmed != true || ssid.isEmpty) return;

    setState(() {
      _busyWifiRouter = true;
      _wifiRouterMessage = '「$ssid」へ接続テスト中（最大40秒）…';
    });
    try {
      final res = await clip.configureWifiRouter(
        ssid,
        password: pw.isEmpty ? null : pw,
      );
      if (mounted) {
        setState(() {
          _wifiRouterStatus = RouterConnection(
            running: false,
            ssid: res.ssid ?? ssid,
            ip: res.ip,
            port: res.port,
          );
          _wifiRouterMessage =
              '接続テスト成功・ルーターを Clip に保存しました（${res.ssid ?? ssid}${res.ip != null ? ' / IP: ${res.ip}' : ''}）';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _wifiRouterMessage = 'ルーター接続テスト失敗: $e');
      }
    } finally {
      if (mounted) setState(() => _busyWifiRouter = false);
    }
  }

  Future<void> _refreshClipStorage() async {
    final clip = widget.clip;
    if (clip == null || !clip.isConnected) {
      setState(() => _clipStorageStatus = 'Clipに未接続です（接続後に取得できます）');
      return;
    }
    setState(() {
      _loadingClipStorage = true;
      _clipStorageStatus = 'Clipの状態を取得中…';
    });
    try {
      // Enumerate sessions first: this also mounts an idle-unmounted SD card
      // so the subsequent AT+STORAGE? call returns live capacity numbers and
      // we get byte-accurate totals for recordings under 1 MB.
      ClipRemoteSessionStats? sessionStats;
      try {
        final sessions = await clip.listAllSessions();
        sessionStats = ClipLink.summarizeSessions(sessions);
      } catch (_) {}
      final storage = await clip.getStorageInfo();
      int? autoDel;
      var loadedAutoDel = false;
      try {
        autoDel = await clip.getAutoDeleteDays();
        loadedAutoDel = true;
      } catch (_) {}
      if (mounted) {
        setState(() {
          _clipStorage = storage;
          _clipSessionStats = sessionStats;
          _clipAutoDeleteDays = autoDel;
          _clipAutoDeleteLoaded = loadedAutoDel;
          _clipStorageStatus = null;
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _clipStorageStatus = 'Clip状態取得エラー: $e');
      }
    } finally {
      if (mounted) setState(() => _loadingClipStorage = false);
    }
  }

  Future<void> _updateClipAutoDelete(int? days) async {
    final clip = widget.clip;
    if (clip == null || !clip.isConnected) {
      setState(() => _clipStorageStatus = 'Clipに未接続です');
      return;
    }
    setState(() {
      _loadingClipStorage = true;
      _clipStorageStatus = '自動削除日数を設定中…';
    });
    try {
      final updated = await clip.setAutoDeleteDays(days);
      if (mounted) {
        setState(() {
          _clipAutoDeleteDays = updated;
          _clipAutoDeleteLoaded = true;
          _clipStorageStatus = updated == null
              ? 'Clip本体の自動削除を OFF にしました'
              : 'Clip本体の自動削除を $updated日 に設定しました';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _clipStorageStatus = '自動削除設定エラー: $e');
      }
    } finally {
      if (mounted) setState(() => _loadingClipStorage = false);
    }
  }

  Future<void> _runClipGc() async {
    final clip = widget.clip;
    if (clip == null || !clip.isConnected) {
      setState(() => _clipStorageStatus = 'Clipに未接続です');
      return;
    }
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('Clip 本体の同期済みデータを掃除'),
        content: const Text(
          'すでにダウンロード済みの録音と空セッションだけを Clip 本体から削除します（未ダウンロードの録音は保持されます）。実行しますか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('掃除を実行'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    setState(() {
      _loadingClipStorage = true;
      _clipStorageStatus = 'Clip本体を掃除中 (AT+GC)…';
    });
    try {
      final res = await clip.cleanupStorage();
      ClipRemoteSessionStats? sessionStats;
      try {
        final sessions = await clip.listAllSessions();
        sessionStats = ClipLink.summarizeSessions(sessions);
      } catch (_) {}
      final storage = await clip.getStorageInfo();
      if (mounted) {
        setState(() {
          _clipStorage = storage;
          _clipSessionStats = sessionStats;
          _clipStorageStatus =
              '掃除完了: ${res.removed}件削除（同期済み ${res.synced}件 / 空 ${res.empty}件）';
        });
      }
    } catch (e) {
      if (mounted) {
        setState(() => _clipStorageStatus = 'Clip掃除エラー: $e');
      }
    } finally {
      if (mounted) setState(() => _loadingClipStorage = false);
    }
  }

  Future<void> _clearLocalAudioCache() async {
    final ok = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        title: const Text('スマホ内の音声キャッシュを削除'),
        content: const Text(
          'ダウンロード済みの音声ファイル（.opus / .ogg）をスマホから削除します。文字起こし履歴や Google Drive 上のファイルは消えません。実行しますか？',
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: const Text('キャンセル'),
          ),
          FilledButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: const Text('削除する'),
          ),
        ],
      ),
    );
    if (ok != true) return;
    await _localStorage.clearAllAudio();
    await _refreshLocalAudioStats();
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('スマホ内の音声キャッシュを削除しました')),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final isLocal = _backend == TranscriberBackend.local;
    final isTinyAsr = _backend == TranscriberBackend.tinyasr;
    final isOpenAi = _backend == TranscriberBackend.openai;
    final isGoogleAccount = _driveSyncMode == DriveSyncMode.googleAccount;
    final isAppsScript = _driveSyncMode == DriveSyncMode.appsScript;
    final sectionStyle = Theme.of(context).textTheme.titleMedium;
    return Scaffold(
      appBar: AppBar(title: const Text('設定')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Text('文字起こしエンジン', style: sectionStyle),
          const SizedBox(height: 8),
          SegmentedButton<TranscriberBackend>(
            segments: const [
              ButtonSegment(
                value: TranscriberBackend.local,
                label: Text('OS標準'),
                icon: Icon(Icons.phonelink_lock),
              ),
              ButtonSegment(
                value: TranscriberBackend.tinyasr,
                label: Text('TinyASR'),
                icon: Icon(Icons.memory),
              ),
              ButtonSegment(
                value: TranscriberBackend.openai,
                label: Text('Whisper'),
                icon: Icon(Icons.cloud_outlined),
              ),
            ],
            selected: {_backend},
            onSelectionChanged: (s) {
              final next = s.first;
              setState(() => _backend = next);
              if (next == TranscriberBackend.tinyasr && _tinyAsrStatus == null) {
                _refreshTinyAsrStatus();
              }
            },
          ),
          if (isLocal) ...[
            const SizedBox(height: 8),
            Text(
              'Android 13+ の端末内オンデバイス音声認識を使います。OpenAI APIキーは不要です。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('実時間相当の速度でPCMを送る（低速互換モード）'),
              subtitle: const Text('最速送信で認識が不安定な場合のみON'),
              value: _localPaced,
              onChanged: (v) => setState(() => _localPaced = v),
            ),
            OutlinedButton.icon(
              onPressed: _checkingSupport ? null : _checkLocalSupport,
              icon: const Icon(Icons.fact_check_outlined),
              label: const Text('オンデバイス音声認識の対応状態を確認'),
            ),
            if (_supportStatus != null)
              Padding(
                padding: const EdgeInsets.only(top: 6, bottom: 4),
                child: Text(
                  _supportStatus!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
          ] else if (isTinyAsr) ...[
            const SizedBox(height: 8),
            Text(
              'TinyASR（INT4 Zipformer + Silero VAD + 段落整形・Apache-2.0）で完全に端末内のみで文字起こしします。OSの音声認識サービスに依存せず、長時間録音も低メモリで高速に処理できます。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 6),
            Text(
              _tinyAsrStatus?.message ?? 'TinyASR の状態を確認中…',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            if (_busyTinyAsr && _tinyAsrDownloadText != null) ...[
              const SizedBox(height: 6),
              LinearProgressIndicator(value: _tinyAsrDownloadFraction),
            ],
            if (_tinyAsrDownloadText != null &&
                _tinyAsrDownloadText != _tinyAsrStatus?.message)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _tinyAsrDownloadText!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _busyTinyAsr ? null : _downloadTinyAsrModels,
                  icon: const Icon(Icons.download_outlined),
                  label: Text(
                    _tinyAsrStatus?.modelsInstalled == true
                        ? 'モデルを再確認 / 更新'
                        : '日本語モデルをダウンロード (約39MB)',
                  ),
                ),
                if (_tinyAsrStatus?.modelsInstalled == true)
                  TextButton.icon(
                    onPressed: _busyTinyAsr ? null : _deleteTinyAsrModels,
                    icon: const Icon(Icons.delete_outline),
                    label: const Text('モデル削除'),
                  ),
              ],
            ),
          ],
          TextField(
            controller: _openai,
            decoration: InputDecoration(
              labelText: isOpenAi
                  ? 'OpenAI APIキー（Whisper用・必須）'
                  : 'OpenAI APIキー（Whisper選択時のみ必要）',
            ),
            obscureText: true,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('接続時に録音済みデータを自動同期'),
            subtitle: const Text('Clip接続・再接続時に未処理の録音を自動でダウンロードして文字起こしします'),
            value: _autoSyncOnConnect,
            onChanged: (v) => setState(() => _autoSyncOnConnect = v),
          ),
          const Divider(height: 32),
          Text('Wi-Fi 高速同期（長時間録音向け）', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('大きい録音を Wi-Fi で高速同期する'),
            subtitle: const Text(
              'しきい値以上の録音は自動で Wi-Fi (UDP) 転送を使い、失敗時や録音中は自動で BLE にフォールバックします',
            ),
            value: _wifiSyncEnabled,
            onChanged: (v) => setState(() => _wifiSyncEnabled = v),
          ),
          if (_wifiSyncEnabled) ...[
            Row(
              children: [
                const Expanded(child: Text('Wi-Fi 切替しきい値')),
                DropdownButton<int>(
                  value: const [0, 512, 1024, 2048, 5120]
                          .contains(_wifiSyncThresholdKb)
                      ? _wifiSyncThresholdKb
                      : 1024,
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('常に Wi-Fi を使う')),
                    DropdownMenuItem(value: 512, child: Text('512 KB 以上（約3分〜）')),
                    DropdownMenuItem(value: 1024, child: Text('1 MB 以上（約5分〜・推奨）')),
                    DropdownMenuItem(value: 2048, child: Text('2 MB 以上（約10分〜）')),
                    DropdownMenuItem(value: 5120, child: Text('5 MB 以上（約25分〜）')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _wifiSyncThresholdKb = v);
                  },
                ),
              ],
            ),
            const SizedBox(height: 4),
            Text(
              _wifiRouterStatus?.ssid?.isNotEmpty == true
                  ? '登録済みルーター: ${_wifiRouterStatus!.ssid}（自宅/職場で確認ダイアログなしに自動同期）'
                  : 'Clip 側ルーター未登録（登録するとスマホの Wi-Fi を切替えず完全自動で高速同期できます）',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            Align(
              alignment: Alignment.centerLeft,
              child: FilledButton.tonalIcon(
                onPressed: _busyWifiRouter || widget.clip?.isConnected != true
                    ? null
                    : _openWifiRouterSetupDialog,
                icon: _busyWifiRouter
                    ? const SizedBox(
                        width: 16,
                        height: 16,
                        child: CircularProgressIndicator(strokeWidth: 2),
                      )
                    : const Icon(Icons.router_outlined),
                label: Text(
                  _wifiRouterStatus?.ssid?.isNotEmpty == true
                      ? 'Clip の Wi-Fi ルーターを変更'
                      : 'Clip に Wi-Fi ルーターを登録',
                ),
              ),
            ),
            if (_wifiRouterMessage != null)
              Padding(
                padding: const EdgeInsets.only(top: 6),
                child: Text(
                  _wifiRouterMessage!,
                  style: Theme.of(context).textTheme.bodySmall,
                ),
              ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('外出先では Clip のホットスポットを使う'),
              subtitle: const Text(
                'ルーター未登録・LAN外では Clip 本体の Wi-Fi AP へ一時接続を試みます（接続確認ダイアログが出る場合があります）',
              ),
              value: _wifiHotspotFallbackEnabled,
              onChanged: (v) =>
                  setState(() => _wifiHotspotFallbackEnabled = v),
            ),
          ],
          const Divider(height: 32),
          Text('Google Drive 全自動同期', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こしをすべて自動でGoogle Driveへ同期'),
            subtitle: const Text('新しい文字起こし・過去の未同期分を自動でDriveフォルダへ保存します'),
            value: _driveAutoSyncEnabled,
            onChanged: (v) => setState(() => _driveAutoSyncEnabled = v),
          ),
          const SizedBox(height: 8),
          SegmentedButton<DriveSyncMode>(
            segments: const [
              ButtonSegment(
                value: DriveSyncMode.appsScript,
                label: Text('Script'),
                icon: Icon(Icons.bolt),
              ),
              ButtonSegment(
                value: DriveSyncMode.googleAccount,
                label: Text('Google'),
                icon: Icon(Icons.account_circle_outlined),
              ),
              ButtonSegment(
                value: DriveSyncMode.oauthApi,
                label: Text('OAuth'),
                icon: Icon(Icons.key),
              ),
            ],
            selected: {_driveSyncMode},
            onSelectionChanged: (s) => setState(() => _driveSyncMode = s.first),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: _driveFolderName,
            decoration: const InputDecoration(
              labelText: 'Google Drive 保存先フォルダ名',
              hintText: 'reSpeaker-Clip',
            ),
          ),
          if (isGoogleAccount) ...[
            const SizedBox(height: 8),
            Text(
              _driveAccountAuthorized
                  ? '連携済み: 文字起こし完了時に自動でGoogle Driveへ保存します（drive.file 最小権限）。'
                  : '自前ビルド＋自身のGCPプロジェクト（Android OAuthクライアント登録済み）向けの1タップ連携です。配布APKをそのまま使う場合は「Script」タブ（GCP不要）をご利用ください。',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                FilledButton.tonalIcon(
                  onPressed: _authorizingDrive ? null : _authorizeGoogleDrive,
                  icon: const Icon(Icons.login),
                  label: Text(
                    _driveAccountAuthorized
                        ? 'Googleアカウント再ログイン'
                        : 'Googleでログインして連携',
                  ),
                ),
                if (_driveAccountAuthorized)
                  TextButton(
                    onPressed: _disconnectGoogleDrive,
                    child: const Text('連携を解除'),
                  ),
              ],
            ),
          ] else if (isAppsScript) ...[
            const SizedBox(height: 8),
            Text(
              '【おすすめ・GCP不要】①下のボタンでコードをコピー → script.google.com に貼り付け → ②「デプロイ」→「新しいデプロイ」→「ウェブアプリ」（アクセスできるユーザー: 全員）→ ③発行されたURLを下に貼り付け',
              style: Theme.of(context).textTheme.bodySmall,
            ),
            const SizedBox(height: 8),
            OutlinedButton.icon(
              onPressed: _copyAppsScript,
              icon: const Icon(Icons.copy),
              label: const Text('Apps Scriptコードをコピー'),
            ),
            TextField(
              controller: _driveScriptUrl,
              decoration: const InputDecoration(
                labelText: 'Apps Script ウェブアプリURL',
                hintText: 'https://script.google.com/macros/s/.../exec',
              ),
              keyboardType: TextInputType.url,
            ),
            TextField(
              controller: _driveScriptToken,
              decoration: const InputDecoration(
                labelText: 'シークレットトークン（任意）',
                helperText: 'Apps Script 側の SECRET_TOKEN と一致させると認証できます',
              ),
              obscureText: true,
            ),
          ] else ...[
            TextField(
              controller: _driveOAuthClientId,
              decoration: const InputDecoration(labelText: 'OAuth Client ID'),
            ),
            TextField(
              controller: _driveOAuthClientSecret,
              decoration:
                  const InputDecoration(labelText: 'OAuth Client Secret（任意）'),
              obscureText: true,
            ),
            TextField(
              controller: _driveOAuthRefreshToken,
              decoration:
                  const InputDecoration(labelText: 'OAuth Refresh Token'),
              obscureText: true,
            ),
            TextField(
              controller: _driveFolderId,
              decoration: const InputDecoration(
                labelText: '保存先フォルダID（任意）',
                helperText: '空なら上のフォルダ名でマイドライブ直下に自動作成します',
              ),
            ),
          ],
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _testingDrive ? null : _testDriveSync,
            icon: const Icon(Icons.cloud_upload_outlined),
            label: const Text('Google Drive 接続テスト'),
          ),
          if (_driveTestStatus != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: SelectableText(
                _driveTestStatus!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          const Divider(height: 32),
          Text('メール送信（任意・Gmail SMTP/IMAP）', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こし後に自動でメール送信'),
            subtitle: const Text('OFFのときはローカル文字起こしまで自動実行し、履歴から個別に送信できます'),
            value: _sendAll,
            onChanged: (v) => setState(() => _sendAll = v),
          ),
          TextField(
            controller: _gmail,
            decoration: InputDecoration(
              labelText: _sendAll
                  ? 'Gmailアドレス（自動送信ON時は必須）'
                  : 'Gmailアドレス（メール送信時のみ必要）',
            ),
            keyboardType: TextInputType.emailAddress,
          ),
          TextField(
            controller: _appPassword,
            decoration: const InputDecoration(
              labelText: 'Gmailアプリパスワード',
              helperText: 'Gmail全体へのアクセス権になります。端末の安全な領域に保存されます。',
            ),
            obscureText: true,
          ),
          TextField(
            controller: _recipientEmail,
            decoration: InputDecoration(
              labelText: _sendAll
                  ? '送信先メールアドレス（自動送信ON時は必須）'
                  : '送信先メールアドレス（メール送信時のみ必要）',
              hintText: 'recipient@example.com',
            ),
            keyboardType: TextInputType.emailAddress,
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('返信を自動で読み上げる'),
            value: _autoTts,
            onChanged: (v) => setState(() => _autoTts = v),
          ),
          const Divider(height: 32),
          Text('任意 Webhook 連携', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こし後に自動でWebhookへ送信'),
            subtitle: const Text('OFFでもURL設定済みなら履歴から手動送信できます'),
            value: _webhookEnabled,
            onChanged: (v) => setState(() => _webhookEnabled = v),
          ),
          TextField(
            controller: _webhookUrl,
            decoration: const InputDecoration(
              labelText: 'Webhook URL',
              hintText: 'https://example.com/webhook',
              helperText: 'Slack / Discord / n8n / Make 等。安全な領域に保存されます。',
            ),
            keyboardType: TextInputType.url,
          ),
          const SizedBox(height: 12),
          SegmentedButton<WebhookFormat>(
            segments: const [
              ButtonSegment(value: WebhookFormat.json, label: Text('汎用JSON')),
              ButtonSegment(value: WebhookFormat.slack, label: Text('Slack')),
              ButtonSegment(
                  value: WebhookFormat.discord, label: Text('Discord')),
            ],
            selected: {_webhookFormat},
            onSelectionChanged: (s) => setState(() => _webhookFormat = s.first),
          ),
          TextField(
            controller: _webhookHeaders,
            decoration: const InputDecoration(
              labelText: 'カスタムHTTPヘッダー（任意・1行1件）',
              hintText: 'Authorization: Bearer your-token',
            ),
            minLines: 1,
            maxLines: 4,
          ),
          const SizedBox(height: 8),
          OutlinedButton.icon(
            onPressed: _testingWebhook ? null : _testWebhook,
            icon: const Icon(Icons.send_outlined),
            label: const Text('Webhookテスト送信'),
          ),
          if (_webhookTestStatus != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _webhookTestStatus!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          const Divider(height: 32),
          Text('端末フォルダ自動保存 / 出力形式', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Markdown形式 (.md) で保存・同期'),
            subtitle: const Text('OFFのときはプレーンテキスト (.txt)'),
            value: _exportMarkdown,
            onChanged: (v) => setState(() => _exportMarkdown = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こし後に端末の指定フォルダへ自動保存'),
            subtitle: Text(
              _autoSaveFolderLabel.isNotEmpty
                  ? '保存先: $_autoSaveFolderLabel'
                  : '保存先フォルダが未選択です',
            ),
            value: _autoSaveEnabled,
            onChanged: (v) => setState(() => _autoSaveEnabled = v),
          ),
          Wrap(
            spacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _pickAutoSaveFolder,
                icon: const Icon(Icons.folder_open),
                label: const Text('保存先フォルダを選択'),
              ),
              if (_autoSaveTreeUri.isNotEmpty)
                TextButton(
                  onPressed: () => setState(() {
                    _autoSaveTreeUri = '';
                    _autoSaveFolderLabel = '';
                    _autoSaveEnabled = false;
                  }),
                  child: const Text('クリア'),
                ),
            ],
          ),
          const Divider(height: 32),
          Text('バッテリーアラート（Clip）', style: sectionStyle),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Clip のバッテリー低下・電池切れ予想を通知'),
            subtitle: const Text('残量推移から電池切れを予想し、しきい値以下で通知します（充電開始で自動リセット）'),
            value: _batteryAlertEnabled,
            onChanged: (v) => setState(() => _batteryAlertEnabled = v),
          ),
          if (_batteryAlertEnabled) ...[
            Row(
              children: [
                const Expanded(child: Text('残量しきい値')),
                DropdownButton<int>(
                  value: const [0, 10, 15, 20, 30]
                          .contains(_batteryAlertLowPercent)
                      ? _batteryAlertLowPercent
                      : 20,
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('OFF')),
                    DropdownMenuItem(value: 10, child: Text('10% 以下')),
                    DropdownMenuItem(value: 15, child: Text('15% 以下')),
                    DropdownMenuItem(value: 20, child: Text('20% 以下')),
                    DropdownMenuItem(value: 30, child: Text('30% 以下')),
                  ],
                  onChanged: (v) {
                    if (v != null) setState(() => _batteryAlertLowPercent = v);
                  },
                ),
              ],
            ),
            Row(
              children: [
                const Expanded(child: Text('予想残り時間しきい値')),
                DropdownButton<int>(
                  value: const [0, 1, 2, 4, 8]
                          .contains(_batteryAlertRemainingHours)
                      ? _batteryAlertRemainingHours
                      : 2,
                  items: const [
                    DropdownMenuItem(value: 0, child: Text('OFF')),
                    DropdownMenuItem(value: 1, child: Text('残り 1時間以内')),
                    DropdownMenuItem(value: 2, child: Text('残り 2時間以内')),
                    DropdownMenuItem(value: 4, child: Text('残り 4時間以内')),
                    DropdownMenuItem(value: 8, child: Text('残り 8時間以内')),
                  ],
                  onChanged: (v) {
                    if (v != null) {
                      setState(() => _batteryAlertRemainingHours = v);
                    }
                  },
                ),
              ],
            ),
          ],
          const Divider(height: 32),
          Text('ストレージ管理（Clip / スマホ）', style: sectionStyle),
          const SizedBox(height: 8),
          if (_clipSessionStats != null)
            Text(
              'Clip 内の録音: ${_clipSessionStats!.sessionCount}セッション / ${_clipSessionStats!.formatSize()}'
              '${_clipStorage?.unsynced == true ? '（未同期あり）' : ''}',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          if (_clipStorage != null)
            Text(
              'Clip SDカード: 空き ${_clipStorage!.freeMb} MB / ${_clipStorage!.totalMb} MB'
              '（使用 ${_clipStorage!.usedMb} MB・${_clipStorage!.usedPercent}%）',
              style: Theme.of(context).textTheme.bodySmall,
            )
          else if (_clipSessionStats == null)
            Text(
              widget.clip?.isConnected == true
                  ? 'Clip 本体: 容量情報を取得できます'
                  : 'Clip 本体: 未接続（接続中に容量確認・掃除・自動削除日数の設定ができます）',
              style: Theme.of(context).textTheme.bodySmall,
            ),
          const SizedBox(height: 8),
          Wrap(
            spacing: 8,
            runSpacing: 8,
            children: [
              OutlinedButton.icon(
                onPressed: _loadingClipStorage ? null : _refreshClipStorage,
                icon: const Icon(Icons.storage_outlined),
                label: const Text('Clip容量を更新'),
              ),
              OutlinedButton.icon(
                onPressed: _loadingClipStorage || widget.clip?.isConnected != true
                    ? null
                    : _runClipGc,
                icon: const Icon(Icons.cleaning_services_outlined),
                label: const Text('同期済みをClipから掃除'),
              ),
            ],
          ),
          if (_clipAutoDeleteLoaded) ...[
            const SizedBox(height: 8),
            Row(
              children: [
                const Expanded(child: Text('Clip本体の自動削除日数')),
                DropdownButton<int?>(
                  value: const [null, 1, 3, 7, 14, 30]
                          .contains(_clipAutoDeleteDays)
                      ? _clipAutoDeleteDays
                      : null,
                  items: const [
                    DropdownMenuItem(value: null, child: Text('OFF（自動削除しない）')),
                    DropdownMenuItem(value: 1, child: Text('1日後')),
                    DropdownMenuItem(value: 3, child: Text('3日後')),
                    DropdownMenuItem(value: 7, child: Text('7日後')),
                    DropdownMenuItem(value: 14, child: Text('14日後')),
                    DropdownMenuItem(value: 30, child: Text('30日後')),
                  ],
                  onChanged: _loadingClipStorage ? null : _updateClipAutoDelete,
                ),
              ],
            ),
          ],
          if (_clipStorageStatus != null)
            Padding(
              padding: const EdgeInsets.only(top: 6),
              child: Text(
                _clipStorageStatus!,
                style: Theme.of(context).textTheme.bodySmall,
              ),
            ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こし完了後に Clip から自動削除'),
            subtitle: const Text('Drive自動同期ON時はDrive保存成功後にのみ削除します（既定OFF）'),
            value: _autoDeleteRemoteAfterSync,
            onChanged: (v) => setState(() => _autoDeleteRemoteAfterSync = v),
          ),
          const SizedBox(height: 8),
          Text(
            _localAudioStats == null
                ? 'スマホ内音声キャッシュ: 確認中…'
                : 'スマホ内音声キャッシュ: ${_localAudioStats!.sessionDirs}セッション / ${_localAudioStats!.formatSize()}（履歴テキストは別管理）',
            style: Theme.of(context).textTheme.bodySmall,
          ),
          const SizedBox(height: 6),
          Align(
            alignment: Alignment.centerLeft,
            child: OutlinedButton.icon(
              onPressed:
                  (_localAudioStats?.totalBytes ?? 0) == 0 ? null : _clearLocalAudioCache,
              icon: const Icon(Icons.delete_sweep_outlined),
              label: const Text('スマホ内の音声キャッシュを全削除'),
            ),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('文字起こし後にスマホ内の音声ファイルを自動削除'),
            subtitle: const Text('文字起こし履歴とGoogle Driveのファイルは保持されます（既定OFF）'),
            value: _autoDeleteLocalAudioAfterTranscribe,
            onChanged: (v) =>
                setState(() => _autoDeleteLocalAudioAfterTranscribe = v),
          ),
          const SizedBox(height: 24),
          FilledButton(
            onPressed: () async {
              final recipient = _recipientEmail.text.trim();
              final driveFolder = _driveFolderName.text.trim();
              final newScriptUrl = _driveScriptUrl.text.trim();
              final newRefresh = _driveOAuthRefreshToken.text.trim();
              final newlyConfiguredDrive =
                  (widget.settings.driveScriptUrl.isEmpty &&
                          newScriptUrl.isNotEmpty) ||
                      (widget.settings.driveOAuthRefreshToken.isEmpty &&
                          newRefresh.isNotEmpty);
              widget.settings
                ..gmailAddress = _gmail.text.trim()
                ..gmailAppPassword = _appPassword.text.trim()
                ..recipientEmail = recipient
                ..openaiApiKey = _openai.text.trim()
                ..transcriberBackend = _backend
                ..localPaced = _localPaced
                ..autoTts = _autoTts
                ..autoSyncOnConnect = _autoSyncOnConnect
                ..autoDeleteRemoteAfterSync = _autoDeleteRemoteAfterSync
                ..autoDeleteLocalAudioAfterTranscribe =
                    _autoDeleteLocalAudioAfterTranscribe
                ..sendAll = _sendAll
                ..webhookEnabled = _webhookEnabled
                ..webhookUrl = _webhookUrl.text.trim()
                ..webhookHeaders = _webhookHeaders.text
                ..webhookFormat = _webhookFormat
                ..autoSaveEnabled = _autoSaveEnabled
                ..autoSaveTreeUri = _autoSaveTreeUri
                ..autoSaveFolderLabel = _autoSaveFolderLabel
                ..exportMarkdown = _exportMarkdown
                ..driveAutoSyncEnabled =
                    _driveAutoSyncEnabled || newlyConfiguredDrive
                ..driveSyncMode = _driveSyncMode
                ..driveAccountAuthorized = _driveAccountAuthorized
                ..driveFolderName =
                    driveFolder.isNotEmpty ? driveFolder : 'reSpeaker-Clip'
                ..driveScriptUrl = newScriptUrl
                ..driveScriptToken = _driveScriptToken.text.trim()
                ..driveOAuthClientId = _driveOAuthClientId.text.trim()
                ..driveOAuthClientSecret = _driveOAuthClientSecret.text.trim()
                ..driveOAuthRefreshToken = newRefresh
                ..driveFolderId = _driveFolderId.text.trim()
                ..batteryAlertEnabled = _batteryAlertEnabled
                ..batteryAlertLowPercent = _batteryAlertLowPercent
                ..batteryAlertRemainingHours = _batteryAlertRemainingHours
                ..wifiSyncEnabled = _wifiSyncEnabled
                ..wifiSyncThresholdKb = _wifiSyncThresholdKb
                ..wifiHotspotFallbackEnabled = _wifiHotspotFallbackEnabled;
              await widget.settings.save();
              if (context.mounted) Navigator.of(context).pop();
            },
            child: const Text('保存'),
          ),
        ],
      ),
    );
  }
}
