import 'package:flutter/widgets.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/security/app_lock.dart';
import 'package:sshbox/src/security/pin_hasher.dart';

class FakeBiometrics implements BiometricAuth {
  bool isAvailable = true;
  BiometricResult next = BiometricResult.success;
  int asked = 0;

  @override
  Future<bool> available() async => isAvailable;

  @override
  Future<BiometricResult> authenticate(String reason) async {
    asked++;
    return next;
  }
}

class FakeWindow implements SecureWindow {
  final calls = <bool>[];

  @override
  Future<void> set(bool on) async => calls.add(on);
}

/// Cheap enough for a test, the production cost being what it is.
const cheap = PinHasher(iterations: 50, inIsolate: false);

void main() {
  late InMemorySecretStore secrets;
  late FakeBiometrics bio;
  late FakeWindow window;
  late DateTime clock;
  late AppLock lock;
  var locks = 0;
  var wiped = 0;

  AppLock make() => AppLock(
    secrets: secrets,
    biometrics: bio,
    hasher: cheap,
    window: window,
    now: () => clock,
    wipeSecrets: () async => wiped++,
    onLock: () => locks++,
  );

  setUp(() async {
    SharedPreferences.setMockInitialValues({});
    secrets = InMemorySecretStore();
    bio = FakeBiometrics();
    window = FakeWindow();
    clock = DateTime(2026, 12, 4, 9);
    locks = 0;
    wiped = 0;
    lock = make();
    await lock.load();
  });

  tearDown(() => lock.dispose());

  group('the PIN hash', () {
    test(
      'is salted and slow, never the PIN, and verifies only the PIN',
      () async {
        final a = await cheap.hash('4321');
        final b = await cheap.hash('4321');
        expect(a, isNot(b), reason: 'a salt of its own each time');
        expect(a, isNot(contains('4321')));
        expect(a, startsWith(r'pbkdf2-sha256$50$'));
        expect(await cheap.verify('4321', a), isTrue);
        expect(await cheap.verify('4322', a), isFalse);
        expect(await cheap.verify('4321', 'garbage'), isFalse);
        expect(
          await cheap.verify('4321', r'pbkdf2-sha256$x$AA==$AA=='),
          isFalse,
        );
        expect(await cheap.verify('4321', r'pbkdf2-sha256$5$!!$!!'), isFalse);
      },
    );

    test('production cost is high, and runs off the UI isolate', () async {
      expect(const PinHasher().iterations, greaterThanOrEqualTo(200000));
      const light = PinHasher(iterations: 10);
      final h = await light.hash('abcd');
      expect(await light.verify('abcd', h), isTrue);
      expect(await light.verify('abce', h), isFalse);
    });

    test('an old count still verifies after the count is raised', () async {
      final old = await const PinHasher(
        iterations: 7,
        inIsolate: false,
      ).hash('pw12');
      expect(
        await const PinHasher(
          iterations: 90,
          inIsolate: false,
        ).verify('pw12', old),
        isTrue,
      );
    });
  });

  group('turning it on and off', () {
    test('off by default: not locked, nothing hidden', () {
      expect(lock.enabled, isFalse);
      expect(lock.locked, isFalse);
      expect(window.calls, [false]);
    });

    test('on stores a hash in the secret store, never the PIN, and hides the '
        'window by default', () async {
      await lock.enable('1234');
      expect(lock.enabled, isTrue);
      expect(lock.locked, isFalse, reason: 'the one who set it is in');
      final stored = await secrets.read(AppLock.hashKey);
      expect(stored, startsWith('pbkdf2-sha256'));
      expect(stored, isNot(contains('1234')));
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getKeys().any((k) => prefs.get(k) == '1234'), isFalse);
      expect(window.calls.last, isTrue);
      expect(lock.hideContent, isTrue);
    });

    test('a lock that is on starts locked at the next launch', () async {
      await lock.enable('1234');
      final next = make();
      await next.load();
      expect(next.enabled, isTrue);
      expect(next.locked, isTrue);
      expect(next.biometricsOn, isFalse);
      next.dispose();
    });

    test('a lost hash means no lock, not a lock nobody can open', () async {
      await lock.enable('1234');
      await secrets.write(AppLock.hashKey, null);
      final next = make();
      await next.load();
      expect(next.enabled, isFalse);
      expect(next.locked, isFalse);
      next.dispose();
    });

    test('off needs the PIN', () async {
      await lock.enable('1234');
      expect(await lock.disable('0000'), isFalse);
      expect(lock.enabled, isTrue);
      expect(await lock.disable('1234'), isTrue);
      expect(lock.enabled, isFalse);
      expect(await secrets.read(AppLock.hashKey), isNull);
      expect(window.calls.last, isFalse);
    });

    test('changing needs the old PIN, and the new one then works', () async {
      await lock.enable('1234');
      expect(await lock.change('0000', 'abcd'), isFalse);
      expect(await lock.check('1234'), isTrue);
      expect(await lock.change('1234', 'abcd'), isTrue);
      expect(await lock.check('1234'), isFalse);
      expect(await lock.check('abcd'), isTrue);
    });

    test('screen protection is its own switch', () async {
      await lock.enable('1234');
      await lock.setHideContent(false);
      expect(window.calls.last, isFalse);
      expect(lock.enabled, isTrue);
      await lock.setHideContent(true);
      expect(window.calls.last, isTrue);
    });
  });

  group('unlocking', () {
    setUp(() async {
      await lock.enable('1234');
      lock.lock();
    });

    test('lock drops the secrets held in memory', () {
      expect(lock.locked, isTrue);
      expect(locks, 1);
      lock.lock();
      expect(locks, 1, reason: 'locking a locked app is nothing');
    });

    test('the right PIN opens it', () async {
      expect(await lock.unlock('1234'), UnlockResult.ok);
      expect(lock.locked, isFalse);
    });

    test(
      'a wrong PIN does not, and two free tries come before a wait',
      () async {
        expect(await lock.unlock('1'), UnlockResult.wrong);
        expect(await lock.unlock('2'), UnlockResult.wrong);
        expect(lock.locked, isTrue);
        expect(lock.lockedUntil, isNull);
        expect(await lock.unlock('3'), UnlockResult.lockedOut);
        expect(lock.lockoutLeft, const Duration(seconds: 30));
      },
    );

    test('the wait grows with every wrong try, and a right PIN is refused '
        'while it lasts', () async {
      final waits = <Duration>[];
      for (var i = 0; i < 7; i++) {
        final r = await lock.unlock('bad');
        if (r == UnlockResult.lockedOut) {
          waits.add(lock.lockoutLeft!);
          clock = clock.add(lock.lockoutLeft!);
        }
      }
      expect(waits, [
        const Duration(seconds: 30),
        const Duration(minutes: 1),
        const Duration(minutes: 5),
        const Duration(minutes: 15),
        const Duration(minutes: 30),
      ]);
      // And while waiting, not even the right one.
      expect(await lock.unlock('bad'), UnlockResult.lockedOut);
      expect(await lock.unlock('1234'), UnlockResult.lockedOut);
      expect(lock.locked, isTrue);
      clock = clock.add(const Duration(minutes: 31));
      expect(await lock.unlock('1234'), UnlockResult.ok);
      expect(lock.failures, 0);
    });

    test('the count and the wait survive a restart', () async {
      for (var i = 0; i < 3; i++) {
        await lock.unlock('bad');
      }
      final next = make();
      await next.load();
      expect(next.failures, 3);
      expect(next.lockoutLeft, const Duration(seconds: 30));
      expect(await next.unlock('1234'), UnlockResult.lockedOut);
      next.dispose();
    });

    test('lockoutAfter is the table', () {
      expect(lockoutAfter(0), isNull);
      expect(lockoutAfter(2), isNull);
      expect(lockoutAfter(9), const Duration(minutes: 30));
    });

    test('forgot: wiping deletes the secrets and turns the lock off, and '
        'nothing else opens it', () async {
      await lock.wipeAndDisable();
      expect(wiped, 1);
      expect(lock.enabled, isFalse);
      expect(lock.locked, isFalse);
      expect(await secrets.read(AppLock.hashKey), isNull);
    });
  });

  group('biometrics', () {
    setUp(() async {
      await lock.enable('1234', withBiometrics: true);
      lock.lock();
    });

    test('success opens it', () async {
      expect(await lock.unlockWithBiometrics(), BiometricResult.success);
      expect(lock.locked, isFalse);
    });

    test('a failure leaves it locked, and the PIN still works', () async {
      bio.next = BiometricResult.failed;
      expect(await lock.unlockWithBiometrics(), BiometricResult.failed);
      expect(lock.locked, isTrue);
      expect(await lock.unlock('1234'), UnlockResult.ok);
    });

    test('unavailable leaves it locked', () async {
      bio.next = BiometricResult.unavailable;
      expect(await lock.unlockWithBiometrics(), BiometricResult.unavailable);
      expect(lock.locked, isTrue);
    });

    test('with biometrics off the prompt is never shown', () async {
      await lock.setBiometrics(false);
      expect(await lock.unlockWithBiometrics(), BiometricResult.unavailable);
      expect(bio.asked, 0);
      expect(lock.locked, isTrue);
    });

    test('a wrong biometric costs no try', () async {
      bio.next = BiometricResult.failed;
      await lock.unlockWithBiometrics();
      expect(lock.failures, 0);
    });
  });

  group('auto-lock', () {
    testWidgets('idle timer locks after N minutes, a touch restarts it', (
      tester,
    ) async {
      await lock.enable('1234');
      await lock.setIdleMinutes(1);
      await tester.pump(const Duration(seconds: 50));
      lock.touch();
      await tester.pump(const Duration(seconds: 50));
      expect(lock.locked, isFalse, reason: 'the touch started it over');
      await tester.pump(const Duration(seconds: 11));
      expect(lock.locked, isTrue);
    });

    testWidgets('never means never', (tester) async {
      await lock.enable('1234');
      await lock.setIdleMinutes(0);
      lock.touch();
      await tester.pump(const Duration(hours: 5));
      expect(lock.locked, isFalse);
    });

    testWidgets('a lock that is off never locks', (tester) async {
      await lock.setIdleMinutes(1);
      lock.touch();
      await tester.pump(const Duration(minutes: 5));
      expect(lock.locked, isFalse);
    });
  });

  group('leaving the app', () {
    setUp(() async => lock.enable('1234'));

    test('immediately: locked as it goes to the background', () {
      lock.lifecycle(AppLifecycleState.paused);
      expect(lock.locked, isTrue);
    });

    test('hidden counts as leaving, as a minimised desktop window is', () {
      lock.lifecycle(AppLifecycleState.hidden);
      expect(lock.locked, isTrue);
    });

    test('inactive alone locks nothing', () {
      lock.lifecycle(AppLifecycleState.inactive);
      lock.lifecycle(AppLifecycleState.resumed);
      expect(lock.locked, isFalse);
    });

    test('after 1 min: back sooner is still open, later is locked', () async {
      await lock.setLeaveSeconds(60);
      lock.lifecycle(AppLifecycleState.paused);
      expect(lock.locked, isFalse);
      clock = clock.add(const Duration(seconds: 30));
      lock.lifecycle(AppLifecycleState.resumed);
      expect(lock.locked, isFalse);

      lock.lifecycle(AppLifecycleState.paused);
      clock = clock.add(const Duration(seconds: 61));
      lock.lifecycle(AppLifecycleState.resumed);
      expect(lock.locked, isTrue);
    });

    testWidgets('after 1 min: the timer locks it while the app is away', (
      tester,
    ) async {
      await lock.setLeaveSeconds(60);
      lock.lifecycle(AppLifecycleState.paused);
      await tester.pump(const Duration(seconds: 61));
      expect(lock.locked, isTrue);
    });

    test('off: leaving does nothing', () async {
      await lock.disable('1234');
      lock.lifecycle(AppLifecycleState.paused);
      lock.lifecycle(AppLifecycleState.resumed);
      expect(lock.locked, isFalse);
    });
  });

  group('the cover', () {
    setUp(() async {
      AppLock.snapshotsOnInactiveOverride = true;
      await lock.enable('1234');
    });

    tearDown(() => AppLock.snapshotsOnInactiveOverride = null);

    test('inactive covers, resumed uncovers', () {
      lock.lifecycle(AppLifecycleState.inactive);
      expect(lock.covered, isTrue);
      expect(lock.locked, isFalse);
      lock.lifecycle(AppLifecycleState.resumed);
      expect(lock.covered, isFalse);
    });

    test('not when hiding is switched off', () async {
      await lock.setHideContent(false);
      lock.lifecycle(AppLifecycleState.inactive);
      expect(lock.covered, isFalse);
    });

    test('not on a platform whose snapshot is taken elsewhere', () {
      AppLock.snapshotsOnInactiveOverride = false;
      lock.lifecycle(AppLifecycleState.inactive);
      expect(lock.covered, isFalse);
    });

    test('not with the lock off', () async {
      await lock.disable('1234');
      lock.lifecycle(AppLifecycleState.inactive);
      expect(lock.covered, isFalse);
    });
  });
}
