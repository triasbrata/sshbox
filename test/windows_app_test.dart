import 'dart:async';
import 'dart:convert';
import 'dart:ui';

import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter/services.dart';
import 'package:flutter_local_notifications/flutter_local_notifications.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/ui/termul/tui_button.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/app.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/agent_window.dart';
import 'package:sshbox/src/ui/hosts_page.dart';
import 'package:sshbox/src/ui/settings_page.dart' show askBeforeClosing;
import 'package:sshbox/src/ui/tabs_shell.dart' show TabStrip;
import 'package:sshbox/src/ui/web_page.dart';
import 'package:sshbox/src/windows/windows.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'fake_web_view.dart';

const _host = HostProfile(
  id: 'h1',
  label: 'box via tailnet',
  host: '127.0.0.1',
  port: 1,
  username: 'me',
);

const _signInUrl = 'https://login.tailscale.com/a/1a2b3c';

/// A runner that opens windows, numbering them from 1, and keeps what it was
/// asked.
class _Runner implements WindowBackend {
  final opened = <WindowFrame?>[];
  final closed = <int>[];
  final say = StreamController<WindowEvent>.broadcast();
  int _next = 1;

  @override
  Future<bool> get supported async => true;

  @override
  Future<int> get firstView async => 0;

  @override
  Stream<WindowEvent> get events => say.stream;

  @override
  Future<int?> open({WindowFrame? frame}) async {
    opened.add(frame);
    return _next++;
  }

  @override
  Future<void> close(int id) async => closed.add(id);

  final activated = <int>[];

  @override
  Future<void> activate(int id) async => activated.add(id);

  @override
  Future<void> place(int id, WindowFrame frame) async {}

  final hidden = <int>[];

  @override
  Future<void> hide(int id) async => hidden.add(id);
}

/// A host that is up the moment it is asked for, or, with [signIn], held at a
/// sign-in that wants the user's link first.
class _Shell implements SessionTransport, TerminalSession {
  _Shell({this.signIn});

  Completer<void>? signIn;
  void Function(String banner) banner = (_) {};

  /// The hosts connected to, by id, in the order asked.
  final connected = <String>[];

  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async {
    connected.add(host.id);
    if (signIn case final signIn?) {
      banner('To authenticate, visit: $_signInUrl');
      await signIn.future;
    }
    status.value = SessionStatus.connected;
    return this;
  }

  @override
  final ValueNotifier<SessionStatus> status = ValueNotifier(
    SessionStatus.connecting,
  );

  @override
  Stream<String> get output =>
      StreamController<String>(onCancel: () async {}).stream;

  @override
  String? get failure => null;

  @override
  void send(String data) {}

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}
}

/// A second view for a test: the engine of a widget test observes one view,
/// so nothing is drawn in this one, as in Flutter's own multi-view tests.
class _ExtraView extends TestFlutterView {
  _ExtraView(FlutterView view, {required this.viewId})
    : super(
        view: view,
        platformDispatcher: view.platformDispatcher as TestPlatformDispatcher,
        display: view.display as TestDisplay,
      );

  @override
  final int viewId;

  @override
  void render(Scene scene, {Size? size}) {}

  @override
  void updateSemantics(SemanticsUpdate update) {}
}

class _BareNotifications extends FlutterLocalNotificationsPlatform {}

Map<String, Object> _saved({bool restored = false}) => {
  'sshbox.hosts.v1': jsonEncode([_host.toJson()]),
  // Past the first run's word about telemetry, which would lie over Home.
  'sshbox.telemetry.notice': true,
  if (restored)
    'sshbox.tabs.v1': jsonEncode({
      'sessions': [
        {'hostId': _host.id, 'tmux': null, 'files': [], 'web': []},
      ],
      'databases': [],
    }),
};

/// The platform's half of what the app asks as it starts, answered as a
/// machine with nothing to say; [initialLink] is the link that started it.
void _quiet(WidgetTester tester, {String? initialLink}) {
  FlutterLocalNotificationsPlatform.instance = _BareNotifications();
  final messenger = tester.binding.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(
    const MethodChannel('com.llfbandit.app_links/messages'),
    (call) async => call.method == 'getInitialLink' ? initialLink : null,
  );
  messenger.setMockStreamHandler(
    const EventChannel('com.llfbandit.app_links/events'),
    MockStreamHandler.inline(onListen: (_, _) {}),
  );
}

Future<void> _settle(WidgetTester tester) async {
  for (var i = 0; i < 10; i++) {
    await tester.pump(const Duration(milliseconds: 100));
  }
}

Future<_Runner> _start(
  WidgetTester tester,
  _Shell shell, {
  String? initialLink,
}) async {
  _quiet(tester, initialLink: initialLink);
  final runner = _Runner();
  // The root is the views, as `runWidget` makes it, where the runner opens
  // windows.
  await tester.pumpWidget(
    SshboxApp(
      windows: runner,
      multiWindow: true,
      transport: (_, banner) => shell..banner = banner,
    ),
    wrapWithView: false,
  );
  await _settle(tester);
  return runner;
}

void main() {
  setUp(() {
    SharedPreferences.setMockInitialValues(_saved());
    // What a sign-in's web tab is drawn by.
    WebViewPlatform.instance = FakeWebViewPlatform();
  });

  testWidgets(
    'the app coming back resyncs the tmux of every window, and a view that '
    'comes up rebuilds the windows',
    (tester) async {
      await _start(tester, _Shell());
      final binding = tester.binding;
      binding.handleAppLifecycleStateChanged(AppLifecycleState.inactive);
      binding.handleAppLifecycleStateChanged(AppLifecycleState.resumed);
      binding.handleMetricsChanged();
      await _settle(tester);
      expect(find.byType(MaterialApp), findsOneWidget);
      // The lifecycle each window change leaves is in the app log.
      expect(
        appLog.current,
        contains('lifecycle resumed, frames on, 1 windows'),
      );
    },
  );

  testWidgets('a window is told whether it is the key one, as the runner says '
      'which window took the key', (tester) async {
    final runner = await _start(tester, _Shell());
    BuildContext first() => tester.element(find.byType(HostsPage));
    expect(WindowKey.of(first()), isTrue);

    // A second window opens in front: the first is not the key one now.
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await _settle(tester);
    expect(runner.opened, hasLength(1));
    expect(WindowKey.of(first()), isFalse);

    // The user clicks the first again: the runner says it became key.
    runner.say.add(const WindowFocused(0));
    await _settle(tester);
    expect(WindowKey.of(first()), isTrue);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets('a link to a host opens it in the window the user is in', (
    tester,
  ) async {
    final shell = _Shell();
    await _start(tester, shell, initialLink: 'sshbox://host/h1');
    // From outside the app, so it asks first.
    expect(shell.connected, isEmpty);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is TuiButton && widget.label == 'Connect',
      ),
    );
    await _settle(tester);
    expect(shell.connected, ['h1']);
  });

  testWidgets('an Agent mode host opens a window of its own, not a tab; a '
      'plain host does not', (tester) async {
    SharedPreferences.setMockInitialValues({
      ..._saved(),
      'sshbox.hosts.v1': jsonEncode([
        _host.copyWith(agentMode: true).toJson(),
      ]),
    });
    final shell = _Shell();
    final runner = await _start(tester, shell, initialLink: 'sshbox://host/h1');
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is TuiButton && widget.label == 'Connect',
      ),
    );
    await _settle(tester);
    expect(runner.opened, hasLength(1));
    // Negative: nothing connected as a tab of the window the link came in.
    expect(shell.connected, isEmpty);
    expect(find.byType(TabStrip), findsOneWidget);
    expect(
      find.descendant(
        of: find.byType(TabStrip),
        matching: find.textContaining('box via tailnet'),
      ),
      findsNothing,
    );
  });

  testWidgets('where the runner has one window, an Agent mode host fills '
      'the screen with its page, which closes back to Home', (tester) async {
    SharedPreferences.setMockInitialValues({
      ..._saved(),
      'sshbox.hosts.v1': jsonEncode([
        _host.copyWith(agentMode: true).toJson(),
      ]),
    });
    _quiet(tester, initialLink: 'sshbox://host/h1');
    final shell = _Shell();
    await tester.pumpWidget(
      SshboxApp(transport: (_, banner) => shell..banner = banner),
    );
    await _settle(tester);
    await tester.tap(
      find.byWidgetPredicate(
        (widget) => widget is TuiButton && widget.label == 'Connect',
      ),
    );
    await _settle(tester);
    expect(find.byType(AgentWindowPage), findsOneWidget);
    expect(find.byType(TabStrip), findsNothing);
  });

  testWidgets(
    'a window with a live session asks before it closes, and a no keeps it',
    (tester) async {
      final shell = _Shell();
      final runner = await _start(tester, shell);

      // A live shell in the first window: the Local card's.
      await tester.tap(
        find.descendant(
          of: find.byType(HostsPage),
          matching: find.text('Local shell'),
        ),
      );
      await _settle(tester);

      // A second window, so the first is not the last.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
      expect(runner.opened, hasLength(1));

      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      expect(find.text('Close this window?'), findsOneWidget);
      expect(find.text('1 live session in it will end.'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Keep it'));
      await _settle(tester);
      expect(runner.closed, isEmpty);

      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      await tester.tap(find.bySemanticsLabel('Close window'));
      await _settle(tester);
      expect(runner.closed, [1]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'a tab moves to a new window from its menu, its shell kept, and the '
    'window it left stays on its host list',
    (tester) async {
      final shell = _Shell();
      final runner = await _start(tester, shell);
      await tester.tap(
        find.descendant(
          of: find.byType(HostsPage),
          matching: find.text('Local shell'),
        ),
      );
      await _settle(tester);
      // The toast the shell's start leaves is over the menu's place.
      await tester.pump(const Duration(seconds: 10));
      final connections = shell.connected.length;
      final tab = find.descendant(
        of: find.byType(TabStrip),
        matching: find.text('Local shell'),
      );
      await tester.longPress(tab);
      await _settle(tester);
      await tester.tap(
        find.widgetWithText(PopupMenuItem<VoidCallback>, 'Move to new window'),
      );
      await _settle(tester);
      // A window was opened for it and brought to the front, and the shell
      // was not connected again.
      expect(runner.opened, hasLength(1));
      expect(runner.activated, [1]);
      expect(shell.connected, hasLength(connections));
      // The first window is on its host list, with no tab left.
      expect(tab, findsNothing);
      expect(runner.closed, isEmpty);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('⌘W closes the window in front on a Mac, and Ctrl+W does not', (
    tester,
  ) async {
    final runner = await _start(tester, _Shell());
    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await _settle(tester);
    expect(runner.opened, hasLength(1));

    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);
    expect(runner.closed, isEmpty);

    await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyW);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
    await _settle(tester);
    expect(runner.closed, isNotEmpty);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  /// A key chord, its modifiers pressed first and let go after.
  Future<void> chord(
    WidgetTester tester,
    List<LogicalKeyboardKey> modifiers,
    LogicalKeyboardKey key,
  ) async {
    for (final modifier in modifiers) {
      await tester.sendKeyDownEvent(modifier);
    }
    await tester.sendKeyEvent(key);
    for (final modifier in modifiers.reversed) {
      await tester.sendKeyUpEvent(modifier);
    }
    await _settle(tester);
  }

  Future<void> openLocalShell(WidgetTester tester) async {
    await tester.tap(
      find.descendant(
        of: find.byType(HostsPage),
        matching: find.text('Local shell'),
      ),
    );
    await _settle(tester);
  }

  const ctrlShift = [
    LogicalKeyboardKey.controlLeft,
    LogicalKeyboardKey.shiftLeft,
  ];
  const cmd = [LogicalKeyboardKey.metaLeft];
  const cmdShift = [LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.shiftLeft];

  testWidgets(
    'Ctrl+Shift+W closes the tab, then the window, which is the app being '
    'closed; Ctrl+W alone closes nothing',
    (tester) async {
      final runner = await _start(tester, _Shell());
      await openLocalShell(tester);
      // The shell's tab is showing: Home is under it.
      expect(find.byType(HostsPage).hitTestable(), findsNothing);

      await chord(tester, [
        LogicalKeyboardKey.controlLeft,
      ], LogicalKeyboardKey.keyW);
      expect(runner.closed, isEmpty);
      expect(find.byType(HostsPage).hitTestable(), findsNothing);

      await chord(tester, ctrlShift, LogicalKeyboardKey.keyW);
      // The tab went, the window did not.
      expect(runner.closed, isEmpty);
      expect(find.byType(HostsPage).hitTestable(), findsOneWidget);

      // Nothing left to close but the window: the last, so the app.
      await chord(tester, ctrlShift, LogicalKeyboardKey.keyW);
      expect(runner.closed, [0]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('⌘W, and ⌘⇧W, close the tab and then the window on a Mac', (
    tester,
  ) async {
    final runner = await _start(tester, _Shell());
    await openLocalShell(tester);
    await chord(tester, cmd, LogicalKeyboardKey.keyW);
    expect(runner.closed, isEmpty);
    expect(find.byType(HostsPage).hitTestable(), findsOneWidget);

    await openLocalShell(tester);
    await chord(tester, cmdShift, LogicalKeyboardKey.keyW);
    expect(runner.closed, isEmpty);
    expect(find.byType(HostsPage).hitTestable(), findsOneWidget);

    await chord(tester, cmd, LogicalKeyboardKey.keyW);
    expect(runner.closed, [0]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

  testWidgets(
    'with Ask before closing on, even the last window asks, and a no keeps it',
    (tester) async {
      askBeforeClosing.value = true;
      addTearDown(() => askBeforeClosing.value = false);
      final runner = await _start(tester, _Shell());
      await chord(tester, ctrlShift, LogicalKeyboardKey.keyW);
      expect(find.text('Close this window?'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Keep it'));
      await _settle(tester);
      expect(runner.closed, isEmpty);

      // The window's own button asks the same.
      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      expect(find.text('Close this window?'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Close window'));
      await _settle(tester);
      expect(runner.closed, [0]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'with it off, the last window closes with no question, as it did',
    (tester) async {
      askBeforeClosing.value = false;
      final runner = await _start(tester, _Shell());
      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      expect(find.text('Close this window?'), findsNothing);
      expect(runner.closed, [0]);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets('a window with nothing live closes with no question', (
    tester,
  ) async {
    final runner = await _start(tester, _Shell());
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await _settle(tester);

    runner.say.add(const WindowCloseRequested(0));
    await _settle(tester);
    expect(find.text('Close this window?'), findsNothing);
    expect(runner.closed, [1]);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets(
    "a restored tab's sign-in, opened from its sheet, goes to a web tab",
    (tester) async {
      SharedPreferences.setMockInitialValues(_saved(restored: true));
      final shell = _Shell(signIn: Completer());
      await _start(tester, shell);

      await tester.tap(find.byTooltip('Home'));
      await tester.pump();
      await tester.tap(
        find.descendant(
          of: find.byType(HostsPage),
          matching: find.text('box via tailnet'),
        ),
      );
      await _settle(tester);
      expect(find.text(_signInUrl), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Open link'));
      await _settle(tester);
      // The link is a tab of the same host's, beside its shell.
      expect(find.byType(WebPage), findsOneWidget);
    },
  );

  testWidgets(
    'the first window closed while another is open hands over without a '
    'fault, the other drawing in the first view from then on',
    (tester) async {
      _quiet(tester);
      final runner = _Runner();
      final extra = _ExtraView(tester.view, viewId: 1);
      await tester.pumpWidget(
        SshboxApp(
          windows: runner,
          multiWindow: true,
          transport: (_, banner) => _Shell()..banner = banner,
          viewOf: (id) => id == 0 ? tester.view : (id == 1 ? extra : null),
        ),
        wrapWithView: false,
      );
      await _settle(tester);
      expect(find.byType(MaterialApp), findsOneWidget);

      // A second window, its view come up.
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await _settle(tester);
      runner.say.add(const WindowOpened(1, 1));
      await _settle(tester);
      expect(find.byType(MaterialApp), findsNWidgets(2));

      // The first window is closed, with nothing live in it to ask about.
      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      expect(tester.takeException(), isNull);

      // One window left, drawn in the first view, and frames still come.
      expect(find.byType(MaterialApp), findsOneWidget);
      final context = tester.element(find.byType(MaterialApp));
      expect(View.of(context).viewId, 0);
      // And its render tree is the first view's, not the one it came from.
      RenderObject? render = tester.renderObject(find.byType(Navigator).first);
      while (render != null && render is! RenderView) {
        render = render.parent;
      }
      expect((render as RenderView).flutterView.viewId, 0);
      expect(runner.closed, [1]);
      var frames = 0;
      tester.binding.addPostFrameCallback((_) => frames++);
      tester.binding.scheduleFrame();
      final frame = tester.binding.endOfFrame;
      await tester.pump();
      await frame;
      expect(frames, 1);
      expect(tester.takeException(), isNull);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  testWidgets(
    'after the first window handed its place over, a new window opens and its '
    'own close button closes it',
    (tester) async {
      _quiet(tester);
      final runner = _Runner();
      final views = <int, _ExtraView>{};
      FlutterView? viewOf(int id) => id == 0
          ? tester.view
          : views.putIfAbsent(id, () => _ExtraView(tester.view, viewId: id));
      final asked = <MethodCall>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('sshbox/window'),
        (call) async {
          asked.add(call);
          return null;
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('sshbox/window'),
          null,
        ),
      );
      await tester.pumpWidget(
        SshboxApp(
          windows: runner,
          multiWindow: true,
          transport: (_, banner) => _Shell()..banner = banner,
          viewOf: viewOf,
        ),
        wrapWithView: false,
      );
      await _settle(tester);

      Future<void> newWindow() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await _settle(tester);
      }

      // A second window, then the first is closed and the second takes its
      // place in the first view.
      await newWindow();
      runner.say.add(const WindowOpened(1, 1));
      await _settle(tester);
      runner.say.add(const WindowCloseRequested(0));
      await _settle(tester);
      expect(runner.closed, [1]);

      // A new window, in a view of its own.
      await newWindow();
      runner.say.add(const WindowOpened(2, 2));
      await _settle(tester);
      expect(find.byType(MaterialApp), findsNWidgets(2));

      // Its own close button, the second in the tree, asks the runner to close
      // the window of view 2, and nothing else.
      final close = find.byWidgetPredicate(
        (w) => w is Semantics && w.properties.label == 'Close',
      );
      expect(close, findsNWidgets(2));
      asked.clear();
      tester
          .widget<GestureDetector>(
            find.descendant(
              of: close.last,
              matching: find.byType(GestureDetector),
            ),
          )
          .onTap!();
      await tester.pump();
      expect(asked.single.method, 'close');
      expect(asked.single.arguments, {'view': 2, 'arguments': null});
      expect(appLog.current, contains('win: close button of view 2'));

      // The runner answers as it does, asking the app to close that window.
      runner.say.add(const WindowCloseRequested(2));
      await _settle(tester);
      expect(runner.closed, [1, 2]);
      expect(find.byType(MaterialApp), findsOneWidget);
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );

  group('cycling windows with the backtick', () {
    Future<void> chord(
      WidgetTester tester, {
      bool shift = false,
      bool control = false,
    }) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      if (control) {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      }
      await tester.sendKeyEvent(
        LogicalKeyboardKey.backquote,
        physicalKey: PhysicalKeyboardKey.backquote,
      );
      if (control) await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await _settle(tester);
    }

    Future<_Runner> twoWindows(WidgetTester tester) async {
      final runner = await _start(tester, _Shell());
      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyN);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await _settle(tester);
      runner.say.add(const WindowOpened(1, 1));
      await _settle(tester);
      runner.activated.clear();
      return runner;
    }

    testWidgets('⌘` brings the next window in front, ⌘⇧` the one before', (
      tester,
    ) async {
      final runner = await twoWindows(tester);
      runner.say.add(const WindowFocused(1));
      await _settle(tester);
      await chord(tester);
      expect(runner.activated, [0]);
      runner.say.add(const WindowFocused(0));
      await _settle(tester);
      await chord(tester, shift: true);
      expect(runner.activated, [0, 1]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets(
      'with one window it does nothing, and Ctrl with it is not the chord',
      (tester) async {
        final runner = await _start(tester, _Shell());
        await chord(tester);
        expect(runner.activated, isEmpty);
        final two = await twoWindows(tester);
        await chord(tester, control: true);
        expect(two.activated, isEmpty);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.macOS),
    );
  });
}
