import 'dart:math' as math;

import 'package:flutter/material.dart';

/// Interactive waveform trim bar supporting audio selection up to 60 seconds,
/// draggable start/end handles, draggable selection window, tap-to-center, and live playhead.
class AudioWaveformTrimBar extends StatefulWidget {
  final List<int> waveform;
  final int totalDurationMs;
  final int startMs;
  final int endMs;
  final int minDurationMs;
  final int maxDurationMs;
  final int? playheadMs;
  final ValueChanged<(int startMs, int endMs)> onChanged;
  final VoidCallback? onChangeStart;
  final VoidCallback? onChangeEnd;

  const AudioWaveformTrimBar({
    super.key,
    required this.waveform,
    required this.totalDurationMs,
    required this.startMs,
    required this.endMs,
    required this.onChanged,
    this.minDurationMs = 100,
    this.maxDurationMs = 60000,
    this.playheadMs,
    this.onChangeStart,
    this.onChangeEnd,
  });

  @override
  State<AudioWaveformTrimBar> createState() => _AudioWaveformTrimBarState();
}

enum _DragMode { none, startHandle, endHandle, window }

class _AudioWaveformTrimBarState extends State<AudioWaveformTrimBar> {
  static const double _handleWidth = 18.0;
  static const double _barHeight = 68.0;

  _DragMode _dragMode = _DragMode.none;
  double _dragAnchorX = 0;
  int _dragInitStartMs = 0;
  int _dragInitEndMs = 0;

  int get _safeTotal => math.max(1, widget.totalDurationMs);

  double _msToX(int ms, double trackWidth) {
    return _handleWidth + (ms / _safeTotal).clamp(0.0, 1.0) * trackWidth;
  }

  int _xToMs(double x, double trackWidth) {
    final frac = ((x - _handleWidth) / math.max(1.0, trackWidth)).clamp(0.0, 1.0);
    return (frac * _safeTotal).round();
  }

  void _onDragStart(DragStartDetails details, double trackWidth) {
    final x = details.localPosition.dx;
    final startX = _msToX(widget.startMs, trackWidth);
    final endX = _msToX(widget.endMs, trackWidth);

    final distStart = (x - (startX - _handleWidth / 2)).abs();
    final distEnd = (x - (endX + _handleWidth / 2)).abs();

    if (distStart <= 24 && distStart <= distEnd) {
      _dragMode = _DragMode.startHandle;
    } else if (distEnd <= 24) {
      _dragMode = _DragMode.endHandle;
    } else if (x >= startX && x <= endX) {
      _dragMode = _DragMode.window;
    } else {
      // Tap/drag outside window centers the window at the touched point
      _dragMode = _DragMode.window;
      final centerMs = _xToMs(x, trackWidth);
      final span = (widget.endMs - widget.startMs).clamp(widget.minDurationMs, widget.maxDurationMs).toInt();
      final newStart = (centerMs - span ~/ 2).clamp(0, math.max(0, _safeTotal - span)).toInt();
      widget.onChanged((newStart, math.min(_safeTotal, newStart + span)));
    }

    _dragAnchorX = x;
    _dragInitStartMs = widget.startMs;
    _dragInitEndMs = widget.endMs;
    widget.onChangeStart?.call();
  }

  void _onDragUpdate(DragUpdateDetails details, double trackWidth) {
    if (_dragMode == _DragMode.none) return;
    final dx = details.localPosition.dx - _dragAnchorX;
    final deltaMs = ((dx / math.max(1.0, trackWidth)) * _safeTotal).round();

    int newStart = _dragInitStartMs;
    int newEnd = _dragInitEndMs;
    final maxSpan = math.min(widget.maxDurationMs, _safeTotal);
    final minSpan = math.min(widget.minDurationMs, _safeTotal);

    switch (_dragMode) {
      case _DragMode.startHandle:
        newStart = (_dragInitStartMs + deltaMs).clamp(0, newEnd - minSpan).toInt();
        if (newEnd - newStart > maxSpan) {
          newStart = newEnd - maxSpan;
        }
      case _DragMode.endHandle:
        newEnd = (_dragInitEndMs + deltaMs).clamp(newStart + minSpan, _safeTotal).toInt();
        if (newEnd - newStart > maxSpan) {
          newEnd = newStart + maxSpan;
        }
      case _DragMode.window:
        final span = (_dragInitEndMs - _dragInitStartMs).clamp(minSpan, maxSpan).toInt();
        newStart = (_dragInitStartMs + deltaMs).clamp(0, math.max(0, _safeTotal - span)).toInt();
        newEnd = math.min(_safeTotal, newStart + span);
      case _DragMode.none:
        return;
    }

    if (newStart != widget.startMs || newEnd != widget.endMs) {
      widget.onChanged((newStart, newEnd));
    }
  }

  void _onDragEnd() {
    if (_dragMode != _DragMode.none) {
      _dragMode = _DragMode.none;
      widget.onChangeEnd?.call();
    }
  }

  @override
  Widget build(BuildContext context) {
    final scheme = Theme.of(context).colorScheme;
    return LayoutBuilder(
      builder: (context, constraints) {
        final totalWidth = constraints.maxWidth;
        final trackWidth = math.max(1.0, totalWidth - _handleWidth * 2);
        return GestureDetector(
          behavior: HitTestBehavior.opaque,
          onHorizontalDragStart: (d) => _onDragStart(d, trackWidth),
          onHorizontalDragUpdate: (d) => _onDragUpdate(d, trackWidth),
          onHorizontalDragEnd: (_) => _onDragEnd(),
          onHorizontalDragCancel: _onDragEnd,
          onTapDown: (d) {
            final centerMs = _xToMs(d.localPosition.dx, trackWidth);
            final span = (widget.endMs - widget.startMs)
                .clamp(math.min(widget.minDurationMs, _safeTotal), math.min(widget.maxDurationMs, _safeTotal))
                .toInt();
            final newStart = (centerMs - span ~/ 2).clamp(0, math.max(0, _safeTotal - span)).toInt();
            widget.onChanged((newStart, math.min(_safeTotal, newStart + span)));
            widget.onChangeEnd?.call();
          },
          child: SizedBox(
            height: _barHeight,
            width: totalWidth,
            child: CustomPaint(
              painter: _WaveformTrimPainter(
                waveform: widget.waveform,
                startFraction: (widget.startMs / _safeTotal).clamp(0.0, 1.0),
                endFraction: (widget.endMs / _safeTotal).clamp(0.0, 1.0),
                playheadFraction: widget.playheadMs == null
                    ? null
                    : (widget.playheadMs! / _safeTotal).clamp(0.0, 1.0),
                handleWidth: _handleWidth,
                activeBarColor: scheme.primary,
                inactiveBarColor: scheme.onSurfaceVariant.withAlpha(80),
                selectionFillColor: scheme.primary.withAlpha(36),
                handleColor: scheme.primary,
                handleGripColor: scheme.onPrimary,
                playheadColor: scheme.tertiary,
                trackBgColor: scheme.surfaceContainerHighest,
              ),
            ),
          ),
        );
      },
    );
  }
}

class _WaveformTrimPainter extends CustomPainter {
  final List<int> waveform;
  final double startFraction;
  final double endFraction;
  final double? playheadFraction;
  final double handleWidth;
  final Color activeBarColor;
  final Color inactiveBarColor;
  final Color selectionFillColor;
  final Color handleColor;
  final Color handleGripColor;
  final Color playheadColor;
  final Color trackBgColor;

  _WaveformTrimPainter({
    required this.waveform,
    required this.startFraction,
    required this.endFraction,
    required this.playheadFraction,
    required this.handleWidth,
    required this.activeBarColor,
    required this.inactiveBarColor,
    required this.selectionFillColor,
    required this.handleColor,
    required this.handleGripColor,
    required this.playheadColor,
    required this.trackBgColor,
  });

  @override
  void paint(Canvas canvas, Size size) {
    final trackLeft = handleWidth;
    final trackWidth = math.max(1.0, size.width - handleWidth * 2);
    final trackRect = RRect.fromRectAndRadius(
      Rect.fromLTWH(trackLeft, 2, trackWidth, size.height - 4),
      const Radius.circular(10),
    );
    canvas.drawRRect(trackRect, Paint()..color = trackBgColor);

    final selLeft = trackLeft + startFraction * trackWidth;
    final selRight = trackLeft + endFraction * trackWidth;

    // Selection fill
    canvas.drawRect(
      Rect.fromLTRB(selLeft, 2, selRight, size.height - 2),
      Paint()..color = selectionFillColor,
    );

    // Waveform bars
    final bars = waveform.isEmpty ? List.filled(64, 18) : waveform;
    final barStep = trackWidth / bars.length;
    final barWidth = math.max(1.5, barStep * 0.65);
    final centerY = size.height / 2;
    final maxHalfH = (size.height - 16) / 2;

    final activePaint = Paint()
      ..color = activeBarColor
      ..strokeCap = StrokeCap.round
      ..strokeWidth = barWidth;
    final inactivePaint = Paint()
      ..color = inactiveBarColor
      ..strokeCap = StrokeCap.round
      ..strokeWidth = barWidth;

    for (int i = 0; i < bars.length; i++) {
      final frac = (i + 0.5) / bars.length;
      final x = trackLeft + frac * trackWidth;
      final amp = (bars[i].clamp(0, 100) / 100.0);
      final halfH = math.max(3.0, amp * maxHalfH);
      final isInside = frac >= startFraction && frac <= endFraction;
      canvas.drawLine(
        Offset(x, centerY - halfH),
        Offset(x, centerY + halfH),
        isInside ? activePaint : inactivePaint,
      );
    }

    // Playhead
    if (playheadFraction != null) {
      final px = trackLeft + playheadFraction! * trackWidth;
      canvas.drawLine(
        Offset(px, 4),
        Offset(px, size.height - 4),
        Paint()
          ..color = playheadColor
          ..strokeWidth = 2.5
          ..strokeCap = StrokeCap.round,
      );
    }

    // Selection top/bottom borders
    final borderPaint = Paint()
      ..color = handleColor
      ..strokeWidth = 2.5;
    canvas.drawLine(Offset(selLeft, 2), Offset(selRight, 2), borderPaint);
    canvas.drawLine(Offset(selLeft, size.height - 2), Offset(selRight, size.height - 2), borderPaint);

    // Left & right handles
    _drawHandle(canvas, Rect.fromLTWH(selLeft - handleWidth, 0, handleWidth, size.height), leftSide: true);
    _drawHandle(canvas, Rect.fromLTWH(selRight, 0, handleWidth, size.height), leftSide: false);
  }

  void _drawHandle(Canvas canvas, Rect rect, {required bool leftSide}) {
    final radius = const Radius.circular(8);
    final rrect = RRect.fromRectAndCorners(
      rect,
      topLeft: leftSide ? radius : Radius.zero,
      bottomLeft: leftSide ? radius : Radius.zero,
      topRight: leftSide ? Radius.zero : radius,
      bottomRight: leftSide ? Radius.zero : radius,
    );
    canvas.drawRRect(rrect, Paint()..color = handleColor);

    final cx = rect.center.dx;
    final gripPaint = Paint()
      ..color = handleGripColor
      ..strokeWidth = 2
      ..strokeCap = StrokeCap.round;
    canvas.drawLine(Offset(cx, rect.center.dy - 10), Offset(cx, rect.center.dy + 10), gripPaint);
  }

  @override
  bool shouldRepaint(covariant _WaveformTrimPainter oldDelegate) {
    return oldDelegate.waveform != waveform ||
        oldDelegate.startFraction != startFraction ||
        oldDelegate.endFraction != endFraction ||
        oldDelegate.playheadFraction != playheadFraction ||
        oldDelegate.activeBarColor != activeBarColor;
  }
}
