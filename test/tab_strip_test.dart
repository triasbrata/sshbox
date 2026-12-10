import 'package:flutter/foundation.dart';
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/session/tmux.dart';
import 'package:sshbox/src/ui/connect_sheet.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';

/// A connect that fails at once, without leaving this isolate.
///
/// The tests below connect only to get a session into its failed state. The
/// real transport now runs on an isolate of its own, whose answers arrive on
/// the real event loop rather than the one `testWidgets` drives, so a widget
/// test that let it start would wait for ever.
class _Refused implements SessionTransport {
  @override
  Future<TerminalSession> connect({
    required HostProfile host,
    required SecretStore secrets,
    required int columns,
    required int rows,
    bool shell = true,
    Map<String, String> environment = const {},
    Future<Map<String, String>> Function(ForwardCapable host)? beforeShell,
  }) async =>
      throw const SshSessionException('No password saved for this host.');
}

TabRef _shell(WidgetTester tester, String id, String label) {
  // Never connected: the strip only reads the session's name and status.
  final session = LiveSession(
    host: HostProfile(id: id, label: label, host: '10.0.2.2', username: 'me'),
    transport: (confirmHostKey, onAuthBanner) => _Refused(),
  );
  addTearDown(session.dispose);
  return (session: session, kind: TabKind.terminal, path: null, web: null);
}

Future<void> _pump(
  WidgetTester tester,
  List<TabRef> tabs, {
  void Function(TabRef tab)? onClose,
  void Function(LiveSession session)? onReconnect,
  void Function(String hostId)? onDuplicate,
  Future<void> Function(LiveSession source)? onDuplicateTab,
  Future<void> Function(LiveSession from)? onAttach,
  Future<void> Function(LiveSession session)? onDetach,
  void Function(LiveSession session)? onEditHost,
  int activeIndex = 1,
}) => tester.pumpWidget(
  MaterialApp(
    home: Scaffold(
      body: Column(
        children: [
          TabStrip(
            tabs: tabs,
            activeIndex: activeIndex,
            onSelect: (_, {kind = TabKind.terminal, path, web}) {},
            onClose: onClose ?? (_) {},
            onReconnect: onReconnect ?? (_) {},
            onDuplicate: onDuplicate ?? (_) {},
            onDuplicateTab: onDuplicateTab,
            onAttach: onAttach,
            onDetach: onDetach,
            onEditHost: onEditHost,
          ),
        ],
      ),
    ),
  ),
);

/// Holds nothing, so a password host fails to connect before a socket is
/// ever opened: an ended session without a network.
class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

TabRef _file(TabRef shell, String path) =>
    (session: shell.session, kind: TabKind.file, path: path, web: null);

TabRef _chat(TabRef shell) =>
    (session: shell.session, kind: TabKind.chat, path: null, web: null);

final _touchAndDesktop = TargetPlatformVariant({
  TargetPlatform.android,
  TargetPlatform.linux,
});

Rect _pill(WidgetTester tester, String label) => tester.getRect(
  find.ancestor(of: find.text(label), matching: find.byType(Material)).first,
);

void main() {
  // The default 800dp test surface is a wide strip, where "+" would follow
  // the last tab — so these also show which layout wins for each count.

  testWidgets('the host-list chip is named even when it is only an icon', (
    tester,
  ) async {
    final semantics = tester.ensureSemantics();
    // activeIndex is 1 here, so the host-list chip hands its room back to the
    // session's tab and drops to the bare home icon.
    await _pump(tester, [_shell(tester, 'host-1', 'box')]);
    expect(find.text('Home'), findsNothing);
    // Without a label of its own that chip is an InkWell round an Icon: a
    // screen reader announces an unnamed button, and a Maestro flow has
    // nothing to tap by name — which is how .maestro/tabs.yaml came to assert
    // "Hosts", a string the app has not had since e93419e.
    expect(find.bySemanticsLabel('Home'), findsOneWidget);
    semantics.dispose();
  });

  testWidgets('a lone tab stretches between square end buttons', (
    tester,
  ) async {
    await _pump(tester, [_shell(tester, 'host-1', 'box')]);

    final strip = tester.getRect(find.byType(TabStrip));
    final hosts = tester.getRect(find.byTooltip('Home'));
    final add = tester.getRect(find.byTooltip('New tab'));
    final close = tester.getRect(find.byTooltip('Close box'));
    final pill = _pill(tester, 'box');

    // Square, and level with the tab rather than a loose icon beside it.
    expect(hosts.width, hosts.height);
    expect(add.size, hosts.size);
    expect(pill.height, hosts.height);

    // The pill spans the whole gap, with its close button at the far end.
    expect(pill.left - hosts.right, lessThan(8));
    expect(add.left - pill.right, lessThan(8));
    expect(pill.right - close.right, lessThan(16));
    // The bug button follows +, so it is what ends the strip.
    final bug = tester.getRect(find.bySemanticsLabel('Report a bug'));
    expect(bug.left, add.right);
    expect(strip.right - bug.right, lessThan(10));
  });

  testWidgets('two tabs keep their width and "+" follows the last one', (
    tester,
  ) async {
    await _pump(tester, [
      _shell(tester, 'host-1', 'box'),
      _shell(tester, 'host-2', 'other'),
    ]);

    final strip = tester.getRect(find.byType(TabStrip));
    final add = tester.getRect(find.byTooltip('New tab'));
    final first = _pill(tester, 'box');
    final last = _pill(tester, 'other');

    expect(first.height, add.height);
    expect(first.width, lessThan(strip.width / 3));
    expect(add.left - last.right, lessThan(8));
    expect(strip.right - add.right, greaterThan(strip.width / 2));
  });

  testWidgets('a shell that has ended offers to reconnect instead of close', (
    tester,
  ) async {
    final tab = _shell(tester, 'host-1', 'box');
    LiveSession? reconnected;
    void onReconnect(LiveSession session) => reconnected = session;

    // Not asked to connect yet — the connect sheet does that — so there is
    // nothing to come back from.
    await _pump(tester, [tab], onReconnect: onReconnect);
    expect(find.byTooltip('Close box'), findsOneWidget);
    expect(find.byTooltip('Reconnect'), findsNothing);

    await tab.session.connect(secrets: _NoSecrets());
    await _pump(tester, [tab], onReconnect: onReconnect);
    expect(find.byTooltip('Close box'), findsNothing);

    await tester.tap(find.byTooltip('Reconnect'));
    expect(reconnected, same(tab.session));
  });

  testWidgets('a chat tab whose connection ended offers to reconnect, since '
      'its messages wait for it, and to close from its long press', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    final tab = _chat(shell);
    LiveSession? reconnected;
    TabRef? closed;

    // Connected-or-not-yet: the chat's own close button.
    await _pump(tester, [shell, tab], onReconnect: (s) => reconnected = s);
    expect(find.byTooltip('Reconnect'), findsNothing);

    await shell.session.connect(secrets: _NoSecrets());
    await _pump(
      tester,
      [shell, tab],
      onReconnect: (s) => reconnected = s,
      onClose: (t) => closed = t,
    );
    // The shell's own cable and the chat's: two ways to the same connection.
    expect(find.byTooltip('Reconnect'), findsNWidgets(2));
    await tester.tap(find.byTooltip('Reconnect').last);
    expect(reconnected, same(shell.session));

    // Its close button has become Reconnect, so closing is in its menu.
    await tester.longPress(find.textContaining('Claude'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Close tab').last);
    await tester.pumpAndSettle();
    expect(closed?.kind, TabKind.chat);
  });

  testWidgets(
    'long-pressing a shell that failed to connect offers to close it',
    (tester) async {
      final tab = _shell(tester, 'host-1', 'box');
      TabRef? closed;
      void onClose(TabRef tab) => closed = tab;

      // Still live: the close button is right there on the chip.
      await _pump(tester, [tab], onClose: onClose);
      await tester.longPress(find.text('box'));
      await tester.pumpAndSettle();
      expect(find.text('Close tab'), findsNothing);
      await tester.tapAt(Offset.zero);
      await tester.pumpAndSettle();

      await tab.session.connect(secrets: _NoSecrets());
      await _pump(tester, [tab], onClose: onClose);
      await tester.longPress(find.text('box'));
      await tester.pumpAndSettle();
      await tester.tap(find.text('Close tab'));
      await tester.pumpAndSettle();

      expect(closed, same(tab));
    },
  );

  testWidgets('a file tab reads host · file, and gives up the host for room', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    await _pump(tester, [shell, _file(shell, '/etc/a.c')]);

    expect(find.byTooltip('Close box · a.c'), findsOneWidget);

    // Not selected, so 110dp of name: too little for both at the test font's
    // size. The host is cut, the file is not.
    RenderParagraph paragraph(Finder text) => tester.renderObject(text);
    expect(paragraph(find.text(' · a.c')).didExceedMaxLines, isFalse);
    expect(paragraph(find.text('box').last).didExceedMaxLines, isTrue);
  });

  testWidgets('a chat tab reads host · Claude, as a file tab does', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    await _pump(tester, [shell, _chat(shell)]);

    // Cut the same way as a file tab's name, the host first, which the file
    // tab's test covers: the test font is too wide to measure it here.
    expect(find.byTooltip('Close box · Claude'), findsOneWidget);
  });

  testWidgets('long-pressing a shell offers another session on its host', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    String? duplicated;
    await _pump(tester, [
      shell,
      _file(shell, '/etc/a.c'),
    ], onDuplicate: (hostId) => duplicated = hostId);

    // A file tab has nothing of its own to duplicate.
    await tester.longPress(find.text(' · a.c'));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate session'), findsNothing);

    await tester.longPress(find.text('box').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duplicate session'));
    await tester.pumpAndSettle();

    expect(duplicated, 'host-1');
  });

  testWidgets('Duplicate session hands the tab itself over when the app asks '
      'for it, and the host alone otherwise', (tester) async {
    final shell = _shell(tester, 'host-1', 'box');
    LiveSession? from;
    String? duplicated;
    await _pump(
      tester,
      [shell, _file(shell, '/etc/a.c')],
      onDuplicate: (hostId) => duplicated = hostId,
      onDuplicateTab: (source) async => from = source,
    );
    await tester.longPress(find.text('box').first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Duplicate session'));
    await tester.pumpAndSettle();
    expect(from, same(shell.session));
    expect(duplicated, isNull);
  });

  testWidgets('a web tab is a globe named by its page, or its host till then', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    final page = shell.session.openWeb(Uri.parse('http://box.ts.net:3001/'));
    TabRef web() =>
        (session: shell.session, kind: TabKind.web, path: null, web: page);

    await _pump(tester, [shell, web()]);
    expect(find.byTooltip('Close box.ts.net'), findsOneWidget);
    expect(find.byIcon(Icons.public), findsOneWidget);

    shell.session.updateWeb(page, url: page.url, title: 'Vite + React');
    await _pump(tester, [shell, web()]);
    expect(find.byTooltip('Close Vite + React'), findsOneWidget);

    // Nothing of the shell's: no menu to long-press for.
    await tester.longPress(find.text('Vite + React'));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate session'), findsNothing);
  });

  testWidgets('a shell tab\'s long press offers Edit session…, which opens '
      'its host\'s editor; with no editor wired it is not offered', (
    tester,
  ) async {
    final shell = _shell(tester, 'host-1', 'box');
    LiveSession? edited;
    await _pump(tester, [shell], onEditHost: (s) => edited = s);
    await tester.longPress(find.text('box'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Edit session…'));
    await tester.pumpAndSettle();
    expect(edited, same(shell.session));

    await _pump(tester, [shell]);
    await tester.longPress(find.text('box'));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate session'), findsOneWidget);
    expect(find.text('Edit session…'), findsNothing);
  });

  testWidgets('a shell with no tmux offers neither Attach nor Detach', (
    tester,
  ) async {
    // Detaching a plain shell would be killing it, and listing sessions on a
    // host with no tmux could only fail.
    final tab = _shell(tester, 'host-1', 'box');
    await _pump(tester, [tab], onAttach: (_) async {}, onDetach: (_) async {});
    await tester.longPress(find.text('box'));
    await tester.pumpAndSettle();
    expect(find.text('Duplicate session'), findsOneWidget);
    expect(find.text('Attach to a session…'), findsNothing);
    expect(find.text('Detach'), findsNothing);
    expect(find.text('Close and keep running'), findsNothing);
  });

  testWidgets(
    "Attach lists the app's own sessions first, each group most recently "
    'busy first, a name as plain text, and neither one already open here '
    'nor one tmux reads as an id offered',
    (tester) async {
      DateTime at(int minutes) =>
          DateTime.now().subtract(Duration(minutes: minutes));
      TmuxSessionInfo row(
        String name, {
        int wrote = 0,
        int attached = 0,
        int windows = 1,
      }) => TmuxSessionInfo(
        name: name,
        windows: windows,
        attached: attached,
        created: at(600),
        activity: at(wrote),
      );
      const nasty = 'it\'s "x" \$(touch pwned) `id`; y';
      final picked = <String>[];
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: SingleChildScrollView(
              child: TmuxSessionList(
                // Most recently busy first, as parseList sorts them.
                sessions: [
                  row(nasty, wrote: 1, attached: 1),
                  row('sshbox-open', wrote: 2),
                  row('build', wrote: 3, windows: 3),
                  row('\$1', wrote: 4),
                  row('sshbox-away', wrote: 5),
                ],
                taken: {'sshbox-open'},
                onPick: picked.add,
              ),
            ),
          ),
        ),
      );

      double top(String text) => tester.getTopLeft(find.text(text)).dy;
      final order = [
        "Jeansh's own",
        'sshbox-open',
        'sshbox-away',
        'Started on the host',
        nasty,
        'build',
        '\$1',
      ].map(top).toList();
      expect(order, orderedEquals([...order]..sort()));
      expect(find.textContaining('attached elsewhere'), findsOneWidget);
      expect(
        find.textContaining('3 windows · started 10h ago · wrote 3m ago'),
        findsOneWidget,
      );
      expect(find.textContaining('open in a tab here'), findsOneWidget);
      expect(
        find.textContaining("tmux can't be asked for it by name"),
        findsOneWidget,
      );

      // Already a tab here, or a name tmux takes for an id: shown, and not
      // offered.
      await tester.tap(find.text('sshbox-open'));
      await tester.tap(find.text('\$1'));
      await tester.tap(find.text(nasty));
      expect(picked, [nasty]);
    },
  );

  group('a right-click on a tab', () {
    Future<void> rightClick(WidgetTester tester, Offset at) async {
      await tester.tapAt(
        at,
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
    }

    testWidgets(
      'opens its long-press menu on a desktop, where the pointer is',
      (tester) async {
        final shell = _shell(tester, 'host-1', 'box');
        String? duplicated;
        await _pump(tester, [
          shell,
        ], onDuplicate: (hostId) => duplicated = hostId);

        // On the name's first letter: in the strip's left half, where a menu
        // grows rightwards from the pointer.
        final at = tester.getTopLeft(find.text('box')) + const Offset(4, 4);
        await rightClick(tester, at);
        final item = find.widgetWithText(
          PopupMenuItem<VoidCallback>,
          'Duplicate session',
        );
        // At the pointer, as a context menu opens, not the chip's corner.
        expect(tester.getTopLeft(item).dx, moreOrLessEquals(at.dx));

        await tester.tap(item);
        await tester.pumpAndSettle();
        expect(duplicated, 'host-1');
      },
      variant: TargetPlatformVariant.desktop(),
    );

    testWidgets(
      'opens nothing new on Android, where a long press is how it is asked',
      (tester) async {
        await _pump(tester, [_shell(tester, 'host-1', 'box')]);

        await rightClick(tester, tester.getCenter(find.text('box')));
        expect(find.text('Duplicate session'), findsNothing);

        await tester.longPress(find.text('box'));
        await tester.pumpAndSettle();
        expect(find.text('Duplicate session'), findsOneWidget);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.android),
    );
  });

  group('a selected tab with a long name on a narrow strip', () {
    const long =
        '127.0.0.1:40123/some/deep/folder/of/pages/that/never/stop/index.html';

    void sized(WidgetTester tester, double width) {
      tester.view.devicePixelRatio = 1;
      tester.view.physicalSize = Size(width, 640);
      addTearDown(tester.view.reset);
    }

    // The room the tabs scroll in, between the home chip and +.
    Rect visible(WidgetTester tester) => tester.getRect(
      find.descendant(
        of: find.byType(TabStrip),
        matching: find.byType(SingleChildScrollView),
      ),
    );

    TabRef web(TabRef shell, WebTab tab) =>
        (session: shell.session, kind: TabKind.web, path: null, web: tab);

    // A page of its own each time: the same address goes back to its tab.
    var pages = 0;
    WebTab page(TabRef shell, String? title) {
      final tab = shell.session.openWeb(
        Uri.parse('http://box.ts.net/${pages++}'),
      );
      if (title != null) {
        shell.session.updateWeb(tab, url: tab.url, title: title);
      }
      return tab;
    }

    for (final width in [320.0, 360.0]) {
      testWidgets('keeps its close button in view and tappable at ${width}dp', (
        tester,
      ) async {
        sized(tester, width);
        final shell = _shell(tester, 'host-1', 'box');
        final tabs = [
          shell,
          web(shell, page(shell, '$long a')),
          web(shell, page(shell, '$long b')),
        ];
        TabRef? closed;
        await _pump(tester, tabs, onClose: (tab) => closed = tab);
        // Selecting the last tab is what scrolls it into view.
        await _pump(
          tester,
          tabs,
          onClose: (tab) => closed = tab,
          activeIndex: 3,
        );
        await tester.pumpAndSettle();

        final strip = visible(tester);
        final button = tester.getRect(find.byTooltip('Close $long b'));
        expect(button.left, greaterThanOrEqualTo(strip.left));
        expect(button.right, lessThanOrEqualTo(strip.right));
        // The whole chip fits, not only its button.
        final chip = _pill(tester, '$long b');
        expect(chip.left, greaterThanOrEqualTo(strip.left));
        expect(chip.right, lessThanOrEqualTo(strip.right));
        // The name gives way rather than the button.
        final RenderParagraph name = tester.renderObject(find.text('$long b'));
        expect(name.didExceedMaxLines, isTrue);

        // Tapped where it is, with no scrolling by hand.
        await tester.tapAt(button.center);
        expect(closed, same(tabs[2]));
      });
    }

    testWidgets('comes back into view when its name grows', (tester) async {
      sized(tester, 360);
      final shell = _shell(tester, 'host-1', 'box');
      final first = page(shell, '$long a');
      final last = page(shell, null);
      List<TabRef> tabs() => [shell, web(shell, first), web(shell, last)];

      await _pump(tester, tabs());
      await _pump(tester, tabs(), activeIndex: 3);
      await tester.pumpAndSettle();

      // The page names its tab once it has loaded, and the chip grows past
      // the strip's end, where it had been scrolled to.
      shell.session.updateWeb(last, url: last.url, title: '$long b');
      await _pump(tester, tabs(), activeIndex: 3);
      await tester.pumpAndSettle();

      final strip = visible(tester);
      final button = tester.getRect(find.byTooltip('Close $long b'));
      expect(button.left, greaterThanOrEqualTo(strip.left));
      expect(button.right, lessThanOrEqualTo(strip.right));
    });

    testWidgets(
      'is left as it was on a wide strip',
      variant: _touchAndDesktop,
      (tester) async {
        sized(tester, 1000);
        // On a touch screen the close button is padded out to a tap target.
        final close = defaultTargetPlatform == TargetPlatform.android ? 40 : 24;
        final shell = _shell(tester, 'host-1', 'box');
        await _pump(tester, [
          shell,
          web(shell, page(shell, long)),
        ], activeIndex: 2);
        await tester.pumpAndSettle();

        // 180dp of name, as before, beside its insets, icon and close button,
        // and an idle tab its 110.
        expect(_pill(tester, long).width, 12 + 14 + 6 + 180 + 4 + close);
        expect(
          _pill(tester, 'box').width,
          lessThanOrEqualTo(12 + 14 + 6 + 110 + 4 + close),
        );
      },
    );
  });
}
