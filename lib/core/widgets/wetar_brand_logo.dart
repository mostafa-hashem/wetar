import 'package:material_ui/material_ui.dart';

/// Alias for [WetarBrandLogo] under the Dandan brand identity.
typedef DandanBrandLogo = WetarBrandLogo;

/// Dandan's emblem combines a sculpted beamed double musical note with a warm sound ripple.
class WetarBrandLogo extends StatelessWidget {
  const WetarBrandLogo({
    super.key,
    this.size = 64,
    this.showTileBackground = true,
  });

  final double size;
  final bool showTileBackground;

  @override
  Widget build(BuildContext context) {
    final useLightMark =
        showTileBackground || Theme.of(context).brightness == Brightness.dark;

    return Semantics(
      label: 'Dandan logo',
      image: true,
      child: SizedBox.square(
        dimension: size,
        child: CustomPaint(
          painter: _WetarLogoPainter(
            showTileBackground: showTileBackground,
            useLightMark: useLightMark,
          ),
        ),
      ),
    );
  }
}

class _WetarLogoPainter extends CustomPainter {
  const _WetarLogoPainter({
    required this.showTileBackground,
    required this.useLightMark,
  });

  final bool showTileBackground;
  final bool useLightMark;

  static const _bgStart = Color(0xFFE53924);
  static const _bgMid = Color(0xFFF2542D);
  static const _bgEnd = Color(0xFFFF7F3F);
  static const _warmWhite = Color(0xFFFFF9F2);
  static const _vermilionInk = Color(0xFFE54422);

  static const _bgShaderRect = Rect.fromLTWH(0, 0, 100, 100);
  static const _bgGradient = LinearGradient(
    begin: Alignment(-0.6, -1.0),
    end: Alignment(0.6, 1.0),
    colors: <Color>[_bgStart, _bgMid, _bgEnd],
    stops: <double>[0.0, 0.48, 1.0],
  );

  // Match the paths in docs/branding/dandan_logo.svg.
  static final _note = Path()
    ..moveTo(32.2, 31.8)
    ..cubicTo(32.2, 28.0, 34.6, 25.5, 38.4, 24.7)
    ..lineTo(60.8, 20.0)
    ..cubicTo(65.2, 19.1, 67.8, 21.8, 67.8, 26.2)
    ..lineTo(67.8, 59.5)
    ..cubicTo(67.8, 66.2, 61.6, 71.5, 53.8, 71.5)
    ..cubicTo(47.6, 71.5, 43.4, 67.8, 43.4, 62.5)
    ..cubicTo(43.4, 57.0, 48.6, 52.8, 55.2, 52.8)
    ..cubicTo(57.7, 52.8, 59.6, 53.3, 61.0, 54.2)
    ..lineTo(61.0, 36.8)
    ..cubicTo(61.0, 35.0, 59.8, 34.0, 58.0, 34.4)
    ..lineTo(41.8, 37.8)
    ..cubicTo(40.0, 38.2, 39.0, 39.4, 39.0, 41.2)
    ..lineTo(39.0, 66.5)
    ..cubicTo(39.0, 73.2, 32.8, 78.5, 25.0, 78.5)
    ..cubicTo(18.8, 78.5, 14.6, 74.8, 14.6, 69.5)
    ..cubicTo(14.6, 64.0, 19.8, 59.8, 26.4, 59.8)
    ..cubicTo(28.9, 59.8, 30.8, 60.3, 32.2, 61.2)
    ..close();

  static final _ripple = Path()
    ..moveTo(75.8, 34.2)
    ..cubicTo(76.7, 33.1, 78.3, 32.9, 79.4, 33.8)
    ..cubicTo(83.8, 37.6, 86.3, 43.3, 86.3, 49.6)
    ..cubicTo(86.3, 55.9, 83.8, 61.6, 79.4, 65.4)
    ..cubicTo(78.3, 66.3, 76.7, 66.1, 75.8, 65.0)
    ..cubicTo(74.9, 63.9, 75.1, 62.3, 76.2, 61.3)
    ..cubicTo(79.5, 58.4, 81.4, 54.2, 81.4, 49.6)
    ..cubicTo(81.4, 45.0, 79.5, 40.8, 76.2, 37.9)
    ..cubicTo(75.1, 36.9, 74.9, 35.3, 75.8, 34.2)
    ..close();

  @override
  void paint(Canvas canvas, Size size) {
    final side = size.shortestSide;
    canvas.save();
    canvas.translate((size.width - side) / 2, (size.height - side) / 2);
    canvas.scale(side / 100);

    if (showTileBackground) {
      canvas.drawRRect(
        RRect.fromLTRBR(0, 0, 100, 100, const Radius.circular(23)),
        Paint()..shader = _bgGradient.createShader(_bgShaderRect),
      );
    }

    final markPaint = Paint()
      ..color = useLightMark ? _warmWhite : _vermilionInk;
    canvas.drawPath(_note, markPaint);
    canvas.drawPath(_ripple, markPaint);
    canvas.restore();
  }

  @override
  bool shouldRepaint(covariant _WetarLogoPainter oldDelegate) =>
      oldDelegate.showTileBackground != showTileBackground ||
      oldDelegate.useLightMark != useLightMark;
}
