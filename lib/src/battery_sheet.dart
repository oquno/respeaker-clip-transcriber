import 'dart:async';
import 'dart:math' as math;

import 'package:flutter/material.dart';

import 'battery_tracker.dart';
import 'clip_link.dart';
import 'settings.dart';

/// Compact interactive battery pill shown on the home screen.
class BatteryStatusPill extends StatelessWidget {
  final BatteryPrediction prediction;
  final bool isConnected;
  final Settings settings;
  final VoidCallback onTap;

  const BatteryStatusPill({
    super.key,
    required this.prediction,
    required this.isConnected,
    required this.settings,
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final latest = prediction.latest;
    final cs = Theme.of(context).colorScheme;
    final isLowPercent = latest != null &&
        !latest.charging &&
        settings.batteryAlertLowPercent > 0 &&
        latest.battery <= settings.batteryAlertLowPercent;
    final isLowRemaining = latest != null &&
        !latest.charging &&
        settings.batteryAlertRemainingHours > 0 &&
        prediction.estimatedRemaining != null &&
        prediction.estimatedRemaining! <=
            Duration(hours: settings.batteryAlertRemainingHours);
    final isCritical = latest != null && !latest.charging && latest.battery <= 12;
    final isWarning = isLowPercent || isLowRemaining;

    final Color bg;
    final Color fg;
    if (latest == null) {
      bg = cs.surfaceContainerHighest;
      fg = cs.onSurfaceVariant;
    } else if (latest.charging) {
      bg = Colors.green.withValues(alpha: 0.16);
      fg = Colors.green.shade800;
    } else if (isCritical) {
      bg = cs.errorContainer;
      fg = cs.onErrorContainer;
    } else if (isWarning) {
      bg = Colors.amber.withValues(alpha: 0.24);
      fg = Colors.orange.shade900;
    } else if (!isConnected) {
      bg = cs.surfaceContainerHighest;
      fg = cs.onSurfaceVariant;
    } else {
      bg = cs.primaryContainer.withValues(alpha: 0.7);
      fg = cs.onPrimaryContainer;
    }

    final icon = _batteryIcon(latest);
    final label = latest == null
        ? 'Clip 電池: 取得中…'
        : isConnected
            ? 'Clip ${prediction.formatShortPill()}'
            : 'Clip ${prediction.formatShortPill()}（最終）';

    return ActionChip(
      avatar: Icon(icon, size: 16, color: fg),
      label: Text(
        label,
        style: TextStyle(
          fontSize: 12,
          fontWeight: FontWeight.w600,
          color: fg,
        ),
      ),
      backgroundColor: bg,
      side: BorderSide.none,
      visualDensity: VisualDensity.compact,
      materialTapTargetSize: MaterialTapTargetSize.shrinkWrap,
      onPressed: onTap,
    );
  }

  static IconData _batteryIcon(BatterySample? s) {
    if (s == null) return Icons.battery_unknown;
    if (s.charging) return Icons.battery_charging_full;
    if (s.battery >= 90) return Icons.battery_full;
    if (s.battery >= 70) return Icons.battery_6_bar;
    if (s.battery >= 50) return Icons.battery_4_bar;
    if (s.battery >= 30) return Icons.battery_3_bar;
    if (s.battery >= 15) return Icons.battery_2_bar;
    return Icons.battery_alert;
  }
}

Future<void> showBatteryDetailSheet({
  required BuildContext context,
  required BatteryTracker tracker,
  required ClipLink clip,
  required Settings settings,
}) {
  return showModalBottomSheet<void>(
    context: context,
    isScrollControlled: true,
    showDragHandle: true,
    builder: (_) => _BatteryDetailSheet(
      tracker: tracker,
      clip: clip,
      settings: settings,
    ),
  );
}

class _BatteryDetailSheet extends StatefulWidget {
  final BatteryTracker tracker;
  final ClipLink clip;
  final Settings settings;

  const _BatteryDetailSheet({
    required this.tracker,
    required this.clip,
    required this.settings,
  });

  @override
  State<_BatteryDetailSheet> createState() => _BatteryDetailSheetState();
}

class _BatteryDetailSheetState extends State<_BatteryDetailSheet> {
  Duration _window = const Duration(hours: 24);
  bool _refreshing = false;
  String? _statusMessage;
  StreamSubscription<void>? _sub;

  @override
  void initState() {
    super.initState();
    _sub = widget.tracker.onChanged.listen((_) {
      if (mounted) setState(() {});
    });
  }

  @override
  void dispose() {
    _sub?.cancel();
    super.dispose();
  }

  Future<void> _refreshNow() async {
    if (!widget.clip.isConnected) {
      setState(() => _statusMessage = 'Clip に未接続です');
      return;
    }
    setState(() {
      _refreshing = true;
      _statusMessage = null;
    });
    try {
      final st = await widget.clip.getBatteryStatus();
      if (mounted) {
        setState(() {
          _statusMessage = st != null
              ? '最新状態を取得しました (${st.battery}%)'
              : 'バッテリー情報を取得できませんでした';
        });
      }
    } catch (e) {
      if (mounted) setState(() => _statusMessage = '取得エラー: $e');
    } finally {
      if (mounted) setState(() => _refreshing = false);
    }
  }

  String _formatUpdatedAt(DateTime dt) {
    final l = dt.toLocal();
    final m = l.month.toString().padLeft(2, '0');
    final d = l.day.toString().padLeft(2, '0');
    final hh = l.hour.toString().padLeft(2, '0');
    final mm = l.minute.toString().padLeft(2, '0');
    return '$m/$d $hh:$mm';
  }

  @override
  Widget build(BuildContext context) {
    final now = DateTime.now();
    final prediction = widget.tracker.predict(now: now);
    final latest = prediction.latest;
    final windowSamples = widget.tracker.samplesSince(_window, now: now);
    final cs = Theme.of(context).colorScheme;
    final tt = Theme.of(context).textTheme;

    return DraggableScrollableSheet(
      expand: false,
      initialChildSize: 0.72,
      minChildSize: 0.45,
      maxChildSize: 0.92,
      builder: (_, scrollController) {
        return ListView(
          controller: scrollController,
          padding: const EdgeInsets.fromLTRB(16, 0, 16, 24),
          children: [
            Row(
              children: [
                Icon(
                  BatteryStatusPill._batteryIcon(latest),
                  size: 36,
                  color: latest?.charging == true
                      ? Colors.green.shade700
                      : (latest != null && latest.battery <= 15)
                          ? cs.error
                          : cs.primary,
                ),
                const SizedBox(width: 12),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(
                        latest != null
                            ? 'Clip バッテリー ${latest.battery}%'
                            : 'Clip バッテリー未取得',
                        style: tt.titleLarge,
                      ),
                      const SizedBox(height: 2),
                      Text(
                        prediction.formatRemainingDetail(now: now),
                        style: tt.bodyMedium?.copyWith(
                          color: cs.onSurfaceVariant,
                        ),
                      ),
                    ],
                  ),
                ),
              ],
            ),
            const SizedBox(height: 12),
            if (prediction.drainRatePerHour != null)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(
                  '消費ペース: 約 ${prediction.drainRatePerHour!.toStringAsFixed(1)}%/時'
                  '${prediction.fromHistoricalBaseline ? '（過去サイクル傾向から推定）' : ''}',
                  style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                ),
              ),
            if (latest != null)
              Wrap(
                spacing: 8,
                runSpacing: 6,
                children: [
                  Chip(
                    label: Text(
                      widget.clip.isConnected ? '接続中' : '未接続（最終記録）',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                  if (latest.voltageMv != null)
                    Chip(
                      label: Text(
                        '${(latest.voltageMv! / 1000.0).toStringAsFixed(2)} V',
                        style: const TextStyle(fontSize: 12),
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  if (latest.tempC != null)
                    Chip(
                      label: Text(
                        '${latest.tempC}°C',
                        style: const TextStyle(fontSize: 12),
                      ),
                      visualDensity: VisualDensity.compact,
                    ),
                  if (latest.vbus)
                    const Chip(
                      label: Text('USB電源接続', style: TextStyle(fontSize: 12)),
                      visualDensity: VisualDensity.compact,
                    ),
                  Chip(
                    label: Text(
                      '最終更新 ${_formatUpdatedAt(latest.timestamp)}',
                      style: const TextStyle(fontSize: 12),
                    ),
                    visualDensity: VisualDensity.compact,
                  ),
                ],
              ),
            const SizedBox(height: 16),
            Row(
              mainAxisAlignment: MainAxisAlignment.spaceBetween,
              children: [
                Text('残量推移グラフ', style: tt.titleSmall),
                SegmentedButton<Duration>(
                  style: SegmentedButton.styleFrom(
                    visualDensity: VisualDensity.compact,
                    textStyle: const TextStyle(fontSize: 12),
                  ),
                  segments: const [
                    ButtonSegment(
                      value: Duration(hours: 24),
                      label: Text('24h'),
                    ),
                    ButtonSegment(
                      value: Duration(hours: 72),
                      label: Text('3日'),
                    ),
                    ButtonSegment(
                      value: Duration(days: 7),
                      label: Text('7日'),
                    ),
                  ],
                  selected: {_window},
                  onSelectionChanged: (s) => setState(() => _window = s.first),
                ),
              ],
            ),
            const SizedBox(height: 8),
            Container(
              height: 200,
              padding: const EdgeInsets.fromLTRB(8, 12, 12, 8),
              decoration: BoxDecoration(
                color: cs.surfaceContainerHighest.withValues(alpha: 0.45),
                borderRadius: BorderRadius.circular(12),
              ),
              child: windowSamples.isEmpty
                  ? Center(
                      child: Text(
                        'まだ履歴データがありません。\nClip に接続すると自動で残量推移を記録します。',
                        textAlign: TextAlign.center,
                        style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
                      ),
                    )
                  : CustomPaint(
                      painter: _BatteryChartPainter(
                        samples: windowSamples,
                        prediction: prediction,
                        window: _window,
                        now: now,
                        lowPercentThreshold: widget.settings.batteryAlertEnabled
                            ? widget.settings.batteryAlertLowPercent
                            : 0,
                        dischargeColor: cs.primary,
                        chargingColor: Colors.green.shade600,
                        projectionColor: Colors.orange.shade700,
                        alertLineColor: cs.error.withValues(alpha: 0.65),
                        gridColor: cs.outlineVariant.withValues(alpha: 0.5),
                        labelColor: cs.onSurfaceVariant,
                      ),
                      size: Size.infinite,
                    ),
            ),
            const SizedBox(height: 8),
            Wrap(
              spacing: 14,
              runSpacing: 4,
              children: [
                _LegendItem(color: cs.primary, label: '放電'),
                _LegendItem(color: Colors.green.shade600, label: '充電'),
                _LegendItem(
                  color: Colors.orange.shade700,
                  label: '電池切れ予想',
                  dashed: true,
                ),
                if (widget.settings.batteryAlertEnabled &&
                    widget.settings.batteryAlertLowPercent > 0)
                  _LegendItem(
                    color: cs.error.withValues(alpha: 0.75),
                    label: '通知 (${widget.settings.batteryAlertLowPercent}%)',
                    dashed: true,
                  ),
              ],
            ),
            const SizedBox(height: 16),
            if (widget.settings.batteryAlertEnabled)
              Text(
                'アラート設定: '
                '${widget.settings.batteryAlertLowPercent > 0 ? '${widget.settings.batteryAlertLowPercent}%以下' : '残量OFF'} / '
                '${widget.settings.batteryAlertRemainingHours > 0 ? '残り${widget.settings.batteryAlertRemainingHours}時間以内' : '残り時間OFF'}'
                '（設定画面で変更可能）',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              )
            else
              Text(
                'バッテリーアラート通知は現在 OFF です（設定画面でONにできます）',
                style: tt.bodySmall?.copyWith(color: cs.onSurfaceVariant),
              ),
            if (_statusMessage != null) ...[
              const SizedBox(height: 8),
              Text(_statusMessage!, style: tt.bodySmall),
            ],
            const SizedBox(height: 12),
            Row(
              children: [
                FilledButton.tonalIcon(
                  onPressed:
                      _refreshing || !widget.clip.isConnected ? null : _refreshNow,
                  icon: _refreshing
                      ? const SizedBox(
                          width: 16,
                          height: 16,
                          child: CircularProgressIndicator(strokeWidth: 2),
                        )
                      : const Icon(Icons.refresh),
                  label: const Text('最新状態を取得'),
                ),
                const Spacer(),
                TextButton(
                  onPressed: () => Navigator.of(context).pop(),
                  child: const Text('閉じる'),
                ),
              ],
            ),
          ],
        );
      },
    );
  }
}

class _LegendItem extends StatelessWidget {
  final Color color;
  final String label;
  final bool dashed;

  const _LegendItem({
    required this.color,
    required this.label,
    this.dashed = false,
  });

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: [
        Container(
          width: 14,
          height: 3,
          decoration: BoxDecoration(
            color: dashed ? null : color,
            border: dashed
                ? Border(bottom: BorderSide(color: color, width: 2))
                : null,
          ),
        ),
        const SizedBox(width: 4),
        Text(label, style: Theme.of(context).textTheme.labelSmall),
      ],
    );
  }
}

class _BatteryChartPainter extends CustomPainter {
  final List<BatterySample> samples;
  final BatteryPrediction prediction;
  final Duration window;
  final DateTime now;
  final int lowPercentThreshold;
  final Color dischargeColor;
  final Color chargingColor;
  final Color projectionColor;
  final Color alertLineColor;
  final Color gridColor;
  final Color labelColor;

  _BatteryChartPainter({
    required this.samples,
    required this.prediction,
    required this.window,
    required this.now,
    required this.lowPercentThreshold,
    required this.dischargeColor,
    required this.chargingColor,
    required this.projectionColor,
    required this.alertLineColor,
    required this.gridColor,
    required this.labelColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    const leftPad = 36.0;
    const rightPad = 8.0;
    const topPad = 6.0;
    const bottomPad = 22.0;

    final chartW = math.max(1.0, size.width - leftPad - rightPad);
    final chartH = math.max(1.0, size.height - topPad - bottomPad);

    final nowUtc = now.toUtc();
    final hasFuture =
        prediction.hasPrediction && prediction.estimatedEmptyAt != null;
    final futureWindow = hasFuture
        ? Duration(seconds: (window.inSeconds * 0.28).round())
        : Duration.zero;
    final startUtc = nowUtc.subtract(window);
    final endUtc = nowUtc.add(futureWindow);
    final totalSec = math.max(1, endUtc.difference(startUtc).inSeconds);

    double xOf(DateTime ts) {
      final sec = ts.toUtc().difference(startUtc).inSeconds;
      final t = (sec / totalSec).clamp(0.0, 1.0);
      return leftPad + t * chartW;
    }

    double yOf(double pct) {
      final t = (pct / 100.0).clamp(0.0, 1.0);
      return topPad + (1.0 - t) * chartH;
    }

    final gridPaint = Paint()
      ..color = gridColor
      ..strokeWidth = 1;
    for (final pct in const [0, 25, 50, 75, 100]) {
      final y = yOf(pct.toDouble());
      canvas.drawLine(Offset(leftPad, y), Offset(leftPad + chartW, y), gridPaint);
      if (pct == 0 || pct == 50 || pct == 100) {
        _drawText(
          canvas,
          '$pct%',
          Offset(0, y - 6),
          maxWidth: leftPad - 4,
          align: TextAlign.right,
        );
      }
    }

    if (hasFuture) {
      final nowX = xOf(nowUtc);
      _drawDashedLine(
        canvas,
        Offset(nowX, topPad),
        Offset(nowX, topPad + chartH),
        Paint()
          ..color = gridColor
          ..strokeWidth = 1,
      );
    }

    if (lowPercentThreshold > 0 && lowPercentThreshold < 100) {
      final ty = yOf(lowPercentThreshold.toDouble());
      _drawDashedLine(
        canvas,
        Offset(leftPad, ty),
        Offset(leftPad + chartW, ty),
        Paint()
          ..color = alertLineColor
          ..strokeWidth = 1.2,
      );
    }

    final dischargePaint = Paint()
      ..color = dischargeColor
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;
    final chargingPaint = Paint()
      ..color = chargingColor
      ..strokeWidth = 2.4
      ..strokeCap = StrokeCap.round
      ..style = PaintingStyle.stroke;

    for (var i = 1; i < samples.length; i++) {
      final prev = samples[i - 1];
      final curr = samples[i];
      if (curr.timestamp.difference(prev.timestamp) > const Duration(hours: 4)) {
        continue;
      }
      final p1 = Offset(xOf(prev.timestamp), yOf(prev.battery.toDouble()));
      final p2 = Offset(xOf(curr.timestamp), yOf(curr.battery.toDouble()));
      canvas.drawLine(
        p1,
        p2,
        (prev.charging || curr.charging) ? chargingPaint : dischargePaint,
      );
    }

    if (samples.length <= 45) {
      for (final s in samples) {
        final pt = Offset(xOf(s.timestamp), yOf(s.battery.toDouble()));
        canvas.drawCircle(
          pt,
          2.6,
          Paint()..color = s.charging ? chargingColor : dischargeColor,
        );
      }
    }

    if (hasFuture && prediction.latest != null) {
      final latest = prediction.latest!;
      final startPt = Offset(
        xOf(latest.timestamp),
        yOf(latest.battery.toDouble()),
      );
      final emptyUtc = prediction.estimatedEmptyAt!.toUtc();
      Offset endPt;
      if (!emptyUtc.isAfter(endUtc)) {
        endPt = Offset(xOf(emptyUtc), yOf(0));
      } else {
        final rate = prediction.drainRatePerHour!;
        final hrsToEdge =
            endUtc.difference(latest.timestamp.toUtc()).inSeconds / 3600.0;
        final pctAtEdge = (latest.battery - rate * hrsToEdge).clamp(0.0, 100.0);
        endPt = Offset(leftPad + chartW, yOf(pctAtEdge));
      }
      _drawDashedLine(
        canvas,
        startPt,
        endPt,
        Paint()
          ..color = projectionColor
          ..strokeWidth = 2.0
          ..strokeCap = StrokeCap.round,
        dash: 5,
        gap: 4,
      );
      canvas.drawCircle(startPt, 4.2, Paint()..color = dischargeColor);
    } else if (samples.isNotEmpty) {
      final last = samples.last;
      final pt = Offset(xOf(last.timestamp), yOf(last.battery.toDouble()));
      canvas.drawCircle(
        pt,
        4.2,
        Paint()..color = last.charging ? chargingColor : dischargeColor,
      );
    }

    final startLabel = window.inDays >= 2
        ? '-${window.inDays}日'
        : '-${window.inHours}時間';
    _drawText(
      canvas,
      startLabel,
      Offset(leftPad, topPad + chartH + 5),
      maxWidth: 64,
    );
    if (hasFuture) {
      final nowX = xOf(nowUtc);
      _drawText(
        canvas,
        '現在',
        Offset(nowX - 18, topPad + chartH + 5),
        maxWidth: 36,
        align: TextAlign.center,
      );
      final futureHours = math.max(1, (futureWindow.inMinutes / 60.0).round());
      final futureLabel = futureHours >= 24
          ? '+${(futureHours / 24).round()}日'
          : '+$futureHours時間';
      _drawText(
        canvas,
        futureLabel,
        Offset(leftPad + chartW - 56, topPad + chartH + 5),
        maxWidth: 56,
        align: TextAlign.right,
      );
    } else {
      _drawText(
        canvas,
        '現在',
        Offset(leftPad + chartW - 40, topPad + chartH + 5),
        maxWidth: 40,
        align: TextAlign.right,
      );
    }
  }

  void _drawDashedLine(
    Canvas canvas,
    Offset start,
    Offset end,
    Paint paint, {
    double dash = 4,
    double gap = 4,
  }) {
    final dx = end.dx - start.dx;
    final dy = end.dy - start.dy;
    final dist = math.sqrt(dx * dx + dy * dy);
    if (dist <= 0.1) return;
    final ux = dx / dist;
    final uy = dy / dist;
    var cur = 0.0;
    while (cur < dist) {
      final next = math.min(cur + dash, dist);
      canvas.drawLine(
        Offset(start.dx + ux * cur, start.dy + uy * cur),
        Offset(start.dx + ux * next, start.dy + uy * next),
        paint,
      );
      cur += dash + gap;
    }
  }

  void _drawText(
    Canvas canvas,
    String text,
    Offset offset, {
    required double maxWidth,
    TextAlign align = TextAlign.left,
  }) {
    final tp = TextPainter(
      text: TextSpan(
        text: text,
        style: TextStyle(color: labelColor, fontSize: 10),
      ),
      textAlign: align,
      textDirection: TextDirection.ltr,
    )..layout(minWidth: maxWidth, maxWidth: maxWidth);
    tp.paint(canvas, offset);
  }

  @override
  bool shouldRepaint(covariant _BatteryChartPainter oldDelegate) => true;
}
