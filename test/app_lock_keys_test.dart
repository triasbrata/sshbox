import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/app.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/security/app_lock.dart';
import 'package:sshbox/src/security/pin_hasher.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/ui/lock_screen.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/terminal_schemes.dart';
import 'package:sshbox/src/ui/text_size.dart';
import 'package:sshbox/src/ui/tui.dart';

class _NoWindow implements SecureWindow {
  @override
  Future<void> set(bool on) async {}
}

class _BareNotifications extends FlutterLocalNotificationsPlatform {}

final _settings = find.byType(SettingsPage, skipOffstage: false);

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 6; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

bool get _mac => defaultTargetPlatform == TargetPlatform.macOS;

/// [key] with the platform's chord modifiers held: ⌘ on a Mac, Ctrl (and
/// Shift when [shift]) elsewhere.
Future<void> _chord(
  WidgetTester tester,
  LogicalKeyboardKey key, {
  bool shift = false,
}) async {
  final main = _mac
      ? LogicalKeyboardKey.metaLeft
      : LogicalKeyboardKey.controlLeft;
  await tester.sendKeyDownEvent(main);
  if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyEvent(key);
  if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
  await tester.sendKeyUpEvent(main);
  await _settle(tester);
}

int _logged(String line) => line.allMatches(appLog.current).length;

void main() {
  final desktops = TargetPlatformVariant({
    TargetPlatform.macOS,
    TargetPlatform.linux,
    TargetPlatform.windows,
  });

  group('the app\'s chords while it is locked', () {
    setUp(() {
      SharedPreferences.setMockInitialValues({'sshbox.telemetry.notice': true});
      localTmux.value = (on: false, path: '');
    });
    tearDown(() => localTmux.value = (on: true, path: ''));

    Future<void> start(WidgetTester tester) async {
      FlutterLocalNotificationsPlatform.instance = _BareNotifications();
      final memory = <String, String>{};
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(
        const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
        (call) async {
          final args = call.arguments as Map?;
          final key = args?['key'] as String?;
          switch (call.method) {
            case 'read':
              return memory[key];
            case 'write':
              memory[key!] = args!['value'] as String;
            case 'delete':
              memory.remove(key);
            case 'containsKey':
              return memory.containsKey(key);
          }
          return null;
        },
      );
      messenger.setMockMethodCallHandler(
        const MethodChannel('com.llfbandit.app_links/messages'),
        (_) async => null,
      );
      messenger.setMockStreamHandler(
        const EventChannel('com.llfbandit.app_links/events'),
        MockStreamHandler.inline(onListen: (_, _) {}),
      );
      await tester.pumpWidget(SshboxApp());
      await _settle(tester);
    }

    testWidgets(
      'Settings, the close chain and text size act unlocked and do nothing '
      'locked',
      (tester) async {
        await start(tester);
        final size = uiTextSize.value;

        // Unlocked: each chord does its work.
        await _chord(tester, LogicalKeyboardKey.comma);
        expect(_settings, findsOneWidget, reason: 'unlocked: Settings opens');
        await _chord(tester, LogicalKeyboardKey.comma);
        await tester.pump(const Duration(seconds: 2));
        expect(_settings, findsNothing);
        final closes = _logged('action close key');
        await _chord(tester, LogicalKeyboardKey.keyW, shift: true);
        expect(_logged('action close key'), closes + 1);

        // Locked: none does.
        await tester.runAsync(() => appLock.enable('1234'));
        await appLock.setIdleMinutes(0);
        appLock.lock();
        await _settle(tester);
        expect(find.byType(LockScreen), findsOneWidget);

        await _chord(tester, LogicalKeyboardKey.comma);
        expect(_settings, findsNothing, reason: 'locked: Settings stays shut');
        await _chord(tester, LogicalKeyboardKey.keyW, shift: true);
        await _chord(tester, LogicalKeyboardKey.keyW);
        expect(_logged('action close key'), closes + 1);
        await _chord(tester, LogicalKeyboardKey.equal);
        await _chord(tester, LogicalKeyboardKey.minus);
        expect(uiTextSize.value, size);
        // Pane chords too: Shift with an arrow.
        await _chord(tester, LogicalKeyboardKey.arrowLeft, shift: true);
        expect(find.byType(LockScreen), findsOneWidget);

        // Unlocked again: the same chord works.
        await tester.runAsync(() => appLock.unlock('1234'));
        await _settle(tester);
        await _chord(tester, LogicalKeyboardKey.comma);
        expect(_settings, findsOneWidget);

        await tester.runAsync(() => appLock.disable('1234'));
      },
      variant: desktops,
    );

    testWidgets('the native menu does nothing while locked', (tester) async {
      await start(tester);
      Future<void> menu(String method) async {
        await tester.binding.defaultBinaryMessenger.handlePlatformMessage(
          'sshbox/menu',
          const StandardMethodCodec().encodeMethodCall(MethodCall(method)),
          (_) {},
        );
        await _settle(tester);
      }

      await menu('openSettings');
      expect(_settings, findsOneWidget, reason: 'unlocked: the menu works');
      await menu('openSettings');
      await tester.pump(const Duration(seconds: 2));
      expect(_settings, findsNothing);

      await tester.runAsync(() => appLock.enable('1234'));
      await appLock.setIdleMinutes(0);
      appLock.lock();
      await _settle(tester);
      await menu('openSettings');
      await menu('zoomIn');
      expect(_settings, findsNothing);
      await tester.runAsync(() => appLock.disable('1234'));
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));
  });

  group('the lock screen\'s own field', () {
    final reached = <LogicalKeyboardKey>[];
    late AppLock lock;

    KeyEventResult probe(KeyEvent e) {
      if (e is KeyDownEvent) reached.add(e.logicalKey);
      return KeyEventResult.ignored;
    }

    setUp(() {
      SharedPreferences.setMockInitialValues({'sshbox.applock.idleMinutes': 0});
      reached.clear();
    });

    Future<void> mount(WidgetTester tester, {required bool locked}) async {
      lock = AppLock(
        window: _NoWindow(),
        secrets: InMemorySecretStore(),
        hasher: const PinHasher(iterations: 20, inIsolate: false),
      );
      await lock.load();
      await lock.enable('1234');
      if (locked) lock.lock();
      final guard = lockKeyGuard(lock);
      FocusManager.instance.addEarlyKeyEventHandler(guard);
      addTearDown(() {
        FocusManager.instance.removeEarlyKeyEventHandler(guard);
        lock.dispose();
      });
      await tester.pumpWidget(
        MaterialApp(
          theme: jeanshTheme(terminalSchemes.first.palette(Brightness.dark)),
          // What the focus tree hands on: the app's own widgets are below this.
          builder: (context, child) => Focus(
            canRequestFocus: false,
            onKeyEvent: (_, e) => probe(e),
            child: AppLockGate(lock: lock, child: child!),
          ),
          home: const Scaffold(body: TextField(key: Key('page'))),
        ),
      );
      await tester.pump();
    }

    testWidgets('typing and editing chords reach it; every other chord does '
        'not', (tester) async {
      await mount(tester, locked: true);
      expect(find.byType(LockScreen), findsOneWidget);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.digit1);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
      expect(reached, [LogicalKeyboardKey.digit1, LogicalKeyboardKey.keyA]);
      reached.clear();

      // Paste (Ctrl+V) and select all are editing.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(reached, [LogicalKeyboardKey.keyV]);
      reached.clear();

      // ⌘ and Alt+arrow chords: never.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.altLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.altLeft);
      expect(
        reached.where(
          (k) =>
              k != LogicalKeyboardKey.metaLeft &&
              k != LogicalKeyboardKey.altLeft,
        ),
        isEmpty,
      );
    });

    testWidgets('with no focus inside the lock screen, every key is taken', (
      tester,
    ) async {
      await mount(tester, locked: true);
      final guard = lockKeyGuard(lock);
      FocusManager.instance.primaryFocus?.unfocus();
      await tester.pump();
      const down = KeyDownEvent(
        physicalKey: PhysicalKeyboardKey.keyA,
        logicalKey: LogicalKeyboardKey.keyA,
        timeStamp: Duration.zero,
      );
      expect(guard(down), KeyEventResult.handled);
      await tester.runAsync(() => lock.unlock('1234'));
      expect(guard(down), KeyEventResult.ignored, reason: 'unlocked');
    });

    testWidgets('unlocked, the guard takes nothing', (tester) async {
      await mount(tester, locked: false);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.comma);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      expect(reached, contains(LogicalKeyboardKey.comma));
    });
  });
}
