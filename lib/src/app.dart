import 'dart:async';
import 'dart:io' show Platform;
import 'dart:ui' show FlutterView;

import 'session/open_command.dart' show localHome, writeOpenSecret;

import 'package:app_links/app_links.dart';
import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import 'chat/outbox.dart';
import 'data/draft_store.dart';
import 'data/host_repository.dart';
import 'data/secret_store.dart';
import 'db/db_session.dart';
import 'files/transfers.dart';
import 'models/host_profile.dart';
import 'notifications/notification_gateway.dart';
import 'notifications/notify_key.dart';
import 'notifications/push_messaging.dart';
import 'platform.dart';
import 'session/local_transport.dart';
import 'session/port_forwards.dart';
import 'session/session_keepalive.dart';
import 'session/session_log.dart';
import 'session/session_manager.dart';
import 'telemetry/crash_reporting.dart';
import 'telemetry/telemetry.dart';
import 'security/app_lock.dart';
import 'ui/bug_report.dart';
import 'ui/lock_screen.dart';
import 'ui/connect_sheet.dart';
import 'ui/duplicate_tab.dart';
import 'ui/onboarding_page.dart';
import 'ui/pane_ops.dart' show closeChord, cycleWindowsChord, isCycleKey;
import 'ui/settings_page.dart';
import 'ui/agent_window.dart';
import 'ui/tabs_shell.dart';
import 'ui/text_size.dart';
import 'ui/title_bar.dart';
import 'ui/tui.dart';
import 'telemetry/input_log.dart' show LogRoutes;
import 'ui/toast.dart';
import 'ui/update_dialog.dart';
import 'update/updater.dart';
import 'windows/windows.dart';
import 'telemetry/app_log.dart';

/// What puts a local shell's secret for `jeansh` where its script reads it,
/// or null where there is no such script: a Mac or Linux desktop alone. The
/// arguments are for a test; the app passes none.
@visibleForTesting
void Function(String)? localOpenSecretWriter({
  String? home,
  bool? desktop,
  bool? windows,
}) {
  home ??= localHome();
  if (!(desktop ?? isDesktop) ||
      (windows ?? Platform.isWindows) ||
      home == null ||
      home.isEmpty) {
    return null;
  }
  final folder = home;
  return (secret) => writeOpenSecret(folder, secret);
}

class SshboxApp extends StatefulWidget {
  const SshboxApp({
    super.key,
    @visibleForTesting this.transport,
    this.windows,
    this.multiWindow = false,
    @visibleForTesting this.viewOf,
  });

  /// The Flutter view with an id, where a test has views the platform does
  /// not. Null, and the platform's own.
  final FlutterView? Function(int id)? viewOf;

  /// What opens the app's windows: main gives a desktop its runner's.
  /// Null, and the app has the one window.
  final WindowBackend? windows;

  /// Whether the app is the root of several views, one a window, as
  /// `runWidget` makes it: set by `main` when the runner can open more than
  /// one. Otherwise it is the one view `runApp` gives it.
  final bool multiWindow;

  /// What every host's tabs connect through: SSH's own, or this machine's
  /// for a local or WSL shell, unless a test brings a stand-in, as
  /// [SessionManager.create] takes one.
  final TransportMaker? transport;

  @override
  State<SshboxApp> createState() => _SshboxAppState();
}

class _SshboxAppState extends State<SshboxApp> with WidgetsBindingObserver {
  /// Files another app handed us, waiting for a session to send them to.
  static const _shareChannel = MethodChannel('sshbox/share');

  /// Every window of the app. Whatever is not one window's, the hosts, keys,
  /// settings, chat, the notifications and the update check, is here once.
  late final WindowSet _windowSet = WindowSet(
    // main hands over the runner's backend on a desktop; nothing else asks
    // a platform channel that a widget test never answers.
    backend: widget.windows ?? const SingleWindow(),
    multi: widget.multiWindow,
    first: _makeWindow(SessionManager.defaultSavedKey, null),
    make: _makeWindow,
    restore: _restoreWindow,
    settle: _viewGone,
  )..mayClose = _mayCloseWindow;

  /// The window the user is in: where a link, a share, a notification tap
  /// and a key land, and what [openHost] opens a connect sheet from. Each
  /// runs above the app's own navigator, with no context under it.
  AppWindow get _window => _windowSet.focused;
  GlobalKey<NavigatorState> get _navigator => _window.navigator;
  SessionManager get _sessions => _window.sessions;

  final SecretStore _secrets = KeystoreSecretStore();
  late final NotifyKeys _notifyKeys = NotifyKeys(_secrets);
  late final _resume = ResumeObserver(() {
    for (final window in _windowSet.windows) {
      window.sessions.resyncTmuxModes();
    }
  });

  /// A window with its own tabs. The tab managers are one a window; the
  /// callbacks they take say things in the window the user is in.
  AppWindow _makeWindow(String key, WindowFrame? frame) {
    final sessions = SessionManager(
      notifyKeys: _notifyKeys,
      onNotify: _notifications.showForHost,
      onOpenRefused: _openRefused,
      onOpenDropped: _openDropped,
      onOpenProblem: _openProblem,
      writeLocalOpenSecret: localOpenSecretWriter(),
      savedKey: key,
    );
    sessionLog.follow(sessions);
    return AppWindow(id: -1, key: key, sessions: sessions, frame: frame);
  }

  /// A window taken out of the set leaves the tree in the next frame, and only
  /// then may the runner take its window down: the engine was seen to take the
  /// app with it when a view it was still drawing was removed. A frame that
  /// never comes, as with nothing on screen, is not waited for past a second.
  Future<void> _viewGone() {
    final binding = WidgetsBinding.instance;
    final done = Completer<void>();
    final limit = Timer(const Duration(seconds: 1), () {
      if (!done.isCompleted) done.complete();
    });
    binding.scheduleFrame();
    unawaited(
      binding.endOfFrame.then((_) {
        if (!done.isCompleted) done.complete();
      }),
    );
    return done.future.whenComplete(limit.cancel);
  }

  /// The windows other than [from], each named by the tab it is showing,
  /// numbered where two share a name.
  List<MoveTarget> _moveTargets(AppWindow from) {
    final others = [
      for (final window in _windowSet.windows)
        if (!identical(window, from)) window,
    ];
    final names = windowNames([
      for (final window in others) activeTabName(window.sessions),
    ]);
    return [
      for (final (i, window) in others.indexed)
        (window: window, name: names[i]),
    ];
  }

  /// Closing a window that is not the last: asked when a tab of it holds a
  /// live session, whose shell would end with it.
  Future<bool> _mayCloseWindow(AppWindow window) async {
    // A locked app's window stays: closing it would end its sessions, and
    // the question could not be answered under the lock. The OS can still
    // quit the app.
    if (appLock.locked) return false;
    final live = window.sessions.liveCount;
    final context = window.navigator.currentContext;
    if (context == null || !context.mounted) return true;
    if (live == 0 && !askBeforeClosing.value) return true;
    return showTuiConfirmDialog(
      context,
      title: 'close window',
      message: 'Close this window?',
      detail: live == 0
          ? null
          : '$live live ${live == 1 ? 'session' : 'sessions'} in it will end.',
      confirmLabel: 'Close window',
      cancelLabel: 'Keep it',
    );
  }

  /// Requests `jeansh` made that were right and could not be opened.
  void _openDropped(int count, String reason) {
    final context = _navigator.currentContext;
    if (context == null) return;
    showToast(
      context,
      count == 1
          ? '1 jeansh file was not opened: $reason.'
          : '$count jeansh files were not opened: $reason.',
      type: TuiToastType.warning,
      duration: const Duration(seconds: 5),
    );
  }

  /// `jeansh` could not be set up, or was left alone: said in words.
  void _openProblem(String message) {
    final context = _navigator.currentContext;
    if (context == null) return;
    showToast(
      context,
      message,
      type: TuiToastType.warning,
      duration: const Duration(seconds: 5),
    );
  }

  /// A `jeansh` request a terminal refused. Never says which check, nor that
  /// it was one: a program's output can cause this too.
  void _openRefused() {
    final context = _navigator.currentContext;
    if (context == null) return;
    showToast(
      context,
      'A jeansh request was refused. If you typed jeansh, open a new pane or '
      'tab and try again.',
      type: TuiToastType.warning,
    );
  }

  late final HostRepository _repository = HostRepository(_secrets);

  final AppLinks _appLinks = AppLinks();
  StreamSubscription<Uri>? _linkSubscription;
  late final NotificationGateway _notifications = NotificationGateway(
    onOpenLink: _handleOwnLink,
  );
  late final PushMessaging _push = PushMessaging(
    notifications: _notifications,
    onOpenLink: _handleOwnLink,
    notifyKeys: _notifyKeys,
  );

  /// Android has one window, whose sessions it counts.
  late final SessionKeepAlive _keepAlive = SessionKeepAlive(
    _windowSet.windows.first.sessions,
    portForwards,
  );

  @override
  void initState() {
    super.initState();
    // First, so that no chord below runs while the app is locked.
    FocusManager.instance.addEarlyKeyEventHandler(_lockGuard);
    _keepAlive.attach();
    _notifications.contentHidden = () => appLock.locked;
    // The app lock: a forgotten PIN deletes the saved secrets, and each lock
    // drops the ones held in memory.
    appLock.wipeSecrets = () async {
      for (final host in await _repository.load()) {
        await _secrets.purgeHost(host.id);
      }
    };
    appLock.onLock = () {
      final store = _secrets;
      if (store is KeystoreSecretStore) store.dropKept();
    };
    WidgetsBinding.instance.addObserver(_resume);
    WidgetsBinding.instance.addObserver(this);
    _windowSet.alwaysAsk = () => askBeforeClosing.value;
    LiveSession.keepTmuxOnClose = () => closeKeepsTmux.value;
    LiveSession.tmuxSessionLimit = () => tmuxSessionLimit.value;
    LiveSession.onManyTmuxSessions = _tellManyTmux;
    unawaited(_windowSet.start());
    unawaited(_startNotifications());
    unawaited(_listenForLinks());
    unawaited(_listenForShares());
    unawaited(_checkForUpdate());
    unawaited(_countThisInstall());
    unawaited(_sayIfFontMissing());
    unawaited(_sayIfOpenCommandMissing());
    lastFault.addListener(_offerToReport);
    secretNotice.addListener(_saySecretNotice);
    localTmux.addListener(_noTmux.clear);
    if (isDesktop) {
      FocusManager.instance.addEarlyKeyEventHandler(_onSettingsKey);
      FocusManager.instance.addEarlyKeyEventHandler(_onNewWindowKey);
      FocusManager.instance.addEarlyKeyEventHandler(_onCloseKey);
      FocusManager.instance.addEarlyKeyEventHandler(_onCycleKey);
    }
    if (defaultTargetPlatform != TargetPlatform.iOS) {
      FocusManager.instance.addEarlyKeyEventHandler(_zoomKeys.handle);
    }
    if (isDesktop) {
      _menuChannel.setMethodCallHandler((call) async {
        // The native menu does nothing while the app is locked.
        if (appLock.locked) return;
        if (call.method == 'openSettings') _toggleSettings();
        if (call.method == 'cycleWindows') unawaited(_windowSet.cycle());
        if (call.method == 'cycleWindowsBack') {
          unawaited(_windowSet.cycle(reverse: true));
        }
        if (call.method == 'checkForUpdates') _checkFromMenu();
        if (call.method == 'zoomIn') _zoom(1);
        if (call.method == 'zoomOut') _zoom(-1);
        if (call.method == 'zoomReset') _zoom(0);
      });
    }
    // Desktop apps stay open for days: the daily check is asked again every
    // hour, and still reaches the network once a day.
    if (updater.enabled) {
      _updateTimer = Timer.periodic(
        const Duration(hours: 1),
        (_) => unawaited(_checkDaily()),
      );
    }
  }

  Timer? _updateTimer;

  late final _lockGuard = lockKeyGuard(appLock);

  /// The Mac's native menu, its Settings… and Check for Updates… clicked,
  /// arrives here — see `AppDelegate`. Windows and Linux have no menu bar
  /// any more: their Help is drawn beside the window's buttons
  /// (`WindowButtons`), and runs the same check.
  static const _menuChannel = MethodChannel('sshbox/menu');

  late final _zoomKeys = UiZoomKeys(_zoom);

  void _zoom(int direction) => zoomUiText(_navigator.currentContext, direction);

  void _checkFromMenu() {
    final context = _navigator.currentContext;
    if (context != null) unawaited(checkForUpdates(context));
  }

  void _openSettings() {
    final navigator = _navigator.currentState;
    if (navigator != null) openSettings(navigator, notifyKeys: _notifyKeys);
  }

  /// The key and the Mac's menu item: open Settings, or, with it showing,
  /// go back to the page it was opened from.
  void _toggleSettings() {
    final navigator = _navigator.currentState;
    if (navigator != null) {
      toggleSettings(navigator, notifyKeys: _notifyKeys);
    }
  }

  /// Whether this ⌘, went down here, so its key-up is taken too.
  bool _settingsKeyDown = false;

  /// ⌘, on a Mac, Ctrl+, on Linux and Windows, opens Settings, as it does in
  /// every Mac app, wherever the focus is; pressed again it closes it.
  ///
  /// An early handler rather than a shortcut at the root: the focus chain
  /// runs from the focused widget up, so a terminal holding the focus would
  /// see the key first, and xterm2 sends ⌘ keys on to a program that asked
  /// for the kitty keyboard protocol, as Claude Code does. Taken here, the
  /// key reaches no widget, and not the menu either, which Flutter asks only
  /// with what it leaves unhandled — so Settings opens once.
  KeyEventResult _onSettingsKey(KeyEvent event) {
    // Locked: the app's chords do nothing; lockKeyGuard takes the key.
    if (appLock.locked) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.comma) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) {
      if (!_settingsKeyDown) return KeyEventResult.ignored;
      _settingsKeyDown = false;
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final chord = mac
        ? keys.isMetaPressed && !keys.isControlPressed
        : keys.isControlPressed && !keys.isMetaPressed;
    if (!chord || keys.isAltPressed || keys.isShiftPressed) {
      return KeyEventResult.ignored;
    }
    _settingsKeyDown = true;
    if (event is KeyDownEvent) _toggleSettings();
    return KeyEventResult.handled;
  }

  /// Whether this chord went down here, so its key-up is taken too.
  bool _newWindowKeyDown = false;

  /// ⌘N on a Mac, Ctrl+Shift+N on Linux and Windows opens an empty window.
  /// Not Ctrl+N there: that is a shell's next-history key, and a terminal
  /// has to hear it. Taken early, as Settings' key is, so a terminal holding
  /// the focus never sees it. Where the runner opens no second window the
  /// key is not taken at all.
  KeyEventResult _onNewWindowKey(KeyEvent event) {
    // Locked: the app's chords do nothing; lockKeyGuard takes the key.
    if (appLock.locked) return KeyEventResult.ignored;
    if (!_windowSet.multi || event.logicalKey != LogicalKeyboardKey.keyN) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) {
      if (!_newWindowKeyDown) return KeyEventResult.ignored;
      _newWindowKeyDown = false;
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    final mac = defaultTargetPlatform == TargetPlatform.macOS;
    final chord = mac
        ? keys.isMetaPressed &&
              !keys.isControlPressed &&
              !keys.isAltPressed &&
              !keys.isShiftPressed
        : keys.isControlPressed &&
              keys.isShiftPressed &&
              !keys.isMetaPressed &&
              !keys.isAltPressed;
    if (!chord) return KeyEventResult.ignored;
    _newWindowKeyDown = true;
    if (event is KeyDownEvent) {
      appLog.add('action new window');
      unawaited(_windowSet.openNew());
    }
    return KeyEventResult.handled;
  }

  bool _cycleKeyTaken = false;

  /// ⌘` on a Mac brings the next Jeansh window in front, ⌘⇧` the one before
  /// (see [cycleWindowsChord]). Taken here for the reason ⌘N is: Flutter
  /// hears a ⌘ key before the menu does, and a terminal would take it as a
  /// key of its own and type the backtick. With one window it does nothing,
  /// and still types nothing.
  KeyEventResult _onCycleKey(KeyEvent event) {
    // Locked: the app's chords do nothing; lockKeyGuard takes the key.
    if (appLock.locked) return KeyEventResult.ignored;
    if (!isCycleKey(event.logicalKey, event.physicalKey)) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) {
      if (!_cycleKeyTaken) return KeyEventResult.ignored;
      _cycleKeyTaken = false;
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    final back = cycleWindowsChord(
      control: keys.isControlPressed,
      shift: keys.isShiftPressed,
      alt: keys.isAltPressed,
      meta: keys.isMetaPressed,
      platform: defaultTargetPlatform,
    );
    if (back == null) return KeyEventResult.ignored;
    _cycleKeyTaken = true;
    if (event is KeyDownEvent) {
      appLog.add('action cycle windows');
      unawaited(_windowSet.cycle(reverse: back));
    }
    return KeyEventResult.handled;
  }

  bool _closeKeyTaken = false;

  /// The close chord (see [closeChord]) closes the smallest thing the user is
  /// in, in the window in front: the focused pane, the tab, then the window,
  /// the last of which is the app quitting. Taken here for the reason ⌘N is:
  /// Flutter hears a ⌘ key before the menu does.
  KeyEventResult _onCloseKey(KeyEvent event) {
    // Locked: the app's chords do nothing; lockKeyGuard takes the key.
    if (appLock.locked) return KeyEventResult.ignored;
    if (event.logicalKey != LogicalKeyboardKey.keyW) {
      return KeyEventResult.ignored;
    }
    if (event is KeyUpEvent) {
      if (!_closeKeyTaken) return KeyEventResult.ignored;
      _closeKeyTaken = false;
      return KeyEventResult.handled;
    }
    final keys = HardwareKeyboard.instance;
    if (!closeChord(
      event.logicalKey,
      control: keys.isControlPressed,
      shift: keys.isShiftPressed,
      alt: keys.isAltPressed,
      meta: keys.isMetaPressed,
      platform: defaultTargetPlatform,
    )) {
      return KeyEventResult.ignored;
    }
    _closeKeyTaken = true;
    if (event is KeyDownEvent) {
      appLog.add('action close key');
      final window = _window;
      final step = window.sessions.closeSmallest;
      unawaited(step != null ? step() : _windowSet.closeWindow(window));
    }
    return KeyEventResult.handled;
  }

  /// The app's lifecycle, as the runner's windows drive it, in the app log:
  /// with several windows it is what says whether frames are drawn at all, and
  /// a state left hidden by a window closing would stop them in every window.
  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (!_windowSet.multi) return;
    appLog.add(
      'lifecycle ${state.name}, frames '
      '${WidgetsBinding.instance.framesEnabled ? 'on' : 'off'}, '
      '${_windowSet.windows.length} windows',
    );
  }

  /// A window's view has come up, or gone: the views to draw are read again.
  @override
  void didChangeMetrics() {
    if (_windowSet.multi && mounted) setState(() {});
  }

  /// The `jeansh` command the Settings switch keeps on this computer, when
  /// putting it back at start failed: said once the app is on screen.
  Future<void> _sayIfOpenCommandMissing() async {
    if (localOpenCommand.startupProblem == null) return;
    await WidgetsBinding.instance.endOfFrame;
    final message = localOpenCommand.startupProblem;
    if (message != null) _openProblem(message);
  }

  /// The font the saved choice named, when this computer no longer has it:
  /// said once the app is on screen — see [TerminalSettings.sayIfMissing].
  /// A host with more tmux sessions than Settings allows, said once after a
  /// connect: a toast with a way to the Resume list, where each can be
  /// resumed or ended. The text names the host and the count and no session.
  void _tellManyTmux(LiveSession session, int count) {
    final context = _window.navigator.currentContext;
    if (context == null || !context.mounted) return;
    final host = session.host;
    showToast(
      context,
      '${host.displayName} has $count tmux sessions running',
      logAs: 'many tmux sessions',
      duration: const Duration(seconds: 10),
      action: (
        label: 'Show them',
        onPressed: () {
          final shown = _window.navigator.currentContext;
          if (shown == null || !shown.mounted) return;
          unawaited(
            openInSheet(
              shown,
              _window.sessions,
              host,
              secrets: _secrets,
              transport: session.transport,
              pickTmux: true,
            ),
          );
        },
      ),
    );
  }

  Future<void> _sayIfFontMissing() async {
    if (terminalSettings.missing == null) return;
    await WidgetsBinding.instance.endOfFrame;
    final context = _navigator.currentContext;
    if (context != null && context.mounted) {
      terminalSettings.sayIfMissing(context);
    }
  }

  /// Once a day, and only while telemetry is on: the install id, the version,
  /// the platform and the OS version, and nothing else. It says nothing here
  /// whatever happens — see [Telemetry.pingDaily].
  ///
  /// The first run of a new install also gets a word about it, since the
  /// switch is on to begin with and a count goes before the user has said
  /// anything. A toast rather than a dialog: it is a thing to know, not a
  /// thing to answer.
  ///
  /// A fresh install opens on the first-run slides, and the word waits until
  /// they are done rather than covering them.
  Future<void> _countThisInstall() async {
    unawaited(telemetry.pingDaily());
    if (!onboardingDone.value) await _onboarded();
    await _sayTelemetryOn();
  }

  /// Completes once the first-run slides are done.
  Future<void> _onboarded() {
    final done = Completer<void>();
    void once() {
      if (!onboardingDone.value) return;
      onboardingDone.removeListener(once);
      done.complete();
    }

    onboardingDone.addListener(once);
    return done.future;
  }

  Future<void> _sayTelemetryOn() async {
    if (!telemetryOn.value) return;
    await WidgetsBinding.instance.endOfFrame;
    if (!await telemetry.claimFirstRunNotice()) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    showToast(
      context,
      'Jeansh reports crashes\nIt also counts this install once a day. '
      'Neither report carries a hostname, login, path or command. You can '
      'turn both off in Settings.',
      action: (label: 'Settings', onPressed: _openSettings),
      // Low, clear of Home's header and title, which it lands on, and of
      // its Add.
      low: true,
    );
  }

  /// The one offer a run makes: something went wrong, and here is a way to
  /// say so. Shown whether or not telemetry is on, because reporting a bug is
  /// the user's own act — see `showBugReport`.
  /// What the secret store had to say: a secret not moved to a signed
  /// build's keychain, or one moved where this build cannot reach.
  void _saySecretNotice() {
    final notice = secretNotice.value;
    if (notice == null) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    showToast(
      context,
      notice.message,
      type: TuiToastType.warning,
      duration: const Duration(seconds: 8),
      logAs: 'secret notice',
    );
  }

  void _offerToReport() {
    final fault = lastFault.value;
    if (fault == null) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    showToast(
      context,
      'Jeansh hit an error',
      type: TuiToastType.error,
      action: (
        label: 'Report',
        onPressed: () => showBugReport(context, about: fault),
      ),
    );
  }

  /// What the last update left beside this copy goes first, then
  /// [_checkDaily].
  Future<void> _checkForUpdate() async {
    // What the last update left beside this copy — the copy it replaced, or
    // a build it never swapped in — goes first, and the second is said.
    if (updater.enabled && (updater.install?.cleanUp() ?? false)) {
      await WidgetsBinding.instance.endOfFrame;
      final context = _navigator.currentContext;
      if (context != null && context.mounted) {
        showToast(
          context,
          'The last update did not go in, so this is still Jeansh '
          '${updater.version}.',
          type: TuiToastType.warning,
        );
      }
    }
    await _checkDaily();
  }

  /// Once a day, on a desktop build with an update host baked in: a newer
  /// release offers itself, and anything else — no update, a feed out of
  /// reach, a release with no build for this platform — says nothing here.
  /// Settings' Check for updates, and the menu's, always answer.
  Future<void> _checkDaily() async {
    final Update? update;
    try {
      update = await updater.checkDaily();
    } catch (_) {
      return;
    }
    if (update == null) return;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return;
    await showUpdate(context, update);
  }

  /// A window's tabs open when the app last went away, back as they were:
  /// see [SessionManager.restoreTabs]. Only this, the one running copy, gets
  /// here: a second hands its intent over before Dart starts.
  Future<void> _restoreWindow(AppWindow window) async {
    final hosts = await _repository.load();
    // Unsent chat messages of a host deleted while the app was closed.
    unawaited(OutboxStore.shared.sweep({for (final host in hosts) host.id}));
    // Drafts an earlier build left in plain preferences move to the keychain.
    unawaited(DraftStore.shared.migrateLegacy());
    return window.sessions.restoreTabs(
      hosts: hosts,
      databases: await loadDatabases(),
      transport: widget.transport,
      localShell: _localShell,
    );
  }

  /// This machine's own shells: [localShellFor], as Settings has it now, over
  /// a test's transport when it brings one.
  ///
  /// A machine or distro whose tmux could not be used earlier in this run is
  /// not asked again until the setting changes: the page has said so once,
  /// and each shell after it is a plain one straight away, rather than one
  /// more toast and one more search.
  LocalShell? _localShell(String hostId) {
    final shell = localShellFor(
      hostId,
      tmux: localTmux.value,
      tmuxMissing: _noTmux.contains(hostId),
    );
    final transport = widget.transport;
    if (shell == null || transport == null) return shell;
    return (host: shell.host, transport: transport);
  }

  /// The machines and distros whose tmux could not be used since the setting
  /// last changed: see [_localShell].
  final _noTmux = <String>{};

  /// A fresh install waits for the first-run slides to be done: starting
  /// asks Android for leave to post, and its dialog would lie over them.
  Future<void> _startNotifications() async {
    if (!onboardingDone.value) await _onboarded();
    // Local notifications first: FCM only delivers messages, the display and
    // tap routing below it are shared.
    await _notifications.initialize();
    await _notifications.followTransfers(transfers);
    await _push.initialize();
  }

  Future<void> _listenForLinks() async {
    // Cold start: the tap on the notification is what launched us, so the link
    // is waiting rather than arriving on the stream. Missing this case is the
    // usual reason a notification works only when the app was already open.
    final initial = await _appLinks.getInitialLink();
    if (initial != null) unawaited(_handleLink(initial));

    // Warm start: app was already running.
    _linkSubscription = _appLinks.uriLinkStream.listen(_handleLink);
  }

  /// `sshbox://host/<hostId>` opens a host; `sshbox://notify/<hostId>` posts a
  /// notification that opens it when tapped.
  ///
  /// The second exists so the whole notify → tap → resume path can be
  /// exercised end to end without any push infrastructure — adb can fire the
  /// URI directly. Once FCM is wired it calls the same
  /// [NotificationGateway.showForHost]. Debug builds only: any web page or
  /// app can fire the link, and in a release build that would let it post a
  /// notification saying whatever it likes, under the app's name.
  ///
  /// A link from outside, the system's or another app's, can be fired by any
  /// web page or app, and `host` would connect with the stored credentials:
  /// it asks first, naming the host. [own] is a link this app made itself, a
  /// notification's payload, which does not.
  Future<void> _handleLink(Uri uri, {bool own = false}) async {
    if (uri.scheme != 'sshbox') return;
    if (uri.pathSegments.isEmpty) return;
    final hostId = uri.pathSegments.first;

    switch (uri.host) {
      // `sshbox://transfers/<id>`: a transfer's notification, tapped or
      // cancelled from.
      case 'transfers':
        _sessions.showTransfers(select: true);
      case 'host':
        if (!own && !await _confirmLink(hostId)) return;
        await openHost(hostId);
      case 'notify' when kDebugMode:
        await _notifications.showForHost(
          hostId: hostId,
          title: uri.queryParameters['title'] ?? 'Jeansh',
          body: uri.queryParameters['body'] ?? 'Tap to return to your session',
        );
    }
  }

  /// A link this app made itself: see [_handleLink].
  Future<void> _handleOwnLink(Uri uri) => _handleLink(uri, own: true);

  /// "Connect to `host`?" for a link that came from outside. A host that is
  /// not saved needs no question: [openHost] says it is gone.
  Future<bool> _confirmLink(String hostId) async {
    String? name;
    if (hostId == 'local' || hostId.startsWith('wsl:')) {
      name = hostId == 'local' ? 'this computer' : hostId.substring(4);
    } else {
      for (final host in await _repository.load()) {
        if (host.id == hostId) name = host.displayName;
      }
    }
    if (name == null) return true;
    final context = _navigator.currentContext;
    if (context == null || !context.mounted) return false;
    return showTuiConfirmDialog(
      context,
      title: 'Connect to $name?',
      message: 'A link outside Jeansh asked to open $name.',
      confirmLabel: 'Connect',
      confirmVariant: TuiButtonVariant.primary,
    );
  }

  /// "Take me back to my session, or start a new one": what a notification
  /// tap wants. [SessionManager.resume] shows a terminal already open on this
  /// host, and only when there is none does a new one connect, in its sheet.
  ///
  /// [newSession] is Duplicate session instead: another shell on the host,
  /// however many it already has. Either way the tab strip, a view of the
  /// session registry, shows the session once it is up: nothing else is
  /// pushed on the navigator.
  ///
  /// [restoredFirst] is a tap on the host's card, or on its row in Logs:
  /// another shell too, unless a tab of the host brought back from an earlier
  /// run has not connected since — see [SessionManager.restoredTab]. Then
  /// that tab is shown and connected in its sheet instead, because after
  /// Android killed the app the user most likely wants the work they had,
  /// and a new tab would leave it beside the new one, unconnected. On a tmux
  /// host that is the session and whatever runs in it, and a session gone
  /// since says so in the sheet and offers a new one in the same tab; on a
  /// plain host the shell died with the app, but the tab still has its files
  /// to bring back, and is one tab rather than two.
  ///
  /// A tap that opens nothing says why. A host no longer saved is the one
  /// case that can: a notification posted for it before it was deleted, or a
  /// link naming it. The other two ways out stay quiet on purpose. No
  /// navigator cannot happen while the app runs — it is mounted in the same
  /// build as this state, before any await here resumes — and there would be
  /// nothing to say it on. A sheet closed before it connected was closed by
  /// the user, who watched it go.
  Future<void> openHost(
    String hostId, {
    bool newSession = false,
    bool restoredFirst = false,
    AppWindow? window,
  }) async {
    // The window it was asked in, or the one the user is in.
    window ??= _window;
    final sessions = window.sessions;
    final navigator = window.navigator;
    // This machine's own shells are saved nowhere, so the repository has no
    // host to find for them — and none has gone missing either. Otherwise
    // they go as a saved host's do: back to one already open unless another
    // was asked for, and a card's tap connects a tab of theirs brought back
    // from an earlier run before it opens another.
    final local = _localShell(hostId);
    if (local != null) {
      final restored = restoredFirst ? sessions.restoredTab(hostId) : null;
      if (restored != null) {
        await _connectRestored(window, restored);
      } else if (newSession || sessions.resume(hostId) == null) {
        await _openLocal(window, local);
      }
      return;
    }

    final hosts = await _repository.load();
    HostProfile? host;
    for (final candidate in hosts) {
      if (candidate.id == hostId) {
        host = candidate;
        break;
      }
    }
    if (host == null) {
      final context = navigator.currentContext;
      if (context != null && context.mounted) {
        showToast(
          context,
          'That host is no longer saved',
          type: TuiToastType.warning,
        );
      }
      return;
    }

    // Agent mode hosts open in a window of their own, not as a tab.
    if (host.agentMode) {
      await _openAgentWindow(window, host);
      return;
    }

    var session = newSession ? null : sessions.resume(host.id);
    if (session == null) {
      final context = navigator.currentContext;
      if (context == null || !context.mounted) return;
      final restored = restoredFirst ? sessions.restoredTab(host.id) : null;
      if (restored != null) {
        if (!await _connectRestored(window, restored)) return;
        session = restored;
      } else {
        session = await openInSheet(
          context,
          sessions,
          host,
          secrets: _secrets,
          transport: widget.transport,
        );
      }
      // Closed before it connected: the files wait for the next host opened.
      if (session == null) return;
    }

    // Handed over after the session has just been made the showing tab — so
    // the upload runs on the page the user is looking at.
    session.queueUploads(_pendingShares);
    _pendingShares.clear();
  }

  /// An Agent mode host: a window of its own on one connection, where the
  /// runner can open one. Where it cannot (a phone), the same page fills
  /// the screen, and its back goes to the host list. A window already open
  /// for the host is brought forward instead of opening a second.
  Future<void> _openAgentWindow(AppWindow from, HostProfile host) async {
    for (final open in _windowSet.windows) {
      if (open.agentHost?.id == host.id) {
        await _windowSet.backend.activate(open.id);
        return;
      }
    }
    if (_windowSet.multi) {
      final opened = await _windowSet.openNew(agentHost: host);
      if (opened != null) return;
    }
    final context = from.navigator.currentContext;
    if (context == null || !context.mounted) return;
    await Navigator.of(context).push<void>(
      MaterialPageRoute(
        builder: (page) => AgentWindowPage(
          host: host,
          sessions: from.sessions,
          secrets: _secrets,
          transport: widget.transport,
          onClose: () => Navigator.of(page).maybePop(),
        ),
      ),
    );
  }

  /// Resume session… on this machine's own shell or a WSL distro's: the tmux
  /// sessions already running there, in the connect sheet, one joined in a
  /// tab of its own — no session of the app's is made first.
  Future<void> resumeLocal(String hostId, {AppWindow? window}) async {
    window ??= _window;
    final shell = _localShell(hostId);
    final context = window.navigator.currentContext;
    if (shell == null || context == null || !context.mounted) return;
    await openInSheet(
      context,
      window.sessions,
      shell.host,
      secrets: _secrets,
      transport: shell.transport,
      pickTmux: true,
    );
  }

  /// Shows [restored], a tab brought back from an earlier run, and connects
  /// it in its sheet. False when the sheet was closed before it connected.
  Future<bool> _connectRestored(AppWindow window, LiveSession restored) async {
    final context = window.navigator.currentContext;
    if (context == null || !context.mounted) return false;
    // Taken, so its tab showing opens no sheet of its own over this one.
    restored.takeAutoConnect();
    window.sessions.select(restored.id);
    // One still connecting is at its sign-in, in the web tab beside it:
    // shown, and left to finish.
    return restored.connecting ||
        await connectInSheet(
          context,
          restored,
          secrets: _secrets,
          inTab: (url) => window.sessions.openWeb(restored.id, url),
        );
  }

  /// A shell on this machine: the login shell, PowerShell or a WSL distro's
  /// — see [LocalTransport] and [_localShell].
  ///
  /// No connect sheet: there is no address to reach, no host key to rule on
  /// and no sign-in to finish, so the tab opens straight away and whatever the
  /// shell has to say about itself it says in the terminal. A tap when one is
  /// already open adds another, as a tap on a host's card does.
  Future<void> _openLocal(AppWindow window, LocalShell shell) async {
    final session = window.sessions.create(
      shell.host,
      transport: shell.transport,
    );
    window.sessions.add(session);
    await session.connect(secrets: _secrets);
    // tmux asked for and not had, which the page says: see [_localShell].
    if (session.host.useTmux && session.isConnected && session.tmux == null) {
      _noTmux.add(session.host.id);
    }
  }

  /// Files and texts shared into the app before there was anywhere to put
  /// them: see [LiveSession.queueUploads].
  final List<Object> _pendingShares = [];

  /// "Share with Jeansh" from another app.
  ///
  /// Same two arrival paths as a link: a cold start leaves the files waiting on
  /// the Android side until we ask, a warm one pushes them at us.
  Future<void> _listenForShares() async {
    // Android alone answers this channel — MainActivity is what takes the
    // files and copies them somewhere SFTP can read. Asking anywhere else
    // throws MissingPluginException as the app starts, which is what the Mac
    // did; the guard is the same one `clipboardImage` and `saveAs` use.
    if (defaultTargetPlatform != TargetPlatform.android) return;
    _shareChannel.setMethodCallHandler((call) async {
      if (call.method == 'shared') _handleShared(call.arguments);
    });
    _handleShared(
      await _shareChannel.invokeMethod<List<dynamic>>('takeShared'),
    );
  }

  void _handleShared(Object? payload) {
    if (payload is! List) return;
    _pendingShares.addAll(
      payload.cast<Map<dynamic, dynamic>>().map(
        (share) =>
            share['text'] as String? ??
            (path: share['path'] as String, name: share['name'] as String),
      ),
    );
    if (_pendingShares.isEmpty) return;

    final active = _sessions.active;
    // A chat showing takes the share into its box, and nothing is sent.
    if (active != null && _sessions.activeKind == TabKind.chat) {
      active.queueChatShares(_pendingShares);
      _pendingShares.clear();
      return;
    }

    // Straight to the session the user was last in. With no session there is
    // nowhere to upload to yet, so the files wait for the next host they open.
    if (active != null) {
      unawaited(openHost(active.host.id));
      return;
    }
    final context = _navigator.currentContext;
    if (context == null) return;
    // Three seconds rather than a remark's one: it is said as the app comes
    // back from the one the files were shared from.
    final files = _pendingShares.whereType<SharedFile>().length;
    showToast(
      context,
      files == 0
          ? 'Open a host to paste the shared text'
          : 'Open a host to upload $files shared file(s)',
      duration: const Duration(seconds: 3),
    );
  }

  @override
  void dispose() {
    _updateTimer?.cancel();
    lastFault.removeListener(_offerToReport);
    secretNotice.removeListener(_saySecretNotice);
    localTmux.removeListener(_noTmux.clear);
    FocusManager.instance.removeEarlyKeyEventHandler(_lockGuard);
    FocusManager.instance.removeEarlyKeyEventHandler(_onSettingsKey);
    FocusManager.instance.removeEarlyKeyEventHandler(_onNewWindowKey);
    FocusManager.instance.removeEarlyKeyEventHandler(_onCloseKey);
    WidgetsBinding.instance.removeObserver(this);
    FocusManager.instance.removeEarlyKeyEventHandler(_zoomKeys.handle);
    unawaited(_linkSubscription?.cancel());
    WidgetsBinding.instance.removeObserver(_resume);
    _keepAlive.detach();
    unawaited(_keepAlive.shutdown());
    // Not closeAll: that would end every tmux session, and save no tabs to
    // come back to.
    for (final window in _windowSet.windows) {
      unawaited(window.sessions.shutdown());
    }
    _windowSet.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return ListenableBuilder(
      listenable: _windowSet,
      builder: (context, _) {
        final windows = _windowSet.windows;
        if (!_windowSet.multi) return _windowApp(windows.first);
        // One view a window, each with an app of its own: they share what
        // the process holds once. A window whose view the engine has not
        // announced yet waits for it.
        final dispatcher = WidgetsBinding.instance.platformDispatcher;
        FlutterView? viewOf(int id) =>
            (widget.viewOf ?? (id) => dispatcher.view(id: id))(id);
        return ViewCollection(
          views: [
            for (final window in windows)
              if (window.viewId != null && viewOf(window.viewId!) != null)
                // No key of its own: a View is keyed by its FlutterView, which
                // Flutter relies on, so a window moved into another view, as
                // the first window's is when another closes, is a new window
                // in that view and not a View given another view to draw in.
                View(
                  view: viewOf(window.viewId!)!,
                  child: KeyedSubtree(
                    key: ObjectKey(window),
                    child: _windowApp(window),
                  ),
                ),
          ],
        );
      },
    );
  }

  /// One window's app: its navigator, its tabs.
  Widget _windowApp(AppWindow window) {
    // Toasts (see `showToast`), stacked the way `toastConfig` says.
    return ListenableBuilder(
      listenable: Listenable.merge([appTheme, terminalSettings, uiTextSize]),
      builder: (context, _) {
        final look = appTheme.value;
        // termul's look in the theme's own colours: see `jeanshTheme`.
        ThemeData themeOf(Brightness brightness) =>
            jeanshTheme(look.scheme.palette(brightness));

        return MaterialApp(
          title: 'Jeansh',
          debugShowCheckedModeBanner: false,
          scrollBehavior: const ZoomScrollBehavior(),
          navigatorKey: window.navigator,
          navigatorObservers: [LogRoutes()],
          themeMode: look.mode,
          theme: themeOf(Brightness.light),
          darkTheme: themeOf(Brightness.dark),
          // Under the status bar is the tab strip, with no app bar to set
          // the bar's icons, so they follow the theme from here: the
          // system's white ones would vanish on a light theme.
          //
          // Every text in the app at the UI size Settings picked, on top of
          // the system's own: a tab's content takes it back out, see
          // ContentText.
          builder: (context, child) => WindowKey(
            isKey: _windowSet.focused == window,
            turns: _windowSet,
            isKeyNow: () => _windowSet.focused == window,
            child: UiZoomWheel(
              onZoom: _zoom,
              child: MediaQuery(
                data: MediaQuery.of(context).copyWith(
                  textScaler: UiTextScaler(
                    MediaQuery.textScalerOf(context),
                    uiTextSize.value,
                  ),
                ),
                child: AnnotatedRegion<SystemUiOverlayStyle>(
                  value: SystemUiOverlayStyle(
                    statusBarIconBrightness:
                        Theme.of(context).brightness == Brightness.dark
                        ? Brightness.light
                        : Brightness.dark,
                  ),
                  // On a desktop, every page and toast clear of the window's
                  // buttons; onboarding, before the tabs, covers them too.
                  child: TitleBarSpace(
                    navigator: window.navigator,
                    covered: () =>
                        !onboardingDone.value ||
                        (window.navigator.currentState?.canPop() ?? false),
                    // Toasts over every page, taking only the touches that land
                    // on one.
                    // Under the app lock: locked, nothing of the app, a toast
                    // included, shows.
                    child: AppLockGate(
                      lock: appLock,
                      child: ToastLayer(child: child!),
                    ),
                  ),
                ),
              ),
            ),
          ),
          // termul's onboarding before Home, on a fresh install alone: see
          // OnboardingDone.
          home: ValueListenableBuilder(
            valueListenable: onboardingDone,
            builder: (context, done, _) => !done
                ? OnboardingPage(onDone: onboardingDone.complete)
                : window.agentHost != null
                ? AgentWindowPage(
                    host: window.agentHost!,
                    sessions: window.sessions,
                    secrets: _secrets,
                    transport: widget.transport,
                    onClose: () => _windowSet.closeWindow(window),
                  )
                : TabsShell(
                    repository: _repository,
                    secrets: _secrets,
                    sessions: window.sessions,
                    onCloseWindow: () => _windowSet.closeWindow(window),
                    groups: window.groups,
                    // Only where the runner can open a second window.
                    onMove: _windowSet.multi
                        ? (move, to) async {
                            await _windowSet.moveTabs(
                              window,
                              move,
                              to: to?.window,
                            );
                          }
                        : null,
                    moveTargets: () => _moveTargets(window),
                    onOpenHost: (hostId) => openHost(
                      hostId,
                      newSession: true,
                      restoredFirst: true,
                      window: window,
                    ),
                    onDuplicate: (hostId) {
                      appLog.add('action tab duplicate');
                      return openHost(hostId, newSession: true, window: window);
                    },
                    onDuplicateTab: (source) {
                      final context = window.navigator.currentContext;
                      if (context == null || !context.mounted) {
                        return Future.value();
                      }
                      appLog.add('action tab duplicate');
                      return duplicateWithProgram(
                        context: context,
                        source: source,
                        open: () async {
                          final before = {
                            for (final s in window.sessions.sessions) s.id,
                          };
                          await openHost(
                            source.host.id,
                            newSession: true,
                            window: window,
                          );
                          return window.sessions.sessions
                              .where((s) => !before.contains(s.id))
                              .firstOrNull;
                        },
                      );
                    },
                    // Home draws the Local card on a desktop alone.
                    onOpenLocal: () => openHost(
                      localHostId,
                      newSession: true,
                      restoredFirst: true,
                      window: window,
                    ),
                    onResumeLocal: () =>
                        resumeLocal(localHostId, window: window),
                    onResumeWsl: Platform.isWindows
                        ? (distro) =>
                              resumeLocal(wslHost(distro).id, window: window)
                        : null,
                    onOpenWsl: Platform.isWindows
                        ? (distro) => openHost(
                            wslHost(distro).id,
                            newSession: true,
                            restoredFirst: true,
                            window: window,
                          )
                        : null,
                  ),
          ),
        );
      },
    );
  }
}

/// This machine's own shells, saved nowhere: the host a tab of [hostId] runs
/// on and what it connects through, or null for a saved host's id. What a
/// Local or WSL card opens, and what a tab of one saved by an earlier run
/// comes back on.
///
/// In tmux as [tmux] says — see [localTmux] — where there is a tmux to run:
/// never PowerShell, and not where [tmuxMissing]. The binary given goes to
/// this machine's own shell alone, a distro finding its own. No pane record:
/// one is read through a file browser, which these shells have none of.
///
/// Where this build can have no such shell — a tab of one brought back on a
/// phone, or a WSL one off Windows — it still comes back, and its connect
/// says why it cannot open.
@visibleForTesting
LocalShell? localShellFor(
  String hostId, {
  required ({bool on, String path}) tmux,
  bool tmuxMissing = false,
}) {
  final distro = wslDistroOf(hostId);
  if (!isLocalHostId(hostId)) return null;
  final windows = defaultTargetPlatform == TargetPlatform.windows;
  final refused = !isDesktop
      ? 'A shell on this machine needs a desktop build of Jeansh.'
      : distro != null && !windows
      ? 'A WSL shell needs the Windows build of Jeansh.'
      : null;
  final binary = distro == null && tmux.path.isNotEmpty ? tmux.path : null;
  return (
    host: (distro == null ? localHost() : wslHost(distro)).copyWith(
      useTmux: tmux.on && (distro != null || !windows) && !tmuxMissing,
      recordPanes: false,
    ),
    transport: (_, _) => refused != null
        ? RefusedTransport(refused)
        : LocalTransport(wslDistro: distro, tmux: binary),
  );
}
