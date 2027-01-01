import 'package:flutter_test/flutter_test.dart';
import 'package:respeaker_clip_transcriber/src/clip_link.dart';
import 'package:respeaker_clip_transcriber/src/settings.dart';

void main() {
  group('ClipWifiSyncConfig', () {
    test('enables Wi-Fi only when remaining bytes meet threshold', () {
      const cfg = ClipWifiSyncConfig(
        enabled: true,
        thresholdBytes: 1024 * 1024,
      );

      expect(cfg.shouldUseWifi(remainingBytes: 512 * 1024), isFalse);
      expect(cfg.shouldUseWifi(remainingBytes: 1024 * 1024), isTrue);
      expect(cfg.shouldUseWifi(remainingBytes: 5 * 1024 * 1024), isTrue);
      expect(cfg.shouldUseWifi(remainingBytes: null), isFalse);
    });

    test('threshold 0 always tries Wi-Fi even when size is unknown', () {
      const cfg = ClipWifiSyncConfig(
        enabled: true,
        thresholdBytes: 0,
      );

      expect(cfg.shouldUseWifi(remainingBytes: null), isTrue);
      expect(cfg.shouldUseWifi(remainingBytes: 100), isTrue);
    });

    test('skips Wi-Fi when disabled, recording, or discharging with low battery',
        () {
      const cfg = ClipWifiSyncConfig(
        enabled: true,
        thresholdBytes: 1024 * 1024,
        minBatteryPercent: 15,
      );

      expect(
        const ClipWifiSyncConfig(enabled: false)
            .shouldUseWifi(remainingBytes: 10 * 1024 * 1024),
        isFalse,
      );
      expect(
        cfg.shouldUseWifi(
          remainingBytes: 5 * 1024 * 1024,
          isRecording: true,
        ),
        isFalse,
      );
      expect(
        cfg.shouldUseWifi(
          remainingBytes: 5 * 1024 * 1024,
          battery: ClipBatteryStatus(
            battery: 12,
            charging: false,
            timestamp: DateTime.utc(2027, 1, 1),
          ),
        ),
        isFalse,
      );
      expect(
        cfg.shouldUseWifi(
          remainingBytes: 5 * 1024 * 1024,
          battery: ClipBatteryStatus(
            battery: 12,
            charging: true,
            timestamp: DateTime.utc(2027, 1, 1),
          ),
        ),
        isTrue,
      );
    });
  });

  group('ClipDownloadProgress Wi-Fi formatting', () {
    test('includes transport name and supports statusMessage override', () {
      const p1 = ClipDownloadProgress(
        completedFiles: 3,
        totalFiles: 10,
        receivedBytes: 2 * 1024 * 1024,
        totalBytes: 8 * 1024 * 1024,
        transport: 'Wi-Fi (ルーター)',
      );
      expect(p1.formatMessage(), contains('Wi-Fi (ルーター) でダウンロード中'));
      expect(p1.formatMessage(), contains('3/10ファイル'));
      expect(p1.formatMessage(), contains('25%'));

      const p2 = ClipDownloadProgress(
        completedFiles: 0,
        receivedBytes: 0,
        statusMessage: 'Wi-Fi (ルーター: HomeWiFi) に接続中…',
      );
      expect(p2.formatMessage(), 'Wi-Fi (ルーター: HomeWiFi) に接続中…');
    });
  });

  group('Settings Wi-Fi defaults', () {
    test('has Wi-Fi fast sync enabled at 1 MB threshold by default', () {
      final s = Settings();
      expect(s.wifiSyncEnabled, isTrue);
      expect(s.wifiSyncThresholdKb, 1024);
      expect(s.wifiHotspotFallbackEnabled, isTrue);
    });
  });
}
