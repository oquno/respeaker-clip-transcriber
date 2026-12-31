import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter/services.dart';
import 'package:path/path.dart' as p;
import 'package:path_provider/path_provider.dart';

import 'clip_link.dart';

/// Persisted battery telemetry sample from the reSpeaker Clip.
class BatterySample {
  final DateTime timestamp;
  final int battery;
  final int? socRaw;
  final bool charging;
  final bool vbus;
  final int? voltageMv;
  final int? tempC;
  final bool recording;

  const BatterySample({
    required this.timestamp,
    required this.battery,
    this.socRaw,
    required this.charging,
    this.vbus = false,
    this.voltageMv,
    this.tempC,
    this.recording = false,
  });

  factory BatterySample.fromStatus(ClipBatteryStatus s) => BatterySample(
        timestamp: s.timestamp.toUtc(),
        battery: s.battery.clamp(0, 100),
        socRaw: s.socRaw,
        charging: s.charging,
        vbus: s.vbus,
        voltageMv: s.voltageMv,
        tempC: s.tempC,
        recording: s.recording,
      );

  Map<String, dynamic> toJson() => {
        'ts': timestamp.toUtc().toIso8601String(),
        'b': battery,
        if (socRaw != null) 'r': socRaw,
        'c': charging,
        if (vbus) 'v': true,
        if (voltageMv != null) 'mv': voltageMv,
        if (tempC != null) 't': tempC,
        if (recording) 'rec': true,
      };

  static BatterySample? fromJson(Map<String, dynamic> m) {
    final tsRaw = m['ts']?.toString();
    if (tsRaw == null || tsRaw.isEmpty) return null;
    final ts = DateTime.tryParse(tsRaw);
    if (ts == null) return null;
    final bRaw = m['b'];
    final battery = bRaw is int
        ? bRaw
        : bRaw is num
            ? bRaw.toInt()
            : int.tryParse(bRaw?.toString() ?? '');
    if (battery == null) return null;
    int? asInt(Object? v) {
      if (v is int) return v;
      if (v is num) return v.toInt();
      if (v is String) return int.tryParse(v);
      return null;
    }

    return BatterySample(
      timestamp: ts.toUtc(),
      battery: battery.clamp(0, 100),
      socRaw: asInt(m['r']),
      charging: m['c'] == true,
      vbus: m['v'] == true,
      voltageMv: asInt(m['mv']),
      tempC: asInt(m['t']),
      recording: m['rec'] == true,
    );
  }
}

/// Depletion prediction computed from recorded battery samples.
class BatteryPrediction {
  final BatterySample? latest;

  /// Estimated discharge rate in percentage points per hour (%/h).
  /// `null` when charging or insufficient discharge data.
  final double? drainRatePerHour;

  /// Estimated time remaining until 0%.
  final Duration? estimatedRemaining;

  /// Estimated local wall-clock time when battery reaches 0%.
  final DateTime? estimatedEmptyAt;

  /// True when the current discharge segment had too little span/drop and
  /// the rate was inferred from prior discharge cycles in history.
  final bool fromHistoricalBaseline;

  /// Number of samples in the current contiguous discharge segment.
  final int segmentSampleCount;

  /// Time span of the current contiguous discharge segment.
  final Duration? segmentSpan;

  const BatteryPrediction({
    this.latest,
    this.drainRatePerHour,
    this.estimatedRemaining,
    this.estimatedEmptyAt,
    this.fromHistoricalBaseline = false,
    this.segmentSampleCount = 0,
    this.segmentSpan,
  });

  bool get isCharging => latest?.charging == true;

  bool get hasPrediction =>
      !isCharging && drainRatePerHour != null && estimatedRemaining != null;

  static String formatDurationShort(Duration d) {
    final totalMin = d.inMinutes.clamp(0, 999 * 60);
    if (totalMin < 60) {
      return '${totalMin <= 0 ? 1 : totalMin}分';
    }
    final hours = totalMin ~/ 60;
    final mins = totalMin % 60;
    if (hours >= 48) {
      final days = hours ~/ 24;
      final remHours = hours % 24;
      return remHours > 0 ? '$days日$remHours時間' : '$days日';
    }
    if (hours >= 10 || mins < 5) {
      return '$hours時間';
    }
    return '$hours時間$mins分';
  }

  static String formatEta(DateTime etaLocal, {DateTime? now}) {
    final ref = (now ?? DateTime.now()).toLocal();
    final t = etaLocal.toLocal();
    final today = DateTime(ref.year, ref.month, ref.day);
    final targetDay = DateTime(t.year, t.month, t.day);
    final dayDiff = targetDay.difference(today).inDays;
    final hh = t.hour.toString().padLeft(2, '0');
    final mm = t.minute.toString().padLeft(2, '0');
    if (dayDiff == 0) return '今日 $hh:$mm 頃';
    if (dayDiff == 1) return '明日 $hh:$mm 頃';
    return '${t.month}/${t.day} $hh:$mm 頃';
  }

  String formatShortPill() {
    final s = latest;
    if (s == null) return '';
    if (s.charging) return '充電中 ${s.battery}%';
    if (estimatedRemaining != null) {
      return '${s.battery}%・残り約${formatDurationShort(estimatedRemaining!)}';
    }
    return '${s.battery}%';
  }

  String formatRemainingDetail({DateTime? now}) {
    final s = latest;
    if (s == null) return '未取得';
    if (s.charging) {
      return s.battery >= 100 ? '充電完了 (100%)' : '充電中 (${s.battery}%)';
    }
    if (estimatedRemaining == null || estimatedEmptyAt == null) {
      return '消費ペースを計測中（15分以上・2%以上の推移で予測を表示）';
    }
    final durStr = formatDurationShort(estimatedRemaining!);
    final etaStr = formatEta(estimatedEmptyAt!, now: now);
    return '残り約 $durStr（$etaStr）';
  }
}

/// Pure, deterministic battery depletion predictor using OLS linear regression
/// on the current discharge segment, with historical median fallback.
class BatteryPredictor {
  static const double minPlausibleRate = 0.1; // %/h (~40 days max)
  static const double maxPlausibleRate = 60.0; // %/h (~1.6h min)
  static const Duration minCurrentSegmentSpan = Duration(minutes: 15);
  static const int minCurrentSegmentDrop = 2;
  static const Duration minHistoricalSegmentSpan = Duration(minutes: 30);
  static const int minHistoricalSegmentDrop = 3;
  static const Duration maxGapWithinSegment = Duration(hours: 24);
  static const Duration recentRegressionWindow = Duration(hours: 24);

  static BatteryPrediction predict(
    List<BatterySample> samples, {
    DateTime? now,
  }) {
    if (samples.isEmpty) return const BatteryPrediction();
    final sorted = List<BatterySample>.from(samples)
      ..sort((a, b) => a.timestamp.compareTo(b.timestamp));
    final latest = sorted.last;
    if (latest.charging) {
      return BatteryPrediction(latest: latest);
    }

    final segments = _extractDischargeSegments(sorted);
    if (segments.isEmpty) {
      return BatteryPrediction(latest: latest);
    }

    final current = segments.last;
    final currentSpan =
        current.last.timestamp.difference(current.first.timestamp);

    double? rate = _rateForSegment(
      _recentSlice(current, recentRegressionWindow),
      minSpan: minCurrentSegmentSpan,
      minDrop: minCurrentSegmentDrop,
    );
    rate ??= _rateForSegment(
      current,
      minSpan: minCurrentSegmentSpan,
      minDrop: minCurrentSegmentDrop,
    );

    var fromHistory = false;
    if (rate == null && segments.length > 1) {
      final histRates = <double>[];
      for (var i = 0; i < segments.length - 1; i++) {
        final r = _rateForSegment(
          segments[i],
          minSpan: minHistoricalSegmentSpan,
          minDrop: minHistoricalSegmentDrop,
        );
        if (r != null) histRates.add(r);
      }
      if (histRates.isNotEmpty) {
        histRates.sort();
        final mid = histRates.length ~/ 2;
        rate = histRates.length.isOdd
            ? histRates[mid]
            : (histRates[mid - 1] + histRates[mid]) / 2.0;
        fromHistory = true;
      }
    }

    if (rate == null) {
      return BatteryPrediction(
        latest: latest,
        segmentSampleCount: current.length,
        segmentSpan: currentSpan,
      );
    }

    final refNow = (now ?? DateTime.now()).toUtc();
    final rawHours = latest.battery <= 0 ? 0.0 : latest.battery / rate;
    final rawRemaining = Duration(minutes: (rawHours * 60).round());
    final emptyUtc = latest.timestamp.toUtc().add(rawRemaining);

    Duration effectiveRemaining;
    if (refNow.difference(latest.timestamp.toUtc()).abs() <=
        const Duration(minutes: 30)) {
      final diff = emptyUtc.difference(refNow);
      effectiveRemaining = diff.isNegative ? Duration.zero : diff;
    } else {
      effectiveRemaining = rawRemaining;
    }

    return BatteryPrediction(
      latest: latest,
      drainRatePerHour: rate,
      estimatedRemaining: effectiveRemaining,
      estimatedEmptyAt: emptyUtc.toLocal(),
      fromHistoricalBaseline: fromHistory,
      segmentSampleCount: current.length,
      segmentSpan: currentSpan,
    );
  }

  static List<List<BatterySample>> _extractDischargeSegments(
    List<BatterySample> sorted,
  ) {
    final segments = <List<BatterySample>>[];
    List<BatterySample> current = [];

    for (final s in sorted) {
      if (s.charging) {
        if (current.isNotEmpty) {
          segments.add(current);
          current = [];
        }
        continue;
      }
      if (current.isNotEmpty) {
        final prev = current.last;
        final gap = s.timestamp.difference(prev.timestamp);
        final jumpedUp = s.battery >= prev.battery + 3;
        if (jumpedUp || gap > maxGapWithinSegment) {
          segments.add(current);
          current = [];
        }
      }
      current.add(s);
    }
    if (current.isNotEmpty) {
      segments.add(current);
    }
    return segments;
  }

  static List<BatterySample> _recentSlice(
    List<BatterySample> seg,
    Duration window,
  ) {
    if (seg.length < 2) return seg;
    final cutoff = seg.last.timestamp.subtract(window);
    final sliced = seg.where((s) => !s.timestamp.isBefore(cutoff)).toList();
    return sliced.length >= 2 ? sliced : seg;
  }

  static double? _rateForSegment(
    List<BatterySample> seg, {
    required Duration minSpan,
    required int minDrop,
  }) {
    if (seg.length < 2) return null;
    final span = seg.last.timestamp.difference(seg.first.timestamp);
    if (span < minSpan) return null;
    final netDrop = seg.first.battery - seg.last.battery;
    if (netDrop < minDrop) return null;

    final t0 = seg.first.timestamp;
    final n = seg.length;
    var sumX = 0.0;
    var sumY = 0.0;
    final xs = List<double>.filled(n, 0.0);
    final ys = List<double>.filled(n, 0.0);
    for (var i = 0; i < n; i++) {
      final x = seg[i].timestamp.difference(t0).inSeconds / 3600.0;
      final y = seg[i].battery.toDouble();
      xs[i] = x;
      ys[i] = y;
      sumX += x;
      sumY += y;
    }
    final meanX = sumX / n;
    final meanY = sumY / n;
    var num = 0.0;
    var den = 0.0;
    for (var i = 0; i < n; i++) {
      final dx = xs[i] - meanX;
      num += dx * (ys[i] - meanY);
      den += dx * dx;
    }
    if (den <= 1e-9) return null;
    final slope = num / den; // negative when discharging
    final rate = -slope;
    if (!rate.isFinite || rate < minPlausibleRate || rate > maxPlausibleRate) {
      return null;
    }
    return rate;
  }
}

/// Persists Clip battery samples in `battery_history.jsonl` (14-day / 2000-sample retention).
class BatteryTracker {
  static const Duration retention = Duration(days: 14);
  static const int maxSamples = 2000;
  static const Duration minWriteInterval = Duration(minutes: 10);

  File? _file;
  final List<BatterySample> _samples = [];
  BatterySample? _liveLatest;
  final _changes = StreamController<void>.broadcast();

  BatteryTracker({File? storageFile}) : _file = storageFile;

  Stream<void> get onChanged => _changes.stream;
  List<BatterySample> get samples => List.unmodifiable(_samples);

  BatterySample? get latest =>
      _liveLatest ?? (_samples.isNotEmpty ? _samples.last : null);

  Future<void> init() async {
    if (_file == null) {
      final docs = await getApplicationDocumentsDirectory();
      _file = File(p.join(docs.path, 'battery_history.jsonl'));
    }
    _samples.clear();
    if (await _file!.exists()) {
      final lines = await _file!.readAsLines();
      for (final line in lines) {
        final trimmed = line.trim();
        if (trimmed.isEmpty) continue;
        try {
          final parsed = BatterySample.fromJson(
            Map<String, dynamic>.from(jsonDecode(trimmed) as Map),
          );
          if (parsed != null) _samples.add(parsed);
        } catch (_) {}
      }
      _samples.sort((a, b) => a.timestamp.compareTo(b.timestamp));
      final pruned = _prune(DateTime.now().toUtc());
      if (pruned) {
        await _rewriteAll();
      }
    }
    _liveLatest = _samples.isNotEmpty ? _samples.last : null;
  }

  /// Records a new battery status sample. Persists to disk when battery %,
  /// charging state, or recording state changes, or at least [minWriteInterval]
  /// has elapsed since the previous stored sample.
  Future<bool> record(ClipBatteryStatus status) async {
    final sample = BatterySample.fromStatus(status);
    _liveLatest = sample;

    final last = _samples.isNotEmpty ? _samples.last : null;
    final shouldPersist = last == null ||
        sample.battery != last.battery ||
        sample.charging != last.charging ||
        sample.recording != last.recording ||
        sample.timestamp.difference(last.timestamp) >= minWriteInterval;

    if (!shouldPersist) {
      _changes.add(null);
      return false;
    }

    _samples.add(sample);
    final pruned = _prune(sample.timestamp);
    if (_file != null) {
      if (pruned) {
        await _rewriteAll();
      } else {
        await _file!.parent.create(recursive: true);
        await _file!.writeAsString(
          '${jsonEncode(sample.toJson())}\n',
          mode: FileMode.append,
          flush: true,
        );
      }
    }
    _changes.add(null);
    return true;
  }

  List<BatterySample> samplesSince(Duration window, {DateTime? now}) {
    final cutoff = (now ?? DateTime.now()).toUtc().subtract(window);
    return _samples.where((s) => !s.timestamp.isBefore(cutoff)).toList();
  }

  BatteryPrediction predict({DateTime? now}) {
    if (_samples.isEmpty && _liveLatest == null) {
      return const BatteryPrediction();
    }
    final list = List<BatterySample>.from(_samples);
    if (_liveLatest != null &&
        (list.isEmpty ||
            _liveLatest!.timestamp.isAfter(list.last.timestamp))) {
      list.add(_liveLatest!);
    }
    return BatteryPredictor.predict(list, now: now);
  }

  bool _prune(DateTime refUtc) {
    final cutoff = refUtc.subtract(retention);
    final before = _samples.length;
    _samples.removeWhere((s) => s.timestamp.isBefore(cutoff));
    if (_samples.length > maxSamples) {
      _samples.removeRange(0, _samples.length - maxSamples);
    }
    return _samples.length != before;
  }

  Future<void> _rewriteAll() async {
    final file = _file;
    if (file == null) return;
    await file.parent.create(recursive: true);
    final buf = StringBuffer();
    for (final s in _samples) {
      buf.writeln(jsonEncode(s.toJson()));
    }
    final tmp = File('${file.path}.tmp');
    await tmp.writeAsString(buf.toString(), flush: true);
    await tmp.rename(file.path);
  }
}

enum BatteryAlertKind {
  lowPercent,
  predictedEmpty,
  firmwareCritical,
}

class BatteryAlert {
  final BatteryAlertKind kind;
  final int notificationId;
  final String title;
  final String body;

  const BatteryAlert({
    required this.kind,
    required this.notificationId,
    required this.title,
    required this.body,
  });
}

class BatteryAlertDecision {
  final BatteryAlert? alert;
  final bool cancelExistingAlerts;

  const BatteryAlertDecision({
    this.alert,
    this.cancelExistingAlerts = false,
  });
}

/// Evaluates whether a Clip battery alert notification should fire, with
/// per-discharge-cycle deduplication, hysteresis recovery, and cooldown.
class BatteryAlertEvaluator {
  static const int notifIdLowPercent = 2001;
  static const int notifIdPredictedEmpty = 2002;
  static const int notifIdFirmwareCritical = 2003;
  static const Duration firmwareCooldown = Duration(hours: 2);

  final Set<BatteryAlertKind> _firedInCycle = {};
  int? _cycleLowWatermark;
  DateTime? _lastFirmwareAlertAt;

  void resetCycle() {
    _firedInCycle.clear();
    _cycleLowWatermark = null;
  }

  BatteryAlertDecision evaluate(
    BatteryPrediction prediction, {
    required bool enabled,
    required int lowPercentThreshold,
    required int remainingHoursThreshold,
    DateTime? now,
  }) {
    final latest = prediction.latest;
    if (latest == null) return const BatteryAlertDecision();

    if (latest.charging) {
      final hadAlerts = _firedInCycle.isNotEmpty;
      resetCycle();
      return BatteryAlertDecision(cancelExistingAlerts: hadAlerts);
    }

    // Detect recharge that occurred while disconnected (battery jumped +5% over cycle low).
    if (_cycleLowWatermark != null && latest.battery >= _cycleLowWatermark! + 5) {
      resetCycle();
    }
    if (_cycleLowWatermark == null || latest.battery < _cycleLowWatermark!) {
      _cycleLowWatermark = latest.battery;
    }

    if (!enabled) return const BatteryAlertDecision();

    final refNow = now ?? DateTime.now();

    // Priority 1: Low battery percentage threshold.
    if (lowPercentThreshold > 0 &&
        latest.battery <= lowPercentThreshold &&
        !_firedInCycle.contains(BatteryAlertKind.lowPercent)) {
      _firedInCycle.add(BatteryAlertKind.lowPercent);
      // Avoid immediately firing a second predictedEmpty alert right after lowPercent.
      if (remainingHoursThreshold > 0 &&
          prediction.estimatedRemaining != null &&
          prediction.estimatedRemaining! <=
              Duration(hours: remainingHoursThreshold)) {
        _firedInCycle.add(BatteryAlertKind.predictedEmpty);
      }
      final body = prediction.hasPrediction
          ? '${prediction.formatRemainingDetail(now: refNow)}で電池切れの予想です。充電をおすすめします。'
          : 'Clip の充電をおすすめします。';
      return BatteryAlertDecision(
        alert: BatteryAlert(
          kind: BatteryAlertKind.lowPercent,
          notificationId: notifIdLowPercent,
          title: 'Clip バッテリー残量が低下 (${latest.battery}%)',
          body: body,
        ),
      );
    }

    // Priority 2: Predicted remaining time threshold.
    if (remainingHoursThreshold > 0 &&
        prediction.hasPrediction &&
        prediction.estimatedRemaining! <=
            Duration(hours: remainingHoursThreshold) &&
        !_firedInCycle.contains(BatteryAlertKind.predictedEmpty)) {
      _firedInCycle.add(BatteryAlertKind.predictedEmpty);
      return BatteryAlertDecision(
        alert: BatteryAlert(
          kind: BatteryAlertKind.predictedEmpty,
          notificationId: notifIdPredictedEmpty,
          title: 'Clip の電池切れが近づいています (${latest.battery}%)',
          body:
              '現在の消費ペースでは ${prediction.formatRemainingDetail(now: refNow)} です。充電をおすすめします。',
        ),
      );
    }

    return const BatteryAlertDecision();
  }

  BatteryAlert? evaluateFirmwareLow(
    int? level, {
    required bool enabled,
    DateTime? now,
  }) {
    if (!enabled) return null;
    final refNow = now ?? DateTime.now();
    if (_firedInCycle.contains(BatteryAlertKind.firmwareCritical) &&
        _lastFirmwareAlertAt != null &&
        refNow.difference(_lastFirmwareAlertAt!) < firmwareCooldown) {
      return null;
    }
    _firedInCycle.add(BatteryAlertKind.firmwareCritical);
    _lastFirmwareAlertAt = refNow;
    final pctStr = level != null ? ' ($level%)' : '';
    return BatteryAlert(
      kind: BatteryAlertKind.firmwareCritical,
      notificationId: notifIdFirmwareCritical,
      title: 'Clip の電池が残りわずかです$pctStr',
      body: 'まもなく電源が切れます。録音を保存して充電してください。',
    );
  }
}

/// Dispatches high-priority Android local notifications via native MethodChannel
/// without adding extra Flutter notification plugin weight.
class BatteryAlertNotifier {
  static const _channel =
      MethodChannel('com.oquno.respeaker_clip_transcriber/battery_alert');

  Future<void> showAlert(BatteryAlert alert) async {
    try {
      await _channel.invokeMethod<void>('showAlert', {
        'id': alert.notificationId,
        'title': alert.title,
        'body': alert.body,
      });
    } on MissingPluginException {
      // Ignored in unit tests or unsupported platforms.
    } catch (_) {}
  }

  Future<void> cancelAlerts() async {
    try {
      await _channel.invokeMethod<void>('cancelAlerts');
    } on MissingPluginException {
      // Ignored in unit tests or unsupported platforms.
    } catch (_) {}
  }
}
