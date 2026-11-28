import 'dart:math' as math;

import 'package:material_ui/material_ui.dart';
import 'package:wetar/features/personalization/presentation/theme/wetar_tokens.dart';

/// Compact 3-bar equalizer badge indicating the currently loaded / playing track.
/// Animates smoothly when [isPlaying] is true and pauses cleanly when false.
class WetarPlayingBarsIndicator extends StatefulWidget {
  const WetarPlayingBarsIndicator({
    super.key,
    required this.isPlaying,
    this.color,
    this.size = 16,
  });

  final bool isPlaying;
  final Color? color;
  final double size;

  @override
  State<WetarPlayingBarsIndicator> createState() =>
      _WetarPlayingBarsIndicatorState();
}

class _WetarPlayingBarsIndicatorState extends State<WetarPlayingBarsIndicator>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 900),
    );
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  void _syncTicker(BuildContext context) {
    final tokens = context.wetarTokens;
    final tickerEnabled = TickerMode.valuesOf(context).enabled;
    final shouldAnimate =
        widget.isPlaying && tickerEnabled && !tokens.isLiteMode;
    if (shouldAnimate && !_controller.isAnimating) {
      _controller.repeat();
    } else if (!shouldAnimate && _controller.isAnimating) {
      _controller.stop();
    }
  }

  @override
  Widget build(BuildContext context) {
    _syncTicker(context);
    final tokens = context.wetarTokens;
    final barColor = widget.color ?? tokens.accentInk;

    return SizedBox(
      width: widget.size,
      height: widget.size,
      child: AnimatedBuilder(
        animation: _controller,
        builder: (context, _) {
          return CustomPaint(
            painter: _PlayingBarsPainter(
              progress: _controller.value,
              isPlaying: widget.isPlaying && !tokens.isLiteMode,
              color: barColor,
            ),
          );
        },
      ),
    );
  }
}

class _PlayingBarsPainter extends CustomPainter {
  const _PlayingBarsPainter({
    required this.progress,
    required this.isPlaying,
    required this.color,
  });

  final double progress;
  final bool isPlaying;
  final Color color;

  static const List<double> _pausedFractions = <double>[0.45, 0.85, 0.58];
  static const List<double> _phaseOffsets = <double>[0.0, 2.1, 4.2];

  @override
  void paint(Canvas canvas, Size size) {
    final barWidth = (size.width * 0.22).clamp(2.0, 4.0);
    final totalBarsWidth = barWidth * 3;
    final gap = (size.width - totalBarsWidth) / 2;
    final paint = Paint()..color = color;

    for (var i = 0; i < 3; i++) {
      final fraction = isPlaying
          ? 0.28 +
                0.70 *
                    (0.5 +
                        0.5 *
                            math.sin(progress * math.pi * 2 + _phaseOffsets[i]))
          : _pausedFractions[i];
      final barHeight = (size.height * fraction).clamp(3.0, size.height);
      final left = i * (barWidth + gap);
      final rect = RRect.fromRectAndRadius(
        Rect.fromLTWH(left, size.height - barHeight, barWidth, barHeight),
        Radius.circular(barWidth / 2),
      );
      canvas.drawRRect(rect, paint);
    }
  }

  @override
  bool shouldRepaint(_PlayingBarsPainter oldDelegate) =>
      oldDelegate.progress != progress ||
      oldDelegate.isPlaying != isPlaying ||
      oldDelegate.color != color;
}
