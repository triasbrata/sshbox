import 'dart:async';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:shared_preferences/shared_preferences.dart';

import '../platform.dart';
import 'termul/termul_theme.dart';

/// One section of the Settings page: a row in its list, and the settings
/// under it. [id] is what the page remembers and what each [SettingEntry]
/// names.
class SettingsSection {
  const SettingsSection({
    required this.id,
    required this.title,
    required this.summary,
    this.available = _always,
  });

  final String id;
  final String title;

  /// A line under the name in the list: what is inside.
  final String summary;

  /// Whether this platform has the section at all.
  final bool Function() available;
}

bool _always() => true;
bool _desktop() => isDesktop;
bool _notWindows() =>
    isDesktop && defaultTargetPlatform != TargetPlatform.windows;
bool _twoLinkKeys() => switch (defaultTargetPlatform) {
  TargetPlatform.macOS ||
  TargetPlatform.linux ||
  TargetPlatform.windows => true,
  _ => false,
};

/// One setting, as search and the page's anchors know it. The page's widgets
/// wrap the setting in a [SettingAnchor] with the same [id], and a test holds
/// the two lists to each other, so a new setting cannot miss search.
class SettingEntry {
  const SettingEntry(
    this.id,
    this.label,
    this.sectionId, {
    this.help = '',
    this.keywords = const [],
    this.available = _always,
  });

  final String id;
  final String label;
  final String sectionId;

  /// What the setting does, in a few words; searched, not shown.
  final String help;
  final List<String> keywords;

  /// Whether this platform has the setting.
  final bool Function() available;
}

/// The sections in the order the list shows them.
final List<SettingsSection> settingsSections = [
  const SettingsSection(
    id: 'theme',
    title: 'Theme',
    summary: 'Light or dark, colours',
  ),
  const SettingsSection(
    id: 'terminal',
    title: 'Terminal',
    summary: 'Font, text size, clipboard',
  ),
  const SettingsSection(
    id: 'keyboard',
    title: 'Keyboard',
    summary: 'Key bar, links, closing',
  ),
  const SettingsSection(
    id: 'tmux',
    title: 'tmux sessions',
    summary: 'Closing a tab, reminder',
  ),
  const SettingsSection(
    id: 'tabs',
    title: 'Tabs',
    summary: 'Position, Duplicate tab',
  ),
  const SettingsSection(id: 'git', title: 'Git', summary: 'Tab or drawer'),
  const SettingsSection(
    id: 'database',
    title: 'Database',
    summary: 'Safe mode, biometrics',
  ),
  const SettingsSection(
    id: 'chat',
    title: 'Chat',
    summary: 'What sends a message',
  ),
  SettingsSection(
    id: 'local',
    title: 'Local shell',
    summary: 'tmux for local shells',
    available: _desktop,
  ),
  const SettingsSection(
    id: 'notifications',
    title: 'Notifications',
    summary: 'Relay keys',
  ),
  const SettingsSection(
    id: 'security',
    title: 'Security',
    summary: 'PIN, biometrics, idle lock',
  ),
  const SettingsSection(
    id: 'privacy',
    title: 'Privacy',
    summary: 'Telemetry, report a bug',
  ),
  SettingsSection(
    id: 'updates',
    title: 'Updates',
    summary: 'Check for a newer build',
    available: _desktop,
  ),
  const SettingsSection(
    id: 'about',
    title: 'About',
    summary: 'Credits and licences',
  ),
];

/// Every setting. A new one goes here and is wrapped in a [SettingAnchor] of
/// the same id.
final List<SettingEntry> settingsIndex = [
  const SettingEntry(
    'theme.mode',
    'Theme',
    'theme',
    help: 'light, dark or the system\'s',
    keywords: ['light', 'dark', 'system', 'appearance', 'mode', 'night'],
  ),
  const SettingEntry(
    'theme.colours',
    'Colours',
    'theme',
    help: 'the colour theme of the app and the terminal',
    keywords: [
      'color',
      'colors',
      'scheme',
      'palette',
      'dracula',
      'nord',
      'gruvbox',
      'solarized',
      'catppuccin',
      'tokyo',
    ],
  ),
  const SettingEntry(
    'terminal.ui_size',
    'UI text size',
    'terminal',
    help: 'the size of tabs, menus, dialogs and settings',
    keywords: ['font', 'zoom', 'scale', 'interface', 'chrome', 'bigger'],
  ),
  const SettingEntry(
    'terminal.content_size',
    'Content text size',
    'terminal',
    help: 'the size of text read in a tab: terminal, editor, chat',
    keywords: ['font', 'size', 'zoom', 'editor', 'chat', 'bigger'],
  ),
  const SettingEntry(
    'terminal.font',
    'Terminal font',
    'terminal',
    help: 'the typeface of the terminal, installed fonts too',
    keywords: [
      'monospace',
      'nerd',
      'typeface',
      'jetbrains',
      'fira',
      'cascadia',
      'ligatures',
    ],
  ),
  const SettingEntry(
    'terminal.clipboard',
    'Programs may copy to the clipboard',
    'terminal',
    help: 'whether a program on the host can put text on the clipboard',
    keywords: ['osc 52', 'yank', 'copy', 'paste', 'ask', 'never'],
  ),
  SettingEntry(
    'terminal.copy_select',
    'Copy on select',
    'terminal',
    help: 'text selected with the mouse goes to the clipboard',
    keywords: ['mouse', 'selection', 'clipboard'],
    available: _desktop,
  ),
  SettingEntry(
    'terminal.jeansh_command',
    'Add the jeansh command to this computer',
    'terminal',
    help: 'jeansh <file> in a terminal opens that file in a tab',
    keywords: ['open', 'file', 'cli', 'path', 'local bin', 'command'],
    available: _notWindows,
  ),
  const SettingEntry(
    'keyboard.keybar',
    'Key bar',
    'keyboard',
    help: 'the keys above the keyboard in a terminal, and their order',
    keywords: ['keys', 'toolbar', 'arrows', 'ctrl', 'esc', 'tab', 'custom'],
  ),
  SettingEntry(
    'keyboard.link_modifier',
    'Open links with',
    'keyboard',
    help: 'the key held with a click to open a link in the terminal',
    keywords: ['cmd', 'ctrl', 'alt', 'click', 'url', 'hyperlink', 'modifier'],
    available: _twoLinkKeys,
  ),
  const SettingEntry(
    'keyboard.ask_closing',
    'Ask before closing',
    'keyboard',
    help: 'asks first when a pane, tab or window is closed from the keyboard',
    keywords: ['confirm', 'close', 'quit', 'shortcut', 'accident'],
  ),
  const SettingEntry(
    'tmux.closing',
    'Closing a tmux tab',
    'tmux',
    help: 'end the session or keep it running on the host',
    keywords: [
      'tmux',
      'detach',
      'keep running',
      'session',
      'sessions',
      'close',
      'resume',
    ],
  ),
  const SettingEntry(
    'tmux.reminder',
    'Remind me when a computer has more than',
    'tmux',
    help: 'say so once after connecting when many sessions run',
    keywords: ['tmux', 'reminder', 'limit', 'sessions', 'session', 'count'],
  ),
  const SettingEntry(
    'tabs.position',
    'Tab position',
    'tabs',
    help: 'the tab strip along the top or down a side',
    keywords: ['top', 'left', 'right', 'side', 'strip', 'vertical'],
  ),
  const SettingEntry(
    'tabs.agent',
    'Agent tabs',
    'tabs',
    help: 'in an Agent mode window, the agents on top or in the left column',
    keywords: ['agent', 'top', 'side', 'left', 'column', 'workspace'],
  ),
  const SettingEntry(
    'tabs.duplicate',
    'Duplicate tab',
    'tabs',
    help: 'open the same folder and run the program again, or an empty shell',
    keywords: ['duplicate', 'copy', 'folder', 'pwd', 'program', 'run', 'empty'],
  ),
  const SettingEntry(
    'tabs.duplicate_trust',
    'Trusted to run again',
    'tabs',
    help: 'programs and hosts Duplicate session runs without asking',
    keywords: ['duplicate', 'trust', 'forget', 'remove', 'program', 'host'],
  ),
  const SettingEntry(
    'git.panel',
    'Open the git panel as',
    'git',
    help: 'a tab beside the shell or a drawer over the terminal',
    keywords: ['tab', 'drawer', 'repository', 'diff', 'commit'],
  ),
  const SettingEntry(
    'database.biometrics',
    'Biometrics for safe mode',
    'database',
    help: 'ask the device\'s fingerprint or face before a protected command',
    keywords: [
      'safe mode',
      'fingerprint',
      'face id',
      'touch id',
      'hello',
      'biometric',
      'confirm',
      'read-only',
      'production',
    ],
  ),
  const SettingEntry(
    'chat.send',
    'Send a message with',
    'chat',
    help: 'Enter or the chord sends, the other makes a new line',
    keywords: ['enter', 'ctrl', 'cmd', 'newline', 'shift', 'submit', 'claude'],
  ),
  SettingEntry(
    'local.tmux',
    'Use tmux in the Local shell',
    'local',
    help: 'panes split and sessions outlive the app where tmux is found',
    keywords: [
      'tmux',
      'detach',
      'session',
      'sessions',
      'multiplexer',
      'panes',
      'wsl',
    ],
    available: _desktop,
  ),
  SettingEntry(
    'local.tmux_path',
    'tmux binary',
    'local',
    help: 'the tmux to run, found by itself when empty',
    keywords: ['tmux', 'path', 'homebrew', 'executable'],
    available: _notWindows,
  ),
  const SettingEntry(
    'notifications.reset',
    'Reset notification keys',
    'notifications',
    help: 'revoke every host\'s relay key',
    keywords: ['push', 'relay', 'revoke', 'fcm', 'key', 'servers'],
  ),
  const SettingEntry(
    'security.app_lock',
    'App lock',
    'security',
    help: 'ask for a PIN or password to open Jeansh',
    keywords: [
      'lock',
      'biometric',
      'biometrics',
      'fingerprint',
      'face',
      'pin',
      'password',
      'idle',
      'screenshot',
      'app switcher',
    ],
  ),
  const SettingEntry(
    'privacy.telemetry',
    'Telemetry',
    'privacy',
    help: 'a daily count and crash reports, nothing about your hosts',
    keywords: ['analytics', 'crash', 'sentry', 'data', 'usage', 'tracking'],
  ),
  const SettingEntry(
    'privacy.report_bug',
    'Report a bug',
    'privacy',
    help: 'open an issue on GitHub or send one anonymously',
    keywords: ['issue', 'github', 'feedback', 'problem', 'support'],
  ),
  SettingEntry(
    'updates.check',
    'Check for updates',
    'updates',
    help: 'look for a newer build and install it',
    keywords: ['upgrade', 'version', 'release', 'download', 'restart'],
    available: _desktop,
  ),
  const SettingEntry(
    'about.termul',
    'Design based on termul by Iyan Qalbi',
    'about',
    help: 'the kit this look is built from',
    keywords: ['credit', 'author', 'design', 'github'],
  ),
  const SettingEntry(
    'about.author',
    'Iyan Qalbi on GitHub',
    'about',
    help: 'the author of termul',
    keywords: ['credit', 'author', 'github'],
  ),
  const SettingEntry(
    'about.licences',
    'Open-source licences',
    'about',
    help: 'the licence of every package and font Jeansh ships',
    keywords: ['license', 'licenses', 'legal', 'packages', 'oss'],
  ),
];

/// The sections this platform has.
List<SettingsSection> availableSections() => [
  for (final s in settingsSections)
    if (s.available()) s,
];

SettingsSection? settingsSectionById(String id) {
  for (final s in settingsSections) {
    if (s.id == id) return s;
  }
  return null;
}

SettingEntry? settingEntryById(String id) {
  for (final e in settingsIndex) {
    if (e.id == id) return e;
  }
  return null;
}

/// Whether the setting is on this platform: what its widget checks, so the
/// page and the index never disagree.
bool settingAvailable(String id) =>
    (settingEntryById(id) ?? (throw ArgumentError('no setting $id')))
        .available();

/// The settings that match [query], best first: every word typed must be in
/// the setting's label, its help, its section's name or a keyword; a word at
/// the start of the label ranks above one inside it, above one in a keyword,
/// above the rest. Nothing typed matches nothing.
List<SettingEntry> searchSettings(String query) {
  final words = query
      .toLowerCase()
      .split(RegExp(r'\s+'))
      .where((w) => w.isNotEmpty)
      .toList();
  if (words.isEmpty) return const [];
  final scored = <(int, int, SettingEntry)>[];
  for (var i = 0; i < settingsIndex.length; i++) {
    final e = settingsIndex[i];
    final section = settingsSectionById(e.sectionId);
    if (!e.available() || section == null || !section.available()) continue;
    final label = e.label.toLowerCase();
    final keys = e.keywords.map((k) => k.toLowerCase()).toList();
    final help = e.help.toLowerCase();
    final sectionName = section.title.toLowerCase();
    var total = 0;
    var ok = true;
    for (final w in words) {
      final int score;
      if (label.startsWith(w) || label.contains(' $w')) {
        score = 0;
      } else if (label.contains(w)) {
        score = 1;
      } else if (keys.any((k) => k.contains(w))) {
        score = 2;
      } else if (sectionName.contains(w)) {
        score = 3;
      } else if (help.contains(w)) {
        score = 4;
      } else {
        ok = false;
        break;
      }
      total += score;
    }
    if (ok) scored.add((total, i, e));
  }
  scored.sort((a, b) {
    final c = a.$1.compareTo(b.$1);
    return c != 0 ? c : a.$2.compareTo(b.$2);
  });
  return [for (final s in scored) s.$3];
}

/// The last section opened in Settings, kept for the next time. `main` reads
/// the saved one in.
class SettingsSectionSetting extends ValueNotifier<String?> {
  SettingsSectionSetting() : super(null);

  static const _key = 'sshbox.settings.section';

  Future<void> load() async {
    final prefs = await SharedPreferences.getInstance();
    value = prefs.getString(_key);
  }

  Future<void> choose(String id) async {
    value = id;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(_key, id);
  }
}

/// The app's one.
final settingsSection = SettingsSectionSetting();

/// Where each [SettingAnchor] is, so a search result can scroll to its
/// setting and light it for a moment.
class SettingsAnchors {
  final Map<String, GlobalKey> _keys = {};
  final ValueNotifier<String?> highlighted = ValueNotifier(null);
  Timer? _timer;
  bool _disposed = false;

  GlobalKey keyFor(String id) => _keys.putIfAbsent(id, GlobalKey.new);

  /// Scrolls to [id] once it is on screen, which may be a frame or two after
  /// its section was picked, and lights it for a moment.
  void reveal(String id, {int tries = 0}) {
    if (_disposed) return;
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (_disposed) return;
      final context = _keys[id]?.currentContext;
      if (context != null && context.mounted) {
        Scrollable.ensureVisible(
          context,
          alignment: 0.1,
          duration: const Duration(milliseconds: 200),
        );
        highlighted.value = id;
        _timer?.cancel();
        _timer = Timer(const Duration(milliseconds: 1600), () {
          if (!_disposed && highlighted.value == id) highlighted.value = null;
        });
      } else if (tries < 12) {
        reveal(id, tries: tries + 1);
      }
    });
    WidgetsBinding.instance.ensureVisualUpdate();
  }

  void dispose() {
    _disposed = true;
    _timer?.cancel();
    highlighted.dispose();
  }
}

class SettingsScope extends InheritedWidget {
  const SettingsScope({super.key, required this.anchors, required super.child});

  final SettingsAnchors anchors;

  static SettingsAnchors? maybeOf(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<SettingsScope>()?.anchors;

  @override
  bool updateShouldNotify(SettingsScope old) => anchors != old.anchors;
}

/// Marks one setting in the page: the place a search result scrolls to and
/// lights. [id] must be in [settingsIndex].
class SettingAnchor extends StatelessWidget {
  const SettingAnchor({super.key, required this.id, required this.child})
    : assert(id != '');

  final String id;
  final Widget child;

  @override
  Widget build(BuildContext context) {
    assert(
      settingEntryById(id) != null,
      'SettingAnchor "$id" is not in settingsIndex',
    );
    final anchors = SettingsScope.maybeOf(context);
    if (anchors == null) return child;
    final p = TermulThemeData.of(context).palette;
    return KeyedSubtree(
      key: anchors.keyFor(id),
      child: ValueListenableBuilder<String?>(
        valueListenable: anchors.highlighted,
        builder: (context, lit, child) => AnimatedContainer(
          key: ValueKey('setting-highlight:$id'),
          duration: const Duration(milliseconds: 200),
          decoration: BoxDecoration(
            color: lit == id ? p.selection : Colors.transparent,
          ),
          child: child,
        ),
        child: child,
      ),
    );
  }
}
