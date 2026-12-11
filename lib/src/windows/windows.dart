import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:flutter/widgets.dart'
    show BuildContext, GlobalKey, InheritedWidget, NavigatorState;
import 'package:shared_preferences/shared_preferences.dart';

import '../models/host_profile.dart';
import '../session/session_manager.dart';
import '../telemetry/app_log.dart';
import '../session/tab_tag.dart';
import '../ui/tab_groups.dart';

/// Whether the window a widget is in is the one the user is in, the key
/// window.
///
/// Flutter keeps one focus for every view, and a view whose scope gains it
/// asks the platform to make its window key. So a widget that takes the
/// focus, or a key, for its page while its window is not the key one pulls
/// that window forward again, and the click that switched windows is undone:
/// the user clicks until it holds. A page that takes focus by itself asks
/// [WindowKey.of] first. With no [WindowKey] above, a single window or a test,
/// it is always true.
class WindowKey extends InheritedWidget {
  const WindowKey({
    super.key,
    required this.isKey,
    required super.child,
    this.turns,
    this.isKeyNow,
  });

  final bool isKey;

  /// Notifies the moment the window set hears a window turn key, and
  /// [isKeyNow] answers for this window then. A rebuild, and the frame it
  /// waits for, can come seconds later; a page that has to take the typing
  /// listens here instead.
  final Listenable? turns;
  final bool Function()? isKeyNow;

  static WindowKey? maybeOf(BuildContext context) =>
      context.getInheritedWidgetOfExactType<WindowKey>();

  static bool of(BuildContext context) =>
      context.dependOnInheritedWidgetOfExactType<WindowKey>()?.isKey ?? true;

  @override
  bool updateShouldNotify(WindowKey old) => isKey != old.isKey;
}

/// Where a window is: its top left, its size, and whether it is maximized.
/// What the runner reports as a window moves, and what is saved to open the
/// window there again.
@immutable
class WindowFrame {
  const WindowFrame({
    required this.x,
    required this.y,
    required this.width,
    required this.height,
    this.maximized = false,
  });

  final double x;
  final double y;
  final double width;
  final double height;
  final bool maximized;

  Map<String, Object?> toJson() => {
    'x': x,
    'y': y,
    'width': width,
    'height': height,
    'maximized': maximized,
  };

  /// A frame from what was saved or what a runner sent, or null for
  /// anything that is not one: a file somebody edited, or an older build's.
  /// Every number within ±100000, and a size of at least 1.
  static WindowFrame? fromJson(Object? json) {
    if (json is! Map) return null;
    double? number(String key) {
      final value = json[key];
      if (value is! num || !value.isFinite || value.abs() > 100000) return null;
      return value.toDouble();
    }

    final x = number('x');
    final y = number('y');
    final width = number('width');
    final height = number('height');
    if (x == null || y == null || width == null || height == null) return null;
    if (width < 1 || height < 1) return null;
    return WindowFrame(
      x: x,
      y: y,
      width: width,
      height: height,
      maximized: json['maximized'] == true,
    );
  }

  @override
  bool operator ==(Object other) =>
      other is WindowFrame &&
      other.x == x &&
      other.y == y &&
      other.width == width &&
      other.height == height &&
      other.maximized == maximized;

  @override
  int get hashCode => Object.hash(x, y, width, height, maximized);
}

/// What the runner tells the app about its windows.
sealed class WindowEvent {
  const WindowEvent(this.id);

  final int id;
}

/// A window's view is there to draw into. [viewId] is Flutter's id for it.
class WindowOpened extends WindowEvent {
  const WindowOpened(super.id, this.viewId);

  final int viewId;
}

/// The user focused this window: keys, links and shares go to it.
class WindowFocused extends WindowEvent {
  const WindowFocused(super.id);
}

/// The user asked to close this window, with its button or a key. Nothing
/// closes until the app answers with [WindowBackend.close].
class WindowCloseRequested extends WindowEvent {
  const WindowCloseRequested(super.id);
}

/// The window is gone, for whatever reason.
class WindowClosed extends WindowEvent {
  const WindowClosed(super.id);
}

/// The window moved or was resized.
class WindowMoved extends WindowEvent {
  const WindowMoved(super.id, this.frame);

  final WindowFrame frame;
}

/// The one small interface the app's windows go through: each platform's
/// runner is behind it, so a platform that cannot open a second window says
/// so and the app stays as it was, with one.
///
/// Window 0 is the window the app starts with, whose view is Flutter's
/// implicit view, 0. It is never destroyed while the app runs, the engine
/// assuming that view always exists: [close] on it hides it, and [open]
/// shows it again before it makes a new one.
abstract interface class WindowBackend {
  /// Whether this runner can open more than one window.
  Future<bool> get supported;

  /// Flutter's id for the view of the window the app starts with: 0, the
  /// engine's implicit view, where a runner has one. A Mac, which opens
  /// windows by turning the engine's several views on, has none, and its
  /// first window's view is 1.
  Future<int> get firstView;

  Stream<WindowEvent> get events;

  /// Opens a window, at [frame] when given; its [WindowOpened] follows.
  /// Null when the runner could not.
  Future<int?> open({WindowFrame? frame});

  Future<void> close(int id);

  Future<void> activate(int id);

  /// Moves and sizes window [id] to [frame]. A runner that cannot leaves the
  /// window where it is.
  Future<void> place(int id, WindowFrame frame);

  /// Takes window [id] off the screen at once, so it takes no more input,
  /// before the app drops its view from the tree and then closes it. A
  /// pointer over a window whose view is gone is an event for a view that is
  /// not there. The first window, whose view stays, is not hidden.
  Future<void> hide(int id);
}

/// No second window: mobile, a runner without the native half, and tests.
class SingleWindow implements WindowBackend {
  const SingleWindow();

  @override
  Future<bool> get supported async => false;

  @override
  Future<int> get firstView async => 0;

  @override
  Stream<WindowEvent> get events => const Stream.empty();

  @override
  Future<int?> open({WindowFrame? frame}) async => null;

  @override
  Future<void> close(int id) async {}

  @override
  Future<void> activate(int id) async {}

  @override
  Future<void> place(int id, WindowFrame frame) async {}

  @override
  Future<void> hide(int id) async {}
}

/// The runner's half, over the `sshbox/windows` channel.
///
/// Calls to it: `supported`, `open` (an optional frame, answering the new
/// window's id), `close` and `activate` (a window id). Calls from it:
/// `opened` (id, viewId), `focused`, `closeRequested`, `closed` (an id) and
/// `moved` (id and a frame).
class ChannelWindowBackend implements WindowBackend {
  ChannelWindowBackend([MethodChannel? channel])
    : _channel = channel ?? const MethodChannel('sshbox/windows') {
    _channel.setMethodCallHandler(_heard);
  }

  final MethodChannel _channel;
  final _events = StreamController<WindowEvent>.broadcast();

  @override
  Stream<WindowEvent> get events => _events.stream;

  @override
  Future<bool> get supported async {
    try {
      // The engine's id goes with it: a runner that opens windows through
      // the engine's C API, as Windows' does, finds the engine by it.
      return await _channel.invokeMethod<bool>(
            'supported',
            PlatformDispatcher.instance.engineId,
          ) ??
          false;
    } on MissingPluginException {
      return false;
    } on PlatformException {
      return false;
    }
  }

  @override
  Future<int> get firstView async {
    try {
      return await _channel.invokeMethod<int>('firstView') ?? 0;
    } on MissingPluginException {
      return 0;
    } on PlatformException {
      return 0;
    }
  }

  @override
  Future<int?> open({WindowFrame? frame}) async {
    try {
      return await _channel.invokeMethod<int>('open', frame?.toJson());
    } on PlatformException {
      return null;
    }
  }

  @override
  Future<void> close(int id) => _channel.invokeMethod<void>('close', id);

  @override
  Future<void> activate(int id) => _channel.invokeMethod<void>('activate', id);

  @override
  Future<void> hide(int id) async {
    try {
      await _channel.invokeMethod<void>('hide', id);
    } on MissingPluginException {
      // A runner without it leaves the window up until it closes.
    } on PlatformException {
      // The same.
    }
  }

  @override
  Future<void> place(int id, WindowFrame frame) async {
    try {
      await _channel.invokeMethod<void>('place', {'id': id, ...frame.toJson()});
    } on MissingPluginException {
      // A runner without it leaves the window where it is.
    } on PlatformException {
      // The same.
    }
  }

  Future<Object?> _heard(MethodCall call) async {
    final arguments = call.arguments;
    if (arguments is int) {
      switch (call.method) {
        case 'focused':
          _events.add(WindowFocused(arguments));
        case 'closeRequested':
          _events.add(WindowCloseRequested(arguments));
        case 'closed':
          _events.add(WindowClosed(arguments));
      }
    } else if (arguments is Map) {
      final id = arguments['id'];
      if (id is! int) return null;
      switch (call.method) {
        case 'opened':
          final view = arguments['viewId'];
          if (view is int) _events.add(WindowOpened(id, view));
        case 'moved':
          final frame = WindowFrame.fromJson(arguments);
          if (frame != null) _events.add(WindowMoved(id, frame));
      }
    }
    return null;
  }
}

/// One window of the app: the tabs it holds, and the navigator they sit in.
///
/// What lives in the process once, the hosts, keys, settings, chat and the
/// notification listeners, is not here: a window is only its own tabs.
class AppWindow {
  AppWindow({
    required this.id,
    required this.key,
    required this.sessions,
    this.frame,
    TabGroups? groups,
  }) : groups = groups ?? TabGroups();

  /// The runner's id for it, and null until it has one.
  int id;

  /// Flutter's id for its view, null until the runner says the view is up.
  int? viewId;

  /// The host this window is an Agent mode window of, or null for a window
  /// of tabs. An agent window is never saved or brought back: its workspaces
  /// are on the host, and opening the host makes it again.
  HostProfile? agentHost;

  /// Where its tabs are saved: see [SessionManager.savedKey].
  String key;

  final SessionManager sessions;

  /// The tab groups of its strip. Here rather than in the strip so a group
  /// moved from another window is waiting when the strip is built.
  final TabGroups groups;

  /// Where it was last seen, saved to open it there again.
  WindowFrame? frame;

  /// What the window's own `MaterialApp` navigates with.
  final navigator = GlobalKey<NavigatorState>();
}

/// Another window a tab can move to, and what to call it.
typedef MoveTarget = ({AppWindow window, String name});

/// What a move of tabs to another window takes along, which the strip
/// worked out from the tab the user chose.
class TabMove {
  const TabMove({
    this.sessionIds = const [],
    this.databases = const [],
    this.groups = const [],
    this.titles = const {},
    this.tags = const [],
    this.tagged = const {},
    this.keys = const [],
    this.show,
  });

  /// The stable keys of the tabs that move, which the window they leave
  /// forgets the titles and tags of.
  final List<String> keys;

  /// The titles the user gave the tabs that move, by stable key.
  final Map<String, String> titles;

  /// The tags that move whole, every tab of them moving, and their tabs by
  /// stable key. A tab whose tag stays behind leaves it.
  final List<TabTag> tags;
  final Map<String, String> tagged;

  /// The shells that move, with every tab hanging off each.
  final List<int> sessionIds;

  /// The databases' tabs that move.
  final List<DbTab> databases;

  /// The groups that move, each made new for the window it goes to, holding
  /// only the tabs that move.
  final List<TabGroup> groups;

  /// The tab the user chose, which is the one showing in the other window.
  final ({int? id, TabKind kind, String? path, WebTab? web, DbTab? db})? show;
}

/// Names for windows listed side by side: each window's own, with a number
/// after one that another shares.
List<String> windowNames(List<String> names) => [
  for (final (i, name) in names.indexed)
    names.where((other) => other == name).length == 1
        ? name
        : '$name (${names.take(i + 1).where((other) => other == name).length})',
];

/// What is saved of the windows: `sshbox.windows.v1` holds, for each open
/// window in order, where its tabs are saved and where it was. The first
/// window keeps the key every build before several windows saved its tabs
/// under, so what an older build saved comes back as that window's, and
/// with no registry at all there is that one window.
class WindowRegistry {
  const WindowRegistry();

  static const prefsKey = 'sshbox.windows.v1';

  Future<List<({String key, WindowFrame? frame})>> load() async {
    final prefs = await SharedPreferences.getInstance();
    try {
      final saved = jsonDecode(prefs.getString(prefsKey) ?? '{}');
      final windows = saved is Map ? saved['windows'] : null;
      return [
        if (windows is List)
          for (final window in windows)
            if (window is Map && _keyOk(window['key']))
              (
                key: window['key'] as String,
                frame: WindowFrame.fromJson(window['frame']),
              ),
      ];
    } on FormatException {
      return const [];
    }
  }

  Future<void> save(List<({String key, WindowFrame? frame})> windows) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString(
      prefsKey,
      jsonEncode({
        'windows': [
          for (final window in windows)
            {'key': window.key, 'frame': window.frame?.toJson()},
        ],
      }),
    );
  }

  /// Forgets a window's tabs.
  Future<void> forget(String key) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.remove(key);
  }

  /// A saved key is one this registry made, so what it is given back can
  /// never name another setting.
  static bool _keyOk(Object? key) =>
      key is String && RegExp(r'^sshbox\.tabs\.v1(\.w[0-9]+)?$').hasMatch(key);

  /// A key no window of [taken] has.
  static String newKey(Iterable<String> taken) {
    var n = 1;
    while (taken.contains('sshbox.tabs.v1.w$n')) {
      n++;
    }
    return 'sshbox.tabs.v1.w$n';
  }
}

/// Every open window, and which one the user is in.
///
/// Opening, closing and focus go through a [WindowBackend]; what each window
/// holds is the app's, handed over by [make] and [restore]. With a backend
/// that does not [WindowBackend.supported] the app has its one window, as it
/// always had.
class WindowSet extends ChangeNotifier {
  WindowSet({
    required this.backend,
    required AppWindow first,
    required this.make,
    required this.restore,
    bool multi = false,
    this.registry = const WindowRegistry(),
    this.settle = _noSettle,
  }) : // A named parameter cannot be private, and the field is.
       // ignore: prefer_initializing_formals
       _multi = multi {
    first
      ..id = 0
      ..viewId = 0;
    _windows[0] = first;
  }

  final WindowBackend backend;

  /// A window holding no tabs yet, with its own tab manager.
  final AppWindow Function(String key, WindowFrame? frame) make;

  /// Brings back the tabs a window had saved.
  final Future<void> Function(AppWindow window) restore;

  final WindowRegistry registry;

  /// Completes once a window removed from [windows] has left the tree, so its
  /// view is gone from the engine's side before the runner takes the native
  /// window down: a view still being drawn when it is removed was seen to
  /// take the whole app with it, now and then.
  final Future<void> Function() settle;

  static Future<void> _noSettle() async {}

  /// Whether the runner can open more than one window, as the app was told
  /// when it began, and as [start] asks again.
  bool get multi => _multi;
  bool _multi;

  final Map<int, AppWindow> _windows = {};
  StreamSubscription<WindowEvent>? _events;
  int _focused = 0;

  /// The window's tabs, asked before it closes: a yes closes it, a no keeps
  /// it. Left unset, a window closes with no question.
  Future<bool> Function(AppWindow window)? mayClose;

  /// Whether every close asks, the last window's included, which otherwise
  /// quits the app with no question. Null: never.
  bool Function()? alwaysAsk;

  List<AppWindow> get windows => List.unmodifiable(_windows.values);

  /// The window the user last focused, the first one at first.
  AppWindow get focused => _windows[_focused] ?? _windows.values.first;

  /// Starts with the window the app opened with and, where the runner can,
  /// brings back the others that were open when the app last went away. The
  /// first window saved is the one in the runner's first window, so what
  /// stood in it stands in it again.
  Future<void> start() async {
    final first = _windows[0]!;
    _multi = await backend.supported;
    notifyListeners();
    if (!_multi) {
      await restore(first);
      return;
    }
    first.viewId = await backend.firstView;
    notifyListeners();
    final saved = await registry.load();
    if (saved.isNotEmpty) {
      first
        ..key = saved.first.key
        ..frame = saved.first.frame;
      first.sessions.savedKey = saved.first.key;
    }
    _events = backend.events.listen(_heard);
    final restoring = restore(first);
    for (final other in saved.skip(1)) {
      final window = make(other.key, other.frame);
      final id = await backend.open(frame: other.frame);
      if (id == null) continue;
      _register(window, id);
      await restore(window);
    }
    await restoring;
  }

  /// Views the runner announced before its window was known here.
  final Map<int, int> _viewsEarly = {};

  void _register(AppWindow window, int id) {
    window.id = id;
    window.viewId ??= _viewsEarly.remove(id);
    _windows[id] = window;
    notifyListeners();
  }

  /// Opens an empty window, which is Cmd+N or Ctrl+N. Null where the runner
  /// cannot.
  Future<AppWindow?> openNew({HostProfile? agentHost}) async {
    if (!_multi) return null;
    final key = WindowRegistry.newKey([
      for (final window in _windows.values) window.key,
    ]);
    _log('openNew asked, the set is $_state');
    final window = make(key, null)..agentHost = agentHost;
    final id = await backend.open();
    if (id == null) return null;
    // The first window, hidden after it was closed, is opened again before
    // a new one is made, and answers with its own id.
    _log('openNew: runner gave id=$id');
    _register(window, id);
    _focused = id;
    await _save();
    return window;
  }

  /// Moves tabs from [from] to [to], or to a window opened for them when
  /// [to] is null, and brings that window to the front. The shells keep their
  /// connections: they are handed over, not closed and made again. [from]
  /// stays, on the tab it was in before, or on its host list when nothing
  /// else is left. Null when the move cannot be made: a window not in the
  /// set, [to] the same as [from], or a runner that opens no window.
  Future<AppWindow?> moveTabs(
    AppWindow from,
    TabMove move, {
    AppWindow? to,
  }) async {
    if (!identical(_windows[from.id], from)) return null;
    if (to != null && (identical(to, from) || !_windows.containsKey(to.id))) {
      return null;
    }
    final target = to ?? await openNew();
    if (target == null) return null;
    _log('moveTabs from id=${from.id} to id=${target.id} $_state');
    target.sessions.beginSaving();
    for (final id in move.sessionIds) {
      final session = from.sessions.release(id);
      if (session != null) target.sessions.adopt(session);
    }
    for (final tab in move.databases) {
      from.sessions.closeDb(tab);
      target.sessions.adoptDb(tab);
    }
    from.sessions.forgetTabs(move.keys);
    target.sessions.adoptTabState(
      titles: move.titles,
      tags: move.tags,
      tagged: move.tagged,
    );
    from.groups.forget([for (final g in move.groups) ...g.ids]);
    for (final group in move.groups) {
      target.groups.adopt(group);
    }
    final show = move.show;
    if (show != null) {
      target.sessions.select(
        show.id,
        kind: show.kind,
        path: show.path,
        web: show.web,
        // The tab the window has for that database, which is not the one
        // that moved if it already held the same one.
        db: show.db == null
            ? null
            : target.sessions.dbTabs
                  .where((tab) => tab.db.id == show.db!.db.id)
                  .firstOrNull,
      );
    }
    _focused = target.id;
    notifyListeners();
    await backend.activate(target.id);
    await _save();
    return target;
  }

  void _heard(WindowEvent event) {
    switch (event) {
      case WindowOpened(:final id, :final viewId):
        final window = _windows[id];
        if (window == null) {
          _viewsEarly[id] = viewId;
          return;
        }
        window.viewId = viewId;
        notifyListeners();
      case WindowFocused(:final id):
        if (_windows.containsKey(id)) {
          _focused = id;
          _log('window $id turned key (heard)');
          notifyListeners();
        }
      case WindowMoved(:final id, :final frame):
        final window = _windows[id];
        if (window == null || window.frame == frame) return;
        window.frame = frame;
        unawaited(_save());
      case WindowCloseRequested(:final id):
        final window = _windows[id];
        _log(
          'closeRequested by the runner id=$id known=${window != null} $_state',
        );
        if (window != null) unawaited(closeWindow(window));
      case WindowClosed(:final id):
        _gone(id);
    }
  }

  /// Closes [window] if the user lets it, asking first when it holds tabs.
  /// The last window closing is the app quitting: its tabs stay saved, and
  /// come back at the next start.
  ///
  /// Closes are decided one at a time, in the order asked: a close asked for
  /// while another is being decided waits its turn rather than being dropped
  /// or running over it. Only the deciding is in turn; what is left to do
  /// afterwards, the settle, the tabs, the saving and the runner, is not, so
  /// one that is slow holds up no other.
  /// Brings the next window in front, in the order they were opened, the
  /// one after the key window and round to the first; [reverse] the one
  /// before. With one window there is nothing to bring and nothing happens.
  Future<void> cycle({bool reverse = false}) async {
    final all = windows;
    if (all.length < 2) return;
    final at = all.indexWhere((window) => window.id == _focused);
    final from = at < 0 ? 0 : at;
    final target = all[(from + (reverse ? -1 : 1)) % all.length];
    _focused = target.id;
    notifyListeners();
    await backend.activate(target.id);
  }

  Future<void> closeWindow(AppWindow window) {
    _log('closeWindow asked id=${window.id} view=${window.viewId}');
    final decided = _turn.then((_) => _decide(window));
    // A failure to decide must not stop the closes behind it.
    _turn = decided.then((_) {}, onError: (_) {});
    return decided.then((finish) => finish?.call());
  }

  Future<void> _turn = Future.value();

  /// What closing [window] changes in the set, and what is left to do after
  /// it, or null when it is not closing.
  Future<Future<void> Function()?> _decide(AppWindow window) async {
    if (!_windows.containsKey(window.id) ||
        !identical(_windows[window.id], window)) {
      _log('close ignored: id=${window.id} is no window of the set $_state');
      return null;
    }
    Future<void> Function() quit() => () async {
      await backend.close(window.id);
      _log('runner close ${window.id} answered');
    };
    // The last window closing is the app quitting, which asks nothing unless
    // every close is asked.
    if (_windows.length <= 1 && alwaysAsk?.call() != true) {
      _log('close of the last window id=${window.id}: the app quits');
      return quit();
    }
    final ask = mayClose;
    if (ask != null && !await ask(window)) {
      _log('close of id=${window.id} refused by the user');
      return null;
    }
    // Asked, the set may have changed under the dialog.
    if (!identical(_windows[window.id], window)) {
      _log('close ignored after asking: id=${window.id} went meanwhile');
      return null;
    }
    if (_windows.length <= 1) {
      _log('close of the last window id=${window.id}: the app quits');
      return quit();
    }
    if (window.id == 0) {
      return _handOver(window);
    }
    // Off the screen first, then out of the tree.
    await backend.hide(window.id);
    _windows.remove(window.id);
    if (_focused == window.id) _focused = _windows.keys.first;
    notifyListeners();
    _log('closed id=${window.id}, the set is $_state');
    return () async {
      await settle();
      _log('settled for id=${window.id}');
      await window.sessions.retire();
      await registry.forget(window.key);
      await _save();
      await backend.close(window.id);
      _log('runner close ${window.id} answered');
    };
  }

  /// The first window closed while others are open. Its view is the engine's
  /// first, which cannot go while the app runs, so what the user sees go is
  /// done the other way round: another window's tabs, and its place, move into
  /// the first window, and that other window's own view, which can go, goes.
  /// The window the user closed is gone and the other stayed, with the same
  /// tabs where they were.
  Future<Future<void> Function()> _handOver(AppWindow closing) async {
    final heir = _windows.values.firstWhere((window) => window.id != 0);
    final heirId = heir.id;
    final place = heir.frame;
    // The heir's own window comes off the screen first, its view being about
    // to leave the tree, and the first window takes its place and size before
    // its view shows the heir's tabs.
    await backend.hide(heirId);
    if (place != null) await backend.place(0, place);
    final rest = [
      for (final window in _windows.values)
        if (window.id != 0 && window.id != heirId) window,
    ];
    _windows.clear();
    // In the first window's view, whichever it is: 0 where the runner has an
    // implicit view, and a Mac's first window has another.
    heir
      ..id = 0
      ..viewId = closing.viewId;
    // First, so the first window saved is the first window the runner has.
    _windows[0] = heir;
    for (final window in rest) {
      _windows[window.id] = window;
    }
    _focused = 0;
    notifyListeners();
    _log('handed over: heir was id=$heirId, the set is $_state');
    return () async {
      await settle();
      _log('settled for the handover');
      await closing.sessions.retire();
      await registry.forget(closing.key);
      await _save();
      await backend.close(heirId);
      _log('runner close $heirId answered');
    };
  }

  /// The set as the app log shows it: each window's id and view.
  String get _state =>
      '[${_windows.values.map((w) => '${w.id}@${w.viewId}').join(' ')}]';

  void _log(String message) => appLog.add('win: $message');

  /// A window that went without being asked: nothing is kept of it.
  void _gone(int id) {
    final window = _windows[id];
    if (window == null || _windows.length <= 1) return;
    _windows.remove(id);
    if (_focused == id) _focused = _windows.keys.first;
    notifyListeners();
    unawaited(window.sessions.retire());
    unawaited(registry.forget(window.key));
    unawaited(_save());
  }

  Future<void> _save() => registry.save([
    for (final window in _windows.values)
      if (window.agentHost == null) (key: window.key, frame: window.frame),
  ]);

  @override
  void dispose() {
    unawaited(_events?.cancel());
    super.dispose();
  }
}
