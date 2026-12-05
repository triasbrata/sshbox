import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:local_auth_platform_interface/local_auth_platform_interface.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/app.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/security/app_lock.dart';
import 'package:sshbox/src/ui/lock_screen.dart';
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/terminal_schemes.dart';
import 'package:sshbox/src/ui/tui.dart';

class _FakeAuth extends LocalAuthPlatform {
  bool supported = true;
  List<BiometricType> enrolled = [BiometricType.fingerprint];
  Object? throws;
  bool answer = true;

  @override
  Future<bool> isDeviceSupported() async {
    if (throws != null) throw throws!;
    return supported;
  }

  @override
  Future<List<BiometricType>> getEnrolledBiometrics() async => enrolled;

  @override
  Future<bool> authenticate({
    required String localizedReason,
    required Iterable<AuthMessages> authMessages,
    AuthenticationOptions options = const AuthenticationOptions(),
  }) async {
    if (throws != null) throw throws!;
    // The device's own passcode is not this app's lock.
    expect(options.biometricOnly, isTrue);
    return answer;
  }
}

void main() {
  group('the device biometrics', () {
    late _FakeAuth fake;
    setUp(() {
      fake = _FakeAuth();
      LocalAuthPlatform.instance = fake;
    });

    test('available when supported and one is enrolled', () async {
      expect(await const LocalBiometricAuth().available(), isTrue);
    });

    test('not available with none enrolled, or no support', () async {
      fake.enrolled = [];
      expect(await const LocalBiometricAuth().available(), isFalse);
      fake
        ..enrolled = [BiometricType.face]
        ..supported = false;
      expect(await const LocalBiometricAuth().available(), isFalse);
    });

    test('not available where there is no plugin (Linux)', () async {
      fake.throws = MissingPluginException();
      expect(await const LocalBiometricAuth().available(), isFalse);
    });

    test('a prompt: success, failure, and an error as unavailable', () async {
      expect(
        await const LocalBiometricAuth().authenticate('Unlock'),
        BiometricResult.success,
      );
      fake.answer = false;
      expect(
        await const LocalBiometricAuth().authenticate('Unlock'),
        BiometricResult.failed,
      );
      fake.throws = PlatformException(code: 'NotEnrolled');
      expect(
        await const LocalBiometricAuth().authenticate('Unlock'),
        BiometricResult.unavailable,
      );
    });
  });

  group('screen protection', () {
    final calls = <MethodCall>[];

    setUp(() {
      calls.clear();
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('sshbox/share'), (
            call,
          ) async {
            calls.add(call);
            return null;
          });
    });

    tearDown(() {
      debugDefaultTargetPlatformOverride = null;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('sshbox/share'), null);
    });

    test('on Android it sets and clears FLAG_SECURE', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      await const PlatformSecureWindow().set(true);
      await const PlatformSecureWindow().set(false);
      expect(
        [for (final c in calls) c.method],
        ['secureWindow', 'secureWindow'],
      );
      expect([for (final c in calls) c.arguments], [true, false]);
    });

    test('elsewhere it asks the platform nothing: the cover does it', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.iOS;
      await const PlatformSecureWindow().set(true);
      expect(calls, isEmpty);
    });

    test('a build with no native half is not an error', () async {
      debugDefaultTargetPlatformOverride = TargetPlatform.android;
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger
          .setMockMethodCallHandler(const MethodChannel('sshbox/share'), null);
      await const PlatformSecureWindow().set(true);
    });
  });

  testWidgets('Settings has a Security section with the app lock switch', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    LocalAuthPlatform.instance = _FakeAuth();
    await tester.binding.setSurfaceSize(const Size(800, 3000));
    addTearDown(() => tester.binding.setSurfaceSize(null));
    await tester.pumpWidget(
      MaterialApp(
        theme: jeanshTheme(terminalSchemes.first.palette(Brightness.dark)),
        home: const SettingsPage(initialSection: 'security'),
      ),
    );
    await tester.pump();
    expect(find.text('Security'), findsWidgets);
    expect(find.text('App lock'), findsOneWidget);
  });

  testWidgets('the app wires the lock in: a gate over every window, a wipe '
      'that deletes the saved hosts\' secrets, and a lock that drops what is '
      'held', (tester) async {
    const host = HostProfile(
      id: 'h1',
      label: 'box',
      host: '127.0.0.1',
      port: 1,
      username: 'u',
    );
    SharedPreferences.setMockInitialValues({
      'sshbox.hosts.v1': jsonEncode([host.toJson()]),
      'sshbox.telemetry.notice': true,
    });
    final deleted = <String>[];
    final messenger = tester.binding.defaultBinaryMessenger;
    messenger.setMockMethodCallHandler(
      const MethodChannel('plugins.it_nomads.com/flutter_secure_storage'),
      (call) async {
        if (call.method == 'delete') {
          deleted.add((call.arguments as Map)['key'] as String);
        }
        return null;
      },
    );
    AndroidFlutterLocalNotificationsPlugin.registerWith();
    messenger.setMockMethodCallHandler(
      const MethodChannel('dexterous.com/flutter/local_notifications'),
      (call) async =>
          call.method == 'getActiveNotifications' ? const <Object>[] : null,
    );
    messenger.setMockMethodCallHandler(
      const MethodChannel('sshbox/share'),
      (call) async => call.method == 'notificationIcon' ? '2131165312' : null,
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
    for (var i = 0; i < 10; i++) {
      await tester.pump(const Duration(milliseconds: 100));
    }

    expect(find.byType(AppLockGate), findsOneWidget);
    expect(appLock.wipeSecrets, isNotNull);
    await appLock.wipeSecrets!();
    expect(deleted, containsAll(['sshbox.password.h1', 'sshbox.pem.h1']));
    // Nothing held to drop here, and dropping it is not an error.
    appLock.onLock!();
  });
}
