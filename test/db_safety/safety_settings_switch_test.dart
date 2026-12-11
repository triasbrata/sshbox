import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/db/safety/safety_prefs.dart';
import 'package:sshbox/src/system_fonts.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/termul/components.dart';

final track = find.descendant(
  of: find.byType(TuiSwitch),
  matching: find.byType(AnimatedContainer),
);

Future<void> open(WidgetTester t) async {
  await t.binding.setSurfaceSize(const Size(1000, 900));
  addTearDown(() => t.binding.setSurfaceSize(null));
  await t.pumpWidget(
    const MaterialApp(home: SettingsPage(initialSection: 'database')),
  );
  // the saved value is read from the (real) preferences
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await t.pumpAndSettle();
}

/// The saved value, once the write started from the page has landed.
Future<bool?> saved(WidgetTester t) async {
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await t.pump();
  await t.runAsync(
    () => Future<void>.delayed(const Duration(milliseconds: 50)),
  );
  await t.pump();
  return t.runAsync(DbSafetyPrefs.biometricsEnabled);
}

void main() {
  final realFonts = systemFonts;
  setUp(() => systemFonts = () async => null);
  tearDown(() => systemFonts = realFonts);

  testWidgets('Settings › Database has the biometrics switch, on by default', (
    t,
  ) async {
    SharedPreferences.setMockInitialValues({});
    await open(t);
    expect(find.text('Biometrics for safe mode'), findsWidgets);
    expect(t.widget<TuiSwitch>(find.byType(TuiSwitch)).value, isTrue);
    expect(await saved(t), isTrue);
  });

  testWidgets('turning it off is saved, and back on', (t) async {
    SharedPreferences.setMockInitialValues({});
    await open(t);
    await t.tap(track);
    await t.pumpAndSettle();
    expect(t.widget<TuiSwitch>(find.byType(TuiSwitch)).value, isFalse);
    expect(await saved(t), isFalse);
    await t.tap(track);
    await t.pumpAndSettle();
    expect(t.widget<TuiSwitch>(find.byType(TuiSwitch)).value, isTrue);
  });

  testWidgets('a saved off shows off when Settings opens', (t) async {
    SharedPreferences.setMockInitialValues({
      DbSafetyPrefs.biometricsKey: false,
    });
    await open(t);
    expect(t.widget<TuiSwitch>(find.byType(TuiSwitch)).value, isFalse);
  });
}
