import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart';
import 'package:local_auth/local_auth.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../data/secret_store.dart';
import '../telemetry/app_log.dart';
import 'pin_hasher.dart';

/// What a biometric prompt came to.
enum BiometricResult { success, failed, unavailable }

/// Face ID, Touch ID, Android's BiometricPrompt, Windows Hello. An interface
/// so a test brings a fake; Linux has none, and says it is unavailable.
abstract class BiometricAuth {
  /// Whether the device has a biometric enrolled that the app may use.
  Future<bool> available();

  /// Asks for the user's face or finger. Never throws.
  Future<BiometricResult> authenticate(String reason);
}

class LocalBiometricAuth implements BiometricAuth {
  const LocalBiometricAuth();

  @override
  Future<bool> available() async {
    try {
      final auth = LocalAuthentication();
      if (!await auth.isDeviceSupported()) return false;
      return (await auth.getAvailableBiometrics()).isNotEmpty;
    } catch (_) {
      // No plugin on this platform (Linux), or none answering.
      return false;
    }
  }

  @override
  Future<BiometricResult> authenticate(String reason) async {
    try {
      // Biometric only: the device's own passcode is not this app's lock.
      final ok = await LocalAuthentication().authenticate(
        localizedReason: reason,
        biometricOnly: true,
      );
      return ok ? BiometricResult.success : BiometricResult.failed;
    } catch (_) {
      return BiometricResult.unavailable;
    }
  }
}

/// Keeps the window out of screenshots, screen recordings and the recents
/// list. Android's FLAG_SECURE; nothing elsewhere, where the cover does it.
abstract class SecureWindow {
  Future<void> set(bool on);
}

class PlatformSecureWindow implements SecureWindow {
  const PlatformSecureWindow();

  static const _channel = MethodChannel('sshbox/share');

  @override
  Future<void> set(bool on) async {
    if (defaultTargetPlatform != TargetPlatform.android) return;
    try {
      await _channel.invokeMethod<void>('secureWindow', on);
    } on MissingPluginException {
      // A test or a build with no native half.
    }
  }
}

/// What a wrong try costs. Two free tries, then the wait grows.
@visibleForTesting
Duration? lockoutAfter(int failures) => switch (failures) {
  < 3 => null,
  3 => const Duration(seconds: 30),
  4 => const Duration(minutes: 1),
  5 => const Duration(minutes: 5),
  6 => const Duration(minutes: 15),
  _ => const Duration(minutes: 30),
};

enum UnlockResult { ok, wrong, lockedOut }

/// The app lock: a PIN or password, optionally the device's biometrics, that
/// covers the app on launch, when idle and when the app is left.
///
/// Sessions stay connected while it is locked; the lock only covers them and
/// takes no input for them. Nothing here is a backdoor: a forgotten PIN is
/// answered by [wipeAndDisable], which deletes the saved secrets.
class AppLock extends ChangeNotifier {
  AppLock({
    SecretStore? secrets,
    this.biometrics = const LocalBiometricAuth(),
    this.hasher = const PinHasher(),
    this.window = const PlatformSecureWindow(),
    DateTime Function()? now,
    this.wipeSecrets,
    this.onLock,
  }) : _secrets = secrets ?? KeystoreSecretStore(),
       _now = now ?? DateTime.now;

  static const hashKey = 'sshbox.applock.hash';
  static const _enabledKey = 'sshbox.applock.enabled';
  static const _biometricsKey = 'sshbox.applock.biometrics';
  static const _idleKey = 'sshbox.applock.idleMinutes';
  static const _leaveKey = 'sshbox.applock.leaveSeconds';
  static const _hideKey = 'sshbox.applock.hide';
  static const _failsKey = 'sshbox.applock.fails';
  static const _untilKey = 'sshbox.applock.until';

  /// The choices Settings offers.
  static const idleChoices = [1, 5, 15, 30, 0];
  static const leaveChoices = [0, 60];

  final SecretStore _secrets;
  final BiometricAuth biometrics;
  final PinHasher hasher;
  final SecureWindow window;
  final DateTime Function() _now;

  /// Deletes the saved passwords and keys, for a forgotten PIN.
  Future<void> Function()? wipeSecrets;

  /// Called each time the app locks: the secrets held in memory go.
  VoidCallback? onLock;

  bool _enabled = false;
  bool _biometricsOn = false;
  int _idleMinutes = 5;
  int _leaveSeconds = 0;
  bool _hide = true;
  int _failures = 0;
  DateTime? _until;
  bool _locked = false;
  bool _covered = false;
  DateTime? _leftAt;
  Timer? _idle;
  Timer? _leaveTimer;
  Timer? _untilTimer;

  bool get enabled => _enabled;

  /// Whether the unlock offers the biometric prompt.
  bool get biometricsOn => _biometricsOn;

  /// Minutes of no input before it locks; 0 is never.
  int get idleMinutes => _idleMinutes;

  /// Seconds after the app is left before it locks; 0 is at once.
  int get leaveSeconds => _leaveSeconds;

  /// Whether the window is hidden in the app switcher and in screenshots.
  bool get hideContent => _hide;

  bool get locked => _enabled && _locked;

  /// Whether the app is covered without being locked: it has gone inactive
  /// and its snapshot may be taken.
  bool get covered => _enabled && _hide && _covered;

  int get failures => _failures;

  /// When a wrong try is next let through; null when one is now.
  DateTime? get lockedUntil {
    final until = _until;
    if (until == null || !_now().isBefore(until)) return null;
    return until;
  }

  /// How long until a wrong try is let through; null when one is now.
  Duration? get lockoutLeft => lockedUntil?.difference(_now());

  /// Reads what was saved. Before the first frame: a lock that is on starts
  /// locked.
  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    _biometricsOn = prefs.getBool(_biometricsKey) ?? false;
    _idleMinutes = prefs.getInt(_idleKey) ?? 5;
    _leaveSeconds = prefs.getInt(_leaveKey) ?? 0;
    _hide = prefs.getBool(_hideKey) ?? true;
    _failures = prefs.getInt(_failsKey) ?? 0;
    final until = prefs.getInt(_untilKey);
    _until = until == null ? null : DateTime.fromMillisecondsSinceEpoch(until);
    _enabled = prefs.getBool(_enabledKey) ?? false;
    if (_enabled && await _secrets.read(hashKey) == null) {
      // The hash is gone, the keychain having been cleared: nothing could
      // ever unlock it, so there is no lock rather than one nobody can open.
      _enabled = false;
      await prefs.setBool(_enabledKey, false);
    }
    _locked = _enabled;
    await _applyWindow();
    _armUntilTimer();
    notifyListeners();
  }

  /// Turns the lock on with [pin], a PIN or a password.
  Future<void> enable(String pin, {bool withBiometrics = false}) async {
    await _secrets.write(hashKey, await hasher.hash(pin));
    _enabled = true;
    _biometricsOn = withBiometrics;
    _hide = true;
    _locked = false;
    await _clearFailures();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, true);
    await prefs.setBool(_biometricsKey, withBiometrics);
    await prefs.setBool(_hideKey, true);
    appLog.add('setting app lock on');
    await _applyWindow();
    touch();
    notifyListeners();
  }

  /// Whether [pin] is the lock's. Counts nothing: the lock screen's own try
  /// is [unlock].
  Future<bool> check(String pin) async {
    final stored = await _secrets.read(hashKey);
    return stored != null && await hasher.verify(pin, stored);
  }

  /// A new PIN, given the old one. False for a wrong old one.
  Future<bool> change(String oldPin, String newPin) async {
    if (!await check(oldPin)) return false;
    await _secrets.write(hashKey, await hasher.hash(newPin));
    appLog.add('setting app lock pin changed');
    return true;
  }

  /// Turns the lock off, given its PIN. False for a wrong one.
  Future<bool> disable(String pin) async {
    if (!await check(pin)) return false;
    await _turnOff();
    return true;
  }

  /// The forgotten PIN's one way out: the saved secrets are deleted, and the
  /// lock goes with them. Said plainly on the screen that offers it.
  Future<void> wipeAndDisable() async {
    await wipeSecrets?.call();
    await _turnOff();
    appLog.add('app lock wiped secrets');
  }

  Future<void> _turnOff() async {
    _enabled = false;
    _locked = false;
    _covered = false;
    _biometricsOn = false;
    _idle?.cancel();
    _leaveTimer?.cancel();
    await _secrets.write(hashKey, null);
    await _clearFailures();
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_enabledKey, false);
    await prefs.setBool(_biometricsKey, false);
    appLog.add('setting app lock off');
    await _applyWindow();
    notifyListeners();
  }

  Future<void> setBiometrics(bool on) async {
    _biometricsOn = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_biometricsKey, on);
    notifyListeners();
  }

  Future<void> setIdleMinutes(int minutes) async {
    _idleMinutes = minutes;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_idleKey, minutes);
    touch();
    notifyListeners();
  }

  Future<void> setLeaveSeconds(int seconds) async {
    _leaveSeconds = seconds;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_leaveKey, seconds);
    notifyListeners();
  }

  Future<void> setHideContent(bool on) async {
    _hide = on;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(_hideKey, on);
    await _applyWindow();
    notifyListeners();
  }

  /// Locks now.
  void lock() {
    if (!_enabled || _locked) return;
    _locked = true;
    _idle?.cancel();
    _leaveTimer?.cancel();
    onLock?.call();
    appLog.add('app lock locked');
    notifyListeners();
  }

  /// A try at the lock screen with [pin].
  Future<UnlockResult> unlock(String pin) async {
    if (lockedUntil != null) return UnlockResult.lockedOut;
    if (await check(pin)) {
      await _opened();
      return UnlockResult.ok;
    }
    _failures++;
    final wait = lockoutAfter(_failures);
    _until = wait == null ? null : _now().add(wait);
    final prefs = await SharedPreferences.getInstance();
    await prefs.setInt(_failsKey, _failures);
    if (_until == null) {
      await prefs.remove(_untilKey);
    } else {
      await prefs.setInt(_untilKey, _until!.millisecondsSinceEpoch);
    }
    _armUntilTimer();
    appLog.add('app lock wrong pin');
    notifyListeners();
    return wait == null ? UnlockResult.wrong : UnlockResult.lockedOut;
  }

  /// The biometric prompt, on the lock screen. A success opens the app.
  Future<BiometricResult> unlockWithBiometrics() async {
    if (!_enabled || !_biometricsOn) return BiometricResult.unavailable;
    final result = await biometrics.authenticate('Unlock Jeansh');
    if (result == BiometricResult.success) await _opened();
    return result;
  }

  Future<void> _opened() async {
    _locked = false;
    _covered = false;
    await _clearFailures();
    appLog.add('app lock unlocked');
    touch();
    notifyListeners();
  }

  Future<void> _clearFailures() async {
    _failures = 0;
    _until = null;
    _untilTimer?.cancel();
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(_failsKey);
    await prefs.remove(_untilKey);
  }

  /// The user did something: the idle clock starts again.
  void touch() {
    _idle?.cancel();
    if (!_enabled || _locked || _idleMinutes == 0) return;
    _idle = Timer(Duration(minutes: _idleMinutes), lock);
  }

  /// The app's lifecycle, forwarded by the gate.
  void lifecycle(AppLifecycleState state) {
    if (!_enabled) return;
    switch (state) {
      case AppLifecycleState.inactive:
        // The app switcher's snapshot is taken from here on iOS and macOS.
        if (_hide && _snapshotsOnInactive && !_locked) {
          _covered = true;
          notifyListeners();
        }
      case AppLifecycleState.hidden:
      case AppLifecycleState.paused:
        _leftAt ??= _now();
        if (_leaveSeconds == 0) {
          lock();
        } else {
          _leaveTimer ??= Timer(Duration(seconds: _leaveSeconds), lock);
        }
      case AppLifecycleState.resumed:
        final left = _leftAt;
        _leftAt = null;
        _leaveTimer?.cancel();
        _leaveTimer = null;
        if (left != null &&
            !_locked &&
            !_now().isBefore(left.add(Duration(seconds: _leaveSeconds)))) {
          lock();
        }
        if (_covered) {
          _covered = false;
          notifyListeners();
        }
        touch();
      case AppLifecycleState.detached:
        break;
    }
  }

  /// Whether this platform draws its app-switcher snapshot at `inactive`.
  @visibleForTesting
  static bool? snapshotsOnInactiveOverride;
  static bool get _snapshotsOnInactive =>
      snapshotsOnInactiveOverride ??
      (defaultTargetPlatform == TargetPlatform.iOS ||
          defaultTargetPlatform == TargetPlatform.macOS);

  Future<void> _applyWindow() => window.set(_enabled && _hide);

  void _armUntilTimer() {
    _untilTimer?.cancel();
    final until = lockedUntil;
    if (until == null) return;
    _untilTimer = Timer(until.difference(_now()), notifyListeners);
  }

  @override
  void dispose() {
    _idle?.cancel();
    _leaveTimer?.cancel();
    _untilTimer?.cancel();
    super.dispose();
  }
}

/// The app's one; `main` reads it before the first frame.
final appLock = AppLock();
