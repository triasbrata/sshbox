import 'dart:async';

import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/ui/db_browser_page.dart' show DbOpener;
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/session/tmux.dart' show PaneDirection, TmuxException;
import 'package:sshbox/src/ui/right_click.dart' show disabledAction;
import 'package:sshbox/src/ui/pane_chrome.dart';
import 'package:sshbox/src/ui/pane_ops.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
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

/// A shell that is up the moment it is asked for, and keeps every byte typed
/// into it.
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

final _linux = TargetPlatformVariant.only(TargetPlatform.linux);

void main() {
  late SessionManager manager;
  late List<_Shell> shells;

  Future<void> pump(WidgetTester tester, {DbOpener? openDatabase}) async {
    tester.view.physicalSize = const Size(1200, 1400);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    SharedPreferences.setMockInitialValues({});
    manager = SessionManager();
    addTearDown(manager.closeAll);
    shells = [];
    final repository = HostRepository(_NoSecrets());
    const host = HostProfile(
      id: 'box',
      label: 'box',
      host: '10.0.2.2',
      username: 'me',
    );
    await repository.upsert(host);
    Future<void> open(String id) async {
      final shell = _Shell();
      shells.add(shell);
      await manager
          .open(host, transport: (_, _) => shell)
          .connect(secrets: _NoSecrets());
    }

    await open('box');
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: repository,
          secrets: _NoSecrets(),
          sessions: manager,
          onOpenHost: open,
          openDatabase: openDatabase,
        ),
      ),
    );
    await tester.pumpAndSettle();
  }

  Future<void> rightClick(WidgetTester tester, Offset at) async {
    await tester.tapAt(
      at,
      buttons: kSecondaryButton,
      kind: PointerDeviceKind.mouse,
    );
    await tester.pumpAndSettle();
  }

  Finder item(String text) =>
      find.widgetWithText(PopupMenuItem<VoidCallback>, text);

  bool enabled(WidgetTester tester, String label) =>
      tester.widget<PopupMenuItem<VoidCallback>>(item(label)).enabled;

  List<Terminal> terminals(WidgetTester tester) => tester
      .widgetList<TerminalView>(find.byType(TerminalView))
      .map((view) => view.terminal)
      .toList();

  Offset firstPane(WidgetTester tester) =>
      tester.getCenter(find.byType(TerminalView).first);

  /// Two shells side by side, as Split pane vertically makes them.
  Future<void> grouped(WidgetTester tester) async {
    await pump(tester);
    await rightClick(tester, firstPane(tester));
    await tester.tap(item('Split pane vertically'));
    await tester.pumpAndSettle();
    expect(find.byType(TerminalView), findsNWidgets(2));
  }

  Future<void> chord(
    WidgetTester tester,
    LogicalKeyboardKey key, {
    bool shift = true,
  }) async {
    await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
    if (shift) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyEvent(key);
    if (shift) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
    await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
    await tester.pumpAndSettle();
  }

  /// A drag of the [from]th handle to [to], one nudge past it so the
  /// target has seen the pointer move.
  Future<void> dragHandle(WidgetTester tester, int from, Offset to) async {
    final drag = await tester.startGesture(
      tester.getCenter(find.byKey(const ValueKey('pane handle')).at(from)),
    );
    await drag.moveTo(to);
    await tester.pump();
    await drag.moveTo(to + const Offset(1, 0));
    await tester.pump();
    await drag.up();
    await tester.pumpAndSettle();
  }

  group('a pane of a group', () {
    testWidgets(
      'has a × only while there is another pane, and it closes that pane '
      'without closing the group around it',
      (tester) async {
        await pump(tester);
        expect(find.byKey(const ValueKey('pane close')), findsNothing);
        expect(find.byKey(const ValueKey('pane handle')), findsNothing);
        await rightClick(tester, firstPane(tester));
        expect(item('Close pane'), findsOneWidget);
        expect(enabled(tester, 'Close pane'), isFalse);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        await rightClick(tester, firstPane(tester));
        await tester.tap(item('Split pane vertically'));
        await tester.pumpAndSettle();
        expect(find.byKey(const ValueKey('pane close')), findsNWidgets(2));
        expect(find.byKey(const ValueKey('pane handle')), findsNWidgets(2));
        final first = terminals(tester).first;

        await tester.tap(find.byKey(const ValueKey('pane close')).last);
        await tester.pumpAndSettle();
        // The other pane stays, alone, with no chrome and no group.
        expect(terminals(tester), [first]);
        expect(find.byKey(const ValueKey('pane close')), findsNothing);
        expect(find.byTooltip('Tab group'), findsNothing);
      },
      variant: _linux,
    );

    testWidgets(
      'closes and moves from its right-click menu, greyed where there is '
      'nowhere to go',
      (tester) async {
        await grouped(tester);
        final [left, right] = terminals(tester);
        await rightClick(tester, firstPane(tester));
        expect(item('Close pane'), findsOneWidget);
        expect(item('Close tab'), findsOneWidget);
        expect(item('Close'), findsNothing);
        // Nothing further left of the first; a group of two turns round for
        // up and down.
        expect(enabled(tester, 'Move pane left'), isFalse);
        expect(enabled(tester, 'Move pane right'), isTrue);
        expect(enabled(tester, 'Move pane up'), isTrue);
        await tester.tap(item('Move pane right'));
        await tester.pumpAndSettle();
        expect(terminals(tester), [right, left]);

        await rightClick(tester, firstPane(tester));
        await tester.tap(item('Close pane'));
        await tester.pumpAndSettle();
        expect(find.byType(TerminalView), findsOneWidget);
      },
      variant: _linux,
    );

    testWidgets(
      "has Close pane and Move in the tab's long-press menu too, greyed where "
      'there is nowhere to go, and none of them on a lone tab',
      (tester) async {
        await pump(tester);
        await tester.longPress(find.text('box'));
        await tester.pumpAndSettle();
        expect(item('Close pane'), findsNothing);
        expect(item('Move pane left'), findsNothing);
        await tester.sendKeyEvent(LogicalKeyboardKey.escape);
        await tester.pumpAndSettle();

        await rightClick(tester, firstPane(tester));
        await tester.tap(item('Split pane vertically'));
        await tester.pumpAndSettle();
        final [left, right] = terminals(tester);
        // The focused pane is the right one, which is the last chip.
        await tester.longPress(find.text('box').last);
        await tester.pumpAndSettle();
        expect(enabled(tester, 'Move pane left'), isTrue);
        expect(enabled(tester, 'Move pane right'), isFalse);
        expect(enabled(tester, 'Close pane'), isTrue);
        await tester.tap(item('Move pane left'));
        await tester.pumpAndSettle();
        expect(terminals(tester), [right, left]);

        await tester.longPress(find.text('box').first);
        await tester.pumpAndSettle();
        await tester.tap(item('Close pane'));
        await tester.pumpAndSettle();
        expect(find.byType(TerminalView), findsOneWidget);
      },
      variant: _linux,
    );

    testWidgets('moves down by turning a group of two round', (tester) async {
      await grouped(tester);
      final [left, right] = terminals(tester);
      await rightClick(tester, firstPane(tester));
      await tester.tap(item('Move pane down'));
      await tester.pumpAndSettle();
      // Stacked now, the first pane above the second.
      expect(terminals(tester), [right, left]);
      expect(
        tester.getTopLeft(find.byType(TerminalView).last).dy,
        greaterThan(tester.getTopLeft(find.byType(TerminalView).first).dy),
      );
    }, variant: _linux);

    testWidgets(
      'Ctrl+Shift+W closes and Ctrl+Shift+arrows move the focused pane, the '
      'terminal hearing neither',
      (tester) async {
        await grouped(tester);
        final [left, right] = terminals(tester);
        for (final shell in shells) {
          shell.sent.clear();
        }
        // The new pane is the focused one, on the right.
        await chord(tester, LogicalKeyboardKey.arrowLeft);
        expect(terminals(tester), [right, left]);
        // Nowhere further: nothing moves.
        await chord(tester, LogicalKeyboardKey.arrowLeft);
        expect(terminals(tester), [right, left]);
        await chord(tester, LogicalKeyboardKey.arrowRight);
        expect(terminals(tester), [left, right]);
        expect(shells.expand((shell) => shell.sent), isEmpty);

        await chord(tester, LogicalKeyboardKey.keyW);
        expect(find.byType(TerminalView), findsOneWidget);
        expect(shells.expand((shell) => shell.sent), isEmpty);
      },
      variant: _linux,
    );

    testWidgets(
      'a lone terminal gets Ctrl+Shift+W as before, and so does a group\'s '
      'with no Shift',
      (tester) async {
        await pump(tester);
        await chord(tester, LogicalKeyboardKey.keyW);
        // Nothing took the chord: the one tab is still there, and what the
        // terminal made of it went to the shell.
        expect(find.byType(TerminalView), findsOneWidget);
        final heard = shells.single.sent.join();
        expect(heard, isNotEmpty);

        await grouped(tester);
        for (final shell in shells) {
          shell.sent.clear();
        }
        // Without Shift it is no pane chord, even in a group.
        await chord(tester, LogicalKeyboardKey.keyW, shift: false);
        expect(find.byType(TerminalView), findsNWidgets(2));
        expect(shells.expand((shell) => shell.sent).join(), isNotEmpty);
      },
      variant: _linux,
    );

    testWidgets(
      'is dragged by its handle: the middle swaps, an edge puts it beside '
      'the other, and the target is marked while over',
      (tester) async {
        await grouped(tester);
        final [left, right] = terminals(tester);

        // Over the middle of the second: marked, and dropped it swaps.
        var target = tester.getRect(find.byType(TerminalView).last);
        var drag = await tester.startGesture(
          tester.getCenter(find.byKey(const ValueKey('pane handle')).first),
        );
        await drag.moveTo(target.center);
        await tester.pump();
        await drag.moveTo(target.center + const Offset(1, 0));
        await tester.pump();
        expect(find.byKey(const ValueKey('pane drop marker')), findsOneWidget);
        await drag.up();
        await tester.pumpAndSettle();
        expect(terminals(tester), [right, left]);
        expect(find.byKey(const ValueKey('pane drop marker')), findsNothing);

        // The second dragged onto the first's left edge: before it.
        target = tester.getRect(find.byType(TerminalView).first);
        await dragHandle(tester, 1, target.centerLeft + const Offset(10, 0));
        expect(terminals(tester), [left, right]);

        // The first dragged onto the second's right edge: after it.
        target = tester.getRect(find.byType(TerminalView).last);
        await dragHandle(tester, 0, target.centerRight - const Offset(12, 0));
        expect(terminals(tester), [right, left]);
      },
      variant: _linux,
    );

    testWidgets(
      'dropped on a top edge, a group of two stacks, the dragged pane above',
      (tester) async {
        await grouped(tester);
        final [left, right] = terminals(tester);
        final target = tester.getRect(find.byType(TerminalView).first);
        await dragHandle(tester, 1, target.topCenter + const Offset(0, 10));
        expect(terminals(tester), [right, left]);
        expect(
          tester.getTopLeft(find.byType(TerminalView).last).dy,
          greaterThan(tester.getTopLeft(find.byType(TerminalView).first).dy),
        );
      },
      variant: _linux,
    );
  });

  group('a pane that is no shell', () {
    /// The shell's tab grouped with [chip], the tab just opened: a long
    /// press on it, Group with…, and the shell picked.
    Future<void> groupWithShell(WidgetTester tester, String chip) async {
      await tester.longPress(find.text(chip).first);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Group with…'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('box').last);
      await tester.pumpAndSettle();
      expect(find.byKey(const ValueKey('pane close')), findsNWidgets(2));
    }

    testWidgets("a database's × and Close pane close that database tab alone", (
      tester,
    ) async {
      await pump(
        tester,
        openDatabase: (db, {required confirmHostKey, required onSignIn}) =>
            Future.error(StateError('no database here')),
      );
      const db = DbConnection(
        id: 'db',
        kind: DbKind.redis,
        hostId: 'box',
        port: 6379,
      );
      manager.openDb(db, 'The DB');
      await tester.pumpAndSettle();
      await groupWithShell(tester, 'The DB');
      expect(manager.dbTabs, hasLength(1));

      // Its pane's × (the group's first is the shell's own, left of it).
      await tester.tap(find.byKey(const ValueKey('pane close')).last);
      await tester.pumpAndSettle();
      expect(manager.dbTabs, isEmpty);
      expect(find.byType(TerminalView), findsOneWidget);
      expect(find.byKey(const ValueKey('pane close')), findsNothing);

      manager.openDb(db, 'The DB');
      await tester.pumpAndSettle();
      await groupWithShell(tester, 'The DB');
      await tester.longPress(find.text('The DB').first);
      await tester.pumpAndSettle();
      await tester.tap(item('Close pane'));
      await tester.pumpAndSettle();
      expect(manager.dbTabs, isEmpty);
    }, variant: _linux);

    testWidgets('the Transfers pane closes the Transfers tab', (tester) async {
      await pump(tester);
      manager.showTransfers(select: true);
      await tester.pumpAndSettle();
      expect(manager.transfersTab, isTrue);
      await groupWithShell(tester, 'Transfers');
      await tester.tap(find.byKey(const ValueKey('pane close')).last);
      await tester.pumpAndSettle();
      expect(manager.transfersTab, isFalse);
      expect(find.byType(TerminalView), findsOneWidget);
    }, variant: _linux);

    testWidgets(
      'a greyed item in the tab menu does nothing when tapped, and the menu '
      'stays',
      (tester) async {
        await grouped(tester);
        final [left, right] = terminals(tester);
        await tester.longPress(find.text('box').last);
        await tester.pumpAndSettle();
        expect(enabled(tester, 'Move pane right'), isFalse);
        await tester.tap(item('Move pane right'));
        await tester.pumpAndSettle();
        expect(terminals(tester), [left, right]);
        expect(item('Move pane right'), findsOneWidget);
        // The stand-in itself does nothing.
        disabledAction();
      },
      variant: _linux,
    );

    testWidgets('a pane command tmux turns down says so in a toast, and says '
        'nothing once the page has gone', (tester) async {
      late BuildContext context;
      Widget page() => MaterialApp(
        home: Scaffold(
          body: Builder(
            builder: (c) {
              context = c;
              return const Text('page');
            },
          ),
        ),
      );
      await tester.pumpWidget(page());
      await runPaneCommand(
        context,
        () async => throw const TmuxException('no space for another pane'),
      );
      await tester.pump();
      expect(find.text('tmux: no space for another pane'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 3));

      // Gone before tmux answers: nothing is shown, nothing thrown. The
      // question is asked under a context that is then unmounted.
      await tester.pumpWidget(page());
      final answer = Completer<void>();
      final pending = runPaneCommand(context, () => answer.future);
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      answer.completeError(const TmuxException('too late'));
      await pending;
      await tester.pump();
      expect(find.text('tmux: too late'), findsNothing);
      expect(tester.takeException(), isNull);
    }, variant: _linux);
  });

  group('the pieces', () {
    test('paneEdgeAt: the nearest side within a quarter, else the middle', () {
      const size = Size(200, 100);
      expect(paneEdgeAt(const Offset(10, 50), size), PaneDirection.left);
      expect(paneEdgeAt(const Offset(190, 50), size), PaneDirection.right);
      expect(paneEdgeAt(const Offset(100, 5), size), PaneDirection.up);
      expect(paneEdgeAt(const Offset(100, 95), size), PaneDirection.down);
      expect(paneEdgeAt(const Offset(100, 50), size), isNull);
      expect(paneEdgeAt(Offset.zero, Size.zero), isNull);
    });

    test('paneChord: Ctrl+Shift, or ⌘⇧ on a Mac, with W or an arrow', () {
      ({bool close, PaneDirection? direction})? chordOf(
        LogicalKeyboardKey key, {
        bool control = false,
        bool shift = true,
        bool alt = false,
        bool meta = false,
        TargetPlatform platform = TargetPlatform.linux,
      }) => paneChord(
        key,
        control: control,
        shift: shift,
        alt: alt,
        meta: meta,
        platform: platform,
      );
      expect(chordOf(LogicalKeyboardKey.keyW, control: true)?.close, isTrue);
      expect(
        chordOf(LogicalKeyboardKey.arrowUp, control: true)?.direction,
        PaneDirection.up,
      );
      expect(
        chordOf(LogicalKeyboardKey.arrowDown, control: true)?.direction,
        PaneDirection.down,
      );
      expect(
        chordOf(LogicalKeyboardKey.arrowRight, control: true)?.direction,
        PaneDirection.right,
      );
      expect(
        chordOf(
          LogicalKeyboardKey.arrowLeft,
          meta: true,
          platform: TargetPlatform.macOS,
        )?.direction,
        PaneDirection.left,
      );
      // ⌘⇧W on a Mac; ⌘W alone stays the window's.
      expect(
        chordOf(
          LogicalKeyboardKey.keyW,
          meta: true,
          platform: TargetPlatform.macOS,
        )?.close,
        isTrue,
      );
      expect(
        chordOf(
          LogicalKeyboardKey.keyW,
          meta: true,
          shift: false,
          platform: TargetPlatform.macOS,
        ),
        isNull,
      );
      // Not Ctrl on a Mac, nor ⌘ elsewhere, nor with Alt, with no Shift, or
      // on another key.
      expect(
        chordOf(
          LogicalKeyboardKey.keyW,
          control: true,
          platform: TargetPlatform.macOS,
        ),
        isNull,
      );
      expect(chordOf(LogicalKeyboardKey.keyW, meta: true), isNull);
      expect(
        chordOf(LogicalKeyboardKey.keyW, control: true, alt: true),
        isNull,
      );
      expect(
        chordOf(LogicalKeyboardKey.keyW, control: true, shift: false),
        isNull,
      );
      expect(chordOf(LogicalKeyboardKey.keyA, control: true), isNull);
    });

    testWidgets('closing a pane that runs something asks first', (
      tester,
    ) async {
      var answer = Future<bool>.value(false);
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (context) => TextButton(
              onPressed: () =>
                  answer = confirmClosePane(context, running: true),
              child: const Text('go'),
            ),
          ),
        ),
      );
      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      expect(find.text('Close this pane?'), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Keep it'));
      await tester.pumpAndSettle();
      expect(await answer, isFalse);

      await tester.tap(find.text('go'));
      await tester.pumpAndSettle();
      await tester.tap(find.bySemanticsLabel('Close pane'));
      await tester.pumpAndSettle();
      expect(await answer, isTrue);
      // At a prompt, it asks nothing.
      expect(
        await confirmClosePane(tester.element(find.text('go')), running: false),
        isTrue,
      );
      expect(find.text('Close this pane?'), findsNothing);
    });

    testWidgets('PaneChrome refuses a drop from another scope or from '
        'itself', (tester) async {
      final dropped = <(String, PaneDirection?)>[];
      Widget pane(String scope, String id) => SizedBox(
        width: 250,
        height: 300,
        child: PaneChrome(
          scope: scope,
          id: id,
          shown: true,
          onDrop: (source, edge) => dropped.add(('$id<$source', edge)),
          child: const ColoredBox(color: Colors.white),
        ),
      );
      await tester.pumpWidget(
        MaterialApp(
          home: Row(
            children: [pane('one', 'a'), pane('one', 'b'), pane('two', 'c')],
          ),
        ),
      );
      final handle = find.byKey(const ValueKey('pane handle'));
      Future<void> dragTo(Offset to) async {
        final drag = await tester.startGesture(tester.getCenter(handle.first));
        await drag.moveTo(to);
        await tester.pump();
        await drag.moveTo(to + const Offset(1, 0));
        await tester.pump();
        await drag.up();
        await tester.pumpAndSettle();
      }

      // a onto c: another scope, so nothing. a onto itself: nothing either.
      await dragTo(const Offset(625, 300));
      await dragTo(const Offset(125, 300));
      expect(dropped, isEmpty);
      // a onto b's middle.
      await dragTo(const Offset(375, 300));
      expect(dropped, [('b<a', null)]);
    });
  });
}
