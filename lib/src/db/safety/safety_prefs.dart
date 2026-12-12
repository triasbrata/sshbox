import 'package:shared_preferences/shared_preferences.dart';

/// App-wide choices for safe mode, kept in the preferences.
class DbSafetyPrefs {
  const DbSafetyPrefs._();

  static const biometricsKey = 'sshbox.db.safeBiometrics';

  /// Whether safe mode asks the device for a fingerprint or face. On until the
  /// user turns it off; where the device has none, the gate asks for a typed
  /// confirmation instead.
  static Future<bool> biometricsEnabled() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      return prefs.getBool(biometricsKey) ?? true;
    } catch (_) {
      return true;
    }
  }

  static Future<void> setBiometricsEnabled(bool on) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setBool(biometricsKey, on);
  }
}
