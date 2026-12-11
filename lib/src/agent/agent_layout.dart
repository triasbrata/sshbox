import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../telemetry/app_log.dart';

/// Where an Agent mode window keeps its agent tabs.
enum AgentTabsPlace {
  /// A strip over the conversation.
  top,

  /// A section of the left column, under the workspaces.
  side,
}

/// This device's choice of [AgentTabsPlace] and how the left column is shared
/// between its two sections. Per device, a local preference, apart from the
/// main tab strip's own position. A phone ignores both.
class AgentLayoutSetting extends ChangeNotifier {
  static const _placeKey = 'sshbox.agent.tabs.place';
  static const _splitKey = 'sshbox.agent.tabs.split';

  /// Narrower than this the window keeps the drawer and the tabs row.
  static const double narrowBelow = 600;

  AgentTabsPlace _place = AgentTabsPlace.top;
  AgentTabsPlace get place => _place;

  /// The share of the column the WORKSPACES section takes, 0.15 to 0.85.
  double _split = 0.5;
  double get split => _split;

  bool _loaded = false;

  Future<void> load() async {
    if (_loaded) return;
    _loaded = true;
    try {
      final prefs = await SharedPreferences.getInstance();
      final name = prefs.getString(_placeKey);
      _place =
          AgentTabsPlace.values.where((p) => p.name == name).firstOrNull ??
          AgentTabsPlace.top;
      _split = (prefs.getDouble(_splitKey) ?? 0.5).clamp(0.15, 0.85);
      notifyListeners();
    } catch (_) {
      // Defaults stand.
    }
  }

  Future<void> choose(AgentTabsPlace place) async {
    _place = place;
    notifyListeners();
    appLog.add('setting agent tabs ${place.name}');
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString(_placeKey, place.name);
    } catch (_) {}
  }

  /// Follows a drag of the divider; [save] once it ends.
  void drag(double fraction) {
    _split = fraction.clamp(0.15, 0.85);
    notifyListeners();
  }

  Future<void> save() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setDouble(_splitKey, _split);
    } catch (_) {}
  }

  @visibleForTesting
  void reset() {
    _place = AgentTabsPlace.top;
    _split = 0.5;
    _loaded = false;
  }
}

final agentLayout = AgentLayoutSetting();
