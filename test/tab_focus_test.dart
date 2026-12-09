import 'dart:async';
import 'dart:ui' show ViewFocusDirection, ViewFocusEvent, ViewFocusState;

import 'package:flutter/gestures.dart' show PointerDeviceKind;
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:re_editor/re_editor.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/draft_store.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:sshbox/src/ui/terminal_page.dart';
import 'package:sshbox/src/windows/windows.dart' show WindowKey;
import 'package:xterm2/xterm.dart';

import 'fake_file_browser.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

/// A shell that is up the moment it is asked for, on a host whose files are
/// [FakeFileBrowser]'s, and which keeps every byte typed into it.
class _Shell implements SessionTransport, TerminalSession, FileBrowseCapable {
  final sent = <String>[];

  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async => this;

  @override
  final status = ValueNotifier(SessionStatus.connected);

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) => sent.add(data);

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}

  @override
  FileBrowser openFileBrowser() => FakeFileBrowser();
}

HostProfile _host(String id) =>
    HostProfile(id: id, label: 'box', host: '10.0.2.2', username: 'me');

void main() {
  late SessionManager manager;
  late _Shell shell;

  setUp(() {
    // Drafts live in the secret store, which has no platform side here.
    DraftStore.shared = DraftStore(InMemorySecretStore());
    SharedPreferences.setMockInitialValues({});
    manager = SessionManager();
    shell = _Shell();
    manager.open(_host('host-1'), transport: (_, _) => shell);
  });

  tearDown(() => manager.closeAll());

  /// The app's one screen over [manager], its shells connected.
  Future<void> pumpTabs(WidgetTester tester, {bool isKey = true}) async {
    for (final session in manager.sessions) {
      await session.connect(secrets: _NoSecrets());
    }
    await tester.pumpWidget(
      WindowKey(
        isKey: isKey,
        child: MaterialApp(
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: manager,
            onOpenHost: (_) async {},
          ),
        ),
      ),
    );
    // Each page's first frame, and the focus its terminal takes after it.
    await tester.pump();
    await tester.pump();
  }

  /// Picks notes.txt in the files drawer, the way a finger does.
  Future<void> openFile(WidgetTester tester) async {
    await tester.tap(find.byTooltip('Browse files'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('notes.txt'));
    await tester.pumpAndSettle();
  }

  /// The shell's terminal, found whether its tab is showing or not.
  FocusNode terminal(WidgetTester tester) => tester
      .widget<TerminalView>(find.byType(TerminalView, skipOffstage: false))
      .focusNode!;

  testWidgets(
    'the tab strip and its page fit a 490 by 450 window, and a window '
    'as small as a strip',
    (tester) async {
      for (final size in const [Size(490, 450), Size(490, 60)]) {
        tester.view.physicalSize = size;
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        await pumpTabs(tester);
        await tester.pump(const Duration(seconds: 1));
        expect(tester.takeException(), isNull, reason: '$size');
      }
    },
  );

  testWidgets('hardware arrows reach the shell as its cursor keys', (
    tester,
  ) async {
    await pumpTabs(tester);

    // Android's own key map, so each arrow arrives as the tablet's keyboard
    // sends it: KEYCODE_DPAD_DOWN is scan code 108, as its log shows. A
    // letter first, which shuts the soft keyboard's IME connection and leaves
    // focus as the only way in (see TerminalTextInput).
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA, platform: 'android');
    for (final key in [
      LogicalKeyboardKey.arrowUp,
      LogicalKeyboardKey.arrowDown,
      LogicalKeyboardKey.arrowRight,
      LogicalKeyboardKey.arrowLeft,
    ]) {
      await tester.sendKeyEvent(key, platform: 'android');
    }

    expect(shell.sent, ['a', '\x1b[A', '\x1b[B', '\x1b[C', '\x1b[D']);
  });

  testWidgets('keys typed once a file opens go to its editor, not the shell', (
    tester,
  ) async {
    await pumpTabs(tester);
    await openFile(tester);
    final editor =
        tester.widget<CodeEditor>(find.byType(CodeEditor)).controller!
          ..selection = const CodeLineSelection.collapsed(index: 0, offset: 0);
    await tester.pump();

    // A letter the shell would have sent on, and an arrow only the editor
    // moves on: the drawer closing hands nothing back to the terminal.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    await tester.sendKeyEvent(LogicalKeyboardKey.arrowDown);
    // The moved caret restarts its blink on a timer; let it run out.
    await tester.pump(const Duration(seconds: 1));

    expect(editor.selection.extentIndex, 1);
    expect(shell.sent, isEmpty);
  });

  testWidgets('a hidden shell cannot take focus', (tester) async {
    await pumpTabs(tester);
    await openFile(tester);

    terminal(tester).requestFocus();
    await tester.pump();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);

    expect(terminal(tester).hasFocus, isFalse);
    expect(shell.sent, isEmpty);
  });

  testWidgets('a tab shown again takes the keys back, without the keyboard', (
    tester,
  ) async {
    await pumpTabs(tester);
    await openFile(tester);
    tester.testTextInput.log.clear();

    await tester.tap(find.byIcon(Icons.terminal));
    await tester.pumpAndSettle();
    expect(terminal(tester).hasFocus, isTrue);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    expect(shell.sent, ['a']);

    await tester.tap(find.byIcon(Icons.description_outlined));
    await tester.pumpAndSettle();
    expect(FocusManager.instance.primaryFocus?.debugLabel, 'file editor text');

    expect(
      tester.testTextInput.log.map((call) => call.method),
      isNot(contains('TextInput.show')),
    );
  });

  testWidgets('a shell whose focus fell to nothing takes the next key back', (
    tester,
  ) async {
    await pumpTabs(tester);

    // One hardware key shuts the soft keyboard's IME connection for the run
    // of the app (see TerminalTextInput), so from here the terminal's focus
    // is the only input path there is.
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);
    expect(shell.sent, ['a']);

    // Focus parked on the enclosing scope and handed to no one: what Flutter
    // leaves behind whenever a focused node goes away, and what a page is
    // left with when nothing puts the focus back. With the connection shut
    // there is now no input path at all — the terminal types nothing, and the
    // user's only way out is to leave the app and come back. The terminal
    // takes it back as it falls there, before any key.
    terminal(tester).unfocus();
    await tester.pump();
    expect(terminal(tester).hasFocus, isTrue);

    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(shell.sent, ['a', 'b']);
  });

  testWidgets('a shell in a window that is not the key one does not take the '
      'focus back: that would pull its window forward', (tester) async {
    await pumpTabs(tester, isKey: false);
    terminal(tester).unfocus();
    await tester.pump();
    expect(terminal(tester).hasFocus, isFalse);
  });

  testWidgets('a dialog over the shell keeps the keys it holds', (
    tester,
  ) async {
    await pumpTabs(tester);
    await tester.sendKeyEvent(LogicalKeyboardKey.keyA);

    // Nothing in it takes focus, so its route's own scope holds it: never the
    // shell's scope, which is all the rescue above ever takes focus from.
    showDialog<void>(
      context: tester.element(find.byType(TerminalView)),
      builder: (_) => const AlertDialog(content: Text('asking')),
    );
    await tester.pumpAndSettle();
    await tester.sendKeyEvent(LogicalKeyboardKey.keyB);
    expect(terminal(tester).hasFocus, isFalse);

    await tester.sendKeyEvent(LogicalKeyboardKey.escape);
    await tester.pumpAndSettle();
    expect(find.text('asking'), findsNothing);
    expect(shell.sent, ['a']);
  });

  testWidgets('a tab opened before a page leaves the page as it was', (
    tester,
  ) async {
    final other = manager.open(_host('host-2'), transport: (_, _) => _Shell());
    await pumpTabs(tester);
    State page() => tester.state(
      find.byWidgetPredicate(
        (widget) => widget is TerminalPage && widget.session == other,
        skipOffstage: false,
      ),
    );
    final before = page();

    // Lands between the first shell and the other one, moving it along.
    manager.openFile(manager.sessions.first.id, '/home/me/notes.txt');
    await tester.pumpAndSettle();

    expect(page(), same(before));
  });

  testWidgets(
    'the window that becomes the key one takes the typing, and a dialog of '
    'it keeps the focus',
    (tester) async {
      final managerB = SessionManager()
        ..open(_host('host-2'), transport: (_, _) => _Shell());
      addTearDown(managerB.closeAll);
      for (final session in [...manager.sessions, ...managerB.sessions]) {
        await session.connect(secrets: _NoSecrets());
      }
      final navA = GlobalKey<NavigatorState>();
      Widget windows({required bool aKey}) => Row(
        textDirection: TextDirection.ltr,
        children: [
          for (final (m, key, nav) in [
            (manager, aKey, navA),
            (managerB, !aKey, null),
          ])
            Expanded(
              child: WindowKey(
                isKey: key,
                child: MaterialApp(
                  navigatorKey: nav,
                  home: TabsShell(
                    repository: HostRepository(_NoSecrets()),
                    secrets: _NoSecrets(),
                    sessions: m,
                    onOpenHost: (_) async {},
                  ),
                ),
              ),
            ),
        ],
      );
      Future<void> pumpWindows({required bool aKey}) async {
        await tester.pumpWidget(windows(aKey: aKey));
        await tester.pump();
        await tester.pump();
      }

      FocusNode terminalOf(SessionManager m) => tester
          .widget<TerminalView>(
            find.descendant(
              of: find.byWidgetPredicate(
                (w) => w is TabsShell && w.sessions == m,
              ),
              matching: find.byType(TerminalView, skipOffstage: false),
            ),
          )
          .focusNode!;

      // B is the key window: the typing is there.
      await pumpWindows(aKey: false);
      expect(terminalOf(managerB).hasFocus, isTrue);

      // A becomes the key one: the typing goes there.
      await pumpWindows(aKey: true);
      expect(terminalOf(manager).hasFocus, isTrue);
      expect(terminalOf(managerB).hasFocus, isFalse);

      // And back.
      await pumpWindows(aKey: false);
      expect(terminalOf(managerB).hasFocus, isTrue);
      expect(terminalOf(manager).hasFocus, isFalse);

      // A dialog open in A: A becoming the key one does not put its
      // terminal's focus over the dialog's page.
      await pumpWindows(aKey: true);
      unawaited(
        showDialog<void>(
          context: tester.element(find.byType(TabsShell).first),
          builder: (_) => const Text('asking'),
        ),
      );
      await tester.pumpAndSettle();
      await pumpWindows(aKey: false);
      await pumpWindows(aKey: true);
      expect(terminalOf(manager).hasFocus, isFalse);
    },
  );

  for (final flipFirst in [false, true]) {
    testWidgets(
      'one click in a window whose shell reads the mouse takes the typing '
      '(${flipFirst ? 'the window turns key first' : 'the click comes first'})',
      (tester) async {
        final managerB = SessionManager()
          ..open(_host('host-2'), transport: (_, _) => _Shell());
        addTearDown(managerB.closeAll);
        for (final session in [...manager.sessions, ...managerB.sessions]) {
          await session.connect(secrets: _NoSecrets());
        }
        Widget windows({required bool aKey}) => Row(
          textDirection: TextDirection.ltr,
          children: [
            for (final (m, key) in [(manager, aKey), (managerB, !aKey)])
              Expanded(
                child: WindowKey(
                  isKey: key,
                  child: MaterialApp(
                    home: TabsShell(
                      repository: HostRepository(_NoSecrets()),
                      secrets: _NoSecrets(),
                      sessions: m,
                      onOpenHost: (_) async {},
                    ),
                  ),
                ),
              ),
          ],
        );
        Finder viewOf(SessionManager m) => find.descendant(
          of: find.byWidgetPredicate((w) => w is TabsShell && w.sessions == m),
          matching: find.byType(TerminalView, skipOffstage: false),
        );
        FocusNode nodeOf(SessionManager m) =>
            tester.widget<TerminalView>(viewOf(m)).focusNode!;

        Future<void> pumpWindows({required bool aKey}) async {
          await tester.pumpWidget(windows(aKey: aKey));
          await tester.pump();
          await tester.pump();
        }

        await pumpWindows(aKey: false);
        // Both shells run a program that reads the mouse and wants to hear
        // about focus.
        for (final m in [manager, managerB]) {
          tester
              .widget<TerminalView>(viewOf(m))
              .terminal
              .write('\x1b[?1049h\x1b[?1000h\x1b[?1002h\x1b[?1006h\x1b[?1004h');
        }
        await tester.pump();
        expect(nodeOf(managerB).hasFocus, isTrue);

        final at = tester.getCenter(viewOf(manager));
        final mouse = await tester.startGesture(
          at,
          kind: PointerDeviceKind.mouse,
        );
        if (flipFirst) await pumpWindows(aKey: true);
        await tester.pump(const Duration(milliseconds: 50));
        await mouse.up();
        await tester.pump(const Duration(milliseconds: 400));
        if (!flipFirst) await pumpWindows(aKey: true);
        await tester.pump(const Duration(milliseconds: 400));

        expect(nodeOf(manager).hasFocus, isTrue);
        expect(nodeOf(managerB).hasFocus, isFalse);
      },
    );
  }

  testWidgets(
    'a window heard turning key gives the typing to its terminal at once, '
    'before any frame rebuilds the page',
    (tester) async {
      for (final session in manager.sessions) {
        await session.connect(secrets: _NoSecrets());
      }
      final turns = ChangeNotifier();
      addTearDown(turns.dispose);
      var keyNow = false;
      await tester.pumpWidget(
        WindowKey(
          isKey: false,
          turns: turns,
          isKeyNow: () => keyNow,
          child: MaterialApp(
            home: TabsShell(
              repository: HostRepository(_NoSecrets()),
              secrets: _NoSecrets(),
              sessions: manager,
              onOpenHost: (_) async {},
            ),
          ),
        ),
      );
      await tester.pump();
      await tester.pump();
      // Another window's terminal holds the focus.
      final other = FocusNode();
      addTearDown(other.dispose);
      await tester.pumpWidget(
        Column(
          textDirection: TextDirection.ltr,
          children: [
            Focus(focusNode: other, child: const SizedBox()),
            Expanded(
              child: WindowKey(
                isKey: false,
                turns: turns,
                isKeyNow: () => keyNow,
                child: MaterialApp(
                  home: TabsShell(
                    repository: HostRepository(_NoSecrets()),
                    secrets: _NoSecrets(),
                    sessions: manager,
                    onOpenHost: (_) async {},
                  ),
                ),
              ),
            ),
          ],
        ),
      );
      other.requestFocus();
      await tester.pump();
      expect(terminal(tester).hasFocus, isFalse);
      keyNow = true;
      // ignore: invalid_use_of_protected_member, invalid_use_of_visible_for_testing_member
      turns.notifyListeners();
      // No pump: the rebuild and its frame are what came late.
      expect(terminal(tester).hasFocus, isTrue);
    },
  );

  testWidgets(
    'two windows: the one heard turning key has the typing at once, with '
    'no frame between, and the other has lost it',
    (tester) async {
      final managerB = SessionManager()
        ..open(_host('host-2'), transport: (_, _) => _Shell());
      addTearDown(managerB.closeAll);
      for (final session in [...manager.sessions, ...managerB.sessions]) {
        await session.connect(secrets: _NoSecrets());
      }
      final turns = ChangeNotifier();
      addTearDown(turns.dispose);
      var keyIs = 'B';
      await tester.pumpWidget(
        Row(
          textDirection: TextDirection.ltr,
          children: [
            for (final (name, m) in [('A', manager), ('B', managerB)])
              Expanded(
                child: WindowKey(
                  isKey: keyIs == name,
                  turns: turns,
                  isKeyNow: () => keyIs == name,
                  child: MaterialApp(
                    home: TabsShell(
                      repository: HostRepository(_NoSecrets()),
                      secrets: _NoSecrets(),
                      sessions: m,
                      onOpenHost: (_) async {},
                    ),
                  ),
                ),
              ),
          ],
        ),
      );
      await tester.pump();
      await tester.pump();
      FocusNode of(SessionManager m) => tester
          .widget<TerminalView>(
            find.descendant(
              of: find.byWidgetPredicate(
                (w) => w is TabsShell && w.sessions == m,
              ),
              matching: find.byType(TerminalView, skipOffstage: false),
            ),
          )
          .focusNode!;
      expect(of(managerB).hasFocus, isTrue);
      keyIs = 'A';
      // ignore: invalid_use_of_protected_member
      turns.notifyListeners();
      expect(of(manager).hasFocus, isTrue);
      expect(of(managerB).hasFocus, isFalse);
    },
  );

  testWidgets(
    'the engine saying another view lost its focus, after this window turned '
    'key, leaves the typing in the terminal',
    (tester) async {
      await pumpTabs(tester);
      expect(terminal(tester).hasFocus, isTrue);
      // The window before this one resigns: the engine parks the focus.
      tester.binding.handleViewFocusChanged(
        ViewFocusEvent(
          viewId: tester.view.viewId + 1,
          state: ViewFocusState.unfocused,
          direction: ViewFocusDirection.undefined,
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(terminal(tester).hasFocus, isTrue);
    },
  );

  // The engine tells the framework which view has the focus, and a view told
  // it has it parks the focus on its own scope: after the window turned key
  // and the terminal took the typing, that parking leaves no one with it.
  for (final direction in [
    ViewFocusDirection.undefined,
    ViewFocusDirection.forward,
  ]) {
    testWidgets(
      'the engine handing the view its focus ($direction) leaves the typing '
      'in the terminal',
      (tester) async {
        await pumpTabs(tester);
        expect(terminal(tester).hasFocus, isTrue);
        final view = tester.view;
        tester.binding.handleViewFocusChanged(
          ViewFocusEvent(
            viewId: view.viewId,
            state: ViewFocusState.focused,
            direction: direction,
          ),
        );
        await tester.pump();
        await tester.pump();
        expect(terminal(tester).hasFocus, isTrue);
      },
    );
  }

  testWidgets('a window turning key gives the keys to the file tab it shows', (
    tester,
  ) async {
    final managerB = SessionManager()
      ..open(_host('host-2'), transport: (_, _) => _Shell());
    addTearDown(managerB.closeAll);
    for (final session in [...manager.sessions, ...managerB.sessions]) {
      await session.connect(secrets: _NoSecrets());
    }
    manager.openFile(manager.sessions.first.id, '/home/me/notes.txt');
    Widget windows({required bool aKey}) => Row(
      textDirection: TextDirection.ltr,
      children: [
        for (final (m, key) in [(manager, aKey), (managerB, !aKey)])
          Expanded(
            child: WindowKey(
              isKey: key,
              child: MaterialApp(
                home: TabsShell(
                  repository: HostRepository(_NoSecrets()),
                  secrets: _NoSecrets(),
                  sessions: m,
                  onOpenHost: (_) async {},
                ),
              ),
            ),
          ),
      ],
    );
    Future<void> pumpWindows({required bool aKey}) async {
      await tester.pumpWidget(windows(aKey: aKey));
      await tester.pumpAndSettle();
    }

    bool inEditor() =>
        FocusManager.instance.primaryFocus?.context
            ?.findAncestorWidgetOfExactType<CodeEditor>() !=
        null;

    await pumpWindows(aKey: true);
    expect(inEditor(), isTrue);
    await pumpWindows(aKey: false);
    expect(inEditor(), isFalse);
    await pumpWindows(aKey: true);
    expect(inEditor(), isTrue);
  });
}
