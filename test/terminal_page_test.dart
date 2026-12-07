import 'dart:async';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/foundation.dart' show defaultTargetPlatform;
import 'package:flutter/gestures.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/files/file_browser.dart';
import 'package:sshbox/src/files/transfers.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/file_browser_page.dart';
import 'package:sshbox/src/ui/key_bar.dart';
import 'package:sshbox/src/ui/mermaid_canvas.dart';
import 'package:sshbox/src/ui/mermaid_view.dart';
import 'package:sshbox/src/session/tmux.dart' show PaneDirection;
import 'package:sshbox/src/ui/right_click.dart' show TabActions, TabMenu;
import 'package:sshbox/src/ui/settings_page.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:sshbox/src/ui/terminal_page.dart';
import 'package:sshbox/src/ui/desktop_clipboard.dart';
import 'package:sshbox/src/ui/terminal_paste.dart'
    show desktopClipboard, shareTextLimit;
import 'package:sshbox/src/ui/tmux_panes.dart';
import 'package:sshbox/src/ui/toast.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';
import 'package:xterm2/xterm.dart';

import 'fake_drop.dart';
import 'fake_file_browser.dart';
import 'fake_file_picker.dart';
import 'fake_web_view.dart';

/// The phone's url_launcher, able to open links only the [ways] it is given,
/// and failing the rest the way Android does: by throwing.
class _Launcher extends UrlLauncherPlatform {
  _Launcher(this.ways);

  final Set<PreferredLaunchMode> ways;

  /// Every launch asked for, whether it opened or not.
  final tried = <(String, PreferredLaunchMode)>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    tried.add((url, options.mode));
    if (ways.contains(options.mode)) return true;
    throw PlatformException(code: 'ACTIVITY_NOT_FOUND');
  }
}

/// Holds nothing, so a password host fails to connect before a socket is
/// ever opened: the page comes up and stays up without a network.
class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

/// A connect that fails at once, without leaving this isolate.
///
/// The real transport now runs on an isolate of its own, whose answers arrive
/// on the real event loop rather than the one `testWidgets` drives, so a
/// widget test that let it start would wait for ever.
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

/// A shell that is up the moment it is asked for, on a host whose files are
/// [FakeFileBrowser]'s and whose terminal is running `claude` in /home/me.
class _Shell
    implements
        SessionTransport,
        TerminalSession,
        FileBrowseCapable,
        FileUploadCapable,
        CommandCapable {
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

  /// One filesystem, whichever of the page's browsers asks for it.
  final files = FakeFileBrowser();

  @override
  FileBrowser openFileBrowser() => files;

  /// What the `/proc` probe prints on the host: nothing, where there is no
  /// `/proc` to read.
  String probe = 'sshbox\t42\t0\tclaude\t/home/me';

  /// How the host answers a command, where a test says; anything else gets
  /// [probe].
  Stream<String>? Function(String command) answer = (_) => null;

  @override
  Stream<String> run(String command, {bool pty = false}) =>
      answer(command) ?? Stream.value(probe);

  /// Every upload asked for, and where each landed.
  final uploaded = <({String path, String name})>[];

  @override
  Future<String> uploadToTmp({
    required String localPath,
    required String fileName,
    void Function(int sent, int total)? onProgress,
    Future<void>? cancel,
  }) async {
    uploaded.add((path: localPath, name: fileName));
    return '/tmp/$fileName';
  }
}

/// A Linux or Windows clipboard as [DesktopClipboard] reads it, without the
/// program it would start: [picture] is what it found, [said] why it could
/// not look.
class _Desktop extends DesktopClipboard {
  SharedFile? picture;
  String? said;
  bool? askedWindows;

  @override
  Future<SharedFile?> image(int limit, {required bool windows}) async {
    askedWindows = windows;
    return picture;
  }

  @override
  String? get missing => said;
}

/// Every paste test runs as Android: the clipboard's image comes over a
/// channel that exists there and nowhere else, and so does the guard in front
/// of it.
final _android = TargetPlatformVariant.only(TargetPlatform.android);

/// Where the right-click tests' hyperlink points.
const _address = 'https://edot.youtrack.cloud/issue/COR-6025';

/// The toast saying [message], if it is one of [type]'s.
Finder _toast(String message, TuiToastType type) => find.ancestor(
  of: find.text(message),
  matching: find.byWidgetPredicate(
    (widget) => widget is TuiToastCard && widget.type == type,
  ),
);

void main() {
  testWidgets('no header: its buttons ride in the key bar, and no menu', (
    tester,
  ) async {
    final session = LiveSession(
      host: const HostProfile(
        id: 'host-1',
        label: 'box',
        host: '10.0.2.2',
        username: 'me',
      ),
      transport: (_, _) => _Refused(),
    );
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: TerminalPage(
          session: session,
          secrets: _NoSecrets(),
          onOpenFile: (_, {line}) {},
          onOpenWeb: (_) {},
          onOpenChat: () {},
          onOpenGit: () {},
          onOpenDiff: (_) {},
          onSaveFileRoot: (_) async {},
        ),
      ),
    );
    // Holds nothing to sign in with, so this one fails at once.
    await session.connect(secrets: _NoSecrets());
    await tester.pump();
    expect(session.ended, isTrue);

    expect(find.byType(AppBar), findsNothing);
    expect(find.byIcon(Icons.more_vert), findsNothing);

    // Still there with no shell to talk to, the way the header's were; the
    // keys are not.
    final bar = find.byType(TerminalKeyBar);
    for (final tooltip in ['Browse files', 'Upload a file to /tmp']) {
      expect(
        find.descendant(of: bar, matching: find.byTooltip(tooltip)),
        findsOneWidget,
      );
    }
    expect(find.text('ESC'), findsNothing);
  });

  testWidgets('a font picked in Settings redraws the open terminal at once', (
    tester,
  ) async {
    SharedPreferences.setMockInitialValues({});
    addTearDown(() => terminalSettings.value = TerminalSettings.defaultStyle);
    final session = LiveSession(
      host: const HostProfile(
        id: 'host-1',
        label: 'box',
        host: '10.0.2.2',
        username: 'me',
      ),
      transport: (_, _) => _Shell(),
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: TerminalPage(
          session: session,
          secrets: _NoSecrets(),
          onOpenFile: (_, {line}) {},
          onOpenWeb: (_) {},
          onOpenChat: () {},
          onOpenGit: () {},
          onOpenDiff: (_) {},
          onSaveFileRoot: (_) async {},
        ),
      ),
    );
    await tester.pump();
    TerminalView view() => tester.widget(find.byType(TerminalView));
    expect(view().textStyle, TerminalSettings.defaultStyle);
    final columns = session.terminal.viewWidth;

    await terminalSettings.choose(family: 'Cascadia Mono', size: 20);
    await tester.pump();

    expect(view().textStyle, terminalStyleOf('Cascadia Mono', 20));
    expect(
      view().textStyle.fontFamilyFallback,
      contains('CaskaydiaCove Nerd Font Mono'),
    );
    expect(
      tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal
          .cellSize,
      terminalCellSize(view().textStyle, TextScaler.noScaling),
    );
    // Bigger cells, fewer of them: the shell is told its new size.
    expect(session.terminal.viewWidth, lessThan(columns));
  });

  testWidgets('a key taken off in Settings leaves the open terminal\'s bar at '
      'once, and a key of your own types into the shell', (tester) async {
    SharedPreferences.setMockInitialValues({});
    addTearDown(() => keyBarSettings.value = KeyBarSettings.defaults);
    final shell = _Shell();
    final session = LiveSession(
      host: const HostProfile(
        id: 'host-1',
        label: 'box',
        host: '10.0.2.2',
        username: 'me',
      ),
      transport: (_, _) => shell,
    );
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: TerminalPage(
          session: session,
          secrets: _NoSecrets(),
          onOpenFile: (_, {line}) {},
          onOpenWeb: (_) {},
          onOpenChat: () {},
          onOpenGit: () {},
          onOpenDiff: (_) {},
          onSaveFileRoot: (_) async {},
        ),
      ),
    );
    await session.connect(secrets: _NoSecrets());
    await tester.pump();
    expect(find.text('ESC'), findsOneWidget);

    await keyBarSettings.choose([
      // First, so it is in sight on a bar as wide as a phone.
      (id: 'custom:a', custom: (label: 'LS', send: r'ls\n', combo: null)),
      for (final item in KeyBarSettings.defaults)
        if (item.id != 'esc') item,
    ]);
    await tester.pump();

    expect(find.text('ESC'), findsNothing);
    expect(find.text('TAB'), findsOneWidget);
    await tester.tap(find.text('LS'));
    await tester.pump();
    expect(shell.sent, ['ls\r']);
  });

  group('openUrl', () {
    /// Opens [url] on a phone that can open it only the [ways] given, and
    /// returns every way that was tried.
    Future<List<(String, PreferredLaunchMode)>> open(
      WidgetTester tester,
      String url,
      Set<PreferredLaunchMode> ways, {
      void Function(Uri url)? inTab,
    }) async {
      final launcher = _Launcher(ways);
      UrlLauncherPlatform.instance = launcher;
      await tester.pumpWidget(
        const MaterialApp(home: Scaffold(body: SizedBox())),
      );
      await openUrl(
        tester.element(find.byType(SizedBox)),
        Uri.parse(url),
        inTab: inTab,
      );
      await tester.pump();
      return launcher.tried;
    }

    const inApp = PreferredLaunchMode.inAppBrowserView;
    const browser = PreferredLaunchMode.externalApplication;

    testWidgets('a web link from a shell opens in a tab next to it', (
      tester,
    ) async {
      final manager = SessionManager();
      final shell = manager.open(
        const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
      );
      addTearDown(manager.closeAll);

      final tried = await open(tester, 'https://dart.dev', {
        inApp,
        browser,
      }, inTab: (url) => manager.openWeb(shell.id, url));

      expect(tried, isEmpty);
      expect(shell.webTabs.single.url, Uri.parse('https://dart.dev'));
      expect(manager.activeWeb, same(shell.webTabs.single));
    });

    testWidgets('but a mailto: from one goes where the phone sends it', (
      tester,
    ) async {
      const platform = PreferredLaunchMode.platformDefault;
      final tabbed = <Uri>[];
      expect(
        await open(tester, 'mailto:me@box', {platform}, inTab: tabbed.add),
        [('mailto:me@box', platform)],
      );
      expect(tabbed, isEmpty);
    });

    testWidgets('a web link with no shell beside it opens in-app', (
      tester,
    ) async {
      expect(await open(tester, 'https://dart.dev', {inApp, browser}), [
        ('https://dart.dev', inApp),
      ]);
    });

    testWidgets('and so does one from a page that has gone', (tester) async {
      final launcher = _Launcher({inApp});
      UrlLauncherPlatform.instance = launcher;
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      final gone = tester.element(find.byType(SizedBox));
      await tester.pumpWidget(const MaterialApp(home: Placeholder()));

      // A toast's Open, pressed after its tab closed.
      final tabbed = <Uri>[];
      await openUrl(gone, Uri.parse('https://dart.dev'), inTab: tabbed.add);

      expect(tabbed, isEmpty);
      expect(launcher.tried, [('https://dart.dev', inApp)]);
    });

    testWidgets('and in the browser when it cannot open in-app', (
      tester,
    ) async {
      expect(await open(tester, 'http://box.ts.net:3001', {browser}), [
        ('http://box.ts.net:3001', inApp),
        ('http://box.ts.net:3001', browser),
      ]);
      expect(find.byType(SnackBar), findsNothing);
    });

    testWidgets('anything else goes where the phone sends it', (tester) async {
      const platform = PreferredLaunchMode.platformDefault;
      expect(await open(tester, 'mailto:me@box', {platform}), [
        ('mailto:me@box', platform),
      ]);
    });

    testWidgets('a tel: goes where the phone sends it too', (tester) async {
      const platform = PreferredLaunchMode.platformDefault;
      expect(await open(tester, 'tel:+62123', {platform}), [
        ('tel:+62123', platform),
      ]);
    });

    // Every scheme but a web page, a mail and a call is refused, whoever
    // asks: an intent: starts an activity, file: reads the phone, sshbox:
    // connects to a saved host, and any app can answer to a scheme of its
    // own. The phone is never asked, the tab never opened, and the address
    // can still be copied.
    for (final url in [
      'intent://scan/#Intent;scheme=zxing;package=com.example;end',
      'sshbox://host/host-1',
      'javascript:alert(1)',
      'file:///sdcard/Download/keys.txt',
      'market://details?id=cloud.brata.terminal',
      'INTENT:#Intent;end',
    ]) {
      testWidgets('refuses $url', (tester) async {
        final tabbed = <Uri>[];
        final tried = await open(
          tester,
          url,
          PreferredLaunchMode.values.toSet(),
          inTab: tabbed.add,
        );
        // The toast's own frame, after the one that put its overlay in, and
        // its slide in.
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        expect(tried, isEmpty);
        expect(tabbed, isEmpty);
        final scheme = Uri.parse(url).scheme;
        expect(
          _toast(
            'Not opened: a $scheme: link is not a web, mail or phone link',
            TuiToastType.warning,
          ),
          findsOneWidget,
        );

        String? copied;
        tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          SystemChannels.platform,
          (call) async {
            if (call.method == 'Clipboard.setData') {
              copied = (call.arguments as Map)['text'] as String;
            }
            return null;
          },
        );
        await tester.tap(find.text('COPY'));
        await tester.pump();
        expect(copied, Uri.parse(url).toString());
        await tester.pumpAndSettle();
      });
    }

    testWidgets('says so when nothing can open it', (tester) async {
      await open(tester, 'https://dart.dev', {});
      // The toast's own frame, after the one that put its overlay in, and its
      // slide in.
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(
        _toast('No app can open https://dart.dev', TuiToastType.error),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
    });
  });

  group('Ctrl+tap', () {
    late _Shell shell;
    late _Launcher launcher;
    late List<String> opened;
    late List<Uri> openedWeb;
    late List<String> openedHtml;

    // Columns: the URL 0–15, dev/ 17–20, notes.txt 22–30, missing/x 32–40.
    const line = 'https://dart.dev dev/ notes.txt missing/x';

    Future<void> pumpPage(WidgetTester tester, {TabActions? tab}) async {
      shell = _Shell();
      UrlLauncherPlatform.instance = launcher = _Launcher({
        PreferredLaunchMode.inAppBrowserView,
      });
      opened = [];
      openedWeb = [];
      openedHtml = [];
      final session = LiveSession(
        host: const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
        transport: (_, _) => shell,
      );
      addTearDown(session.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: TabMenu(
            items: () => const [],
            actions: () => tab,
            child: TerminalPage(
              session: session,
              secrets: _NoSecrets(),
              onOpenFile: (path, {line}) => opened.add(path),
              onOpenWeb: openedWeb.add,
              onOpenHtml: openedHtml.add,
              onOpenChat: () {},
              onOpenGit: () {},
              onOpenDiff: (_) {},
              onSaveFileRoot: (_) async {},
            ),
          ),
        ),
      );
      await session.connect(secrets: _NoSecrets());
      await tester.pump();
      session.terminal.write(line);
      await tester.pump();
    }

    TerminalController links(WidgetTester tester) =>
        tester.widget<TerminalView>(find.byType(TerminalView)).controller!;

    /// Where on screen the middle of the cell at [column] on [row] is.
    Offset cellAt(WidgetTester tester, int column, [int row = 0]) {
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      return render.localToGlobal(
        render.getOffset(CellOffset(column, row)) +
            render.cellSize.center(Offset.zero),
      );
    }

    Future<void> tapColumn(
      WidgetTester tester,
      int column, {
      int row = 0,
    }) async {
      await tester.tapAt(cellAt(tester, column, row));
      // A lone tap lands once the double-tap window has run out.
      await tester.pump(kDoubleTapTimeout);
      await tester.pump();
      await tester.pump(const Duration(seconds: 1));
    }

    testWidgets(
      'underlines the links, opens a URL in a tab, and uses CTRL up',
      (tester) async {
        await pumpPage(tester);
        await tester.tap(find.text('CTRL'));
        await tester.pump();
        // The URL, dev/ and missing/x. A bare name is not underlined until the
        // host says it exists.
        expect(links(tester).underlines, hasLength(3));

        await tapColumn(tester, 3);

        expect(openedWeb, [Uri.parse('https://dart.dev')]);
        expect(launcher.tried, isEmpty);
        expect(shell.sent, isEmpty);
        expect(links(tester).underlines, isEmpty);
      },
    );

    testWidgets('a folder opens the drawer there', (tester) async {
      await pumpPage(tester);
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 18);

      final drawer = tester.widget<FileBrowserPage>(
        find.byType(FileBrowserPage),
      );
      expect(drawer.initialRoot, '/home/me/dev');
      expect(opened, isEmpty);
    });

    testWidgets('the drawer reopens scrolled where it was, but a folder '
        'opened this way starts at its top', (tester) async {
      await pumpPage(tester);
      for (var i = 0; i < 60; i++) {
        await shell.files.writeText('/home/me/file$i.txt', '');
      }
      Future<void> tapTooltip(String tooltip) async {
        await tester.tap(find.byTooltip(tooltip));
        await tester.pumpAndSettle();
      }

      final tree = find.descendant(
        of: find.byType(FileBrowserPage),
        matching: find.byType(Scrollable),
      );
      await tapTooltip('Browse files');
      await tester.drag(tree, const Offset(0, -400));
      await tester.pumpAndSettle();
      final left = tester.state<ScrollableState>(tree).position.pixels;
      expect(left, greaterThan(0));

      await tapTooltip('Close files');
      await tapTooltip('Browse files');
      expect(tester.state<ScrollableState>(tree).position.pixels, left);

      await tapTooltip('Close files');
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 18);
      final drawer = tester.widget<FileBrowserPage>(
        find.byType(FileBrowserPage),
      );
      expect(drawer.initialScrollOffset, 0);
    });

    testWidgets('an HTML file in the drawer opens in a browser tab, and the '
        'drawer closes', (tester) async {
      await pumpPage(tester);
      await shell.files.writeText('/home/me/page.html', '<h1>x</h1>');

      await tester.tap(find.byTooltip('Browse files'));
      await tester.pumpAndSettle();
      final row = find.descendant(
        of: find.byType(ListView),
        matching: find.text('page.html'),
      );
      await tester.longPress(row);
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open in browser tab'));
      await tester.pumpAndSettle();

      expect(openedHtml, ['/home/me/page.html']);
      expect(opened, isEmpty);
      expect(find.byType(FileBrowserPage), findsNothing);
    });

    testWidgets('a file opens in a tab, taken from where claude is', (
      tester,
    ) async {
      await pumpPage(tester);
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 24);

      expect(opened, ['/home/me/notes.txt']);
      expect(find.byType(FileBrowserPage), findsNothing);
    });

    testWidgets('a shell-escaped or quoted path with spaces opens the real '
        'file, and foo\\ bar with no path in front opens nothing', (
      tester,
    ) async {
      await pumpPage(tester);
      await shell.files.writeText('/home/me/ini file(20).txt', 'x');
      await shell.files.writeText('/home/me/foo bar', 'x');
      tester
          .widget<TerminalView>(find.byType(TerminalView))
          .terminal
          .write(
            "\r\n~/ini\\ file\\(20\\).txt\r\n'~/ini file(20).txt'\r\nfoo\\ bar",
          );
      await tester.pump();

      for (final row in [1, 2]) {
        opened.clear();
        await tester.tap(find.text('CTRL'));
        await tester.pump();
        await tapColumn(tester, 8, row: row);
        expect(opened, ['/home/me/ini file(20).txt'], reason: 'row $row');
      }

      opened.clear();
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 1, row: 3);
      expect(opened, isEmpty);
    });

    testWidgets('a path printed with bare spaces opens the file the host has '
        'under its longer name, and says Not found when there is none', (
      tester,
    ) async {
      await pumpPage(tester);
      await shell.files.writeText('/Users/x/Downloads/message (48).txt', 'x');
      tester
          .widget<TerminalView>(find.byType(TerminalView))
          .terminal
          .write(
            '\r\n> /Users/x/Downloads/message (48).txt\r\n> /Users/x/gone (1).txt',
          );
      await tester.pump();

      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 12, row: 1);
      expect(opened, ['/Users/x/Downloads/message (48).txt']);

      opened.clear();
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 8, row: 2);
      await tester.pump(const Duration(milliseconds: 600));
      expect(opened, isEmpty);
      expect(
        _toast('Not found: /Users/x/gone', TuiToastType.error),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('a path that is not there says so in a red toast', (
      tester,
    ) async {
      await pumpPage(tester);
      await tester.tap(find.text('CTRL'));
      await tester.pump();
      await tapColumn(tester, 35);
      // The toast's slide in.
      await tester.pump(const Duration(milliseconds: 600));

      expect(
        _toast('Not found: /home/me/missing/x', TuiToastType.error),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      expect(opened, isEmpty);
      await tester.pumpAndSettle();
    });

    testWidgets('without Ctrl a tap opens nothing and raises the keyboard', (
      tester,
    ) async {
      await pumpPage(tester);
      tester.testTextInput.log.clear();

      await tapColumn(tester, 3);

      expect(launcher.tried, isEmpty);
      expect(openedWeb, isEmpty);
      expect(opened, isEmpty);
      expect(find.byType(FileBrowserPage), findsNothing);
      expect(
        tester.testTextInput.log.map((call) => call.method),
        contains('TextInput.show'),
      );
    });

    testWidgets('an armed CTRL takes the tap but never the scroll, so the '
        'alternate screen still scrolls under a finger', (tester) async {
      await pumpPage(tester);
      // The alternate screen, where Claude Code, vim and less live: xterm2
      // has no scrollback of its own to move, so a drag becomes the arrow
      // keys the program scrolls by. That is the only way a finger can
      // scroll there — a tablet has no wheel.
      tester.widget<TerminalView>(find.byType(TerminalView)).terminal
        ..resize(40, 10)
        ..write('\x1b[?1049h');
      await tester.pump();

      await tester.tap(find.text('CTRL'));
      await tester.pump();
      shell.sent.clear();

      final drag = await tester.startGesture(
        tester.getCenter(find.byType(TerminalView)),
      );
      for (var i = 0; i < 10; i++) {
        await drag.moveBy(const Offset(0, 20));
        await tester.pump(const Duration(milliseconds: 16));
      }
      await drag.up();
      await tester.pump(const Duration(milliseconds: 300));

      // Suspending every pointer input, as arming CTRL used to, swallowed
      // these and froze the terminal until the app was killed.
      expect(shell.sent, isNotEmpty);
      expect(shell.sent, everyElement('\x1b[A'));
    });

    group('on a desktop, the key Settings picked', () {
      setUp(() => SharedPreferences.setMockInitialValues({}));
      tearDown(() => linkModifier.value = null);

      /// A click on notes.txt with [key] held, as a mouse gives it.
      Future<void> clickHolding(
        WidgetTester tester,
        LogicalKeyboardKey key,
      ) async {
        await tester.sendKeyDownEvent(key);
        await tester.pump();
        await tapColumn(tester, 24);
        await tester.sendKeyUpEvent(key);
        await tester.pump();
      }

      testWidgets('on a Mac is ⌘ by default, and Ctrl opens nothing', (
        tester,
      ) async {
        await pumpPage(tester);
        await clickHolding(tester, LogicalKeyboardKey.controlLeft);
        expect(opened, isEmpty);

        await clickHolding(tester, LogicalKeyboardKey.metaLeft);
        expect(opened, ['/home/me/notes.txt']);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('on a Mac can be Ctrl, and then ⌘ opens nothing', (
        tester,
      ) async {
        await linkModifier.choose(LinkModifier.control);
        await pumpPage(tester);
        await clickHolding(tester, LogicalKeyboardKey.metaLeft);
        expect(opened, isEmpty);

        await clickHolding(tester, LogicalKeyboardKey.controlLeft);
        expect(opened, ['/home/me/notes.txt']);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('on Linux is Ctrl by default, and Alt opens nothing', (
        tester,
      ) async {
        await pumpPage(tester);
        await clickHolding(tester, LogicalKeyboardKey.altLeft);
        expect(opened, isEmpty);

        await clickHolding(tester, LogicalKeyboardKey.controlLeft);
        expect(opened, ['/home/me/notes.txt']);
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

      testWidgets('on Linux can be Alt: its click opens the link and never '
          'reaches a program reading the mouse, while Ctrl+click now does', (
        tester,
      ) async {
        await linkModifier.choose(LinkModifier.alt);
        await pumpPage(tester);
        // Mouse reporting on, as vim, less or Claude Code turn it on.
        tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            .write('\x1b[?1000h');
        await tester.pump();
        shell.sent.clear();

        await clickHolding(tester, LogicalKeyboardKey.altLeft);
        expect(opened, ['/home/me/notes.txt']);
        expect(shell.sent.join(), isNot(contains('\x1b[M')));

        await clickHolding(tester, LogicalKeyboardKey.controlLeft);
        expect(opened, ['/home/me/notes.txt']);
        expect(shell.sent.join(), contains('\x1b[M'));
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

      testWidgets('a choice another platform offers gives way to Ctrl on a '
          'phone', (tester) async {
        // Saved on a Mac and restored onto Android, say: not offered here.
        linkModifier.value = LinkModifier.command;
        await pumpPage(tester);
        await clickHolding(tester, LogicalKeyboardKey.metaLeft);
        expect(opened, isEmpty);

        await clickHolding(tester, LogicalKeyboardKey.controlLeft);
        expect(opened, ['/home/me/notes.txt']);
      });
    });

    group('an OSC 8 hyperlink', () {
      /// The page, with [label] on the second row as a hyperlink to
      /// [address], written the way Claude Code writes one once it believes
      /// the terminal can show it: the label alone, its address hidden.
      Future<void> pumpLink(
        WidgetTester tester,
        String address, {
        String label = 'COR-6025',
      }) async {
        await pumpPage(tester);
        tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            .write('\r\n\x1b]8;;$address\x07$label\x1b]8;;\x07 after');
        await tester.pump();
      }

      testWidgets('is underlined under CTRL, and a Ctrl+tap on it opens '
          'where it points', (tester) async {
        await pumpLink(tester, 'https://edot.youtrack.cloud/issue/COR-6025');
        await tester.tap(find.text('CTRL'));
        await tester.pump();
        // The first row's three, and the hyperlink's own.
        expect(links(tester).underlines, hasLength(4));

        await tapColumn(tester, 2, row: 1);

        expect(openedWeb, [
          Uri.parse('https://edot.youtrack.cloud/issue/COR-6025'),
        ]);
        expect(launcher.tried, isEmpty);
        expect(shell.sent, isEmpty);
      });

      testWidgets('outranks what its label spells out', (tester) async {
        await pumpLink(
          tester,
          'https://example.com/elsewhere',
          label: 'https://dart.dev',
        );
        await tester.tap(find.text('CTRL'));
        await tester.pump();
        await tapColumn(tester, 3, row: 1);

        expect(openedWeb, [Uri.parse('https://example.com/elsewhere')]);
      });

      testWidgets('to a file: opens that file on the host, as its path '
          'would', (tester) async {
        await pumpLink(tester, 'file:///home/me/notes.txt', label: 'notes');
        await tester.tap(find.text('CTRL'));
        await tester.pump();
        await tapColumn(tester, 1, row: 1);

        expect(opened, ['/home/me/notes.txt']);
        expect(launcher.tried, isEmpty);
      });

      // The address was written by whatever program runs, and the label can
      // say anything: openUrl's allowlist holds for it as for any link.
      for (final address in [
        'intent://x#Intent;component=cloud.brata.terminal/.MainActivity;end',
        'javascript:alert(document.cookie)',
        'sshbox://host/host-1',
      ]) {
        testWidgets('to $address is refused', (tester) async {
          await pumpLink(tester, address, label: 'docs');
          await tester.tap(find.text('CTRL'));
          await tester.pump();
          await tapColumn(tester, 1, row: 1);
          await tester.pump(const Duration(milliseconds: 600));

          expect(launcher.tried, isEmpty);
          expect(openedWeb, isEmpty);
          expect(opened, isEmpty);
          final scheme = Uri.parse(address).scheme;
          expect(
            _toast(
              'Not opened: a $scheme: link is not a web, mail or phone link',
              TuiToastType.warning,
            ),
            findsOneWidget,
          );
          await tester.pumpAndSettle();
        });
      }

      testWidgets('never opens on a tap without Ctrl', (tester) async {
        await pumpLink(tester, 'https://edot.youtrack.cloud/issue/COR-6025');
        await tapColumn(tester, 2, row: 1);

        expect(launcher.tried, isEmpty);
        expect(openedWeb, isEmpty);
      });

      testWidgets('shows and copies its address from a long press, before '
          'anything opens it', (tester) async {
        final copied = <Object?>[];
        final platform = tester.binding.defaultBinaryMessenger;
        platform.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') copied.add(call.arguments);
          return null;
        });
        addTearDown(
          () =>
              platform.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await pumpLink(tester, 'https://edot.youtrack.cloud/issue/COR-6025');

        // Plain text has no address to copy.
        final plain = await tester.startGesture(cellAt(tester, 18));
        await tester.pump(kLongPressTimeout);
        await plain.up();
        await tester.pump();
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Copy link address'), findsNothing);
        await tester.tapAt(cellAt(tester, 30, 3));
        await tester.pump(kDoubleTapTimeout);
        await tester.pump();

        final hold = await tester.startGesture(cellAt(tester, 2, 1));
        await tester.pump(kLongPressTimeout);
        await hold.up();
        await tester.pump();
        await tester.tap(find.text('Copy link address'));
        await tester.pump();
        await tester.pump();
        await tester.pump(const Duration(milliseconds: 600));

        expect(copied, [
          {'text': 'https://edot.youtrack.cloud/issue/COR-6025'},
        ]);
        expect(
          _toast(
            'Copied https://edot.youtrack.cloud/issue/COR-6025',
            TuiToastType.success,
          ),
          findsOneWidget,
        );
        expect(openedWeb, isEmpty);
        expect(launcher.tried, isEmpty);
        await tester.pumpAndSettle();
      });
    });

    group('a right-click', () {
      late List<Object?> copied;

      /// The page, with an OSC 8 hyperlink to [_address] labelled COR-6025
      /// on the second row, and every copy kept in [copied].
      ///
      /// In a window tall enough for the whole pane menu, which a shorter one
      /// scrolls, building only the rows on screen.
      Future<void> pumpLink(WidgetTester tester, {TabActions? tab}) async {
        tester.view.physicalSize = const Size(1200, 1400);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        copied = [];
        final platform = tester.binding.defaultBinaryMessenger;
        platform.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') copied.add(call.arguments);
          if (call.method == 'Clipboard.getData') return {'text': 'pasted'};
          return null;
        });
        addTearDown(
          () =>
              platform.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await pumpPage(tester, tab: tab);
        tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            .write('\r\n\x1b]8;;$_address\x07COR-6025\x1b]8;;\x07 after');
        await tester.pump();
      }

      /// Whether the open menu's row [label] can be picked.
      bool enabled(WidgetTester tester, String label) => tester
          .widget<PopupMenuItem<VoidCallback>>(
            find.widgetWithText(PopupMenuItem<VoidCallback>, label),
          )
          .enabled;

      Future<void> rightClick(WidgetTester tester, Offset at) async {
        await tester.tapAt(
          at,
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
      }

      testWidgets(
        'on a desktop opens a menu at the pointer: Copy for a selection, '
        'Paste, and Copy link address on a hyperlink',
        (tester) async {
          await pumpLink(tester);

          // Plain text, nothing selected: Copy greyed out, and no address.
          final at = cellAt(tester, 18);
          await rightClick(tester, at);
          final menu = tester.getTopLeft(
            find.widgetWithText(PopupMenuItem<VoidCallback>, 'New tab…'),
          );
          expect(menu.dx, moreOrLessEquals(at.dx));
          expect(enabled(tester, 'Copy'), isFalse);
          expect(enabled(tester, 'Paste'), isTrue);
          expect(find.text('Copy link address'), findsNothing);
          await tester.tapAt(const Offset(1190, 1390));
          await tester.pumpAndSettle();

          // "https" selected, as a mouse drag would.
          final buffer = tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal
              .buffer;
          links(
            tester,
          ).setSelection(buffer.createAnchor(0, 0), buffer.createAnchor(5, 0));
          await rightClick(tester, cellAt(tester, 2, 1));
          await tester.tap(find.text('Copy'));
          await tester.pumpAndSettle();
          await rightClick(tester, cellAt(tester, 2, 1));
          await tester.tap(find.text('Copy link address'));
          await tester.pumpAndSettle();

          expect(copied, [
            {'text': 'https'},
            {'text': _address},
          ]);
          // Copied, never opened, and nothing typed into the shell.
          expect(openedWeb, isEmpty);
          expect(launcher.tried, isEmpty);
          expect(shell.sent, isEmpty);
        },
        variant: TargetPlatformVariant.desktop(),
      );

      testWidgets('its Paste pastes, as Ctrl+V does', (tester) async {
        await pumpLink(tester);
        await rightClick(tester, cellAt(tester, 18));
        await tester.tap(find.text('Paste'));
        await tester.pumpAndSettle();

        expect(shell.sent.join(), contains('pasted'));
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

      testWidgets('opens the menu even under a program that reads the mouse, '
          'Shift+right-click being the program\'s', (tester) async {
        await pumpLink(tester);
        // What vim, less, tmux or Claude Code asks for with its mouse on.
        tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            .write('\x1b[?1000h\x1b[?1002h');
        await tester.pump();
        shell.sent.clear();

        await rightClick(tester, cellAt(tester, 2, 1));
        expect(find.text('Copy link address'), findsOneWidget);
        expect(shell.sent, isEmpty);
        await tester.tapAt(const Offset(1190, 1390));
        await tester.pumpAndSettle();

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await rightClick(tester, cellAt(tester, 2, 1));
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        expect(find.text('Paste'), findsNothing);
        // The right button's press and its release, in X10's encoding, at
        // column 3 of row 2, with no Shift in them.
        expect(shell.sent.join(), '\x1b[M"#"\x1b[M##"');

        // And the mouse is the program's again after the menu: a plain
        // left click reaches it.
        await tester.tapAt(cellAt(tester, 2, 1), kind: PointerDeviceKind.mouse);
        await tester.pumpAndSettle();
        expect(shell.sent.join(), contains('\x1b[M #"'));
      }, variant: TargetPlatformVariant.desktop());

      // #132: iTerm2's pane menu, each item doing what it says, and greyed
      // out where it cannot.
      group('the pane menu', () {
        final linux = TargetPlatformVariant.only(TargetPlatform.linux);

        /// Selects [text] where the terminal shows it on [row].
        void select(WidgetTester tester, String text, {int row = 0}) {
          final terminal = tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal;
          final at = terminal.buffer.lines[row].getText().indexOf(text);
          expect(at, isNot(-1), reason: '$text is not on row $row');
          links(tester).setSelection(
            terminal.buffer.createAnchor(at, row),
            terminal.buffer.createAnchor(at + text.length, row),
          );
        }

        Future<void> pick(WidgetTester tester, String label) async {
          await rightClick(tester, tester.getCenter(find.byType(TerminalView)));
          await tester.tap(find.text(label));
          await tester.pumpAndSettle();
        }

        List<String> launched() => [
          ...openedWeb.map((url) => '$url'),
          ...launcher.tried.map((tried) => tried.$1),
        ];

        testWidgets('hands each of the tab\'s items to the tab', (
          tester,
        ) async {
          final did = <String>[];
          VoidCallback log(String what) =>
              () => did.add(what);
          await pumpLink(
            tester,
            tab: TabActions(
              newTab: () async => [('Local shell', log('local'))],
              splitSideBySide: log('vertically'),
              splitStacked: log('horizontally'),
              groupWith: log('group'),
              takeOutOfGroup: log('out'),
              moveToWindow: log('window'),
              swap: log('swap'),
              closePane: log('close pane'),
              move: {
                PaneDirection.left: log('left'),
                PaneDirection.right: log('right'),
                PaneDirection.up: log('up'),
                PaneDirection.down: log('down'),
              },
              editSession: log('edit'),
              close: log('close'),
              restart: log('restart'),
              duplicate: log('duplicate'),
              detach: log('detach'),
              closeKeepRunning: log('keep'),
              attach: log('attach'),
              record: log('record'),
            ),
          );
          for (final label in [
            'Split pane vertically',
            'Split pane horizontally',
            'Move into a group…',
            'Take out of group',
            'Move to window…',
            'Swap with the next pane',
            'Move pane left',
            'Move pane right',
            'Move pane up',
            'Move pane down',
            'Close pane',
            'Edit session…',
            'Close tab',
            'Restart',
            'Duplicate session',
            'Detach',
            'Close and keep running',
            'Attach to a session…',
            'Pane record',
          ]) {
            await pick(tester, label);
          }
          // New tab… is a second menu, where the first was.
          await pick(tester, 'New tab…');
          await tester.tap(find.text('Local shell'));
          await tester.pumpAndSettle();

          expect(did, [
            'vertically',
            'horizontally',
            'group',
            'out',
            'window',
            'swap',
            'left',
            'right',
            'up',
            'down',
            'close pane',
            'edit',
            'close',
            'restart',
            'duplicate',
            'detach',
            'keep',
            'attach',
            'record',
            'local',
          ]);
          expect(shell.sent, isEmpty);
        }, variant: linux);

        testWidgets('greys out what the tab cannot do, and what wants a '
            'selection', (tester) async {
          await pumpLink(tester, tab: const TabActions(close: _nothing));
          await rightClick(tester, cellAt(tester, 2));
          for (final label in [
            'New tab…',
            'Search the web for selection',
            'Send email to selected address',
            'Download with scp',
            'Open selection',
            'Split pane vertically',
            'Split pane horizontally',
            'Move into a group…',
            'Take out of group',
            'Move to window…',
            'Swap with the next pane',
            'Move pane left',
            'Move pane right',
            'Move pane up',
            'Move pane down',
            'Close pane',
            'Copy',
            'Edit session…',
            'Restart',
            'Duplicate session',
            'Detach',
            'Close and keep running',
            'Attach to a session…',
            'Pane record',
          ]) {
            expect(enabled(tester, label), isFalse, reason: label);
          }
          for (final label in [
            'Paste',
            'Select all',
            'Clear buffer',
            'Close tab',
            'Reset terminal',
          ]) {
            expect(enabled(tester, label), isTrue, reason: label);
          }
        }, variant: linux);

        testWidgets('searches the web for the selection, and opens a link '
            'selected', (tester) async {
          await pumpLink(tester);
          select(tester, 'https://dart.dev');
          await pick(tester, 'Search the web for selection');
          select(tester, 'https://dart.dev');
          await pick(tester, 'Open selection');

          expect(launched(), [
            'https://www.google.com/search?q=https%3A%2F%2Fdart.dev',
            'https://dart.dev',
          ]);
        }, variant: linux);

        testWidgets('mails a selected address', (tester) async {
          await pumpLink(tester);
          tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal
              .write('\r\nmail me@example.com');
          await tester.pump();
          select(tester, 'me@example.com', row: 2);
          await pick(tester, 'Send email to selected address');

          expect(launched(), ['mailto:me@example.com']);
        }, variant: linux);

        testWidgets('names a selected path for Download', (tester) async {
          await pumpLink(tester);
          tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal
              .write('\r\nsee /etc/hosts');
          await tester.pump();
          select(tester, '/etc/hosts', row: 2);
          await rightClick(tester, cellAt(tester, 2));

          expect(enabled(tester, 'Download /etc/hosts'), isTrue);
          expect(find.text('Download with scp'), findsNothing);
        }, variant: linux);

        testWidgets('selects all, which Copy then takes', (tester) async {
          await pumpLink(tester);
          await pick(tester, 'Select all');
          await pick(tester, 'Copy');

          expect(copied, hasLength(1));
          final text = (copied.single as Map)['text'] as String;
          expect(text, startsWith(line));
          expect(text, contains('COR-6025 after'));
        }, variant: linux);

        testWidgets('clears what has scrolled off', (tester) async {
          await pumpLink(tester);
          final terminal = tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal;
          terminal.write('\r\n' * 200);
          await tester.pump();
          expect(terminal.buffer.height, greaterThan(terminal.viewHeight));

          await pick(tester, 'Clear buffer');
          expect(terminal.buffer.height, terminal.viewHeight);
          expect(shell.sent, isEmpty);
        }, variant: linux);

        testWidgets('resets the terminal on this side', (tester) async {
          await pumpLink(tester);
          final terminal = tester
              .widget<TerminalView>(find.byType(TerminalView))
              .terminal;
          terminal.write('\x1b[?1000h');
          await tester.pump();
          expect(terminal.mouseMode, isNot(MouseMode.none));

          await pick(tester, 'Reset terminal');
          expect(terminal.mouseMode, MouseMode.none);
          expect(shell.sent, isEmpty);
        }, variant: linux);
      });

      testWidgets('on Android opens nothing new', (tester) async {
        await pumpLink(tester);
        await rightClick(tester, cellAt(tester, 2, 1));

        expect(find.text('Paste'), findsNothing);
        expect(find.text('Copy link address'), findsNothing);
      }, variant: _android);
    });

    group('Show as diagram', () {
      late List<Object?> copied;

      /// The page with a mermaid block below the link line, drawn indented
      /// as Claude Code draws a code block, on rows 1 to 3.
      Future<void> pumpDiagram(
        WidgetTester tester, {
        String block = '\r\n  graph TD\r\n    A\x1b[1C-->\x1b[1CB\r\n',
      }) async {
        WebViewPlatform.instance = FakeWebViewPlatform();
        copied = [];
        final platform = tester.binding.defaultBinaryMessenger;
        platform.setMockMethodCallHandler(SystemChannels.platform, (
          call,
        ) async {
          if (call.method == 'Clipboard.setData') copied.add(call.arguments);
          return null;
        });
        addTearDown(
          () =>
              platform.setMockMethodCallHandler(SystemChannels.platform, null),
        );
        await pumpPage(tester);
        tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            // The gap a cursor move, as Claude Code draws one.
            .write(block);
        await tester.pump();
      }

      void selectDiagram(WidgetTester tester) {
        final buffer = tester
            .widget<TerminalView>(find.byType(TerminalView))
            .terminal
            .buffer;
        links(
          tester,
        ).setSelection(buffer.createAnchor(0, 1), buffer.createAnchor(12, 2));
      }

      testWidgets('a long press over Mermaid offers it, and it draws the '
          'diagram with its source to copy', (tester) async {
        await pumpDiagram(tester);
        final hold = await tester.startGesture(cellAt(tester, 4, 1));
        await tester.pump(kLongPressTimeout);
        await hold.up();
        await tester.pump();
        selectDiagram(tester);
        await tester.pump();

        await tester.tap(find.text('Show as diagram'));
        await tester.pumpAndSettle();
        expect(
          tester.widget<MermaidBlock>(find.byType(MermaidBlock)).source,
          'graph TD\n  A --> B\n',
        );
        expect(find.byType(MermaidCanvas), findsOneWidget);
        expect(find.byType(MermaidView), findsNothing);
        await tester.tap(find.text('COPY SOURCE'));
        await tester.pumpAndSettle();
        expect(copied, [
          {'text': 'graph TD\n  A --> B\n'},
        ]);
      }, variant: _android);

      testWidgets('a long press over anything else does not', (tester) async {
        await pumpDiagram(tester);
        final hold = await tester.startGesture(cellAt(tester, 18));
        await tester.pump(kLongPressTimeout);
        await hold.up();
        await tester.pump();

        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Show as diagram'), findsNothing);
      }, variant: _android);

      testWidgets('a right-click on a Mac offers it beside Copy', (
        tester,
      ) async {
        await pumpDiagram(tester);
        selectDiagram(tester);
        await tester.tapAt(
          cellAt(tester, 4, 1),
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Show as diagram'));
        await tester.pumpAndSettle();
        expect(find.byType(MermaidCanvas), findsOneWidget);
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('where no web view is, a flowchart is still offered and '
          'drawn natively', (tester) async {
        await pumpDiagram(tester);
        selectDiagram(tester);
        await tester.tapAt(
          cellAt(tester, 4, 1),
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        await tester.tap(find.text('Show as diagram'));
        await tester.pumpAndSettle();
        expect(find.byType(MermaidCanvas), findsOneWidget);
        expect(find.byType(MermaidView), findsNothing);
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

      testWidgets('where no web view is, a kind not drawn natively is not '
          'offered', (tester) async {
        await pumpDiagram(tester, block: '\r\n  pie\r\n    "a" : 1\r\n');
        selectDiagram(tester);
        await tester.tapAt(
          cellAt(tester, 4, 1),
          buttons: kSecondaryButton,
          kind: PointerDeviceKind.mouse,
        );
        await tester.pumpAndSettle();
        expect(find.text('Copy'), findsOneWidget);
        expect(find.text('Show as diagram'), findsNothing);
      }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
    });
  });

  group('cd from the files drawer', () {
    /// Picks "Open in terminal" on ~/dev with the host reporting [probe], and
    /// returns what reached the shell.
    Future<List<String>> openDevInTerminal(
      WidgetTester tester,
      String probe,
    ) async {
      final shell = _Shell()..probe = probe;
      final session = LiveSession(
        host: const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
        transport: (_, _) => shell,
      );
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: TerminalPage(
            session: session,
            secrets: _NoSecrets(),
            onOpenFile: (_, {line}) {},
            onOpenWeb: (_) {},
            onOpenChat: () {},
            onOpenGit: () {},
            onOpenDiff: (_) {},
            onSaveFileRoot: (_) async {},
          ),
        ),
      );
      await session.connect(secrets: _NoSecrets());
      await tester.pump();

      await tester.tap(find.byTooltip('Browse files'));
      await tester.pumpAndSettle();
      await tester.longPress(
        find.descendant(
          of: find.byType(FileBrowserPage),
          matching: find.text('dev'),
        ),
      );
      await tester.pumpAndSettle();
      await tester.tap(find.text('Open in terminal'));
      // Not settled: that would sit out a refusal's toast as well. A frame for
      // the toast's overlay, one for the toast, and its slide in.
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      return shell.sent;
    }

    testWidgets('a shell at its prompt goes', (tester) async {
      final sent = await openDevInTerminal(
        tester,
        'sshbox\t42\t1\tbash\t/home/me',
      );
      expect(sent, ['cd /home/me/dev\n']);
    });

    testWidgets('a shell already there is left alone', (tester) async {
      final sent = await openDevInTerminal(
        tester,
        'sshbox\t42\t1\tbash\t/home/me/dev',
      );
      expect(sent, isEmpty);
    });

    testWidgets('a running program is named and gets nothing typed into it', (
      tester,
    ) async {
      final sent = await openDevInTerminal(
        tester,
        'sshbox\t42\t0\tclaude\t/home/me',
      );
      expect(sent, isEmpty);
      expect(
        _toast(
          'claude is running — not moving the shell',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      // Said in a toast, not a snack bar.
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets('a host that cannot say gets nothing typed either', (
      tester,
    ) async {
      final sent = await openDevInTerminal(tester, '');
      expect(sent, isEmpty);
      expect(
        _toast(
          'The host cannot say what the shell is running — not moving it',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
    });
  });

  group('a server forwarded to the tailnet', () {
    late List<Uri> openedWeb;
    const said = 'Port 3000 is on a.tail1.ts.net:3001';

    /// Brings up a shell on a host set to forward ports, where vite starts on
    /// 3000 once the session is up and tailscale serves it on 3001.
    Future<void> pumpPage(WidgetTester tester) async {
      openedWeb = [];
      final serving = StreamController<String>()
        ..add('|-- tcp://a.tail1.ts.net:3001');
      final shell = _Shell()
        ..answer = (command) => command.startsWith('tailscale serve')
            ? serving.stream
            : command.contains('/proc/net/tcp')
            // The uid, a sweep with nothing up, then one with vite in it.
            ? Stream.fromIterable(['1000', '', '0100007F:0BB8 1000', ''])
            : null;
      final session = LiveSession(
        host: const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
          forwardPorts: true,
        ),
        transport: (_, _) => shell,
      );
      addTearDown(session.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: TerminalPage(
            session: session,
            secrets: _NoSecrets(),
            onOpenFile: (_, {line}) {},
            onOpenWeb: openedWeb.add,
            onOpenChat: () {},
            onOpenGit: () {},
            onOpenDiff: (_) {},
            onSaveFileRoot: (_) async {},
          ),
        ),
      );
      await session.connect(secrets: _NoSecrets());
      // The forward lands as the page takes it in; then a frame for the
      // toast's overlay, one for it, and its slide in.
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    testWidgets('says so in an info toast that stays five seconds', (
      tester,
    ) async {
      await pumpPage(tester);
      expect(_toast(said, TuiToastType.info), findsOneWidget);
      expect(find.byType(SnackBar), findsNothing);

      // Four seconds in, still up.
      await tester.pump(const Duration(milliseconds: 3400));
      expect(find.text(said), findsOneWidget);
      // At five it goes. Not settled: that would wait out any countdown.
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(find.text(said), findsNothing);
    });

    testWidgets('and its Open opens the port in a tab beside the shell', (
      tester,
    ) async {
      await pumpPage(tester);
      await tester.tap(find.text('OPEN'));
      await tester.pumpAndSettle();

      expect(openedWeb, [Uri.parse('http://a.tail1.ts.net:3001')]);
      expect(find.text(said), findsNothing);
    });
  });

  group('a forward landing, through the app', () {
    const said = 'Port 3000 is on a.tail1.ts.net:3001';
    late StreamController<String> watch;
    late StreamController<String> serving;
    late SessionManager manager;

    /// The app's one screen, wrapped the way `SshboxApp` wraps it, over one
    /// shell on a host set to forward ports. The test writes what the host's
    /// watch and `tailscale serve` say.
    Future<void> pumpApp(WidgetTester tester) async {
      SharedPreferences.setMockInitialValues({});
      watch = StreamController<String>();
      serving = StreamController<String>();
      final shell = _Shell()
        ..answer = (command) => command.startsWith('tailscale serve')
            ? serving.stream
            : command.contains('/proc/net/tcp')
            ? watch.stream
            : null;
      manager = SessionManager();
      addTearDown(manager.closeAll);
      manager.open(
        const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
          forwardPorts: true,
        ),
        transport: (_, _) => shell,
      );

      await tester.pumpWidget(
        MaterialApp(
          builder: (context, child) => ToastLayer(child: child!),
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: manager,
            onOpenHost: (_) async {},
          ),
        ),
      );
      await manager.sessions.single.connect(secrets: _NoSecrets());
      await tester.pump();
    }

    /// A while into the session vite starts on 3000, with anything [beside]
    /// it, and tailscale answers for it with [tailscale]; with [exits], and
    /// then gives up.
    Future<void> viteStarts(
      WidgetTester tester,
      List<String> tailscale, {
      bool exits = false,
      List<String> beside = const [],
    }) async {
      // The uid, and a sweep with nothing new up.
      watch
        ..add('1000')
        ..add('');
      await tester.pump(const Duration(seconds: 2));
      watch.add('0100007F:0BB8 1000');
      beside.forEach(watch.add);
      watch.add('');
      await tester.pump();
      tailscale.forEach(serving.add);
      if (exits) unawaited(serving.close());
      // The toast's overlay, the toast, and its slide in.
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    testWidgets('with the shell showing: a blue toast at the top with Open, '
        'for five seconds', (tester) async {
      await pumpApp(tester);
      await viteStarts(tester, ['|-- tcp://a.tail1.ts.net:3001']);

      final toast = _toast(said, TuiToastType.info);
      expect(toast, findsOneWidget);
      expect(
        find.descendant(of: toast, matching: find.text('OPEN')),
        findsOneWidget,
      );
      // Up where the tabs are, not down by the shell's key bar.
      expect(
        tester.getTopLeft(toast).dy,
        lessThan(tester.getBottomLeft(find.byType(TabStrip)).dy),
      );
      expect(find.byType(SnackBar), findsNothing);

      await tester.pump(const Duration(milliseconds: 3400));
      expect(find.text(said), findsOneWidget);
      await tester.pump(const Duration(seconds: 1));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(find.text(said), findsNothing);
    });

    testWidgets('and with a file of that session showing instead', (
      tester,
    ) async {
      await pumpApp(tester);
      manager.openFile(manager.sessions.single.id, '/home/me/notes.txt');
      await tester.pumpAndSettle();
      expect(manager.activeKind, TabKind.file);

      await viteStarts(tester, ['|-- tcp://a.tail1.ts.net:3001']);
      expect(_toast(said, TuiToastType.info), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets("vite with Cloudflare's plugin is one toast: workerd's "
        'inspector beside it stays off the tailnet', (tester) async {
      await pumpApp(tester);
      await viteStarts(
        tester,
        ['|-- tcp://a.tail1.ts.net:3001'],
        beside: ['0100007F:240D 1000'], // 127.0.0.1:9229
      );
      expect(_toast(said, TuiToastType.info), findsOneWidget);
      expect(find.byType(TuiToastCard), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets('a server that stops says its port closed', (tester) async {
      await pumpApp(tester);
      await viteStarts(tester, ['|-- tcp://a.tail1.ts.net:3001']);
      // A sweep without vite.
      watch.add('');
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
      expect(_toast('Port 3000 closed', TuiToastType.info), findsOneWidget);
      await tester.pumpAndSettle();
    });

    testWidgets("a refused forward is a red toast with all of tailscale's "
        'reason, for eight seconds', (tester) async {
      const why = [
        'sending serve config: Access denied: serve config denied',
        "Use 'sudo tailscale serve --tcp 3001 tcp://localhost:3000'.",
        "To not require root, use 'sudo tailscale set --operator=\$USER' once.",
      ];
      await pumpApp(tester);
      await viteStarts(tester, why, exits: true);

      final toast = _toast('Port 3000 not forwarded', TuiToastType.error);
      expect(toast, findsOneWidget);
      // Under the title rather than in it, which stops at two lines.
      expect(
        find.descendant(of: toast, matching: find.text(why.join('\n'))),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);

      await tester.pump(const Duration(seconds: 6));
      expect(toast, findsOneWidget);
      await tester.pump(const Duration(seconds: 2));
      await tester.pump(const Duration(milliseconds: 700));
      await tester.pump();
      expect(toast, findsNothing);
    });

    testWidgets('and so is a host that cannot forward at all', (tester) async {
      await pumpApp(tester);
      watch.add('tailscale is not installed on this host');
      unawaited(watch.close());
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      final toast = _toast('Not forwarding ports', TuiToastType.error);
      expect(
        find.descendant(
          of: toast,
          matching: find.text('tailscale is not installed on this host'),
        ),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
    });
  });

  group('paste', () {
    late _Shell shell;
    late Directory temp;

    /// What MainActivity answers when asked for the clipboard's image: a file
    /// of ours, no image at all, or a refusal.
    Map<String, String>? image;
    PlatformException? refusal;

    /// What the system clipboard holds as text, for the paste that is not an
    /// image.
    String? clipboardText;

    /// What was put on the system clipboard, if anything.
    String? copied;

    const channel = MethodChannel('sshbox/share');

    late _Desktop desktop;

    setUp(() {
      desktop = _Desktop();
      desktopClipboard = desktop;
      temp = Directory.systemTemp.createTempSync('paste-test');
      image = null;
      refusal = null;
      clipboardText = null;
      copied = null;
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, (call) async {
        if (call.method != 'clipboardImage') return null;
        if (refusal case final refused?) throw refused;
        return image;
      });
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String?;
        }
        if (call.method != 'Clipboard.getData') return null;
        return clipboardText == null ? null : {'text': clipboardText};
      });
    });

    tearDown(() {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(channel, null);
      messenger.setMockMethodCallHandler(SystemChannels.platform, null);
      desktopClipboard = DesktopClipboard();
      temp.deleteSync(recursive: true);
      transfers.clearFinished();
    });

    /// A picture already copied out of the clipboard, as MainActivity hands
    /// one over: our own file, and the name to give it on the host.
    Map<String, String> pictureNamed(String name) {
      final file = File('${temp.path}/$name')..writeAsBytesSync([1, 2, 3]);
      return {'path': file.path, 'name': name};
    }

    Future<LiveSession> pumpPage(WidgetTester tester) async {
      shell = _Shell();
      final session = LiveSession(
        host: const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
        transport: (_, _) => shell,
      );
      addTearDown(session.dispose);

      await tester.pumpWidget(
        MaterialApp(
          home: TerminalPage(
            session: session,
            secrets: _NoSecrets(),
            onOpenFile: (_, {line}) {},
            onOpenWeb: (_) {},
            onOpenChat: () {},
            onOpenGit: () {},
            onOpenDiff: (_) {},
            onSaveFileRoot: (_) async {},
          ),
        ),
      );
      await session.connect(secrets: _NoSecrets());
      await tester.pump();
      tester
          .widget<TerminalView>(find.byType(TerminalView))
          .focusNode!
          .requestFocus();
      await tester.pump();
      return session;
    }

    /// The paste a hardware keyboard sends, which xterm2 would otherwise
    /// answer itself with the clipboard's text alone.
    Future<void> pressCtrlV(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
      // Long enough for the toast that follows to have slid in.
      await tester.pump(const Duration(milliseconds: 600));
    }

    /// Ctrl+V held down, as Android reports it: one press and then a repeat
    /// about every 50 ms for as long as the thumb stays there.
    Future<void> holdCtrlV(WidgetTester tester, {int repeats = 3}) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      for (var i = 0; i < repeats; i++) {
        await tester.sendKeyRepeatEvent(LogicalKeyboardKey.keyV);
      }
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    testWidgets('an image goes to the host and its path is typed', (
      tester,
    ) async {
      await pumpPage(tester);
      image = pictureNamed('Screenshot.png');

      await pressCtrlV(tester);

      expect(shell.uploaded, [(path: image!['path'], name: 'Screenshot.png')]);
      // A trailing space, so the next thing written is an argument.
      expect(shell.sent, contains('/tmp/Screenshot.png '));
      expect(
        _toast('Uploaded to /tmp/Screenshot.png', TuiToastType.success),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('a program that asked for bracketed paste gets the path as a '
        'paste, which Claude Code turns into [Image #N]', (tester) async {
      final session = await pumpPage(tester);
      session.terminal.write('\x1b[?2004h');
      image = pictureNamed('Screenshot.png');

      await pressCtrlV(tester);

      expect(shell.sent, contains('\x1b[200~/tmp/Screenshot.png \x1b[201~'));
      expect(shell.sent, isNot(contains('/tmp/Screenshot.png ')));
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('the paperclip\'s picture is pasted the same way', (
      tester,
    ) async {
      useFakePicker().next = [
        _Picked(File('${temp.path}/shot.png')..writeAsBytesSync([1])),
      ];
      final session = await pumpPage(tester);
      session.terminal.write('\x1b[?2004h');

      await tester.tap(find.byTooltip('Upload a file to /tmp'));
      await tester.pumpAndSettle();

      expect(shell.sent, contains('\x1b[200~/tmp/shot.png \x1b[201~'));
    }, variant: _android);

    testWidgets('on a Mac the picture goes up too, from Cmd+V', (tester) async {
      await pumpPage(tester);
      image = pictureNamed('Screenshot.png');

      await tester.sendKeyDownEvent(LogicalKeyboardKey.metaLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.metaLeft);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      expect(shell.uploaded, [(path: image!['path'], name: 'Screenshot.png')]);
      expect(shell.sent, contains('/tmp/Screenshot.png '));
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('on Linux the picture goes up too, from Ctrl+V, '
        'read off the desktop\'s own clipboard', (tester) async {
      await pumpPage(tester);
      final shot = pictureNamed('pasted-20260921-070503.png');
      desktop.picture = (path: shot['path']!, name: shot['name']!);
      // Not Android's channel: nothing answers it on these desktops.
      image = pictureNamed('wrong.png');

      await pressCtrlV(tester);

      expect(shell.uploaded, [
        (path: shot['path'], name: 'pasted-20260921-070503.png'),
      ]);
      expect(shell.sent, contains('/tmp/pasted-20260921-070503.png '));
      expect(desktop.askedWindows, isFalse);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('and on Windows, where it is asked of PowerShell', (
      tester,
    ) async {
      await pumpPage(tester);
      final shot = pictureNamed('Capture.PNG');
      desktop.picture = (path: shot['path']!, name: shot['name']!);

      await pressCtrlV(tester);

      expect(shell.uploaded, [(path: shot['path'], name: 'Capture.PNG')]);
      expect(shell.sent, contains('/tmp/Capture.PNG '));
      expect(desktop.askedWindows, isTrue);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.windows));

    testWidgets('where no picture is found, a desktop paste is text', (
      tester,
    ) async {
      await pumpPage(tester);
      desktop.said = 'install wl-clipboard';
      clipboardText = 'plain';

      await pressCtrlV(tester);

      expect(shell.uploaded, isEmpty);
      expect(shell.sent.join(), contains('plain'));
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    /// Where the user saw `git push origin` come out as `gitpushorigin`.
    final desktops = TargetPlatformVariant({
      TargetPlatform.linux,
      TargetPlatform.windows,
      TargetPlatform.macOS,
    });

    /// The key a copy or a paste chord is made with here: ⌘ on a Mac, Ctrl
    /// everywhere else.
    LogicalKeyboardKey chordKey() =>
        defaultTargetPlatform == TargetPlatform.macOS
        ? LogicalKeyboardKey.metaLeft
        : LogicalKeyboardKey.controlLeft;

    testWidgets('on a desktop a paste sends every space, from the keyboard '
        'and from the menu', (tester) async {
      final session = await pumpPage(tester);
      const command = 'git push origin --delete some-branch';
      clipboardText = command;

      await tester.sendKeyDownEvent(chordKey());
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyV);
      await tester.sendKeyUpEvent(chordKey());
      await tester.pump();
      await tester.pump();
      expect(shell.sent, [command]);

      // The selection menu's Paste, from a hold on a word.
      shell.sent.clear();
      session.terminal.write('hello');
      await tester.pump();
      final render = tester
          .state<TerminalViewState>(find.byType(TerminalView))
          .renderTerminal;
      final hold = await tester.startGesture(
        render.localToGlobal(
          render.getOffset(
                CellOffset(1, session.terminal.buffer.absoluteCursorY),
              ) +
              render.cellSize.center(Offset.zero),
        ),
      );
      await tester.pump(kLongPressTimeout);
      await hold.up();
      await tester.pump();
      await tester.tap(find.text('Paste'));
      await tester.pump();
      await tester.pump();
      expect(shell.sent, [command]);
      await tester.pumpAndSettle();
    }, variant: desktops);

    testWidgets('on a desktop the keyboard copy keeps the spaces of a line a '
        'program drew with cursor moves', (tester) async {
      final session = await pumpPage(tester);
      final terminal = session.terminal;
      final row = terminal.buffer.absoluteCursorY;
      terminal.write(
        '\rgit\x1b[1Cpush\x1b[1Corigin\x1b[1C--delete\x1b[1Csome-branch',
      );
      tester
          .widget<TerminalView>(find.byType(TerminalView))
          .controller!
          .setSelection(
            terminal.buffer.createAnchor(0, row),
            terminal.buffer.createAnchor(terminal.viewWidth, row),
          );
      await tester.pump();

      // Ctrl+Shift+C, or ⌘C: the chord xterm2's own copy shortcut takes.
      final apple = defaultTargetPlatform == TargetPlatform.macOS;
      await tester.sendKeyDownEvent(chordKey());
      if (!apple) await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.keyC);
      if (!apple) await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(chordKey());
      await tester.pump();

      expect(copied, 'git push origin --delete some-branch');
      // Nothing of the chord reached the shell.
      expect(shell.sent, isEmpty);
    }, variant: desktops);

    testWidgets('with no tool to read a picture and no text, what to install '
        'is said', (tester) async {
      await pumpPage(tester);
      desktop.said =
          'Nothing on the clipboard a terminal can paste as text. To paste a '
          'picture, install wl-clipboard.';

      await pressCtrlV(tester);

      expect(shell.uploaded, isEmpty);
      expect(_toast(desktop.said!, TuiToastType.warning), findsOneWidget);
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('files dropped on a desktop go up to the host in order, '
        'each path pasted, the highlight showing while they hover', (
      tester,
    ) async {
      final session = await pumpPage(tester);
      session.terminal.write('\x1b[?2004h');
      final shot = File('${temp.path}/shot.png')..writeAsBytesSync([1]);
      final log = File('${temp.path}/build.log')..writeAsBytesSync([1]);

      await dropOnTerminal(tester, [shot.path], land: false);
      expect(find.byKey(const ValueKey('drop-highlight')), findsOneWidget);

      await dropOnTerminal(tester, [shot.path, log.path]);
      await tester.pumpAndSettle();

      expect(find.byKey(const ValueKey('drop-highlight')), findsNothing);
      expect(shell.uploaded.map((file) => file.name), [
        'shot.png',
        'build.log',
      ]);
      expect(shell.sent.where((text) => text.contains('/tmp/')), [
        '\x1b[200~/tmp/shot.png \x1b[201~',
        '\x1b[200~/tmp/build.log \x1b[201~',
      ]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a folder dropped on a host is refused, not uploaded', (
      tester,
    ) async {
      await pumpPage(tester);
      final folder = Directory('${temp.path}/photos')..createSync();

      await dropOnTerminal(tester, [folder.path]);
      // A toast goes in after the frame that asked for it.
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));

      expect(shell.uploaded, isEmpty);
      expect(
        _toast('A folder cannot be uploaded: photos', TuiToastType.warning),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('the upload button takes several files, and types every '
        'path in the order they were picked', (tester) async {
      useFakePicker().next = [
        for (final name in ['shot.png', 'build.log', 'notes.txt'])
          _Picked(File('${temp.path}/$name')..writeAsBytesSync([1])),
      ];
      await pumpPage(tester);

      await tester.tap(find.byTooltip('Upload a file to /tmp'));
      await tester.pumpAndSettle();

      expect(shell.uploaded.map((file) => file.name), [
        'shot.png',
        'build.log',
        'notes.txt',
      ]);
      // One line, in the order picked, each ready to be followed by the next.
      expect(shell.sent.where((text) => text.startsWith('/tmp/')), [
        '/tmp/shot.png ',
        '/tmp/build.log ',
        '/tmp/notes.txt ',
      ]);
    }, variant: _android);

    testWidgets('with no image on it, the clipboard is text as before', (
      tester,
    ) async {
      await pumpPage(tester);
      clipboardText = 'ls -la';

      await pressCtrlV(tester);

      expect(shell.uploaded, isEmpty);
      expect(shell.sent, contains('ls -la'));
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('a held Ctrl+V pastes once, not once per auto-repeat', (
      tester,
    ) async {
      await pumpPage(tester);
      clipboardText = 'ls -la';

      await holdCtrlV(tester);

      // Each repeat used to fall past the chord handler to xterm2's own paste
      // shortcut, whose SingleActivator takes repeats, so a thumb left on the
      // key pasted again every 50 ms — and would have uploaded a picture
      // again every 50 ms.
      expect(shell.sent.where((data) => data == 'ls -la'), hasLength(1));
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('a held Ctrl+V uploads the picture once', (tester) async {
      await pumpPage(tester);
      image = pictureNamed('Screenshot.png');

      await holdCtrlV(tester);

      expect(shell.uploaded, hasLength(1));
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('nothing it can use is said, not passed over in silence', (
      tester,
    ) async {
      await pumpPage(tester);

      await pressCtrlV(tester);

      expect(
        _toast(
          'Nothing on the clipboard a terminal can paste',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('a picture the owning app will not hand over says so', (
      tester,
    ) async {
      await pumpPage(tester);
      refusal = PlatformException(
        code: 'unreadable',
        message:
            'com.android.chrome.FileProvider would not hand over the '
            'picture on the clipboard. Try copying it again, or share it into '
            'Jeansh.',
      );

      await pressCtrlV(tester);

      expect(shell.uploaded, isEmpty);
      expect(
        _toast(
          'com.android.chrome.FileProvider would not hand over the picture on '
          'the clipboard. Try copying it again, or share it into Jeansh.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    }, variant: _android);

    testWidgets('an image too big to send is refused, not uploaded', (
      tester,
    ) async {
      await pumpPage(tester);
      refusal = PlatformException(
        code: 'too_big',
        message:
            'That image is bigger than 20 MB — send it from the files '
            'drawer instead.',
      );

      await pressCtrlV(tester);

      expect(shell.uploaded, isEmpty);
      expect(
        _toast(
          'That image is bigger than 20 MB — send it from the files drawer '
          'instead.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    }, variant: _android);

    /// "Share with Jeansh" from another app, handed to the session the way
    /// app.dart hands a share over, and given the frames to land in.
    Future<void> share(
      WidgetTester tester,
      LiveSession session,
      List<Object> shares,
    ) async {
      session.queueUploads(shares);
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    /// Everything sent to the host that mentions [text].
    List<String> sentWith(String text) =>
        shell.sent.where((data) => data.contains(text)).toList();

    testWidgets('a shared link is written at the prompt, never with an Enter', (
      tester,
    ) async {
      final session = await pumpPage(tester);

      // Chrome's link can come with a line break after it.
      await share(tester, session, ['https://example.com/a?b=c\n']);

      expect(sentWith('example.com'), ['https://example.com/a?b=c']);
      expect(shell.sent.where((data) => data.contains('\r')), isEmpty);
      expect(copied, isNull);
      await tester.pumpAndSettle();
    });

    testWidgets('several lines go in bracketed, for a shell that asked for '
        'bracketed paste', (tester) async {
      final session = await pumpPage(tester);
      session.terminal.write('\x1b[?2004h');

      await share(tester, session, ['echo one\necho two\n']);

      expect(sentWith('echo'), ['\x1b[200~echo one\necho two\x1b[201~']);
      await tester.pumpAndSettle();
    });

    testWidgets('several lines are not pasted into a shell that would run '
        'them: they go on the clipboard instead', (tester) async {
      final session = await pumpPage(tester);

      await share(tester, session, ['echo one\nrm -rf ~/work']);

      expect(sentWith('echo'), isEmpty);
      expect(copied, 'echo one\nrm -rf ~/work');
      expect(
        _toast(
          'Not pasted: this shell would run each line of it. It is on the '
          'clipboard instead.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('a shared text past the ceiling is refused, not pasted', (
      tester,
    ) async {
      final session = await pumpPage(tester);

      await share(tester, session, ['x' * (shareTextLimit + 1)]);

      expect(sentWith('xxxx'), isEmpty);
      expect(copied, isNull);
      expect(
        _toast(
          'The shared text is too long to paste: 64 KB at most',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('a file and a text shared one after the other land in that '
        'order', (tester) async {
      final session = await pumpPage(tester);
      final shot = pictureNamed('shot.png');

      await share(tester, session, [
        (path: shot['path']!, name: 'shot.png'),
        'https://example.com',
      ]);
      await tester.pumpAndSettle();

      expect(
        shell.sent.where(
          (data) => data.contains('/tmp/') || data.contains('example.com'),
        ),
        ['/tmp/shot.png ', 'https://example.com'],
      );
    });
  });

  group('the chat button', () {
    /// Opens a page on a host whose Claude Code says it is [version], and
    /// counts the chats the button opened and the times the host was asked.
    Future<({List<void> opened, _ClaudeHost host})> pumpChat(
      WidgetTester tester,
      String version, {
      bool asInTheApp = false,
    }) async {
      final host = _ClaudeHost(version);
      final opened = <void>[];
      final session = LiveSession(
        host: const HostProfile(
          id: 'host-1',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
        ),
        transport: (_, _) => host,
      );
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          // The app lays its toasts over the navigator, as SshboxApp does.
          builder: asInTheApp
              ? (context, child) => ToastLayer(child: child!)
              : null,
          home: TerminalPage(
            session: session,
            secrets: _NoSecrets(),
            onOpenFile: (_, {line}) {},
            onOpenWeb: (_) {},
            onOpenChat: () => opened.add(null),
            onOpenGit: () {},
            onOpenDiff: (_) {},
            onSaveFileRoot: (_) async {},
          ),
        ),
      );
      await session.connect(secrets: _NoSecrets());
      await tester.pump();
      return (opened: opened, host: host);
    }

    Future<void> tapChat(WidgetTester tester) async {
      await tester.tap(find.byTooltip('Chat with Claude'));
      await tester.pump();
      await tester.pump();
      // The toast's slide in.
      await tester.pump(const Duration(milliseconds: 600));
    }

    // The other half of issue #127: what was off on the Mac was a Local
    // shell's; a saved host's files and chat never were.
    testWidgets('and the files drawer are on for a saved host on a Mac', (
      tester,
    ) async {
      final (:opened, host: _) = await pumpChat(
        tester,
        '2.1.300 (Claude Code)',
      );
      for (final tooltip in ['Chat with Claude', 'Browse files']) {
        final button = tester.widget<IconButton>(
          find
              .ancestor(
                of: find.byTooltip(tooltip),
                matching: find.byType(IconButton),
              )
              .first,
        );
        expect(button.onPressed, isNotNull, reason: tooltip);
      }
      await tapChat(tester);
      expect(opened, hasLength(1));
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('on a host whose Claude Code is too old it says so, with both '
        'versions, and opens nothing', (tester) async {
      final (:opened, :host) = await pumpChat(tester, '2.0.14 (Claude Code)');

      await tapChat(tester);

      expect(opened, isEmpty);
      expect(
        _toast(
          'Claude Code 2.0.14 on this host is too old for chat — it needs '
          '2.1.259 or newer.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      expect(find.byType(SnackBar), findsNothing);
      await tester.pumpAndSettle();
    });

    testWidgets('its refusal stays long enough to read, where a warning '
        'would go after a second', (tester) async {
      await pumpChat(tester, '2.1.100 (Claude Code)');

      await tapChat(tester);
      await tester.pump(const Duration(milliseconds: 1400));

      expect(
        _toast(
          'Claude Code 2.1.100 on this host is too old for chat — it needs '
          '2.1.259 or newer.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });

    testWidgets('its refusal shows, and stays past 2 s, in the toast layer the '
        'app lays over its navigator, as a node of its own', (tester) async {
      final (:opened, host: _) = await pumpChat(
        tester,
        '2.1.100 (Claude Code)',
        asInTheApp: true,
      );

      await tapChat(tester);
      await tester.pump(const Duration(seconds: 2));

      expect(opened, isEmpty);
      expect(
        _toast(
          'Claude Code 2.1.100 on this host is too old for chat — it needs '
          '2.1.259 or newer.',
          TuiToastType.warning,
        ),
        findsOneWidget,
      );
      // A node of its own, the card's size, as Maestro and a screen reader
      // need: not merged into the node that holds the whole app.
      final handle = tester.ensureSemantics();
      final node = tester.getSemantics(find.byType(TuiToastCard));
      expect(node.label, contains('too old for chat'));
      expect(node.rect.height, lessThan(200));
      handle.dispose();
      await tester.pumpAndSettle();
    });

    testWidgets('on a host whose Claude Code is new enough it opens the chat, '
        'and asks the host once a connection', (tester) async {
      final (:opened, :host) = await pumpChat(tester, '2.1.277 (Claude Code)');

      await tapChat(tester);
      await tapChat(tester);

      expect(opened, hasLength(2));
      expect(host.asked, 1);
      expect(find.byType(TuiToastCard), findsNothing);
    });

    testWidgets('a host with no Claude Code keeps saying so', (tester) async {
      final (:opened, :host) = await pumpChat(
        tester,
        'Claude Code is not installed on this host (looked on PATH, in '
        '~/.local/bin, ~/.claude/local and the usual package managers)',
      );

      await tapChat(tester);

      expect(opened, isEmpty);
      expect(
        find.textContaining('Claude Code is not installed on this host'),
        findsOneWidget,
      );
      await tester.pumpAndSettle();
    });
  });
}

/// A host the chat can run on: a shell with command channels beside it,
/// whose `claude --version` answers [version].
class _ClaudeHost extends _Shell implements ChannelCapable {
  _ClaudeHost(this.version);

  final String version;

  /// How many times the host was asked which Claude Code it has.
  var asked = 0;

  @override
  Future<CommandChannel> open(String command) async {
    if (command.contains('--version')) asked++;
    return (
      output: Stream.value(Uint8List.fromList('$version\n'.codeUnits)),
      write: (Uint8List data) {},
      close: () {},
    );
  }
}

/// A file picked on the phone, standing on a real file so the upload can read
/// it.
final class _Picked extends PlatformFile {
  _Picked(this.file);

  final File file;

  @override
  String get name => file.uri.pathSegments.last;

  @override
  Uri get uri => file.uri;

  @override
  get xFile => throw UnimplementedError();

  @override
  int? lengthSync() => file.lengthSync();

  @override
  Future<int> length() => file.length();

  @override
  Future<Uint8List> readAsBytes() => file.readAsBytes();

  @override
  Stream<Uint8List> readAsByteStream() =>
      file.openRead().map(Uint8List.fromList);
}

/// A tab action that does nothing.
void _nothing() {}
