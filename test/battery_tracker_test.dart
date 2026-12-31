import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:path/path.dart' as p;
import 'package:respeaker_clip_transcriber/src/battery_tracker.dart';
import 'package:respeaker_clip_transcriber/src/clip_link.dart';

void main() {
  group('ClipLink.parseBatteryResponse', () {
    test('parses standard AT+BATT payload', () {
      final ts = DateTime.utc(2026, 12, 31, 10, 0);
      final parsed = ClipLink.parseBatteryResponse(
        {
          'ok': true,
          'data': {
            'battery': 85,
            'soc_raw': 86,
            'charging': true,
            'voltage': 3980,
            'temp': 26,
            'vbus': true,
            'complete': false,
          },
        },
        recording: true,
        timestamp: ts,
      );

      expect(parsed, isNotNull);
      expect(parsed!.battery, 85);
      expect(parsed.socRaw, 86);
      expect(parsed.charging, isTrue);
      expect(parsed.vbus, isTrue);
      expect(parsed.voltageMv, 3980);
      expect(parsed.tempC, 26);
      expect(parsed.complete, isFalse);
      expect(parsed.recording, isTrue);
      expect(parsed.timestamp, ts);
    });

    test('returns null when battery field is missing', () {
      final parsed = ClipLink.parseBatteryResponse({'ok': true, 'data': {}});
      expect(parsed, isNull);
    });
  });

  group('BatteryPredictor', () {
    test('predicts steady linear discharge accurately', () {
      final t0 = DateTime.utc(2026, 12, 31, 0, 0);
      final samples = [
        BatterySample(timestamp: t0, battery: 80, charging: false),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 1)),
          battery: 75,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 2)),
          battery: 70,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 3)),
          battery: 65,
          charging: false,
        ),
      ];

      final now = t0.add(const Duration(hours: 3));
      final pred = BatteryPredictor.predict(samples, now: now);

      expect(pred.hasPrediction, isTrue);
      expect(pred.fromHistoricalBaseline, isFalse);
      expect(pred.drainRatePerHour, closeTo(5.0, 0.01));
      expect(pred.estimatedRemaining, const Duration(hours: 13));
      expect(
        pred.estimatedEmptyAt!.toUtc(),
        now.add(const Duration(hours: 13)),
      );
    });

    test('returns no depletion prediction while charging', () {
      final t0 = DateTime.utc(2026, 12, 31, 0, 0);
      final samples = [
        BatterySample(timestamp: t0, battery: 50, charging: false),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 1)),
          battery: 45,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 2)),
          battery: 60,
          charging: true,
        ),
      ];

      final pred = BatteryPredictor.predict(
        samples,
        now: t0.add(const Duration(hours: 2)),
      );
      expect(pred.isCharging, isTrue);
      expect(pred.hasPrediction, isFalse);
      expect(pred.estimatedRemaining, isNull);
    });

    test('splits segment on recharge and falls back to historical median rate',
        () {
      final t0 = DateTime.utc(2026, 12, 30, 0, 0);
      final samples = [
        BatterySample(timestamp: t0, battery: 100, charging: false),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 5)),
          battery: 80,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 6)),
          battery: 100,
          charging: true,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 7)),
          battery: 100,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 12)),
          battery: 70,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 15)),
          battery: 100,
          charging: false,
        ),
        BatterySample(
          timestamp: t0.add(const Duration(hours: 15, minutes: 5)),
          battery: 99,
          charging: false,
        ),
      ];

      final now = t0.add(const Duration(hours: 15, minutes: 5));
      final pred = BatteryPredictor.predict(samples, now: now);

      expect(pred.hasPrediction, isTrue);
      expect(pred.fromHistoricalBaseline, isTrue);
      expect(pred.drainRatePerHour, closeTo(5.0, 0.01));
      expect(pred.estimatedRemaining, const Duration(minutes: 1188));
    });

    test('returns null prediction when insufficient span and no history', () {
      final t0 = DateTime.utc(2026, 12, 31, 0, 0);
      final samples = [
        BatterySample(timestamp: t0, battery: 90, charging: false),
        BatterySample(
          timestamp: t0.add(const Duration(minutes: 5)),
          battery: 89,
          charging: false,
        ),
      ];

      final pred = BatteryPredictor.predict(
        samples,
        now: t0.add(const Duration(minutes: 5)),
      );
      expect(pred.hasPrediction, isFalse);
      expect(pred.drainRatePerHour, isNull);
    });
  });

  group('BatteryTracker persistence', () {
    late Directory tmpDir;

    setUp(() async {
      tmpDir = await Directory.systemTemp.createTemp('battery_tracker_test_');
    });

    tearDown(() async {
      if (await tmpDir.exists()) {
        await tmpDir.delete(recursive: true);
      }
    });

    test('persists, dedupes rapid identical polls, reloads, and prunes >14d',
        () async {
      final file = File(p.join(tmpDir.path, 'battery_history.jsonl'));
      final tracker = BatteryTracker(storageFile: file);
      await tracker.init();

      final base = DateTime.utc(2026, 12, 31, 10, 0);
      expect(
        await tracker.record(ClipBatteryStatus(
          battery: 50,
          charging: false,
          timestamp: base.subtract(const Duration(days: 20)),
        )),
        isTrue,
      );
      expect(
        await tracker.record(ClipBatteryStatus(
          battery: 80,
          charging: false,
          voltageMv: 3950,
          tempC: 25,
          timestamp: base,
        )),
        isTrue,
      );
      expect(tracker.samples.length, 1);

      expect(
        await tracker.record(ClipBatteryStatus(
          battery: 80,
          charging: false,
          voltageMv: 3948,
          timestamp: base.add(const Duration(minutes: 1)),
        )),
        isFalse,
      );
      expect(tracker.samples.length, 1);
      expect(tracker.latest!.voltageMv, 3948);

      expect(
        await tracker.record(ClipBatteryStatus(
          battery: 79,
          charging: false,
          timestamp: base.add(const Duration(minutes: 2)),
        )),
        isTrue,
      );
      expect(tracker.samples.length, 2);

      expect(
        await tracker.record(ClipBatteryStatus(
          battery: 79,
          charging: false,
          timestamp: base.add(const Duration(minutes: 12)),
        )),
        isTrue,
      );
      expect(tracker.samples.length, 3);

      final reloaded = BatteryTracker(storageFile: file);
      await reloaded.init();
      expect(reloaded.samples.length, 3);
      expect(reloaded.samples.first.battery, 80);
      expect(reloaded.samples.last.battery, 79);
    });
  });

  group('BatteryAlertEvaluator', () {
    BatteryPrediction makePrediction({
      required int battery,
      bool charging = false,
      double? drainRate,
      Duration? remaining,
      DateTime? now,
    }) {
      final ts = now ?? DateTime.utc(2026, 12, 31, 12, 0);
      return BatteryPrediction(
        latest: BatterySample(
          timestamp: ts,
          battery: battery,
          charging: charging,
        ),
        drainRatePerHour: drainRate,
        estimatedRemaining: remaining,
        estimatedEmptyAt: remaining != null ? ts.add(remaining).toLocal() : null,
      );
    }

    test('fires low-percent once per cycle and resets on charging', () {
      final eval = BatteryAlertEvaluator();
      final t = DateTime.utc(2026, 12, 31, 12, 0);

      var d = eval.evaluate(
        makePrediction(
          battery: 30,
          drainRate: 5,
          remaining: const Duration(hours: 6),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert, isNull);

      d = eval.evaluate(
        makePrediction(
          battery: 20,
          drainRate: 5,
          remaining: const Duration(hours: 4),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert?.kind, BatteryAlertKind.lowPercent);

      d = eval.evaluate(
        makePrediction(
          battery: 18,
          drainRate: 5,
          remaining: const Duration(hours: 3, minutes: 30),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert, isNull);

      d = eval.evaluate(
        makePrediction(
          battery: 9,
          drainRate: 5,
          remaining: const Duration(hours: 1, minutes: 48),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert?.kind, BatteryAlertKind.predictedEmpty);

      d = eval.evaluate(
        makePrediction(battery: 15, charging: true, now: t),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.cancelExistingAlerts, isTrue);
      expect(d.alert, isNull);

      d = eval.evaluate(
        makePrediction(
          battery: 19,
          drainRate: 5,
          remaining: const Duration(hours: 3, minutes: 48),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert?.kind, BatteryAlertKind.lowPercent);
    });

    test('fires predictedEmpty even above lowPercent when draining fast', () {
      final eval = BatteryAlertEvaluator();
      final t = DateTime.utc(2026, 12, 31, 12, 0);

      final d = eval.evaluate(
        makePrediction(
          battery: 30,
          drainRate: 20,
          remaining: const Duration(minutes: 90),
          now: t,
        ),
        enabled: true,
        lowPercentThreshold: 20,
        remainingHoursThreshold: 2,
        now: t,
      );
      expect(d.alert?.kind, BatteryAlertKind.predictedEmpty);
    });

    test('respects disabled flag and firmware critical cooldown', () {
      final eval = BatteryAlertEvaluator();
      final t = DateTime.utc(2026, 12, 31, 12, 0);

      expect(
        eval.evaluateFirmwareLow(8, enabled: false, now: t),
        isNull,
      );

      final a1 = eval.evaluateFirmwareLow(8, enabled: true, now: t);
      expect(a1?.kind, BatteryAlertKind.firmwareCritical);

      expect(
        eval.evaluateFirmwareLow(
          7,
          enabled: true,
          now: t.add(const Duration(minutes: 30)),
        ),
        isNull,
      );

      final a2 = eval.evaluateFirmwareLow(
        6,
        enabled: true,
        now: t.add(const Duration(hours: 2, minutes: 1)),
      );
      expect(a2?.kind, BatteryAlertKind.firmwareCritical);
    });
  });
}
