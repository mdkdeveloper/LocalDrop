import 'package:flutter_test/flutter_test.dart';
import 'package:localdrop/ui/device_icon.dart';
import 'package:localdrop/ui/device_icons.g.dart';
import 'package:material_ui/material_ui.dart';

void main() {
  test('logos by platform', () {
    expect(DeviceIcon.logoFor('ios'), 'apple');
    expect(DeviceIcon.logoFor('macos'), 'apple');
    expect(DeviceIcon.logoFor('android'), 'android');
    expect(DeviceIcon.logoFor('windows'), 'windows');
    expect(DeviceIcon.logoFor('linux'), 'linux');
    expect(DeviceIcon.logoFor('linux:steamos'), 'steamos');
    expect(DeviceIcon.logoFor('linux:linuxmint'), 'mint');
    expect(DeviceIcon.logoFor('linux:gentoo'), 'linux');
    expect(DeviceIcon.logoFor('fuchsia'), isNull);
    expect(DeviceIcon.logoFor(''), isNull);
  });

  test('shapes by form factor, else by platform', () {
    expect(DeviceIcon.shapeFor('tablet', 'android'), 'tablet');
    expect(DeviceIcon.shapeFor('laptop', ''), 'laptop');
    expect(DeviceIcon.shapeFor('', 'ios'), 'phone');
    expect(DeviceIcon.shapeFor('', 'linux:arch'), 'desktop');
    expect(DeviceIcon.shapeFor('', 'fuchsia'), isNull);
    expect(DeviceIcon.shapeFor('watch', ''), isNull);
  });

  testWidgets('every shape and logo paints', (tester) async {
    for (final shape in deviceShapes.keys) {
      for (final logo in ['', 'ios', 'android', 'windows', 'linux:omarchy']) {
        await tester.pumpWidget(
          Center(
            child: DeviceIcon(
              platform: logo,
              formFactor: shape,
              size: 32,
              color: const Color(0xFF000000),
              fallback: Icons.laptop,
            ),
          ),
        );
        expect(tester.takeException(), isNull);
        expect(find.byType(CustomPaint), findsWidgets);
      }
    }
    expect(deviceLogos.length, 11);
  });

  testWidgets('unknown device keeps the plain icon', (tester) async {
    await tester.pumpWidget(
      const Directionality(
        textDirection: TextDirection.ltr,
        child: DeviceIcon(
          platform: 'fuchsia',
          formFactor: '',
          size: 24,
          color: Color(0xFF000000),
          fallback: Icons.laptop,
        ),
      ),
    );
    expect(find.byIcon(Icons.laptop), findsOneWidget);
  });
}
