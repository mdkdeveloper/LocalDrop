import 'package:material_ui/material_ui.dart';

import 'device_icons.g.dart';

/// The device icon put together from two parts: the shape from the form factor
/// (phone, tablet, laptop, desktop) and the platform logo drawn into its screen.
/// The parts come from design/tools/device_icons.py (FigCraft page "Device icons").
class DeviceIcon extends StatelessWidget {
  const DeviceIcon({
    super.key,
    required this.platform,
    required this.formFactor,
    required this.size,
    required this.color,
    required this.fallback,
  });

  final String platform;
  final String formFactor;
  final double size;
  final Color color;

  /// Shown when neither the shape nor the platform is known.
  final IconData fallback;

  /// The logo for a platform string (`windows`, `linux:ubuntu`, …), or null.
  static String? logoFor(String platform) {
    final p = platform.toLowerCase();
    if (p.startsWith('linux')) {
      final distro = p.startsWith('linux:') ? p.substring(6) : '';
      return _distros[distro] ?? 'linux';
    }
    return switch (p) {
      'ios' || 'ipados' || 'macos' => 'apple',
      'android' => 'android',
      'windows' => 'windows',
      _ => null,
    };
  }

  /// Distribution ids (os-release `ID`) that have their own logo.
  static const _distros = {
    'steamos': 'steamos',
    'ubuntu': 'ubuntu',
    'arch': 'arch',
    'omarchy': 'omarchy',
    'fedora': 'fedora',
    'debian': 'debian',
    'linuxmint': 'mint',
  };

  /// The shape: the form factor when known, else what the platform usually is.
  static String? shapeFor(String formFactor, String platform) {
    if (deviceShapes.containsKey(formFactor)) return formFactor;
    return switch (logoFor(platform)) {
      null => null,
      'android' => 'phone',
      _ when platform == 'ios' || platform == 'ipados' => 'phone',
      _ => 'desktop',
    };
  }

  @override
  Widget build(BuildContext context) {
    final shape = shapeFor(formFactor, platform);
    if (shape == null) return Icon(fallback, size: size, color: color);
    return CustomPaint(
      size: Size.square(size),
      painter: _DeviceIconPainter(shape, logoFor(platform), color),
    );
  }
}

class _DeviceIconPainter extends CustomPainter {
  _DeviceIconPainter(this.shape, this.logo, this.color);

  final String shape;
  final String? logo;
  final Color color;

  @override
  void paint(Canvas canvas, Size size) {
    final (outline, cx, cy, logoSize) = deviceShapes[shape]!;
    canvas.save();
    canvas.scale(size.width / 24);
    canvas.drawPath(
      _parse(outline),
      Paint()
        ..color = color
        ..style = PaintingStyle.stroke
        ..strokeWidth = deviceIconStroke
        ..strokeCap = StrokeCap.round
        ..strokeJoin = StrokeJoin.round,
    );
    final layers = deviceLogos[logo];
    if (layers != null) {
      final half = logoSize / 2;
      // Holes are cleared from the logo only, inside its own layer.
      canvas.saveLayer(
        Rect.fromLTRB(
          cx - half - 1,
          cy - half - 1,
          cx + half + 1,
          cy + half + 1,
        ),
        Paint(),
      );
      canvas.translate(cx - half, cy - half);
      canvas.scale(logoSize / 24);
      final fill = Paint()..color = color;
      final cut = Paint()..blendMode = BlendMode.clear;
      for (final (isCut, d) in layers) {
        canvas.drawPath(_parse(d), isCut ? cut : fill);
      }
      canvas.restore();
    }
    canvas.restore();
  }

  @override
  bool shouldRepaint(_DeviceIconPainter old) =>
      old.shape != shape || old.logo != logo || old.color != color;
}

final _paths = <String, Path>{};

/// Parses the generated paths: absolute M, L, C and Z only.
Path _parse(String d) => _paths.putIfAbsent(d, () {
  final path = Path();
  final tokens = d.split(' ');
  var i = 0;
  double n() => double.parse(tokens[i++]);
  while (i < tokens.length) {
    final t = tokens[i];
    final cmd = t[0];
    // A command letter is glued to its first number ("M12.5").
    tokens[i] = t.substring(1);
    if (tokens[i].isEmpty) i++;
    switch (cmd) {
      case 'M':
        path.moveTo(n(), n());
      case 'L':
        path.lineTo(n(), n());
      case 'C':
        path.cubicTo(n(), n(), n(), n(), n(), n());
      case 'Z':
        path.close();
      default:
        throw FormatException('device icon path: $cmd');
    }
  }
  return path;
});
