import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/notifications/notification_gateway.dart';
import 'package:sshbox/src/security/app_lock.dart';
import 'package:sshbox/src/security/pin_hasher.dart';
import 'package:sshbox/src/ui/lock_screen.dart';
import 'package:sshbox/src/ui/security_settings.dart';
import 'package:sshbox/src/ui/terminal_schemes.dart';
import 'package:sshbox/src/ui/toast.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'app_lock_test.dart' show FakeBiometrics, FakeWindow;

const _cheap = PinHasher(iterations: 20, inIsolate: false);

/// The app's own wiring: the gate in MaterialApp's builder, above the
/// navigator, over a page that counts taps and takes text.
class _Harness {
  _Harness() {
    secrets = InMemorySecretStore();
    bio = FakeBiometrics();
    window = FakeWindow();
    lock = AppLock(
      secrets: secrets,
      biometrics: bio,
      hasher: _cheap,
      window: window,
      now: () => clock,
      wipeSecrets: () async => wiped++,
    );
  }

  late final InMemorySecretStore secrets;
  late final FakeBiometrics bio;
  late final FakeWindow window;
  late final AppLock lock;
  DateTime clock = DateTime(2026, 12, 4, 9);
  int wiped = 0;
  int taps = 0;
  final typed = TextEditingController();

  Widget app() => MaterialApp(
    theme: jeanshTheme(terminalSchemes.first.palette(Brightness.dark)),
    builder: (context, child) => AppLockGate(
      lock: lock,
      child: ToastLayer(child: child!),
    ),
    home: Scaffold(
      body: StatefulBuilder(
        builder: (context, set) => Column(
          children: [
            TextButton(
              onPressed: () => set(() => taps++),
              child: Text('taps $taps'),
            ),
            SizedBox(
              width: 200,
              child: TextField(key: const Key('page-field'), controller: typed),
            ),
            const Text('SECRET TERMINAL OUTPUT'),
          ],
        ),
      ),
    ),
  );
}

/// A switch's own node: its label is also drawn beside it.
Finder _switch(String label) => find.byWidgetPredicate(
  (w) =>
      w is Semantics &&
      w.properties.label == label &&
      w.properties.toggled != null,
);

/// The steps the platform takes, in the order it takes them.
void _leave(WidgetTester tester) {
  for (final s in [
    AppLifecycleState.inactive,
    AppLifecycleState.hidden,
    AppLifecycleState.paused,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(s);
  }
}

void _back(WidgetTester tester) {
  for (final s in [
    AppLifecycleState.hidden,
    AppLifecycleState.inactive,
    AppLifecycleState.resumed,
  ]) {
    tester.binding.handleAppLifecycleStateChanged(s);
  }
}

Future<void> _pin(WidgetTester tester, String text) async {
  await tester.tap(find.byType(TextField));
  await tester.pump();
  await tester.enterText(find.byType(TextField), text);
  await tester.tap(find.bySemanticsLabel('Unlock'));
  // The try is async: a hash, then the saved count.
  for (var i = 0; i < 4; i++) {
    await tester.pump();
  }
}

void main() {
  late _Harness h;

  setUp(() {
    // No idle clock but where a test wants one, so none is left pending.
    SharedPreferences.setMockInitialValues({'sshbox.applock.idleMinutes': 0});
    h = _Harness();
  });

  tearDown(() => h.lock.dispose());

  Future<void> start(WidgetTester tester, {bool bio = false}) async {
    await h.lock.load();
    await h.lock.enable('1234', withBiometrics: bio);
    h.lock.lock();
    await tester.pumpWidget(h.app());
    await tester.pump();
  }

  group('the lock screen', () {
    testWidgets('covers the app: nothing of it is drawn or reachable', (
      tester,
    ) async {
      await start(tester);
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);
      expect(find.text('Locked'), findsOneWidget);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsNothing);
      // The page is still in the tree, so a session would stay connected.
      expect(
        find.text('SECRET TERMINAL OUTPUT', skipOffstage: false),
        findsOneWidget,
      );
      final before = h.taps;
      await tester.tap(
        find.text('taps 0', skipOffstage: false),
        warnIfMissed: false,
      );
      await tester.pump();
      expect(h.taps, before, reason: 'no input reaches the app while locked');
    });

    testWidgets('the right PIN opens it, and the page is as it was left', (
      tester,
    ) async {
      await h.lock.load();
      await h.lock.enable('1234');
      await tester.pumpWidget(h.app());
      await tester.tap(find.text('taps 0'));
      await tester.enterText(find.byKey(const Key('page-field')), 'half typed');
      await tester.pump();
      expect(h.taps, 1);

      h.lock.lock();
      await tester.pump();
      expect(find.text('taps 1'), findsNothing);
      await _pin(tester, '1234');
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      expect(find.text('taps 1'), findsOneWidget);
      expect(h.typed.text, 'half typed');
    });

    testWidgets('a wrong PIN says so and stays locked; the field is cleared', (
      tester,
    ) async {
      await start(tester);
      await _pin(tester, '9999');
      expect(find.text('Wrong PIN or password.'), findsOneWidget);
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsNothing);
    });

    testWidgets('three wrong tries lock out, with a countdown; the right PIN '
        'is refused until it ends', (tester) async {
      await start(tester);
      for (var i = 0; i < 3; i++) {
        await _pin(tester, 'bad$i');
      }
      expect(find.textContaining('Too many wrong tries'), findsOneWidget);
      expect(find.textContaining('30 s'), findsOneWidget);
      // The field is off and so is the button.
      await tester.enterText(find.byType(TextField), '1234');
      await tester.tap(find.bySemanticsLabel('Unlock'));
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);

      await tester.pump(const Duration(seconds: 1));
      h.clock = h.clock.add(const Duration(seconds: 31));
      await tester.pump(const Duration(seconds: 1));
      expect(find.textContaining('Too many wrong tries'), findsNothing);
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
        reason: 'the field takes the cursor back when the wait ends',
      );
      await _pin(tester, '1234');
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
    });

    testWidgets('biometrics are asked for first when on, and a success opens '
        'it with no PIN', (tester) async {
      await start(tester, bio: true);
      await tester.pump();
      expect(h.bio.asked, 1);
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsOneWidget);
    });

    testWidgets('a biometric that is not recognised leaves the PIN', (
      tester,
    ) async {
      h.bio.next = BiometricResult.failed;
      await start(tester, bio: true);
      await tester.pump();
      expect(find.textContaining('Not recognised'), findsOneWidget);
      await _pin(tester, '1234');
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
    });

    testWidgets('biometrics unavailable says so and leaves the PIN', (
      tester,
    ) async {
      h.bio.next = BiometricResult.unavailable;
      await start(tester, bio: true);
      await tester.pump();
      expect(find.textContaining('not available'), findsOneWidget);
      expect(find.bySemanticsLabel('Use biometrics'), findsOneWidget);
    });

    testWidgets('with biometrics off there is no prompt and no button', (
      tester,
    ) async {
      await start(tester);
      expect(h.bio.asked, 0);
      expect(find.bySemanticsLabel('Use biometrics'), findsNothing);
    });

    testWidgets('forgot PIN: says there is no way round it, and wiping '
        'deletes the secrets and turns the lock off', (tester) async {
      await start(tester);
      await tester.tap(find.bySemanticsLabel('Forgot PIN'));
      await tester.pump();
      expect(find.textContaining('no way round the lock'), findsOneWidget);
      expect(
        find.textContaining('deletes every saved password'),
        findsOneWidget,
      );
      // Back goes back, deleting nothing.
      await tester.tap(find.bySemanticsLabel('Back'));
      await tester.pump();
      expect(h.wiped, 0);
      expect(find.text('Locked'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Forgot PIN'));
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Delete secrets and turn off'));
      await tester.pump();
      expect(h.wiped, 1);
      expect(h.lock.enabled, isFalse);
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsOneWidget);
    });
  });

  group('auto-lock and the background, through the gate', () {
    Future<void> open(WidgetTester tester) async {
      await h.lock.load();
      await h.lock.enable('1234');
      await tester.pumpWidget(h.app());
    }

    testWidgets('idle for the chosen minutes puts the screen up; a touch '
        'before that starts the count again', (tester) async {
      await open(tester);
      await h.lock.setIdleMinutes(1);
      await tester.pump(const Duration(seconds: 50));
      await tester.tap(find.text('taps 0'));
      await tester.pump(const Duration(seconds: 50));
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      await tester.pump(const Duration(seconds: 11));
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);
    });

    testWidgets('a key press counts as activity too', (tester) async {
      await open(tester);
      await h.lock.setIdleMinutes(1);
      await tester.pump(const Duration(seconds: 50));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      await tester.pump(const Duration(seconds: 50));
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      await h.lock.setIdleMinutes(0);
    });

    testWidgets('going to the background locks at once; coming back asks', (
      tester,
    ) async {
      await open(tester);
      _leave(tester);
      await tester.pump();
      _back(tester);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsNothing);
    });

    testWidgets('after 1 min away: a short trip is not locked, a long one is', (
      tester,
    ) async {
      await open(tester);
      await h.lock.setLeaveSeconds(60);
      _leave(tester);
      h.clock = h.clock.add(const Duration(seconds: 20));
      _back(tester);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      _leave(tester);
      h.clock = h.clock.add(const Duration(seconds: 90));
      _back(tester);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-screen')), findsOneWidget);
    });

    testWidgets('inactive draws the cover over the app, resumed takes it '
        'away; with hiding off it never shows', (tester) async {
      AppLock.snapshotsOnInactiveOverride = true;
      addTearDown(() => AppLock.snapshotsOnInactiveOverride = null);
      await open(tester);
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-cover')), findsOneWidget);
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-cover')), findsNothing);

      await h.lock.setHideContent(false);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-cover')), findsNothing);
    });

    testWidgets('with the lock off the gate is invisible', (tester) async {
      await h.lock.load();
      await tester.pumpWidget(h.app());
      _leave(tester);
      _back(tester);
      await tester.pump();
      expect(find.byKey(const ValueKey('app-lock-screen')), findsNothing);
      expect(find.text('SECRET TERMINAL OUTPUT'), findsOneWidget);
    });
  });

  group('Settings › Security', () {
    Future<void> page(WidgetTester tester, {bool biometrics = false}) async {
      h.bio.isAvailable = biometrics;
      await h.lock.load();
      await tester.binding.setSurfaceSize(const Size(700, 1400));
      addTearDown(() => tester.binding.setSurfaceSize(null));
      await tester.pumpWidget(
        MaterialApp(
          theme: jeanshTheme(terminalSchemes.first.palette(Brightness.dark)),
          builder: (context, child) => ToastLayer(child: child!),
          home: Scaffold(
            body: SingleChildScrollView(child: SecuritySettings(lock: h.lock)),
          ),
        ),
      );
      await tester.pump();
    }

    Future<void> setPin(WidgetTester tester, String a, String b) async {
      final fields = find.byType(TextField);
      await tester.enterText(fields.at(0), a);
      await tester.enterText(fields.at(1), b);
      await tester.tap(find.bySemanticsLabel('Save'));
      await tester.pumpAndSettle();
    }

    testWidgets('off to begin with: one switch and no options', (tester) async {
      await page(tester);
      expect(_switch('App lock'), findsOneWidget);
      expect(find.bySemanticsLabel('Lock now'), findsNothing);
      expect(find.text('Lock when idle for'), findsNothing);
    });

    testWidgets('turning it on asks twice, and says what is wrong', (
      tester,
    ) async {
      await page(tester);
      await tester.tap(_switch('App lock'));
      await tester.pumpAndSettle();
      await setPin(tester, '12', '12');
      expect(find.text('At least 4 characters.'), findsOneWidget);
      await setPin(tester, '1234', '1235');
      expect(find.text('The two do not match.'), findsOneWidget);
      expect(h.lock.enabled, isFalse);
      await setPin(tester, '1234', '1234');
      expect(h.lock.enabled, isTrue);
      expect(await h.lock.check('1234'), isTrue);
      expect(h.lock.hideContent, isTrue);
      // The options are there now, with the defaults.
      expect(find.text('Lock when idle for'), findsOneWidget);
      expect(
        find.text('Hide content in app switcher and screenshots'),
        findsOneWidget,
      );
    });

    testWidgets('biometrics are offered only where the device has them', (
      tester,
    ) async {
      await page(tester, biometrics: false);
      await tester.tap(_switch('App lock'));
      await tester.pumpAndSettle();
      expect(_switch('Unlock with biometrics'), findsNothing);
    });

    testWidgets('and chosen in the dialog when they are', (tester) async {
      await page(tester, biometrics: true);
      await tester.tap(_switch('App lock'));
      await tester.pumpAndSettle();
      expect(_switch('Unlock with biometrics'), findsOneWidget);
      await setPin(tester, '1234', '1234');
      expect(h.lock.biometricsOn, isTrue);
      // And switched off afterwards, in the page.
      await tester.tap(_switch('Unlock with biometrics'));
      await tester.pump();
      expect(h.lock.biometricsOn, isFalse);
    });

    testWidgets('the idle, leave and hide choices are saved', (tester) async {
      await page(tester);
      await h.lock.enable('1234');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('15 min'));
      await tester.tap(find.bySemanticsLabel('After 1 min'));
      await tester.tap(_switch('Hide content in app switcher and screenshots'));
      await tester.pump();
      expect(h.lock.idleMinutes, 15);
      expect(h.lock.leaveSeconds, 60);
      expect(h.lock.hideContent, isFalse);
      expect(h.window.calls.last, isFalse);
      await h.lock.setIdleMinutes(0);
    });

    testWidgets('Lock now locks', (tester) async {
      await page(tester);
      await h.lock.enable('1234');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Lock now'));
      expect(h.lock.locked, isTrue);
    });

    testWidgets('turning it off needs the PIN: a wrong one keeps it on', (
      tester,
    ) async {
      await page(tester);
      await h.lock.enable('1234');
      await tester.pump();
      await tester.tap(_switch('App lock'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), 'nope');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(h.lock.enabled, isTrue);
      expect(find.text('Wrong PIN or password'), findsOneWidget);

      await tester.pump(const Duration(seconds: 6));
      await tester.tap(_switch('App lock'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '1234');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();
      expect(h.lock.enabled, isFalse);
    });

    testWidgets('Change PIN: the old one first, then a new one', (
      tester,
    ) async {
      await page(tester);
      await h.lock.enable('1234');
      await tester.pump();
      await tester.tap(find.bySemanticsLabel('Change PIN'));
      await tester.pumpAndSettle();
      await tester.enterText(find.byType(TextField), '1234');
      await tester.tap(find.bySemanticsLabel('Continue'));
      await tester.pumpAndSettle();
      await setPin(tester, 'newpass', 'newpass');
      expect(await h.lock.check('1234'), isFalse);
      expect(await h.lock.check('newpass'), isTrue);
    });
  });

  group('notifications while locked', () {
    testWidgets('show nothing of the host or the message', (tester) async {
      final shown = <Map<Object?, Object?>>[];
      AndroidFlutterLocalNotificationsPlugin.registerWith();
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('dexterous.com/flutter/local_notifications'),
        (call) async {
          if (call.method == 'show') {
            shown.add(Map<Object?, Object?>.from(call.arguments as Map));
          }
          return null;
        },
      );
      var locked = false;
      final gateway = NotificationGateway(onOpenLink: (_) async {})
        ..contentHidden = () => locked;

      await gateway.showForHost(
        hostId: 'h1',
        title: 'prod-db',
        body: 'backup finished',
      );
      expect(shown.single['title'], 'prod-db');
      expect(shown.single['body'], 'backup finished');

      locked = true;
      await gateway.showForHost(
        hostId: 'h1',
        title: 'prod-db',
        body: 'backup finished',
      );
      expect(shown.last['title'], NotificationGateway.lockedTitle);
      expect(shown.last['body'], NotificationGateway.lockedBody);
      expect('${shown.last}', isNot(contains('prod-db')));
      expect('${shown.last}', isNot(contains('backup')));
    });
  });
}
