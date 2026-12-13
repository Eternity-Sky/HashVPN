import 'dart:math';

import 'package:flutter/material.dart';

/// One-shot confetti burst overlay. Call [showConfetti] — pieces fall
/// from the top of the screen for ~2s, then the overlay removes itself.
/// Non-interactive (IgnorePointer), safe to fire before navigation.
void showConfetti(BuildContext context) {
  final overlay = Overlay.maybeOf(context);
  if (overlay == null) return;
  late OverlayEntry entry;
  entry = OverlayEntry(
    builder: (_) => _ConfettiOverlay(
      onDone: () {
        entry.remove();
      },
    ),
  );
  overlay.insert(entry);
}

class _ConfettiOverlay extends StatefulWidget {
  const _ConfettiOverlay({this.onDone});

  final VoidCallback? onDone;

  @override
  State<_ConfettiOverlay> createState() => _ConfettiOverlayState();
}

class _ConfettiOverlayState extends State<_ConfettiOverlay>
    with SingleTickerProviderStateMixin {
  static const _duration = Duration(milliseconds: 2200);
  static const _count = 140;

  late final AnimationController _ctrl;
  late final List<_Piece> _pieces;
  final _rand = Random();

  @override
  void initState() {
    super.initState();
    _ctrl = AnimationController(vsync: this, duration: _duration)
      ..addStatusListener((s) {
        if (s == AnimationStatus.completed) widget.onDone?.call();
      })
      ..forward();
    _pieces = List.generate(_count, (_) => _Piece.random(_rand));
  }

  @override
  void dispose() {
    _ctrl.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return IgnorePointer(
      child: AnimatedBuilder(
        animation: _ctrl,
        builder: (_, __) => CustomPaint(
          painter: _ConfettiPainter(_ctrl.value, _pieces),
          size: Size.infinite,
        ),
      ),
    );
  }
}

class _Piece {
  _Piece.random(Random r)
      : x = r.nextDouble(),
        delay = r.nextDouble() * 0.35,
        fallSpeed = 0.9 + r.nextDouble() * 0.7,
        swayAmp = 0.02 + r.nextDouble() * 0.06,
        swayFreq = 2 + r.nextDouble() * 4,
        swayPhase = r.nextDouble() * 2 * pi,
        width = 4 + r.nextDouble() * 5,
        height = 7 + r.nextDouble() * 8,
        rotationSpeed = (r.nextDouble() - 0.5) * 8,
        rotation0 = r.nextDouble() * 2 * pi,
        color = _palette[r.nextInt(_palette.length)];

  static const _palette = [
    Color(0xFFE53935), // red
    Color(0xFFFB8C00), // orange
    Color(0xFFFDD835), // yellow
    Color(0xFF43A047), // green
    Color(0xFF1E88E5), // blue
    Color(0xFF8E24AA), // purple
    Color(0xFFEC407A), // pink
  ];

  final double x; // normalized 0..1 start column
  final double delay; // staggered start 0..0.35
  final double fallSpeed;
  final double swayAmp;
  final double swayFreq;
  final double swayPhase;
  final double width;
  final double height;
  final double rotationSpeed;
  final double rotation0;
  final Color color;
}

class _ConfettiPainter extends CustomPainter {
  _ConfettiPainter(this.progress, this.pieces);

  final double progress;
  final List<_Piece> pieces;

  @override
  void paint(Canvas canvas, Size size) {
    final paint = Paint()..style = PaintingStyle.fill;
    for (final p in pieces) {
      // Staggered start, then a normalized 0..1 fall.
      final t = ((progress - p.delay) / (1 - p.delay)).clamp(0.0, 1.0);
      if (t <= 0) continue;
      final y = -24 + (size.height + 48) * t * p.fallSpeed;
      final x = p.x * size.width +
          sin(t * p.swayFreq * pi + p.swayPhase) * size.width * p.swayAmp;
      final rot = p.rotation0 + t * p.rotationSpeed;
      final alpha = t > 0.75 ? (1 - t) / 0.25 : 1.0;

      canvas.save();
      canvas.translate(x, y);
      canvas.rotate(rot);
      paint.color = p.color.withValues(alpha: alpha);
      canvas.drawRect(
        Rect.fromCenter(
            center: Offset.zero, width: p.width, height: p.height),
        paint,
      );
      canvas.restore();
    }
  }

  @override
  bool shouldRepaint(_ConfettiPainter old) =>
      old.progress != progress;
}
