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

/// How the right panel (File and Git) of an agent is shown.
enum AgentPanelState {
  /// A thin rail with an icon for each section.
  minimized,

  /// A column of [AgentLayoutSetting.panelWidth].
  normal,

  /// Wide, about half the window, for reading lists and diffs.
  expanded,
}

/// How big the project's terminal is.
enum AgentTerminalSize {
  /// One bar.
  folded,

  /// [AgentLayoutSetting.terminalHeight] high.
  normal,

  /// Nearly all the conversation's area.
  maximized,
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

  static const _panelKey = 'sshbox.agent.panel.state';
  static const _widthKey = 'sshbox.agent.panel.width';
  static const _panelSplitKey = 'sshbox.agent.panel.split';
  static const _fileCollapsedKey = 'sshbox.agent.panel.fileCollapsed';
  static const _gitCollapsedKey = 'sshbox.agent.panel.gitCollapsed';

  static const minWidth = 240.0;
  static const maxWidth = 520.0;

  AgentPanelState _panel = AgentPanelState.normal;
  AgentPanelState get panel => _panel;
  double _panelWidth = 300;
  double get panelWidth => _panelWidth;

  /// The share of the panel the File section takes when Git is shown too.
  double _panelSplit = 0.5;
  double get panelSplit => _panelSplit;
  bool _fileCollapsed = false;
  bool get fileCollapsed => _fileCollapsed;
  bool _gitCollapsed = false;
  bool get gitCollapsed => _gitCollapsed;

  Future<void> _put(Future<void> Function(SharedPreferences p) w) async {
    try {
      await w(await SharedPreferences.getInstance());
    } catch (_) {}
  }

  Future<void> setPanel(AgentPanelState s) async {
    if (_panel == s) return;
    _panel = s;
    notifyListeners();
    await _put((p) => p.setString(_panelKey, s.name));
  }

  void dragPanelWidth(double w) {
    _panelWidth = w.clamp(minWidth, maxWidth);
    notifyListeners();
  }

  Future<void> savePanelWidth() =>
      _put((p) => p.setDouble(_widthKey, _panelWidth));

  void dragPanelSplit(double f) {
    _panelSplit = f.clamp(0.15, 0.85);
    notifyListeners();
  }

  Future<void> savePanelSplit() =>
      _put((p) => p.setDouble(_panelSplitKey, _panelSplit));

  Future<void> setFileCollapsed(bool v) async {
    _fileCollapsed = v;
    notifyListeners();
    await _put((p) => p.setBool(_fileCollapsedKey, v));
  }

  Future<void> setGitCollapsed(bool v) async {
    _gitCollapsed = v;
    notifyListeners();
    await _put((p) => p.setBool(_gitCollapsedKey, v));
  }

  static const _termKey = 'sshbox.agent.terminal.size';
  static const _termHeightKey = 'sshbox.agent.terminal.height';
  static const minTerminalHeight = 100.0;
  static const maxTerminalHeight = 600.0;

  AgentTerminalSize _terminal = AgentTerminalSize.normal;
  AgentTerminalSize get terminal => _terminal;
  double _terminalHeight = 190;
  double get terminalHeight => _terminalHeight;

  /// Whether the user has picked a size: until then a phone has it folded.
  bool _terminalChosen = false;
  bool get terminalChosen => _terminalChosen;

  Future<void> setTerminal(AgentTerminalSize s) async {
    _terminal = s;
    _terminalChosen = true;
    notifyListeners();
    await _put((p) => p.setString(_termKey, s.name));
  }

  void dragTerminalHeight(double h) {
    _terminalHeight = h.clamp(minTerminalHeight, maxTerminalHeight);
    notifyListeners();
  }

  Future<void> saveTerminalHeight() =>
      _put((p) => p.setDouble(_termHeightKey, _terminalHeight));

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
      final panel = prefs.getString(_panelKey);
      _panel =
          AgentPanelState.values.where((p) => p.name == panel).firstOrNull ??
          AgentPanelState.normal;
      _panelWidth = (prefs.getDouble(_widthKey) ?? 300).clamp(
        minWidth,
        maxWidth,
      );
      _panelSplit = (prefs.getDouble(_panelSplitKey) ?? 0.5).clamp(0.15, 0.85);
      final term = prefs.getString(_termKey);
      _terminalChosen = term != null;
      _terminal =
          AgentTerminalSize.values.where((t) => t.name == term).firstOrNull ??
          AgentTerminalSize.normal;
      _terminalHeight = (prefs.getDouble(_termHeightKey) ?? 190).clamp(
        minTerminalHeight,
        maxTerminalHeight,
      );
      _fileCollapsed = prefs.getBool(_fileCollapsedKey) ?? false;
      _gitCollapsed = prefs.getBool(_gitCollapsedKey) ?? false;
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
    _panel = AgentPanelState.normal;
    _panelWidth = 300;
    _panelSplit = 0.5;
    _fileCollapsed = false;
    _gitCollapsed = false;
    _terminal = AgentTerminalSize.normal;
    _terminalHeight = 190;
    _terminalChosen = false;
    _loaded = false;
  }
}

final agentLayout = AgentLayoutSetting();
