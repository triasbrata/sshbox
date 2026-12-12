import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math' as math;
import 'dart:ui' as ui;

import 'fake_drop.dart';
import 'fake_file_browser.dart';

import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/files/file_browser.dart'
    show FileBrowser, FileBrowserException;
import 'package:sshbox/src/files/transfers.dart' show transfers;
import 'package:flutter/gestures.dart';
import 'package:flutter/foundation.dart'
    show debugDefaultTargetPlatformOverride;
import 'package:flutter/material.dart';
import 'package:flutter/rendering.dart'
    show RenderParagraph, RenderRepaintBoundary;
import 'package:flutter/services.dart';
import 'package:flutter_markdown_plus/flutter_markdown_plus.dart'
    show MarkdownBody;
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/telemetry/app_log.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/chat/outbox.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/local_transport.dart' show localHostId;
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/chat_page.dart';
import 'package:sshbox/src/ui/settings_page.dart'
    show TerminalSettings, terminalSettings, terminalStyleOf;
import 'package:sshbox/src/ui/text_size.dart';
import 'package:sshbox/src/ui/code_languages.dart';
import 'package:sshbox/src/ui/file_editor_page.dart' show PictureView;
import 'package:sshbox/src/ui/mermaid_view.dart';
import 'package:sshbox/src/ui/settings_page.dart' show chatEnterSends;
import 'package:sshbox/src/ui/terminal_schemes.dart';
import 'package:url_launcher_platform_interface/link.dart';
import 'package:url_launcher_platform_interface/url_launcher_platform_interface.dart';
import 'package:sshbox/src/ui/tui.dart';
import 'package:sshbox/src/windows/windows.dart' show WindowKey;
import 'package:webview_flutter_platform_interface/webview_flutter_platform_interface.dart';

import 'fake_web_view.dart';
import 'log_messages.dart';

/// Takes every link it is handed and remembers it: what would have gone to
/// the phone's browser, or to whatever app answers the link's scheme.
class _Launcher extends UrlLauncherPlatform {
  final opened = <String>[];

  @override
  LinkDelegate? get linkDelegate => null;

  @override
  Future<bool> launchUrl(String url, LaunchOptions options) async {
    opened.add(url);
    return true;
  }
}

/// What the app put on the clipboard, in place of the phone's own.
List<String> _useFakeClipboard() {
  final copied = <String>[];
  final messenger =
      TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
  messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
    if (call.method == 'Clipboard.setData') {
      copied.add((call.arguments as Map)['text'] as String);
    }
    return null;
  });
  addTearDown(
    () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
  );
  return copied;
}

/// A host whose files can be browsed, as the folder picker needs.
class _BrowseShell extends _Shell implements FileBrowseCapable {
  final browser = FakeFileBrowser();

  @override
  FileBrowser openFileBrowser() => browser;
}

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

/// A host that is up at once and can run a command beside the shell — which
/// is all a chat needs of a session.
/// [_Shell] as a host that takes no uploads: the same channels, and no
/// [FileUploadCapable].
class _NoUploadShell
    implements
        SessionTransport,
        TerminalSession,
        ChannelCapable,
        TerminalChannelCapable {
  _NoUploadShell(this.inner);

  final _Shell inner;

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
  Future<CommandChannel> open(String command) => inner.open(command);

  @override
  Future<CommandChannel> openTerminal(
    String command, {
    int columns = 120,
    int rows = 40,
  }) => inner.openTerminal(command, columns: columns, rows: rows);

  @override
  final status = ValueNotifier(SessionStatus.connected);

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) {}

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}
}

class _Shell
    implements
        SessionTransport,
        TerminalSession,
        ChannelCapable,
        TerminalChannelCapable,
        FileUploadCapable {
  /// What was typed into each terminal opened on the host.
  final typed = <List<String>>[];

  /// What a terminal opened on the host draws first.
  String attachScreen = ' ❯ ';

  /// Every file put on the host, by name; the first [failUploads] of them
  /// fail, as a disk that is full does.
  final uploaded = <String>[];
  var failUploads = 0;

  /// Held until completed, for an upload that takes its time.
  Completer<void>? uploadGate;

  /// Makes the next upload end as one cancelled from Transfers does.
  var cancelUploads = false;

  @override
  Future<String> uploadToTmp({
    required String localPath,
    required String fileName,
    void Function(int sent, int total)? onProgress,
    Future<void>? cancel,
  }) async {
    uploaded.add(fileName);
    final gate = uploadGate;
    if (gate != null) await gate.future;
    if (cancelUploads) throw FileBrowserException.cancelled;
    if (failUploads > 0) {
      failUploads--;
      throw const FileSystemException('disk full');
    }
    return '/tmp/${fileName.split('/').last}';
  }

  @override
  Future<CommandChannel> openTerminal(
    String command, {
    int columns = 120,
    int rows = 40,
  }) async {
    commands.add(command);
    final keys = <String>[];
    typed.add(keys);
    final screen = StreamController<Uint8List>();
    // `claude attach` drawing its input line, or what a test says it shows.
    final draws = attachScreen;
    scheduleMicrotask(() => screen.add(Uint8List.fromList(utf8.encode(draws))));
    // Its input line as Claude Code draws it: what is typed, as it comes.
    // The chat reads it back before Enter.
    var line = '';
    return (
      output: screen.stream,
      write: (Uint8List data) {
        final text = utf8.decode(data);
        keys.add(text);
        if (!text.startsWith('\x1b[200~') && text != '\r' && !screen.isClosed) {
          line += text;
          screen.add(Uint8List.fromList(utf8.encode('\r\n❯ $line')));
        }
        // A path pasted into `claude attach` becomes a chip, which the next
        // part waits for.
        if (text.startsWith('\x1b[200~/') && !screen.isClosed) {
          Timer(const Duration(milliseconds: 20), () {
            if (!screen.isClosed) {
              screen.add(Uint8List.fromList(utf8.encode('\r\n❯ [Image #9] ')));
            }
          });
        }
      },
      close: () => unawaited(screen.close()),
    );
  }

  /// Every command started on the host, and the pipes each one was given.
  final commands = <String>[];
  final written = <String>[];

  /// A channel of its own per command, as the host gives one: the chat opens
  /// a second when it picks a session up, and the first one's is over.
  final _channels = <StreamController<Uint8List>>[];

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

  /// What `claude agents --json` answers, when a test sets one.
  String? listing;

  /// What the CLI answers `initialize` with: its slash commands.
  String slashListing =
      '${jsonEncode({
        'type': 'control_response',
        'response': {
          'response': {
            'commands': [
              {'name': 'model', 'description': 'Set the AI model for Claude Code', 'builtin': true},
              {'name': 'compact', 'description': 'Free up context by summarizing the conversation', 'builtin': true},
            ],
          },
        },
      })}\n';

  /// What finding an interactive session's tmux pane answers: none, unless a
  /// test puts it in one.
  String pane = 'sshbox:no pane\n';

  /// What was written to each command that typed into a pane.
  final paneTyped = <String>[];

  /// What `claude --bg` prints, as it printed it on a real host: the short
  /// id of the session it started.
  String background =
      'backgrounded · \x1b[36m9e1f2a3b\x1b[39m · nginx look\n'
      '\x1b[2m  claude attach 9e1f2a3b    open in this terminal\x1b[22m\n';

  /// What the history command answers: the transcript's size, then its end.
  /// A session that has said nothing, unless a test says otherwise.
  String history = '0\n';

  /// When set, the next history read waits for it, as a slow host makes it
  /// wait.
  Future<void>? historyArrives;

  /// A whole transcript on the host, where a test gives one: the history
  /// command then gets its size and its end, as a real host hands them over,
  /// and a read of an earlier part the bytes it asks for.
  Uint8List? transcript;

  Uint8List _fromTranscript(Uint8List all, String command) {
    if (command.contains('wc -c')) {
      final from = math.max(0, all.length - ClaudeChat.historyLimit);
      return Uint8List.fromList([
        ...utf8.encode('${all.length}\n'),
        ...all.sublist(from),
      ]);
    }
    int number(String pattern) =>
        int.parse(RegExp(pattern).firstMatch(command)!.group(1)!);
    final from = number(r'tail -c \+(\d+)') - 1;
    return all.sublist(from, from + number(r'head -c (\d+)'));
  }

  /// The running session's transcript as it grows, once something follows
  /// it.
  StreamController<Uint8List>? follow;

  /// The session writing one more line to its transcript.
  void adds(Map<String, Object?> line) =>
      follow!.add(Uint8List.fromList(utf8.encode('${jsonEncode(line)}\n')));

  /// What listing the session's sub-agents prints, and the lines of each
  /// sub-agent's transcript by file name, whole, from which a read from a byte
  /// is cut.
  String subAgentsOut = '';
  final subAgentLines = <String, List<String>>{};

  /// What `claude -p /usage` prints on the host, for the plan's usage; nothing
  /// by default, which is Claude Code reporting no limit.
  String usageOut = '';

  /// What the session's task store holds, as the host prints it: one line a
  /// task. Empty, and the list is what the transcript made of it.
  String tasksOut = '';

  @override
  Future<CommandChannel> open(String command) async {
    commands.add(command);
    if (command.contains('/tasks')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(tasksOut))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('ls "\$dir"')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(subAgentsOut))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('/subagents/') && command.contains('wc -c')) {
      final file = RegExp(r'subagents/".{0,8}?(agent-[0-9A-Za-z_-]+)\.jsonl')
          .firstMatch(command)
          ?.group(1);
      final lines = subAgentLines[file] ?? const <String>[];
      final all = lines.isEmpty ? '' : '${lines.join('\n')}\n';
      final bytes = utf8.encode(all);
      final from = int.tryParse(
        RegExp(r'tail -c \+(\d+)').firstMatch(command)?.group(1) ?? '',
      );
      final out = command.contains('head -c "\$s"') || from == null
          ? '${bytes.length}\n$all'
          : '${bytes.length}\n${utf8.decode(bytes.sublist(from - 1))}';
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(out))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('/usage')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(usageOut))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    // Before the rest: tmux's finder has a ` -f ` of its own.
    if (command.contains('list-panes')) {
      final typing = command.contains('load-buffer');
      return (
        output: Stream.value(
          Uint8List.fromList(
            utf8.encode(typing ? 'sshbox:pasted\nsshbox:typed %4\n' : pane),
          ),
        ),
        write: (Uint8List data) => paneTyped.add(utf8.decode(data)),
        close: () {},
      );
    }
    if (command.contains('control_request')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(slashListing))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains(' --bg ')) {
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(background))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains(' -f ')) {
      final controller = StreamController<Uint8List>();
      follow = controller;
      return (
        output: controller.stream,
        write: (Uint8List data) {},
        close: () {},
      );
    }
    final all = transcript;
    if (all != null && command.contains('.jsonl')) {
      return (
        output: Stream.value(_fromTranscript(all, command)),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    if (command.contains('.jsonl')) {
      final bytes = Uint8List.fromList(utf8.encode(history));
      final arrives = historyArrives;
      historyArrives = null;
      return (
        output: arrives == null
            ? Stream.value(bytes)
            : Stream.fromFuture(arrives.then((_) => bytes)),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    final rows = listing;
    if (rows != null && command.contains('agents --json')) {
      // One shot: the listing, then the command is over.
      return (
        output: Stream.value(Uint8List.fromList(utf8.encode(rows))),
        write: (Uint8List data) {},
        close: () {},
      );
    }
    final output = StreamController<Uint8List>();
    _channels.add(output);
    return (
      output: output.stream,
      write: (Uint8List data) => written.add(utf8.decode(data)),
      close: output.close,
    );
  }

  /// One event from Claude, as the process writes it, down the channel it is
  /// talking on now.
  void event(Map<String, dynamic> event) => _channels.last.add(
    Uint8List.fromList(utf8.encode('${jsonEncode(event)}\n')),
  );

  /// One line of the transcript as written, for what jsonEncode cannot make.
  void rawLine(String line) =>
      _channels.last.add(Uint8List.fromList(utf8.encode('$line\n')));

  @override
  final status = ValueNotifier(SessionStatus.connected);

  @override
  Stream<String> get output => const Stream.empty();

  @override
  String? get failure => null;

  @override
  void send(String data) {}

  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}

  @override
  Future<void> dispose() async {}
}

/// The end of a session's transcript, as the host hands it over.
String _history(List<Map<String, Object?>> lines) {
  final body = lines.map(jsonEncode).join('\n');
  return '${utf8.encode(body).length}\n$body\n';
}

final _nightlyHistory = _history([
  {'type': 'mode'},
  {
    'type': 'user',
    'message': {'role': 'user', 'content': 'is the nightly build green?'},
  },
  {
    'type': 'assistant',
    'message': {
      'role': 'assistant',
      'content': [
        {'type': 'text', 'text': 'It failed at the lint step.'},
      ],
    },
  },
  // The turn is over, as a real transcript says once it is.
  {'type': 'system', 'subtype': 'turn_duration', 'durationMs': 9120},
]);

/// Where the conversation is scrolled to: its list, not the sidebar's.
ScrollPosition _conversationAt(WidgetTester tester) => tester
    .widget<CustomScrollView>(find.byType(CustomScrollView))
    .controller!
    .position;

/// Lets a pick-up run out. Closing the drawer, reading the history and
/// starting Claude are futures, not frames, so settling the frames alone
/// returns while they are in flight; this takes turns between the two until
/// both are quiet. Frames are pumped for a while rather than settled: a
/// session mid-turn spins its progress line for as long as the turn runs.
Future<void> _settlePickUp(WidgetTester tester) async {
  for (var turn = 0; turn < 8; turn++) {
    await _frames(tester);
    await tester.runAsync(() => Future<void>.delayed(Duration.zero));
  }
  await tester.pump();
}

/// The reader scrolling the conversation with a mouse wheel by [dy] (negative
/// is up): the reader's own move, as against the program's jumpTo, which
/// the chat does not take for the reader.
Future<void> _wheel(WidgetTester tester, double dy) async {
  final pointer = TestPointer(1, PointerDeviceKind.mouse);
  await tester.sendEventToBinding(
    pointer.hover(tester.getCenter(find.byType(CustomScrollView))),
  );
  await tester.sendEventToBinding(pointer.scroll(Offset(0, dy)));
  await tester.pump();
}

/// What [WidgetTester.pumpAndSettle] does, less the wait for every animation
/// to stop: a second of frames, enough for a drawer or a scroll to finish.
Future<void> _frames(WidgetTester tester) async {
  for (var frame = 0; frame < 60; frame++) {
    await tester.pump(const Duration(milliseconds: 16));
  }
}

/// A session on the host whose process has finished, as `--all` lists it.
Map<String, Object?> _finished(String id, String name, {int started = 0}) => {
  'id': id,
  'cwd': '/srv/app',
  'kind': 'background',
  'startedAt': started,
  'sessionId': '$id-0000-4000-8000-000000000000',
  'name': name,
  'state': 'done',
};

/// The ⋮ beside the box: a focusable control that is not a text field, and
/// whose press only opens its menu.
final _menuGlyph = find
    .descendant(
      of: find.byType(MenuButton<Object>),
      matching: find.byType(Text),
    )
    .first;

/// Picks the finished session [name] from the list, on a phone's drawer:
/// it is continued in place, by a Claude of this chat's own.
Future<void> _continue(WidgetTester tester, String name) async {
  await tester.tap(find.text('SESSIONS ON THIS HOST'));
  await _settlePickUp(tester);
  await tester.tap(find.text(name));
  await _settlePickUp(tester);
}

const _host = HostProfile(
  id: 'host-1',
  label: 'box',
  host: '10.0.2.2',
  username: 'me',
  fileRoot: '/srv/app',
);

void main() {
  // "tab di session chat ketika di click kanan ada menu untuk merge dengan
  // tab lain": a session in the sidebar is no tab, so a right-click on it
  // must not reach the tab's menu, while the message area's still does.
  testWidgets("a right-click on a session in the sidebar is not the tab's", (
    tester,
  ) async {
    tester.view.physicalSize = const Size(1400, 900);
    tester.view.devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..listing = jsonEncode([_finished('aaaa0001', 'nightly build')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    var tabMenus = 0;
    await tester.pumpWidget(
      MaterialApp(
        // As the tab shell wraps every page: a right-click nothing deeper
        // took opens the tab's menu.
        home: GestureDetector(
          behavior: HitTestBehavior.translucent,
          onSecondaryTapUp: (_) => tabMenus++,
          child: Scaffold(body: ChatPage(session: session)),
        ),
      ),
    );
    await _settlePickUp(tester);
    Future<void> rightClick(Finder at) async {
      await tester.tapAt(
        tester.getCenter(at),
        buttons: kSecondaryButton,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pumpAndSettle();
    }

    await rightClick(find.text('nightly build'));
    await rightClick(find.text('Sessions on this host'));
    expect(tabMenus, 0);
    // Nothing picked up by it either.
    expect(shell.commands.where((c) => c.contains(' -f ')), isEmpty);

    await rightClick(find.textContaining('Claude Code on'));
    expect(tabMenus, 1);
  }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

  testWidgets('a new chat starts nothing on the host until its first '
      'message, which starts a background session there and watches it', (
    tester,
  ) async {
    final shell = _Shell()
      ..listing = jsonEncode([
        {
          'pid': 7,
          'id': '9e1f2a3b',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
          'name': 'nginx look',
          'status': 'busy',
          'state': 'working',
        },
      ])
      ..history = _history([
        {
          'type': 'user',
          'message': {'role': 'user', 'content': 'why is nginx slow?'},
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);

    // Only the list is asked for: no Claude of its own, no session.
    expect(shell.commands.where((c) => !c.contains('agents --json')), isEmpty);
    // Nothing said yet: the tab names the host, and explains nothing.
    expect(find.textContaining('Claude Code on'), findsOneWidget);
    expect(find.textContaining('starts a new session'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration!.hintText,
      'Start a new chat…',
    );

    await tester.enterText(find.byType(TextField), 'why is nginx slow?');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await _settlePickUp(tester);

    // Started as a background session, in the files' root; how the message
    // and the path are quoted is claude_chat_test's, through a real shell.
    final started = shell.commands.singleWhere((c) => c.contains(' --bg '));
    expect(started, contains('/srv/app'));
    expect(shell.commands.any((c) => c.contains('stream-json')), isFalse);
    // Then watched, like any session running there, and typed into.
    expect(
      shell.commands.lastWhere((c) => c.contains(' -f ')),
      contains('9e1f2a3b-0000-4000-8000'),
    );
    expect(find.text('why is nginx slow?'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration!.hintText,
      'Message “nginx look”…',
    );
    // And asked for again, so the list has the session just started.
    expect(
      shell.commands.where((c) => c.contains('agents --json --all')),
      hasLength(2),
    );
  });

  testWidgets('a finished session continued here takes what is typed, and '
      'draws what comes back', (tester) async {
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');
    // Continued in place by a Claude of this chat's own, resumed.
    expect(shell.commands.last, contains('--resume'));

    await tester.enterText(find.byType(TextField), 'check the nginx log');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();

    expect(
      jsonDecode(shell.written.single.trim()),
      containsPair('type', 'user'),
    );
    // The user's own words, on screen, and the field cleared for the next.
    expect(find.text('check the nginx log'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      isEmpty,
    );
    // A turn is running: nothing else may be sent until it ends.
    expect(find.textContaining('Working… (0s)'), findsOneWidget);

    shell.event({
      'type': 'assistant',
      'message': {
        'content': [
          {'type': 'text', 'text': 'Looking now.'},
          {
            'type': 'tool_use',
            'id': 'toolu_01',
            'name': 'Bash',
            'input': {'command': 'tail -n 50 error.log'},
          },
        ],
      },
    });
    await tester.pump();
    await tester.pump();

    expect(find.text('Looking now.'), findsOneWidget);
    expect(find.text('Bash'), findsOneWidget);
    expect(find.text('tail -n 50 error.log'), findsOneWidget);

    // Its last message says the turn is over before its result comes: still
    // busy, and still said to be working, not starting a session.
    shell.event({
      'type': 'assistant',
      'message': {
        'stop_reason': 'end_turn',
        'content': [
          {'type': 'text', 'text': 'Done looking.'},
        ],
      },
    });
    await tester.pump();
    await tester.pump();
    expect(find.text('Claude is working…'), findsOneWidget);

    shell.event({'type': 'result', 'subtype': 'success'});
    await tester.pump();
    await tester.pump();
    expect(find.textContaining('Working…'), findsNothing);
    expect(find.text('Claude is working…'), findsNothing);
  });

  testWidgets('a / lists the host\'s commands, and one that opens a dialog '
      'is neither offered nor sent', (tester) async {
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');

    // Read from the host the first time the list opens, and only then.
    expect(shell.commands.where((c) => c.contains('initialize')), isEmpty);
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    await tester.pump();
    expect(shell.commands.where((c) => c.contains('initialize')), hasLength(1));
    expect(find.text('/compact'), findsOneWidget);
    expect(find.text('/model'), findsNothing);

    // Typed whole and sent anyway, it is refused, and nothing reaches Claude.
    await tester.enterText(find.byType(TextField), '/model opus');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(shell.written, isEmpty);
    expect(find.textContaining('run it in the terminal'), findsOneWidget);
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      '/model opus',
    );

    await tester.enterText(find.byType(TextField), '/compact');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(shell.written, hasLength(1));
    await tester.pump(const Duration(seconds: 6));
  });

  testWidgets('on a phone with the keyboard up the list fits, and /con '
      'still shows /context', (tester) async {
    // The CI emulator's screen: 320 by 568, with Gboard over the bottom.
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')])
      ..slashListing =
          '${jsonEncode({
            'type': 'control_response',
            'response': {
              'response': {
                'commands': [
                  for (final name in ['compact', 'context', 'code-review']) {'name': name, 'description': 'What /$name does, said at some length so '
                        'it cannot fit a phone', 'argumentHint': '<optional custom summarization '
                        'instructions>', 'builtin': true},
                  {'name': 'a-skill-whose-name-is-much-too-long-for-a-phone', 'description': 'A skill'},
                ],
              },
            },
          })}\n';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    // A chat with nothing in it yet, the keyboard up: what it says scrolls
    // rather than overflowing, as its button shrinks rather than overflowing.
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pump();
    tester.view.resetViewInsets();
    await tester.pump();
    await _continue(tester, 'Zsh config fix');

    // The keyboard comes up as the box is typed into. An overflow is an
    // error the test framework fails on by itself.
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pump();
    await tester.enterText(find.byType(TextField), '/');
    await tester.pump();
    await tester.pump();
    expect(find.text('/compact').hitTestable(), findsOneWidget);

    await tester.enterText(find.byType(TextField), '/con');
    await tester.pump();
    expect(find.text('/context').hitTestable(), findsOneWidget);
    // The list sits above the box and inside the room the keyboard leaves.
    final list = tester.getRect(find.text('/context'));
    expect(list.bottom, lessThanOrEqualTo(568 - 260));
    expect(
      list.bottom,
      lessThanOrEqualTo(tester.getRect(find.byType(TextField)).top),
    );
  });

  testWidgets('at the largest content text size the list\'s rows still fit '
      'on a phone', (tester) async {
    addTearDown(() => terminalSettings.value = TerminalSettings.defaultStyle);
    tester.view
      ..physicalSize = const Size(320, 568)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')])
      ..slashListing =
          '${jsonEncode({
            'type': 'control_response',
            'response': {
              'response': {
                'commands': [
                  for (final name in ['compact', 'context']) {'name': name, 'description': 'What /$name does', 'argumentHint': '<instructions>', 'builtin': true},
                ],
              },
            },
          })}\n';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');
    terminalSettings.value = terminalStyleOf('monospace', 32);
    tester.view.viewInsets = const FakeViewPadding(bottom: 260);
    await tester.pump();

    // An overflow in a row is an error the test framework fails on.
    await tester.enterText(find.byType(TextField), '/con');
    await tester.pump();
    await tester.pump();
    expect(find.text('/context'), findsOneWidget);
  });

  testWidgets('an unconnected session says so rather than starting anything', (
    tester,
  ) async {
    final shell = _Shell();
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();

    expect(shell.commands, isEmpty);
    expect(find.text('Connect this session first'), findsOneWidget);
  });

  testWidgets('what is typed while the chat is not ready is kept, Send waiting '
      'until it is', (tester) async {
    final shell = _Shell();
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();

    bool sendOn() =>
        tester
            .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.send))
            .onPressed !=
        null;
    // Not ready, as between turns or before the connection is up: the box
    // still takes the text, and Send waits.
    expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    await tester.enterText(find.byType(TextField), 'next question');
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'next question',
    );
    expect(sendOn(), isFalse);

    // Ready again: the same text, and Send on.
    await session.connect(secrets: _NoSecrets());
    await tester.pump();
    await tester.pump();
    expect(
      tester.widget<TextField>(find.byType(TextField)).controller!.text,
      'next question',
    );
    expect(sendOn(), isTrue);
  });

  testWidgets('the sessions on the host are offered, and one still running '
      'is watched live, updating by itself', (tester) async {
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'startedAt': DateTime.now()
              .subtract(const Duration(hours: 2))
              .millisecondsSinceEpoch,
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
          'state': 'done',
        },
        {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('SESSIONS ON THIS HOST'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    // Both kinds are listed, each saying what it is and where it runs.
    expect(find.text('the nightly build'), findsOneWidget);
    expect(find.text('dev-e0'), findsOneWidget);
    expect(find.textContaining('at a terminal'), findsOneWidget);
    expect(find.textContaining('2h ago'), findsOneWidget);

    await tester.tap(find.text('the nightly build'));
    await _settlePickUp(tester);

    // What was already said in it is there: the conversation it had, not a
    // blank tab on a session Claude remembers.
    expect(find.text('is the nightly build green?'), findsOneWidget);
    expect(find.text('It failed at the lint step.'), findsOneWidget);
    // Its process is alive, so it is followed rather than resumed or
    // copied, and the tab says so.
    expect(shell.commands.last, contains(' -f '));
    expect(
      shell.commands.last,
      contains('81badf4a-7e9f-4f01-b098-6968dbe5f070'),
    );
    expect(find.textContaining('Watching'), findsOneWidget);

    // What it says next shows by itself, without picking it again.
    shell.adds({
      'type': 'assistant',
      'message': {
        'role': 'assistant',
        'content': [
          {'type': 'text', 'text': 'Lint fixed, build running again.'},
        ],
      },
    });
    await _settlePickUp(tester);
    expect(find.text('Lint fixed, build running again.'), findsOneWidget);
  });

  testWidgets('a question Claude asks is answered from its card, and the '
      'answer reaches the CLI as the reply it waits for', (tester) async {
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');

    const input = {
      'questions': [
        {
          'question': 'Which colour?',
          'header': 'Colour',
          'multiSelect': false,
          'options': [
            {'label': 'Red', 'description': 'A warm colour.'},
            {'label': 'Blue', 'description': 'A cool colour.'},
          ],
        },
      ],
    };
    shell.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_ask',
            'name': 'AskUserQuestion',
            'input': input,
          },
        ],
      },
    });
    shell.event({
      'type': 'control_request',
      'request_id': 'req-1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'input': input,
        'tool_use_id': 'toolu_ask',
        'requires_user_interaction': true,
      },
    });
    await tester.pump();
    await tester.pump();

    // The question, not a tool row for it.
    expect(find.text('Which colour?'), findsOneWidget);
    expect(find.text('A cool colour.'), findsOneWidget);
    expect(find.text('AskUserQuestion'), findsNothing);

    await tester.tap(find.text('Blue'));
    await tester.pump();
    await tester.tap(find.bySemanticsLabel('Send answers'));
    await tester.pump();

    final reply = shell.written
        .map((line) => jsonDecode(line.trim()) as Map)
        .singleWhere((m) => m['type'] == 'control_response');
    final response = (reply['response'] as Map)['response'] as Map;
    expect((reply['response'] as Map)['request_id'], 'req-1');
    expect(response['behavior'], 'allow');
    expect((response['updatedInput'] as Map)['answers'], {
      'Which colour?': 'Blue',
    });
    // Answered on the card, which now shows what was given.
    expect(find.bySemanticsLabel('Send answers'), findsNothing);
    expect(find.text('Blue'), findsOneWidget);
  });

  testWidgets('the question card\'s buttons and options are each one button '
      'in the accessibility tree, named as they read, and work from there, '
      'as a screen reader and an e2e driver find them', (tester) async {
    final semantics = tester.ensureSemantics();
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');
    const input = {
      'questions': [
        {
          'question': 'Which colour?',
          'header': 'Colour',
          'multiSelect': false,
          'options': [
            {'label': 'Red', 'description': 'A warm colour.'},
            {'label': 'Blue', 'description': 'A cool colour.'},
          ],
        },
      ],
    };
    shell.event({
      'type': 'control_request',
      'request_id': 'req-1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'input': input,
        'tool_use_id': 'toolu_ask',
        'requires_user_interaction': true,
      },
    });
    await tester.pump();
    await tester.pump();

    // Each by the text it shows, once in the whole tree: a button whose
    // accessible text is that and nothing more — Android reads a node's
    // value, label and hint as one string, so a hint would make "Red" read
    // "Red, A warm colour." — and right under the card, with no unnamed
    // node between them for a driver to land on instead.
    void named(String name, {required bool tappable}) {
      final node = find.semantics.byLabel(name);
      expect(node, findsOne, reason: name);
      final element = node.evaluate().single;
      final data = element.getSemanticsData();
      expect(data.flagsCollection.isButton, isTrue, reason: name);
      expect(data.hint, isEmpty, reason: name);
      expect(data.value, isEmpty, reason: name);
      expect(data.hasAction(ui.SemanticsAction.tap), tappable, reason: name);
      expect(
        element.parent?.getSemanticsData().label,
        startsWith('Claude asks a question'),
        reason: name,
      );
    }

    for (final name in ['Red', 'Blue', 'Dismiss']) {
      named(name, tappable: true);
    }
    // Not until something is chosen.
    named('Send answers', tappable: false);
    // What an option means is still read, as words of its own.
    expect(find.semantics.byLabel('A cool colour.'), findsOne);

    tester.semantics.tap(find.semantics.byLabel('Blue'));
    await tester.pump();
    named('Send answers', tappable: true);
    tester.semantics.tap(find.semantics.byLabel('Send answers'));
    await tester.pump();
    final reply = shell.written
        .map((line) => jsonDecode(line.trim()) as Map)
        .singleWhere((m) => m['type'] == 'control_response');
    final response = (reply['response'] as Map)['response'] as Map;
    expect(response['behavior'], 'allow');
    expect((response['updatedInput'] as Map)['answers'], {
      'Which colour?': 'Blue',
    });
    semantics.dispose();
  });

  testWidgets('a Bypass restart while a question is open: its buttons go, '
      'nothing is written to either Claude, and a message is not sent '
      'without a word', (tester) async {
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');

    const input = {
      'questions': [
        {
          'question': 'Which colour?',
          'header': 'Colour',
          'multiSelect': false,
          'options': [
            {'label': 'Red', 'description': 'A warm colour.'},
            {'label': 'Blue', 'description': 'A cool colour.'},
          ],
        },
      ],
    };
    shell.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_ask',
            'name': 'AskUserQuestion',
            'input': input,
          },
        ],
      },
    });
    shell.event({
      'type': 'control_request',
      'request_id': 'req-1',
      'request': {
        'subtype': 'can_use_tool',
        'tool_name': 'AskUserQuestion',
        'input': input,
        'tool_use_id': 'toolu_ask',
      },
    });
    await tester.pump();
    await tester.pump();
    await tester.tap(find.text('Blue'));
    await tester.pump();
    expect(find.bySemanticsLabel('Send answers'), findsOneWidget);
    final before = shell.written.length;

    // Bypass is the mode that restarts Claude, a new process with new request
    // ids, after its confirm.
    await tester.tap(find.byKey(const ValueKey('mode-chip')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.byKey(const ValueKey('choice-bypass')));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    await tester.tap(find.text('TURN ON BYPASS'));
    await _settlePickUp(tester);

    // The question no longer waits on anybody here: no buttons, and it says so.
    expect(find.bySemanticsLabel('Send answers'), findsNothing);
    expect(find.bySemanticsLabel('Dismiss'), findsNothing);
    expect(
      find.textContaining('no longer waiting for this here'),
      findsOneWidget,
    );
    // Nothing went to either process in the meantime: the old one's reply
    // never came, and the new one was never answered for it.
    expect(
      shell.written.skip(before).where((l) => l.contains('control_response')),
      isEmpty,
    );
  });

  testWidgets('a message that was not delivered says why and can be sent '
      'again or removed, and Retry goes through the chat\'s one way in', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    String listed(Map<String, Object?> extra) => jsonEncode([
      {
        'pid': 4079548,
        'id': '81badf4a',
        'cwd': '/srv/app',
        'kind': 'background',
        'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
        'name': 'the nightly build',
        ...extra,
      },
    ]);
    // At a permission prompt: nothing is typed into it.
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = listed({
        'status': 'waiting',
        'state': 'blocked',
        'waitingFor': 'permission prompt',
      });
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('the nightly build'));
    await _settlePickUp(tester);

    Future<void> sendIt(String text) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      for (var turn = 0; turn < 6; turn++) {
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }

    await sendIt('run it once more');
    expect(shell.typed, isEmpty);
    expect(find.textContaining('waiting for permission prompt'), findsWidgets);
    expect(find.bySemanticsLabel('Retry'), findsOneWidget);
    expect(find.bySemanticsLabel('Remove'), findsOneWidget);

    // Removed: the bubble goes, and nothing was sent.
    await tester.tap(find.bySemanticsLabel('Remove'));
    await tester.pump();
    expect(find.text('run it once more'), findsNothing);
    expect(find.bySemanticsLabel('Retry'), findsNothing);

    // Again, and now the session is waiting for a message: Retry sends it.
    await sendIt('run it once more');
    expect(find.bySemanticsLabel('Retry'), findsOneWidget);
    shell.listing = listed({'status': 'idle', 'state': 'done'});
    await tester.tap(find.bySemanticsLabel('Retry'));
    for (var turn = 0; turn < 12; turn++) {
      await tester.pump(const Duration(milliseconds: 250));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    expect(shell.typed.single.first, 'run it once more');
    // The session records it, as it does a message that arrived.
    shell.adds({
      'type': 'user',
      'message': {'role': 'user', 'content': 'run it once more'},
    });
    await _settlePickUp(tester);
    // One bubble, no longer failed: the old one went when Retry was taken.
    expect(find.text('run it once more'), findsOneWidget);
    expect(find.bySemanticsLabel('Retry'), findsNothing);
  });

  // #171 hands the keys typed anywhere on the chat to the box; a question
  // Claude asked is where the user is, and keeps all of them.
  group('a question card under the chat\'s key capture', () {
    const input = {
      'questions': [
        {
          'question': 'Which colour?',
          'header': 'Colour',
          'multiSelect': false,
          'options': [
            {'label': 'Red', 'description': 'A warm colour.'},
            {'label': 'Blue', 'description': 'A cool colour.'},
          ],
        },
      ],
    };

    Future<_Shell> asked(WidgetTester tester, {bool usage = false}) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      shell.event({
        'type': 'assistant',
        'message': {
          // What puts the context chip on screen beside the card.
          if (usage) ...{
            'model': 'claude-opus-5-5',
            'usage': {'input_tokens': 90000, 'output_tokens': 1},
          },
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_ask',
              'name': 'AskUserQuestion',
              'input': input,
            },
          ],
        },
      });
      shell.event({
        'type': 'control_request',
        'request_id': 'req-1',
        'request': {
          'subtype': 'can_use_tool',
          'tool_name': 'AskUserQuestion',
          'input': input,
          'tool_use_id': 'toolu_ask',
        },
      });
      await tester.pump();
      await tester.pump();
      return shell;
    }

    /// Focus on the control that holds [inside], as Tab would leave it.
    Future<void> focusOn(WidgetTester tester, Finder inside) async {
      Focus.of(tester.element(inside)).requestFocus();
      await tester.pump();
    }

    /// What is inside the card's button called [label]: the text it draws,
    /// under the button's own focus.
    Finder insideButton(String label) => find
        .descendant(
          of: find.ancestor(
            of: find.text(label.toUpperCase()),
            matching: find.byType(FocusableActionDetector),
          ),
          matching: find.text(label.toUpperCase()),
        )
        .first;

    String composer(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField).last).controller!.text;

    Map<String, dynamic>? reply(_Shell shell) {
      for (final line in shell.written) {
        final m = jsonDecode(line.trim()) as Map<String, dynamic>;
        if (m['type'] == 'control_response') return m;
      }
      return null;
    }

    testWidgets('an option row keeps Space and Enter: they choose it, and '
        'no key lands in the composer', (tester) async {
      await asked(tester);
      await focusOn(tester, find.byType(TuiCheckbox).last);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      // Chosen: Send answers is on now.
      expect(find.bySemanticsLabel('Send answers'), findsOneWidget);
      await focusOn(tester, find.byType(TuiCheckbox).first);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(composer(tester), isEmpty);
      // Red now, by Enter, and not Blue by Space: one answer.
      await tester.tap(find.bySemanticsLabel('Send answers'));
      await tester.pump();
    });

    testWidgets('Send answers works by keyboard, and sends the choice made '
        'by keyboard', (tester) async {
      final shell = await asked(tester);
      await focusOn(tester, find.byType(TuiCheckbox).last);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      await focusOn(tester, insideButton('Send answers'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      final decision = (reply(shell)!['response'] as Map)['response'] as Map;
      expect(decision['behavior'], 'allow');
      expect((decision['updatedInput'] as Map)['answers'], {
        'Which colour?': 'Blue',
      });
      expect(composer(tester), isEmpty);
    });

    testWidgets('Dismiss works by keyboard', (tester) async {
      final shell = await asked(tester);
      await focusOn(tester, insideButton('Dismiss'));
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      final decision = (reply(shell)!['response'] as Map)['response'] as Map;
      expect(decision['behavior'], 'deny');
      expect(composer(tester), isEmpty);
    });

    testWidgets('the Other field keeps every key, characters and Backspace '
        'among them', (tester) async {
      await asked(tester);
      // The card's field is the first, the composer's the last.
      final other = find.byType(TextField).first;
      await tester.tap(other);
      await tester.pump();
      await tester.enterText(other, 'teal');
      await tester.pump();
      for (final key in [
        LogicalKeyboardKey.keyH,
        LogicalKeyboardKey.backspace,
        LogicalKeyboardKey.space,
        LogicalKeyboardKey.arrowLeft,
        LogicalKeyboardKey.delete,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      expect(composer(tester), isEmpty);
      // The field acted on its own keys — Backspace and Delete edited it —
      // and the composer behind it heard none of them.
      expect(tester.widget<TextField>(other).controller!.text, 'te');
    });

    testWidgets('a character typed with focus on the card never leaks into '
        'the composer', (tester) async {
      await asked(tester);
      await focusOn(tester, find.byType(TuiCheckbox).first);
      for (final key in [
        LogicalKeyboardKey.keyH,
        LogicalKeyboardKey.keyI,
        LogicalKeyboardKey.digit1,
      ]) {
        await tester.sendKeyEvent(key);
        await tester.pump();
      }
      await focusOn(tester, insideButton('Dismiss'));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();
      expect(composer(tester), isEmpty);
    });

    testWidgets('beside the context chip the card keeps its keys: a letter '
        'on an option stays out of the composer, and Enter on Send answers '
        'sends', (tester) async {
      final shell = await asked(tester, usage: true);
      expect(find.byType(ContextGauge), findsOneWidget);
      await focusOn(tester, find.byType(TuiCheckbox).last);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();
      expect(composer(tester), isEmpty);
      await focusOn(tester, insideButton('Send answers'));
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      final decision = (reply(shell)!['response'] as Map)['response'] as Map;
      expect(decision['behavior'], 'allow');
      expect((decision['updatedInput'] as Map)['answers'], {
        'Which colour?': 'Blue',
      });
    });

    testWidgets('and off the card the same key is still the box\'s', (
      tester,
    ) async {
      await asked(tester);
      await focusOn(tester, find.byIcon(Icons.add_photo_alternate_outlined));
      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();
      expect(composer(tester), 'h');
    });
  });

  testWidgets('a question in a session being watched is answered from the '
      'card, typed into its dialog; a session no longer asking is said out '
      'loud and gets no keys', (tester) async {
    const input = {
      'questions': [
        {
          'question': 'Deploy now?',
          'header': 'Deploy',
          'multiSelect': false,
          'options': [
            {'label': 'Yes', 'description': 'Ship it.'},
            {'label': 'No', 'description': 'Wait.'},
          ],
        },
      ],
    };
    final shell = _Shell()
      ..history = _history([
        {
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_ask',
                'name': 'AskUserQuestion',
                'input': input,
              },
            ],
          },
        },
      ])
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the deploy',
          'status': 'idle',
          'state': 'blocked',
          'waitingFor': 'input needed',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await tester.tap(find.text('SESSIONS ON THIS HOST'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));
    // The row says it waits for an answer.
    expect(find.textContaining('waiting for an answer'), findsOneWidget);

    await tester.tap(find.text('the deploy'));
    await _settlePickUp(tester);

    expect(find.text('Deploy now?'), findsOneWidget);
    expect(find.text('Ship it.'), findsOneWidget);
    // Answerable here, and with nothing to dismiss it by at its dialog.
    expect(find.bySemanticsLabel('Dismiss'), findsNothing);
    await tester.tap(find.bySemanticsLabel('No'));
    await tester.pump();

    // The host's side answers in real time, and the pauses between keys are
    // the test's own clock: both go on, a round of each [rounds] times, well
    // inside a toast's 5 s.
    Future<void> wait(int rounds) async {
      for (var turn = 0; turn < rounds; turn++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 250));
      }
    }

    // The session has moved on to a permission prompt: on the card and in a
    // toast, nothing opened or typed, never taken for answered.
    final asking = shell.listing!;
    shell.listing = asking.replaceAll('input needed', 'permission prompt');
    await tester.tap(find.bySemanticsLabel('Send answers'));
    await wait(4);
    expect(
      find.textContaining(
        'Not answered: “the deploy” is not waiting for an '
        'answer but for permission prompt',
      ),
      findsNWidgets(2),
    );
    expect(shell.typed, isEmpty);
    expect(find.text('→ '), findsNothing);
    await tester.pump(const Duration(seconds: 6));

    // Asking again, its dialog on screen: the keys the dialog takes for No,
    // and answered once the session's transcript says so.
    shell
      ..listing = asking
      ..attachScreen =
          'Deploy now?\r\n❯ 1. Yes\r\n  2. No\r\n'
          'Enter to select · ↑/↓ to navigate · Esc to cancel\r\n';
    await tester.tap(find.bySemanticsLabel('Send answers'));
    await wait(12);
    expect(shell.typed.single, ['\x1b[B', '\r']);
    expect(find.bySemanticsLabel('Typing the answer…'), findsOneWidget);
    shell.adds({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_ask',
            'content': 'The user answered.',
          },
        ],
      },
      'toolUseResult': {
        'questions': input['questions'],
        'answers': {'Deploy now?': 'No'},
      },
    });
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 100));
    expect(find.text('→ '), findsOneWidget);
    expect(find.textContaining('Not answered'), findsNothing);
    expect(find.bySemanticsLabel('Send answers'), findsNothing);
    expect(shell.written, isEmpty);
    expect(shell.paneTyped, isEmpty);
  });

  testWidgets('a host that cannot list its sessions says what it said', (
    tester,
  ) async {
    final shell = _Shell()..listing = "error: unknown command 'agents'";
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();

    await tester.tap(find.text('SESSIONS ON THIS HOST'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(find.textContaining("unknown command 'agents'"), findsOneWidget);
  });

  testWidgets('on a tablet the sessions are a sidebar beside the chat, '
      'marking the one showing', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();

    // In view without asking: no sheet, no drawer, and no button in the empty
    // tab to show what is already showing.
    expect(find.text('the nightly build'), findsOneWidget);
    expect(find.text('SESSIONS ON THIS HOST'), findsNothing);

    await tester.tap(find.text('the nightly build'));
    await _settlePickUp(tester);

    // Still beside the chat, with the one picked marked, and its
    // conversation drawn next to it.
    final row = tester
        .widget<TuiChatSessionList>(find.byType(TuiChatSessionList))
        .sessions
        .singleWhere((session) => session.title == 'the nightly build');
    expect(row.selected, isTrue);
    expect(find.text('is the nightly build green?'), findsOneWidget);

    // The « in the list's own header folds it to the rail, for room to
    // read, and the rail's » brings it back. Nothing beside the box does.
    expect(find.byIcon(Icons.view_sidebar_outlined), findsNothing);
    expect(find.byIcon(Icons.view_sidebar), findsNothing);
    await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
    await tester.pumpAndSettle();
    expect(find.text('the nightly build'), findsNothing);
    await tester.tap(find.byTooltip('Expand the sessions'));
    await tester.pumpAndSettle();
    expect(find.text('the nightly build'), findsOneWidget);
  });

  testWidgets('the sessions header is one row: «, the title, + and ↻ on one '
      'centre line, with no paragraph explaining under it', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()..listing = '[]';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);

    final title = tester.getCenter(find.text('Sessions on this host'));
    for (final label in ['Collapse the sessions', 'New chat', 'Refresh']) {
      final at = tester.getCenter(find.bySemanticsLabel(label).first);
      expect(at.dy, moreOrLessEquals(title.dy, epsilon: 0.5), reason: label);
    }
    // In order along the row.
    expect(
      tester.getCenter(find.bySemanticsLabel('Collapse the sessions')).dx,
      lessThan(title.dx),
    );
    expect(
      tester.getCenter(find.bySemanticsLabel('New chat').first).dx,
      greaterThan(title.dx),
    );
    expect(find.textContaining('watched live'), findsNothing);
    expect(find.textContaining('continued where it stopped'), findsNothing);
    expect(
      tester.widget<TuiChatSessionList>(find.byType(TuiChatSessionList)).hint,
      isNull,
    );
  });

  testWidgets('on a narrow screen the sessions are reached from the ⋮, and '
      'nothing beside the box opens them', (tester) async {
    tester.view
      ..physicalSize = const Size(400, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
          'state': 'done',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);
    expect(find.byIcon(Icons.view_sidebar_outlined), findsNothing);
    expect(find.text('the nightly build'), findsNothing);

    await tester.tap(find.byTooltip('Chat settings'));
    await tester.pumpAndSettle();
    await tester.tap(find.text('Sessions on this host').last);
    await _settlePickUp(tester);
    expect(find.text('the nightly build'), findsOneWidget);
    // In a drawer, which closes by its scrim: no « to fold.
    expect(find.bySemanticsLabel('Collapse the sessions'), findsNothing);
  });

  testWidgets('on a wide screen the ⋮ has no sessions entry: the sidebar and '
      'its rail are there', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()..listing = '[]';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);
    await tester.tap(find.byTooltip('Chat settings'));
    await tester.pumpAndSettle();
    expect(find.text('New chat'), findsWidgets);
    // Only the sidebar's own title, none in the menu.
    expect(find.text('Sessions on this host'), findsOneWidget);
  });

  testWidgets('what is typed into a session being watched shows as sending, '
      'then as said once the session has it', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
          'state': 'done',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('the nightly build'));
    await _settlePickUp(tester);

    // Open to typing while watching, and says where it goes.
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration!.hintText,
      'Message “the nightly build”…',
    );
    await tester.enterText(find.byType(TextField), 'run it once more');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    expect(find.text('Sending…'), findsOneWidget);

    for (var turn = 0; turn < 12; turn++) {
      await tester.pump(const Duration(milliseconds: 250));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
    }
    // Into the running session itself, through its attach.
    expect(shell.commands.any((command) => command.contains('attach')), isTrue);
    expect(shell.typed.single.first, 'run it once more');
    expect(find.text('Sending…'), findsOneWidget);

    shell.adds({
      'type': 'user',
      'message': {'role': 'user', 'content': 'run it once more'},
    });
    await _settlePickUp(tester);

    expect(find.text('Sending…'), findsNothing);
    expect(find.text('run it once more'), findsOneWidget);
  });

  for (final wide in [true, false]) {
    testWidgets('the sessions are still there when the '
        '${wide ? 'sidebar' : 'drawer'} is hidden and shown again, without '
        'asking the host again', (tester) async {
      tester.view
        ..physicalSize = wide ? const Size(1280, 800) : const Size(400, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'idle',
            'state': 'done',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);

      Future<void> open() async {
        if (wide) {
          await tester.tap(find.byTooltip('Expand the sessions'));
        } else {
          await tester.tap(find.byTooltip('Chat settings'));
          await tester.pumpAndSettle();
          await tester.tap(find.text('Sessions on this host').last);
        }
      }

      Future<void> show() async {
        await open();
        await _settlePickUp(tester);
      }

      Future<void> hide() async {
        if (wide) {
          await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
        } else {
          // Tapped beside the drawer, as a thumb does.
          await tester.tapAt(const Offset(390, 400));
        }
        await _settlePickUp(tester);
      }

      if (!wide) await show();
      expect(find.text('the nightly build'), findsOneWidget);

      await hide();
      expect(find.text('the nightly build'), findsNothing);
      // Hidden, the list is not asked for, however long it stays hidden.
      final asked = shell.commands.where((c) => c.contains('agents')).length;
      await _settlePickUp(tester);
      expect(shell.commands.where((c) => c.contains('agents')).length, asked);

      // Shown, its rows are there at once, not after asking the host: it
      // only goes on to ask while on show, to keep each row's mark current.
      await open();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      expect(find.text('the nightly build'), findsOneWidget);
      expect(shell.commands.where((c) => c.contains('agents')).length, asked);
    });
  }

  testWidgets('a session pinned in claude agents is pinned in the sidebar, '
      'first', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    Map<String, Object?> bg(String id, String name) => {
      'pid': 1,
      'id': id,
      'cwd': '/srv',
      'kind': 'background',
      'sessionId': '$id-0000-0000-0000-000000000000',
      'name': name,
      'status': 'idle',
      'state': 'done',
    };
    final shell = _Shell()
      ..listing =
          '${jsonEncode([bg('aaaa1111', 'not pinned'), bg('bbbb2222', 'pinned')])}'
          '\n--- pins\n["bbbb2222"]\n';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();

    final rows = tester
        .widget<TuiChatSessionList>(find.byType(TuiChatSessionList))
        .sessions;
    expect([for (final row in rows) row.title], ['pinned', 'not pinned']);
    // termul's pinned mark, on the first alone.
    expect(rows.first.kind, TuiChatSessionKind.pinned);
    expect(find.text('★'), findsOneWidget);
  });

  testWidgets('a tool row opens to its input and its result', (tester) async {
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'Zsh config fix');
    await tester.enterText(find.byType(TextField), 'check the nginx log');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();

    shell.event({
      'type': 'assistant',
      'message': {
        'content': [
          {
            'type': 'tool_use',
            'id': 'toolu_09',
            'name': 'Bash',
            'input': {'command': 'tail -n 50 error.log'},
          },
        ],
      },
    });
    shell.event({
      'type': 'user',
      'message': {
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': 'toolu_09',
            'content': '3 upstream timeouts',
          },
        ],
      },
    });
    // The turn ends, so nothing is left spinning.
    shell.event({'type': 'result', 'subtype': 'success'});
    await tester.pump();
    await tester.pump();

    // The tile keeps its open-or-shut bool in page storage under its own
    // key; the scroll views inside once stored their offset under the same
    // one and read that bool back as a double, which threw — and a release
    // build draws a widget that threw as nothing.
    await tester.tap(find.text('Bash'));
    await tester.pump();
    await tester.pump(const Duration(milliseconds: 400));

    expect(tester.takeException(), isNull);
    expect(
      find.widgetWithText(SelectableText, 'tail -n 50 error.log'),
      findsOneWidget,
    );
    expect(find.text('3 upstream timeouts'), findsOneWidget);
  });

  testWidgets('all of chat follows the content size and not the UI size: '
      'the sessions, a message, a tool row, a code block and the composer', (
    tester,
  ) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    terminalSettings.value = terminalStyleOf('monospace', 26);
    addTearDown(() => terminalSettings.value = TerminalSettings.defaultStyle);
    final shell = _Shell()
      ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    // The app's root as it is, at the largest UI size.
    await tester.pumpWidget(
      MaterialApp(
        builder: (context, child) => MediaQuery(
          data: MediaQuery.of(
            context,
          ).copyWith(textScaler: const UiTextScaler(TextScaler.noScaling, 1.6)),
          child: child!,
        ),
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(find.text('Zsh config fix'));
    await _settlePickUp(tester);
    await tester.enterText(find.byType(TextField), 'check the nginx log');
    await tester.pump();
    await tester.tap(find.byIcon(Icons.send));
    await tester.pump();
    shell.event({
      'type': 'assistant',
      'message': {
        'content': [
          {'type': 'text', 'text': 'Here it is:\n\n```sh\ntail error.log\n```'},
          {
            'type': 'tool_use',
            'id': 'toolu_09',
            'name': 'Bash',
            'input': {'command': 'tail -n 50 error.log'},
          },
        ],
      },
    });
    shell.event({'type': 'result', 'subtype': 'success'});
    await tester.pump();
    await tester.pump();

    double at13(Finder finder) =>
        MediaQuery.textScalerOf(tester.element(finder.first)).scale(13);
    // 26 against the default 13: twice, whatever the UI's 160% says.
    expect(at13(find.text('Zsh config fix')), 26, reason: 'the sessions');
    expect(
      at13(find.textContaining('check the nginx log', findRichText: true)),
      26,
      reason: 'a message',
    );
    expect(at13(find.text('Bash')), 26, reason: 'a tool row');
    expect(
      at13(find.textContaining('tail error.log', findRichText: true)),
      26,
      reason: 'a code block',
    );
    expect(at13(find.byType(TextField)), 26, reason: 'the composer');
  });

  group('an opened tool row', () {
    /// Picks a finished session up, has Claude call [name] with [input] and
    /// get [result] back, and opens the row.
    Future<void> opened(
      WidgetTester tester,
      String name,
      Map<String, Object?> input, {
      Object result = 'done',
      String? titled,
    }) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      await tester.enterText(find.byType(TextField), 'go on');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      shell.event({
        'type': 'assistant',
        'message': {
          'content': [
            {'type': 'tool_use', 'id': 'toolu_1', 'name': name, 'input': input},
          ],
        },
      });
      shell.event({
        'type': 'user',
        'message': {
          'content': [
            {
              'type': 'tool_result',
              'tool_use_id': 'toolu_1',
              'content': result,
            },
          ],
        },
      });
      shell.event({'type': 'result', 'subtype': 'success'});
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text(titled ?? name));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      expect(tester.takeException(), isNull);
    }

    /// The tree node, folded or leaf, whose line reads exactly [text].
    Finder node(String text) => find.byWidgetPredicate(
      (w) =>
          (w is RichText && w.text.toPlainText() == text) ||
          (w is EditableText && w.controller.text == text),
    );

    /// The text of the selectable block that reads exactly [text].
    TextSpan spanOf(WidgetTester tester, String text) => tester
        .widgetList<SelectableText>(find.byType(SelectableText))
        .map((widget) => widget.textSpan)
        .whereType<TextSpan>()
        .firstWhere((span) => span.toPlainText() == text);

    /// What the opened row shows, as against the one line beside the
    /// tool's name.
    Finder shown(String text) => find.widgetWithText(SelectableText, text);

    Finder shownContaining(String text) => find.descendant(
      of: find.byType(SelectableText),
      matching: find.textContaining(text),
    );

    /// Nothing in the opened row drawn as the JSON it came in.
    void noJson(WidgetTester tester) {
      for (final field in tester.widgetList<EditableText>(
        find.descendant(
          of: find.byType(SelectableText),
          matching: find.byType(EditableText),
        ),
      )) {
        expect(field.controller.text, isNot(contains('": "')));
        expect(field.controller.text, isNot(contains(r'\n')));
      }
    }

    testWidgets('every code box has a Copy code button holding exactly its '
        'text: a command, a file written and a result', (tester) async {
      final copied = _useFakeClipboard();
      const command = "grep -n 'error' app.log\ntail -n 5 app.log";
      await opened(tester, 'Bash', {'command': command}, result: 'a\nb');
      final buttons = find.byTooltip('Copy code');
      expect(buttons, findsNWidgets(2));
      await tester.tap(buttons.at(0));
      await tester.pump();
      await tester.tap(buttons.at(1));
      await tester.pump();
      expect(copied, [command, 'a\nb']);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Write and Edit copy the file and the diff as shown', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      const content = 'import os\n\ndef main():\n    pass\n';
      await opened(tester, 'Write', {
        'file_path': '/srv/a.py',
        'content': content,
      });
      await tester.tap(find.byTooltip('Copy code').first);
      await tester.pump();
      expect(copied, [content]);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Edit copies its diff with the - and + lines', (tester) async {
      final copied = _useFakeClipboard();
      await opened(tester, 'Edit', {
        'file_path': '/srv/n.conf',
        'old_string': 'listen 80;',
        'new_string': 'listen 8080;',
      });
      await tester.tap(find.byTooltip('Copy code').first);
      await tester.pump();
      expect(copied, ['- listen 80;\n+ listen 8080;']);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Bash: the command as a command, what it is for above it', (
      tester,
    ) async {
      await opened(tester, 'Bash', {
        'command': "grep -n 'error' app.log\ntail -n 5 app.log",
        'description': 'Look for errors in the log',
        'timeout': 60000,
      });
      noJson(tester);
      expect(
        shown("grep -n 'error' app.log\ntail -n 5 app.log"),
        findsOneWidget,
      );
      expect(shown('Look for errors in the log'), findsOneWidget);
      // What the drawing does not take is still there.
      expect(shown('timeout: 60000'), findsOneWidget);
    });

    testWidgets('Write: the path, then the file with its own newlines, '
        'coloured as the editor colours it', (tester) async {
      const content = 'import os\n\n\ndef main():\n    print("hi")\n';
      await opened(tester, 'Write', {
        'file_path': '/srv/app/tool.py',
        'content': content,
      });
      noJson(tester);
      expect(shown('/srv/app/tool.py'), findsOneWidget);
      final span = spanOf(tester, content);
      final colours = <Color?>{};
      span.visitChildren((child) {
        colours.add(child.style?.color);
        return true;
      });
      expect(colours.length, greaterThan(1));
    });

    testWidgets('Edit and MultiEdit: what went out in red and what came in '
        'in green, the editor\'s colours for a diff', (tester) async {
      await opened(tester, 'MultiEdit', {
        'file_path': '/srv/app/nginx.conf',
        'edits': [
          {'old_string': 'listen 80;', 'new_string': 'listen 8080;'},
          {
            'old_string': 'gzip off;',
            'new_string': 'gzip on;\ngzip_types text/css;',
          },
        ],
      });
      noJson(tester);
      expect(shown('/srv/app/nginx.conf'), findsOneWidget);
      const diff =
          '- listen 80;\n+ listen 8080;\n\n'
          '- gzip off;\n+ gzip on;\n+ gzip_types text/css;\n';
      final colourOf = <String, Color?>{};
      spanOf(tester, diff).visitChildren((child) {
        if (child case TextSpan(:final text?)) {
          colourOf[text] = child.style?.color;
        }
        return true;
      });
      final styles = codeColoursFor(Brightness.light);
      expect(colourOf['- listen 80;\n'], styles['deletion']!.color);
      expect(colourOf['+ listen 8080;\n'], styles['addition']!.color);
      expect(colourOf['+ gzip_types text/css;\n'], styles['addition']!.color);
    });

    testWidgets('Edit: one edit, and what else it said', (tester) async {
      await opened(tester, 'Edit', {
        'file_path': '/srv/app/a.txt',
        'old_string': 'one',
        'new_string': 'two',
        'replace_all': true,
      });
      noJson(tester);
      expect(shown('- one\n+ two\n'), findsOneWidget);
      expect(shown('replace_all: true'), findsOneWidget);
    });

    testWidgets('Read: the path, and the lines read', (tester) async {
      await opened(tester, 'Read', {
        'file_path': '/srv/app/main.go',
        'offset': 10,
        'limit': 50,
      });
      expect(shown('/srv/app/main.go · lines 10–59'), findsOneWidget);
      expect(find.textContaining('offset'), findsNothing);
    });

    testWidgets('Grep and Glob: the pattern on its own, where it looked '
        'after it', (tester) async {
      await opened(tester, 'Grep', {
        'pattern': r'TODO\(\w+\)',
        'path': '/srv/app',
        'glob': '*.dart',
      });
      noJson(tester);
      expect(shown(r'TODO\(\w+\)'), findsOneWidget);
      expect(shown('path: /srv/app\nglob: *.dart'), findsOneWidget);
    });

    testWidgets('TodoWrite: a checklist', (tester) async {
      await opened(tester, 'TodoWrite', {
        'todos': [
          {'content': 'Read the log', 'status': 'completed'},
          {'content': 'Fix the config', 'status': 'in_progress'},
          {'content': 'Reload nginx', 'status': 'pending'},
        ],
      });
      noJson(tester);
      expect(shown('Read the log'), findsOneWidget);
      expect(shown('Reload nginx'), findsOneWidget);
      expect(find.byIcon(Icons.check_box), findsOneWidget);
      expect(
        find.byIcon(Icons.indeterminate_check_box_outlined),
        findsOneWidget,
      );
      expect(find.byIcon(Icons.check_box_outline_blank), findsOneWidget);
    });

    testWidgets('a tool it does not know: its input a tree, text as it '
        'reads', (tester) async {
      await opened(tester, 'mcp__tracker__file_issue', {
        'title': 'Nightly is red',
        'body': 'Lint fails.\nSee the log.',
        'labels': ['ci'],
      }, titled: 'tracker · file_issue');
      noJson(tester);
      expect(node('title: Nightly is red'), findsOneWidget);
      expect(node('body: Lint fails.\nSee the log.'), findsOneWidget);
      expect(node('labels: Array(1)'), findsOneWidget);
    });

    testWidgets('an MCP tool is titled server · tool, with what it is about', (
      tester,
    ) async {
      await opened(tester, 'mcp__tracker__file_issue', {
        'title': 'Nightly is red',
      }, titled: 'tracker · file_issue');
      expect(find.text('tracker · file_issue'), findsOneWidget);
      expect(find.text('mcp__tracker__file_issue'), findsNothing);
      expect(find.text('Nightly is red'), findsOneWidget);
    });

    testWidgets('a SendMessage is titled → who: what, never as JSON', (
      tester,
    ) async {
      await opened(tester, 'SendMessage', {
        'to': 'macos double-click select',
        'summary': 'dblclick passed review',
        'message': 'All good. Merge it.',
      });
      expect(
        find.text('→ macos double-click select: dblclick passed review'),
        findsOneWidget,
      );
      expect(find.textContaining('{'), findsNothing);
    });

    testWidgets('a nested input opens and closes a node at a tap', (
      tester,
    ) async {
      await opened(tester, 'Mystery', {
        'meta': {
          'inner': {'deep': 'value'},
        },
      });
      expect(node('meta: Object(1)'), findsOneWidget);
      expect(node('deep: value'), findsNothing);
      await tester.tap(node('meta: Object(1)'));
      await tester.pump();
      await tester.tap(node('inner: Object(1)'));
      await tester.pump();
      expect(node('deep: value'), findsOneWidget);
      await tester.tap(node('meta: Object(1)'));
      await tester.pump();
      expect(node('deep: value'), findsNothing);
    });

    testWidgets('a long string is folded behind show more, and copies whole', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      final long = List.filled(50, 'abcdefghij').join();
      await opened(tester, 'Mystery', {'note': long});
      expect(node('note: ${long.substring(0, 200)}…'), findsOneWidget);
      await tester.tap(find.text('show more'));
      await tester.pump();
      expect(node('note: $long'), findsOneWidget);
      expect(find.text('show less'), findsOneWidget);
      await tester.tap(find.byTooltip('Copy code').first);
      await tester.pump();
      expect(jsonDecode(copied.single), {'note': long});
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('a JSON result of a tool with no renderer is a tree too', (
      tester,
    ) async {
      await opened(
        tester,
        'Mystery',
        {'q': 'x'},
        result: jsonEncode({
          'rows': [1, 2],
          'ok': true,
        }),
      );
      expect(node('rows: Array(2)'), findsOneWidget);
      expect(node('ok: true'), findsOneWidget);
    });

    testWidgets('an input nested far too deep still opens, and copies a '
        'note instead of throwing', (tester) async {
      final copied = _useFakeClipboard();
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      await tester.enterText(find.byType(TextField), 'go on');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      const depth = 400000;
      shell.rawLine(
        '{"type":"assistant","message":{"content":[{"type":"tool_use",'
        '"id":"toolu_1","name":"Mystery","input":{"deep":'
        '${'[' * depth}1${']' * depth}}}]}}',
      );
      shell.event({'type': 'result', 'subtype': 'success'});
      await tester.pump();
      await tester.pump();
      await tester.tap(find.text('Mystery'));
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.byTooltip('Copy code').first);
      await tester.pump();
      expect(copied.single, '(too deep to copy)');
      expect(tester.takeException(), isNull);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('shapes it did not expect throw nothing', (tester) async {
      await opened(tester, 'Mystery', {
        'a': null,
        'b': [
          1,
          {'c': []},
          null,
        ],
        'd': {},
        'e': 3.5,
        'f': {r'$oid': 'x'},
        'g': '',
      }, result: '{"cut off');
      expect(node('d: {}'), findsOneWidget);
      expect(find.text('{"cut off'), findsOneWidget);
    });

    testWidgets('a known tool of a shape it did not expect still shows '
        'everything, and throws nothing', (tester) async {
      await opened(tester, 'MultiEdit', {
        'file_path': 42,
        'edits': [
          {'old_string': 'a', 'new_string': 'b'},
          'not an edit',
        ],
      });
      expect(shownContaining('file_path: 42'), findsOneWidget);
      expect(shownContaining('"not an edit"'), findsOneWidget);
      expect(shownContaining('- a'), findsNothing);
    });

    testWidgets('a result that came back as a JSON string reads as its text', (
      tester,
    ) async {
      await opened(tester, 'Bash', {
        'command': 'cat notes',
      }, result: jsonEncode('first line\nsecond line'));
      expect(shown('first line\nsecond line'), findsOneWidget);
    });
  });

  testWidgets('the list has the finished sessions too, under their own '
      'heading, after the pinned and the running ones', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..listing =
          '${jsonEncode([
            _finished('aaaa0001', 'finished long ago', started: 100),
            {'pid': 1, 'id': 'bbbb0002', 'cwd': '/srv', 'kind': 'background', 'startedAt': 200, 'sessionId': 'bbbb0002-0000-4000-8000-000000000000', 'name': 'running', 'status': 'idle', 'state': 'done'},
            _finished('cccc0003', 'finished lately', started: 300),
            _finished('dddd0004', 'pinned and finished', started: 50),
          ])}'
          '\n--- pins\n["dddd0004"]\n';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);

    expect(shell.commands.first, contains('agents --json --all'));
    final order = [
      for (final text in tester.widgetList<Text>(
        find.descendant(of: find.byType(ListView), matching: find.byType(Text)),
      ))
        // The headings are termul's section labels, drawn in capitals.
        if (const {
          'PINNED',
          'RUNNING',
          'FINISHED (2)',
          'pinned and finished',
          'running',
          'finished lately',
          'finished long ago',
        }.contains(text.data))
          text.data,
    ];
    expect(order, [
      'PINNED',
      'pinned and finished',
      'RUNNING',
      'running',
      'FINISHED (2)',
      'finished lately',
      'finished long ago',
    ]);
    expect(find.textContaining('finished ·'), findsNWidgets(3));
  });

  testWidgets('the sidebar explains nothing: no word of copies, and no '
      'paragraph on what picking does', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()..listing = '[]';
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);

    expect(find.textContaining('copy'), findsNothing);
    expect(find.textContaining('nothing said here reaches it'), findsNothing);
    expect(find.textContaining('watched live'), findsNothing);
    expect(find.textContaining('what you send goes into it'), findsNothing);
    // Nor does the empty tab: its title and the way to the sessions only.
    expect(find.textContaining('It runs on the host'), findsNothing);
    expect(find.textContaining('What you send starts'), findsNothing);
  });

  testWidgets('New chat leaves the session being watched running, and the '
      'next message starts another', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
          'state': 'done',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);
    await tester.tap(find.text('the nightly build'));
    await _settlePickUp(tester);
    expect(find.text('It failed at the lint step.'), findsOneWidget);

    await tester.tap(find.bySemanticsLabel('New chat'));
    await _settlePickUp(tester);

    // A new one: nothing of the old on screen, and the box starts one.
    expect(find.text('It failed at the lint step.'), findsNothing);
    expect(
      tester.widget<TextField>(find.byType(TextField)).decoration!.hintText,
      'Start a new chat…',
    );
    // The old one was let go of, not stopped, and is still listed.
    expect(shell.commands.any((c) => c.contains(' stop ')), isFalse);
    expect(find.text('the nightly build'), findsOneWidget);
    final row = tester
        .widget<TuiChatSessionList>(find.byType(TuiChatSessionList))
        .sessions
        .singleWhere((session) => session.title == 'the nightly build');
    expect(row.selected, isFalse);
  });

  testWidgets('a session started at a terminal in no tmux pane is shown '
      'read-only, and says why', (tester) async {
    final shell = _Shell()
      ..history = _nightlyHistory
      ..listing = jsonEncode([
        {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'dev-e0');

    // Followed live, like any running session, and its turns drawn.
    expect(shell.commands.last, contains(' -f '));
    expect(find.text('It failed at the lint step.'), findsOneWidget);
    // Said to be read-only, why, and nowhere said to take what is sent.
    expect(
      find.textContaining(
        '“dev-e0”, read-only: it runs in a terminal outside '
        'tmux',
      ),
      findsOneWidget,
    );
    expect(find.textContaining('what you send'), findsNothing);
    // The box is shut; there is nothing to send.
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.enabled, isFalse);
    expect(
      field.decoration!.hintText,
      'Read-only: “dev-e0” cannot be typed into from here',
    );
    expect(
      tester
          .widget<IconButton>(find.widgetWithIcon(IconButton, Icons.send))
          .onPressed,
      isNull,
    );
    expect(shell.typed, isEmpty);
  });

  testWidgets('a session started at a terminal in a tmux pane takes what is '
      'sent, typed into that pane, and shows it sent once recorded', (
    tester,
  ) async {
    final shell = _Shell()
      ..history = _nightlyHistory
      ..pane = 'sshbox:pane %4\n'
      ..listing = jsonEncode([
        {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
      ]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());

    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await tester.pump();
    await _continue(tester, 'dev-e0');

    expect(find.textContaining('in tmux pane %4'), findsOneWidget);
    final field = tester.widget<TextField>(find.byType(TextField));
    expect(field.enabled, isTrue);
    expect(field.decoration!.hintText, 'Message “dev-e0”…');

    await tester.enterText(find.byType(TextField), 'and the lint?');
    await tester.pump();
    await tester.tap(find.widgetWithIcon(IconButton, Icons.send));
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();

    // Into the pane, on stdin; no attach, which it has no id for.
    expect(shell.paneTyped, ['and the lint?']);
    expect(shell.typed, isEmpty);
    expect(find.text('Sending…'), findsOneWidget);

    shell.adds({
      'type': 'user',
      'message': {'role': 'user', 'content': 'and the lint?'},
    });
    await tester.runAsync(
      () => Future<void>.delayed(const Duration(milliseconds: 100)),
    );
    await tester.pump();
    expect(find.text('Sending…'), findsNothing);
    expect(find.text('and the lint?'), findsOneWidget);
  });

  testWidgets('earlier turns go in above the first one showing, and what is '
      'on screen stays where it is', (tester) async {
    tester.view
      ..physicalSize = const Size(1280, 800)
      ..devicePixelRatio = 1;
    addTearDown(tester.view.reset);
    // More than the first read takes, and less than one earlier chunk.
    final lines = [
      for (var n = 0; n < 200; n++)
        jsonEncode({
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': 'turn $n'},
            ],
          },
          'pad': 'x' * 6000,
        }),
    ];
    final all = Uint8List.fromList(utf8.encode('${lines.join('\n')}\n'));
    // The first turn the first read has whole: the one after the line its
    // start falls in.
    final cut = all.length - ClaudeChat.historyLimit;
    var first = 0;
    for (var end = 0; end <= cut; first++) {
      end += utf8.encode(lines[first]).length + 1;
    }
    final shell = _Shell()
      ..transcript = all
      ..listing = jsonEncode([_finished('dddd0001', 'long one')]);
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    await tester.pumpWidget(
      MaterialApp(
        home: Scaffold(body: ChatPage(session: session)),
      ),
    );
    await _settlePickUp(tester);
    await tester.tap(find.text('long one'));
    await _settlePickUp(tester);

    // Up at the top of what the first read brought, the offer of more.
    final at = _conversationAt(tester);
    await _wheel(tester, -1e6);
    expect(find.text('turn ${first - 1}'), findsNothing);
    final y = tester.getTopLeft(find.text('turn $first')).dy;
    final pixels = at.pixels;

    await tester.tap(find.text('Load earlier turns'));
    await _settlePickUp(tester);

    // Nothing on screen moved; the earlier turns are above it, all the way
    // to the first, and there is nothing further back to offer.
    expect(tester.getTopLeft(find.text('turn $first')).dy, y);
    expect(at.pixels, pixels);
    expect(find.text('Load earlier turns'), findsNothing);
    expect(tester.getTopLeft(find.text('turn ${first - 1}')).dy, lessThan(y));
    await _wheel(tester, -1e6);
    expect(find.text('turn 0'), findsOneWidget);
  });

  group('where a session was left', () {
    /// A transcript long enough to scroll: [count] answers.
    String long(String word, int count) => _history([
      for (var n = 0; n < count; n++)
        {
          'type': 'assistant',
          'message': {
            'role': 'assistant',
            'content': [
              {'type': 'text', 'text': '$word $n'},
            ],
          },
        },
    ]);

    /// Two finished sessions to move between. Where one was left is kept
    /// for as long as the app runs, so each test has sessions of its own.
    Future<({_Shell shell, ScrollPosition Function() at})> twoSessions(
      WidgetTester tester,
      String ids,
    ) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([
          _finished('${ids}0001', 'first', started: 2),
          _finished('${ids}0002', 'second', started: 1),
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      // The conversation's list, not the sidebar's: the one with a
      // controller of its own.
      ScrollPosition at() => _conversationAt(tester);
      return (shell: shell, at: at);
    }

    Future<void> pick(
      WidgetTester tester,
      _Shell shell,
      String name,
      String history,
    ) async {
      shell.history = history;
      await tester.tap(find.text(name));
      await _settlePickUp(tester);
    }

    testWidgets('picked again, a session comes back where it was scrolled '
        'to', (tester) async {
      final (:shell, :at) = await twoSessions(tester, 'aaaa');
      await pick(tester, shell, 'first', long('first', 60));
      // Opened at its newest.
      expect(at().pixels, at().maxScrollExtent);

      at().jumpTo(400);
      await tester.pump();
      await pick(tester, shell, 'second', long('second', 60));
      expect(at().pixels, at().maxScrollExtent);

      await pick(tester, shell, 'first', long('first', 60));
      expect(at().pixels, 400);
      expect(at().maxScrollExtent - at().pixels, greaterThan(240));
    });

    testWidgets('scrolled up only a little, a session still comes back '
        'there', (tester) async {
      final (:shell, :at) = await twoSessions(tester, 'cccc');
      await pick(tester, shell, 'first', long('first', 60));
      // A few lines up from the newest, by a finger, as the user did: well
      // inside the distance at which new output is still followed.
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
      await tester.pumpAndSettle();
      final place = at().pixels;
      expect(at().maxScrollExtent - place, inInclusiveRange(60, 200));

      await pick(tester, shell, 'second', long('second', 60));
      await pick(tester, shell, 'first', long('first', 60));
      expect(at().pixels, place);
    });

    testWidgets('a session of long and short turns, read slowly, comes back '
        'to what was on screen', (tester) async {
      final (:shell, :at) = await twoSessions(tester, 'eeee');
      // Short turns first and long ones after: what a list can see of it
      // from its top says nothing of how long it really is.
      final mixed = _history([
        for (var n = 0; n < 60; n++)
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {
                  'type': 'text',
                  'text': n < 30
                      ? 'first $n'
                      : 'first $n\n\n${'a longer answer, ' * 60}\n\n'
                            '```\n${'code line\n' * 12}```',
                },
              ],
            },
          },
      ]);
      await pick(tester, shell, 'first', mixed);
      at().jumpTo(at().maxScrollExtent - 900);
      await tester.pump();
      final place = at().pixels;
      // What the reader was looking at, and where on the screen it was.
      final seen = [
        for (var n = 0; n < 60; n++)
          if (find.text('first $n').evaluate().isNotEmpty) n,
      ].first;
      final y = tester.getTopLeft(find.text('first $seen')).dy;

      // One-line turns, laid out where the long ones were.
      await pick(tester, shell, 'second', long('second', 60));
      // The host takes its time handing the transcript over.
      final arrives = Completer<void>();
      shell
        ..history = mixed
        ..historyArrives = arrives.future;
      await tester.tap(find.text('first'));
      for (var frame = 0; frame < 5; frame++) {
        await tester.pump(const Duration(milliseconds: 16));
      }
      arrives.complete();
      await _settlePickUp(tester);
      expect(at().pixels, moreOrLessEquals(place, epsilon: 1));
      expect(tester.getTopLeft(find.text('first $seen')).dy, y);
    });

    testWidgets('closed and opened again, the tab comes back to where a '
        'session was left', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([_finished('ffff0001', 'first')])
        ..history = long('first', 60);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      Future<void> openTab() async {
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ChatPage(session: session)),
          ),
        );
        await _settlePickUp(tester);
        await tester.tap(find.text('first'));
        await _settlePickUp(tester);
      }

      await openTab();
      await tester.drag(find.byType(CustomScrollView), const Offset(0, 120));
      await tester.pumpAndSettle();
      final place = _conversationAt(tester).pixels;
      expect(_conversationAt(tester).maxScrollExtent - place, greaterThan(2));

      // The tab's ✕: the page goes, and the session lets its chat go.
      await tester.pumpWidget(const MaterialApp(home: SizedBox()));
      session.closeChat();
      await openTab();
      expect(_conversationAt(tester).pixels, place);
    });

    testWidgets('one left at its bottom comes back at its bottom', (
      tester,
    ) async {
      final (:shell, :at) = await twoSessions(tester, 'bbbb');
      await pick(tester, shell, 'first', long('first', 60));
      await pick(tester, shell, 'second', long('second', 60));
      at().jumpTo(300);
      await tester.pump();

      // Grown meanwhile, as a running session does: still its bottom.
      await pick(tester, shell, 'first', long('first', 90));
      expect(at().pixels, at().maxScrollExtent);
      expect(find.text('first 89'), findsOneWidget);
    });
  });

  group('a mermaid fence in a reply', () {
    Future<void> pumpAnswer(WidgetTester tester, String markdown) async {
      WebViewPlatform.instance = FakeWebViewPlatform();
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Diagrams')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': markdown},
              ],
            },
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Diagrams');
    }

    testWidgets('is drawn as a diagram with its source copyable, and other '
        'code stays code', (tester) async {
      final copied = _useFakeClipboard();
      await pumpAnswer(
        tester,
        'Here:\n\n```mermaid\ngraph TD\n  A --> B\n```\n\n'
        '```sh\necho hello\n```\n',
      );

      expect(
        tester.widget<MermaidBlock>(find.byType(MermaidBlock)).source,
        'graph TD\n  A --> B\n',
      );
      expect(find.textContaining('A --> B'), findsNothing);
      expect(find.textContaining('echo hello'), findsOneWidget);

      await tester.tap(find.byTooltip('Copy diagram source'));
      await tester.pumpAndSettle();
      expect(copied, ['graph TD\n  A --> B\n']);
    });

    testWidgets('one not closed yet stays code', (tester) async {
      await pumpAnswer(tester, 'Drawing:\n\n```mermaid\ngraph TD\n  A --> B');

      expect(find.byType(MermaidBlock), findsNothing);
      expect(find.textContaining('A --> B'), findsOneWidget);
    });
  });

  group('code in a reply', () {
    final wide = [for (var i = 0; i < 40; i++) 'word_$i'].join(' ');
    const inline = 'inline_code()';

    Future<void> pump(WidgetTester tester, String md) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Sel')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': md},
              ],
            },
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Sel');
    }

    RenderParagraph paragraph(WidgetTester tester, String containing) =>
        tester.renderObject<RenderParagraph>(
          find.textContaining(containing, findRichText: true).first,
        );

    /// Global ends of [word] in [para]'s text.
    (Offset, Offset) ends(RenderParagraph para, String word) {
      final at = para.text.toPlainText().indexOf(word);
      final boxes = para.getBoxesForSelection(
        TextSelection(baseOffset: at, extentOffset: at + word.length),
      );
      return (
        para.localToGlobal(boxes.first.toRect().centerLeft) +
            const Offset(1, 0),
        para.localToGlobal(boxes.last.toRect().centerRight) -
            const Offset(1, 0),
      );
    }

    Future<void> dragAndCopy(
      WidgetTester tester,
      Offset from,
      Offset to,
    ) async {
      final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await g.moveTo(to);
      await tester.pump();
      await g.up();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    testWidgets('desktop: a drag over inline code, the box focused, then '
        'Ctrl+C copies just it', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'Words and `$inline` here.');
      await tester.tap(find.byType(TextField));
      await tester.pump();
      final (a, b) = ends(paragraph(tester, inline), inline);
      await dragAndCopy(tester, a, b);
      expect(copied, [inline]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('desktop: a drag over a fenced block copies its lines, no '
        'fence and no language', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, '```sh\necho one\necho two\n```\n');
      await tester.tap(find.byType(TextField));
      await tester.pump();
      final para = paragraph(tester, 'echo one');
      final (a, _) = ends(para, 'echo one');
      final (_, b) = ends(para, 'echo two');
      await dragAndCopy(tester, a, b);
      expect(copied, ['echo one\necho two']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Android: a long press on inline code then the toolbar\'s '
        'Copy copies it', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'Words and `$inline` here.');
      final (a, b) = ends(paragraph(tester, inline), inline);
      await tester.longPressAt(Offset.lerp(a, b, 0.5)!);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Copy'));
      await tester.pump();
      // A long press takes the word under it, as everywhere on Android.
      expect(copied, ['inline_code']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('a block with a line wider than the chat wraps: nothing '
        'scrolls sideways, nothing overflows, and every way of copying '
        'gives the line unbroken', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, '```\n$wide\n```\n');
      expect(tester.takeException(), isNull);
      final sideways = find.byWidgetPredicate(
        (w) =>
            w is SingleChildScrollView && w.scrollDirection == Axis.horizontal,
      );
      expect(sideways, findsNothing);
      final para = paragraph(tester, 'word_0');
      expect(para.size.width, lessThan(tester.view.physicalSize.width));
      expect(para.size.height, greaterThan(para.text.style!.fontSize! * 2));

      // The button, clicked with a mouse.
      final click = await tester.startGesture(
        tester.getCenter(find.byTooltip('Copy code')),
        kind: PointerDeviceKind.mouse,
      );
      await click.up();
      await tester.pump();
      expect(copied, [wide]);

      // A drag across all of it, then Ctrl+C.
      copied.clear();
      final r = para.localToGlobal(Offset.zero) & para.size;
      await dragAndCopy(
        tester,
        r.topLeft + const Offset(1, 1),
        r.bottomRight - const Offset(1, 1),
      );
      expect(copied, [wide]);
      await tester.pump(const Duration(seconds: 2));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('a table in a reply', () {
    const table =
        'Before the table.\n\n'
        '| Name | Note |\n| --- | --- |\n'
        '| alpha | first `code_one()` cell |\n'
        '| beta | second row |\n\n'
        'After the table.\n';

    Future<void> pump(WidgetTester tester, String md) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Sel')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': md},
              ],
            },
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Sel');
    }

    (Offset, Offset) ends(WidgetTester tester, String word, {String? within}) {
      final para = tester.renderObject<RenderParagraph>(
        find.textContaining(within ?? word, findRichText: true).first,
      );
      final from = para.text.toPlainText().indexOf(word);
      final boxes = para.getBoxesForSelection(
        TextSelection(baseOffset: from, extentOffset: from + word.length),
      );
      return (
        para.localToGlobal(boxes.first.toRect().centerLeft) +
            const Offset(1, 0),
        para.localToGlobal(boxes.last.toRect().centerRight) -
            const Offset(1, 0),
      );
    }

    Future<void> dragThenCopy(
      WidgetTester tester,
      Offset from,
      Offset to,
    ) async {
      final g = await tester.startGesture(from, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await g.moveTo(Offset.lerp(from, to, 0.5)!);
      await g.moveTo(to);
      await tester.pump();
      await g.up();
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
    }

    testWidgets('a drag within one cell copies what it covers', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, b) = ends(tester, 'second row');
      await dragThenCopy(tester, a, b);
      expect(copied, ['second row']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a drag within a cell holding inline code copies it', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, b) = ends(tester, 'code_one()');
      await dragThenCopy(tester, a, b);
      expect(copied, ['code_one()']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a drag from the text before the table to the text after '
        'copies the cells between, in reading order', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, _) = ends(tester, 'Before');
      final (_, b) = ends(tester, 'After the table.');
      await dragThenCopy(tester, a, b);
      expect(copied, hasLength(1));
      final text = copied.single;
      for (final part in [
        'Before the table.',
        'Name',
        'Note',
        'alpha',
        'code_one()',
        'beta',
        'second row',
        'After the table.',
      ]) {
        expect(text, contains(part));
      }
      expect(text.indexOf('alpha'), lessThan(text.indexOf('beta')));
      expect(text.indexOf('first'), lessThan(text.indexOf('second row')));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    final wide =
        '| ${[for (var i = 0; i < 8; i++) 'Column$i'].join(' | ')} |\n'
        '| ${List.filled(8, '---').join(' | ')} |\n'
        '| ${[for (var i = 0; i < 8; i++) 'cell_$i has quite a lot of words in it'].join(' | ')} |\n';

    testWidgets('a wide table, scrolling sideways, still copies a drag in '
        'a cell', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'Intro.\n\n$wide');
      final (a, b) = ends(tester, 'cell_0');
      await dragThenCopy(tester, a, b);
      expect(copied, ['cell_0']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a wide table: a long press in a cell then Copy', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'Intro.\n\n$wide');
      final (a, b) = ends(tester, 'cell_0');
      await tester.longPressAt(Offset.lerp(a, b, 0.5)!);
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copied, ['cell_0']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('a double-click on a word in a cell, then Ctrl+C', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, b) = ends(tester, 'second');
      final at = Offset.lerp(a, b, 0.5)!;
      await tester.tapAt(at, kind: PointerDeviceKind.mouse);
      await tester.pump(const Duration(milliseconds: 50));
      await tester.tapAt(at, kind: PointerDeviceKind.mouse);
      await tester.pump();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pump();
      expect(copied, ['second']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a drag down a column from one cell to the next copies both, '
        'one after the other', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, _) = ends(tester, 'alpha');
      final (_, b) = ends(tester, 'beta');
      await dragThenCopy(tester, a, b);
      expect(copied, hasLength(1));
      expect(copied.single, contains('alpha'));
      expect(copied.single, contains('beta'));
      expect(
        copied.single.indexOf('alpha'),
        lessThan(copied.single.indexOf('beta')),
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('cells copy apart: a tab between the cells of a row and a '
        'newline between rows', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, _) = ends(tester, 'Name');
      final (_, b) = ends(tester, 'second row');
      await dragThenCopy(tester, a, b);
      expect(
        copied.single,
        'Name\tNote\nalpha\tfirst code_one() cell\nbeta\tsecond row',
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('two paragraphs copy with a newline between them', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'First paragraph.\n\nSecond paragraph.\n');
      final (a, _) = ends(tester, 'First');
      final (_, b) = ends(tester, 'Second paragraph.');
      await dragThenCopy(tester, a, b);
      expect(copied.single, 'First paragraph.\nSecond paragraph.');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a list copies a line per item', (tester) async {
      final copied = _useFakeClipboard();
      await pump(tester, '- one\n- two\n- three\n');
      final (a, _) = ends(tester, 'one');
      final (_, b) = ends(tester, 'three');
      await dragThenCopy(tester, a, b);
      expect(copied.single.split('\n').map((l) => l.trim()).toList(), [
        'one',
        '• two',
        '• three',
      ]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('part of one paragraph copies with no separator added', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, 'Alpha beta gamma.\n\nOther.\n');
      final (a, b) = ends(tester, 'beta gamma');
      await dragThenCopy(tester, a, b);
      expect(copied, ['beta gamma']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Android: a long press in a cell then Copy copies the word', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      await pump(tester, table);
      final (a, b) = ends(tester, 'second row');
      await tester.longPressAt(a + const Offset(6, 0));
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.text('Copy'));
      await tester.pump();
      expect(copied, ['second']);
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));
  });

  group('code in a reply, in the real shell', () {
    const inline = 'inline_code()';

    /// The app's TabsShell holding a terminal tab and its chat, the chat
    /// shown, a finished session picked and [md] its last answer.
    Future<_Shell> pumpApp(WidgetTester tester, String md) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Sel')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': md},
              ],
            },
          },
        ]);
      final manager = SessionManager();
      addTearDown(manager.closeAll);
      final session = manager.open(_host, transport: (_, _) => shell);
      await session.connect(secrets: _NoSecrets());
      manager.openChat(session.id);
      await tester.pumpWidget(
        MaterialApp(
          home: TabsShell(
            repository: HostRepository(_NoSecrets()),
            secrets: _NoSecrets(),
            sessions: manager,
            onOpenHost: (_) async {},
          ),
        ),
      );
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      // pumpAndSettle never settles under the shell, which animates.
      Future<void> frames() async {
        for (var i = 0; i < 6; i++) {
          await tester.pump(const Duration(milliseconds: 100));
        }
      }

      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await frames();
      await tester.tap(find.text('Sel'));
      await frames();
      return shell;
    }

    (Offset, Offset) ends(WidgetTester tester, String word) {
      final para = tester.renderObject<RenderParagraph>(
        find.textContaining(word, findRichText: true).first,
      );
      final at = para.text.toPlainText().indexOf(word);
      final boxes = para.getBoxesForSelection(
        TextSelection(baseOffset: at, extentOffset: at + word.length),
      );
      return (
        para.localToGlobal(boxes.first.toRect().centerLeft) +
            const Offset(1, 0),
        para.localToGlobal(boxes.last.toRect().centerRight) -
            const Offset(1, 0),
      );
    }

    Future<void> dragThenCopy(
      WidgetTester tester,
      (Offset, Offset) span, {
      required LogicalKeyboardKey chord,
    }) async {
      final g = await tester.startGesture(
        span.$1,
        kind: PointerDeviceKind.mouse,
      );
      await tester.pump();
      await g.moveTo(span.$2);
      await tester.pump();
      await g.up();
      await tester.pump();
      await tester.sendKeyDownEvent(chord);
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
      await tester.sendKeyUpEvent(chord);
      await tester.pump();
    }

    testWidgets('inline code in the user\'s own bubble copies', (tester) async {
      final copied = _useFakeClipboard();
      await pumpApp(tester, 'ok');
      await tester.enterText(find.byType(TextField), 'try `mine_code()` now');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 300));
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await dragThenCopy(
        tester,
        ends(tester, 'mine_code()'),
        chord: LogicalKeyboardKey.controlLeft,
      );
      expect(copied, ['mine_code()']);
    });

    for (final (platform, chord) in [
      (TargetPlatform.linux, LogicalKeyboardKey.controlLeft),
      (TargetPlatform.macOS, LogicalKeyboardKey.metaLeft),
    ]) {
      testWidgets('inline code in a finished reply copies on $platform', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        final copied = _useFakeClipboard();
        await pumpApp(tester, 'Words and `$inline` here.');
        await tester.tap(find.byType(TextField));
        await tester.pump();
        await dragThenCopy(tester, ends(tester, inline), chord: chord);
        debugDefaultTargetPlatformOverride = null;
        expect(copied, [inline]);
      });

      testWidgets('inline code in a reply being written copies on $platform', (
        tester,
      ) async {
        debugDefaultTargetPlatformOverride = platform;
        final copied = _useFakeClipboard();
        final shell = await pumpApp(tester, 'Words and `$inline` here.');
        await tester.enterText(find.byType(TextField), 'go on');
        await tester.pump();
        await tester.tap(find.byIcon(Icons.send));
        await tester.pump();
        shell.event({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'text', 'text': 'Now a `second_code()` while it goes'},
            ],
          },
        });
        await tester.pump();
        await tester.tap(find.byType(TextField));
        await tester.pump();
        final span = ends(tester, inline);
        final g = await tester.startGesture(
          span.$1,
          kind: PointerDeviceKind.mouse,
        );
        await g.moveTo(span.$2);
        await g.up();
        await tester.pump();
        shell.event({
          'type': 'assistant',
          'message': {
            'content': [
              {'type': 'text', 'text': ' and more words'},
            ],
          },
        });
        await tester.pump();
        await tester.sendKeyDownEvent(chord);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(chord);
        await tester.pump();
        debugDefaultTargetPlatformOverride = null;
        expect(copied, [inline]);
      });
    }
  });

  group('a link in a reply', () {
    const ticket = 'https://edot.youtrack.cloud/issue/COR-6025';

    /// A finished session whose answer is [markdown], picked in the chat.
    /// Returns what went to a web tab beside the shell and what went to the
    /// phone, to its browser or any other app.
    Future<({List<Uri> inTab, List<String> launched})> pumpAnswer(
      WidgetTester tester,
      String markdown,
    ) async {
      final launcher = _Launcher();
      UrlLauncherPlatform.instance = launcher;
      final inTab = <Uri>[];
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Ticket triage')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': markdown},
              ],
            },
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());

      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatPage(session: session, onOpenWeb: inTab.add),
          ),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Ticket triage');
      return (inTab: inTab, launched: launcher.opened);
    }

    /// Lets a tap's toast show without waiting it out, which settling would.
    Future<void> showToast(WidgetTester tester) async {
      await tester.pump();
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 600));
    }

    /// Presses Copy on the toast a refused link left, and waits it out.
    Future<void> copyFromToast(WidgetTester tester) async {
      await showToast(tester);
      await tester.tap(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.text('COPY'),
        ),
      );
      await tester.pumpAndSettle();
    }

    testWidgets('opens in a web tab beside the shell on a phone', (
      tester,
    ) async {
      final (:inTab, :launched) = await pumpAnswer(
        tester,
        'Filed as [COR-6025]($ticket).',
      );

      await tester.tapOnText(find.textRange.ofSubstring('COR-6025'));
      await tester.pumpAndSettle();

      expect(inTab, [Uri.parse(ticket)]);
      expect(launched, isEmpty);
    });

    testWidgets('goes to the machine\'s own browser on a desktop', (
      tester,
    ) async {
      final (:inTab, :launched) = await pumpAnswer(
        tester,
        'Filed as [COR-6025]($ticket).',
      );

      await tester.tapOnText(find.textRange.ofSubstring('COR-6025'));
      await tester.pumpAndSettle();

      expect(inTab, isEmpty);
      expect(launched, [ticket]);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('that is not a web address is launched nowhere', (
      tester,
    ) async {
      final copied = _useFakeClipboard();
      final (:inTab, :launched) = await pumpAnswer(
        tester,
        'Try [this](javascript:alert(1)) or [that](sshbox://open).',
      );

      await tester.tapOnText(find.textRange.ofSubstring('this'));
      // Nothing copied until asked: openUrl refuses a web page's own
      // navigation the same way, and a page must not fill the clipboard.
      await showToast(tester);
      expect(copied, isEmpty);
      await copyFromToast(tester);
      await tester.tapOnText(find.textRange.ofSubstring('that'));
      await copyFromToast(tester);

      // Neither to a tab nor to the phone, where a scheme is whatever app
      // answers to it — this one's own among them.
      expect(inTab, isEmpty);
      expect(launched, isEmpty);
      // Tapped all the same, rather than missed.
      expect(copied, ['javascript:alert(1)', 'sshbox://open']);
    });

    testWidgets('that is not opened has its address copied, which its label '
        'hides', (tester) async {
      final copied = _useFakeClipboard();
      await pumpAnswer(
        tester,
        'Fixed in [the chat page](lib/src/ui/chat_page.dart) and '
        '[here](javascript:alert(1)).',
      );

      await tester.tapOnText(find.textRange.ofSubstring('the chat page'));
      await showToast(tester);
      expect(copied, ['lib/src/ui/chat_page.dart']);
      expect(
        find.descendant(
          of: find.byType(TuiToastCard),
          matching: find.textContaining('lib/src/ui/chat_page.dart'),
        ),
        findsOneWidget,
      );

      await tester.pumpAndSettle();
      await tester.tapOnText(find.textRange.ofSubstring('here'));
      await copyFromToast(tester);
      expect(copied.last, 'javascript:alert(1)');
    });
  });

  group('what the user types', () {
    /// A finished session continued here, [typed] sent into it. Returns the
    /// host, what went to a web tab and what went to the phone.
    Future<({_Shell shell, List<Uri> inTab, List<String> launched})> send(
      WidgetTester tester,
      String typed,
    ) async {
      final launcher = _Launcher();
      UrlLauncherPlatform.instance = launcher;
      final inTab = <Uri>[];
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Notes')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ChatPage(session: session, onOpenWeb: inTab.add),
          ),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Notes');
      await tester.enterText(find.byType(TextField), typed);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      await tester.pump();
      return (shell: shell, inTab: inTab, launched: launcher.opened);
    }

    /// Every span drawn in the bubble, as (text, style).
    List<(String, TextStyle?)> bubbleSpans(WidgetTester tester) {
      final out = <(String, TextStyle?)>[];
      for (final text in tester.widgetList<RichText>(
        find.descendant(
          of: find.byType(TuiChatBubble),
          matching: find.byType(RichText),
        ),
      )) {
        text.text.visitChildren((span) {
          if (span is TextSpan && span.text != null) {
            out.add((span.text!, span.style));
          }
          return true;
        });
      }
      return out;
    }

    const typed =
        'Run **this** and see [the ticket](https://example.com/t/1):\n'
        '\n'
        '```sh\n'
        'make test\n'
        '```';

    testWidgets('goes to Claude byte for byte as typed', (tester) async {
      final (:shell, inTab: _, launched: _) = await send(tester, typed);
      final sent = jsonDecode(shell.written.single.trim()) as Map;
      expect(((sent['message'] as Map)['content'] as List).single, {
        'type': 'text',
        'text': typed,
      });
    });

    testWidgets('is drawn in its bubble as Markdown: bold, a code block with '
        'its copy button, and a link', (tester) async {
      await send(tester, typed);
      final spans = bubbleSpans(tester);

      expect(
        spans.singleWhere((s) => s.$1 == 'this').$2!.fontWeight,
        FontWeight.bold,
      );
      // No markers left on screen: drawn, not shown as source.
      expect(spans.any((s) => s.$1.contains('**')), isFalse);
      expect(spans.any((s) => s.$1.contains('```')), isFalse);
      expect(spans.any((s) => s.$1.contains('make test')), isTrue);
      expect(
        find.descendant(
          of: find.byType(TuiChatBubble),
          matching: find.byTooltip('Copy code'),
        ),
        findsOneWidget,
      );
      expect(
        spans.singleWhere((s) => s.$1 == 'the ticket').$2!.decoration,
        TextDecoration.underline,
      );
    });

    testWidgets('a link in it goes through the same allowlist as a reply\'s', (
      tester,
    ) async {
      final (:shell, :inTab, :launched) = await send(
        tester,
        'see [the ticket](https://example.com/t/1) or [refused](javascript:x)',
      );
      // The turn over, so nothing is left spinning to settle.
      shell.event({'type': 'result', 'subtype': 'success'});
      await tester.pump();
      await tester.tapOnText(find.textRange.ofSubstring('the ticket'));
      await tester.pumpAndSettle();
      expect(inTab, [Uri.parse('https://example.com/t/1')]);

      await tester.tapOnText(find.textRange.ofSubstring('refused'));
      await tester.pumpAndSettle();
      expect(inTab, hasLength(1));
      expect(launched, isEmpty);
    });

    group('a key typed while the box has no focus', () {
      Future<TextField> pumpChat(WidgetTester tester) async {
        final shell = _Shell()
          ..listing = jsonEncode([_finished('cf58d27a', 'Notes')]);
        final session = LiveSession(host: _host, transport: (_, _) => shell);
        addTearDown(session.dispose);
        await session.connect(secrets: _NoSecrets());
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ChatPage(session: session)),
          ),
        );
        await tester.pump();
        await _continue(tester, 'Notes');
        return tester.widget<TextField>(find.byType(TextField));
      }

      testWidgets('moves the focus to the box and lands there once', (
        tester,
      ) async {
        final box = await pumpChat(tester);
        expect(box.focusNode!.hasFocus, isFalse);

        await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
        await tester.pump();

        expect(box.focusNode!.hasFocus, isTrue);
        expect(box.controller!.text, 'h');
        expect(
          box.controller!.selection,
          const TextSelection.collapsed(offset: 1),
        );
      });

      testWidgets('leaves shortcuts, Tab, Escape and the F-keys alone', (
        tester,
      ) async {
        final box = await pumpChat(tester);

        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyC);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        for (final key in [LogicalKeyboardKey.escape, LogicalKeyboardKey.f5]) {
          await tester.sendKeyEvent(key);
        }
        await tester.pump();

        expect(box.focusNode!.hasFocus, isFalse);
        expect(box.controller!.text, isEmpty);

        // Tab is the focus traversal's, not a character: with the box now the
        // first thing in the composer it may land there, and types nothing.
        await tester.sendKeyEvent(LogicalKeyboardKey.tab);
        await tester.pump();
        expect(box.controller!.text, isEmpty);
      });

      testWidgets('leaves Space to a focused button, which it presses', (
        tester,
      ) async {
        final box = await pumpChat(tester);
        Focus.of(tester.element(_menuGlyph)).requestFocus();
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.space);
        await tester.pump();

        expect(box.focusNode!.hasFocus, isFalse);
        expect(box.controller!.text, isEmpty);
      });

      testWidgets('leaves its keys to an open drawer', (tester) async {
        final box = await pumpChat(tester);
        await tester.tap(find.byTooltip('Chat settings'));
        await tester.pumpAndSettle();
        await tester.tap(find.text('Sessions on this host').last);
        await tester.pumpAndSettle();

        await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
        await tester.pump();

        expect(box.focusNode!.hasFocus, isFalse);
        expect(box.controller!.text, isEmpty);
      });

      testWidgets('leaves another text field its keys', (tester) async {
        final box = await pumpChat(tester);
        final other = FocusNode();
        addTearDown(other.dispose);
        // A dialog's field, over the chat.
        unawaited(
          showDialog<void>(
            context: tester.element(find.byType(ChatPage)),
            builder: (_) =>
                Dialog(child: TextField(focusNode: other, autofocus: true)),
          ),
        );
        await tester.pumpAndSettle();
        expect(other.hasFocus, isTrue);

        await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
        await tester.pump();

        expect(other.hasFocus, isTrue);
        expect(box.controller!.text, isEmpty);
      });
    });

    group('the keyboard sends', () {
      Future<_Shell> typed(WidgetTester tester, String text) async {
        final shell = _Shell()
          ..listing = jsonEncode([_finished('cf58d27a', 'Notes')]);
        final session = LiveSession(host: _host, transport: (_, _) => shell);
        addTearDown(session.dispose);
        await session.connect(secrets: _NoSecrets());
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ChatPage(session: session)),
          ),
        );
        await tester.pump();
        await _continue(tester, 'Notes');
        await tester.enterText(find.byType(TextField), text);
        await tester.pump();
        return shell;
      }

      Future<void> chord(
        WidgetTester tester,
        LogicalKeyboardKey modifier,
      ) async {
        await tester.sendKeyDownEvent(modifier);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(modifier);
        await tester.pump();
      }

      String box(WidgetTester tester) =>
          tester.widget<TextField>(find.byType(TextField)).controller!.text;

      testWidgets('by default with Ctrl+Enter, a plain Enter sending nothing', (
        tester,
      ) async {
        final shell = await typed(tester, 'hello');
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(shell.written, isEmpty);

        await chord(tester, LogicalKeyboardKey.controlLeft);
        expect(shell.written, hasLength(1));
        expect(box(tester), isEmpty);
      });

      testWidgets('with ⌘+Enter on a Mac', (tester) async {
        final shell = await typed(tester, 'hello');
        await chord(tester, LogicalKeyboardKey.controlLeft);
        expect(shell.written, isEmpty);
        await chord(tester, LogicalKeyboardKey.metaLeft);
        expect(shell.written, hasLength(1));
      }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

      testWidgets('with Enter when Settings says so, Shift+Enter making a new '
          'line and the chord still sending', (tester) async {
        chatEnterSends.value = true;
        addTearDown(() => chatEnterSends.value = false);
        final shell = await typed(tester, 'one');

        await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
        await tester.pump();
        expect(shell.written, isEmpty);
        expect(box(tester), 'one\n');
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'one\ntwo',
            selection: TextSelection.collapsed(offset: 7),
          ),
        );
        await tester.pump();

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(shell.written, hasLength(1));
        expect(
          (((jsonDecode(shell.written.single.trim()) as Map)['message']
                      as Map)['content']
                  as List)
              .single['text'],
          'one\ntwo',
        );
      });

      testWidgets('not while the list of commands is open: Enter picks, and '
          'only the chord sends', (tester) async {
        chatEnterSends.value = true;
        addTearDown(() => chatEnterSends.value = false);
        final shell = await typed(tester, '/com');
        await tester.pump();
        expect(find.text('/compact'), findsOneWidget);

        // Enter picks the command rather than sending a half-typed /com.
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(shell.written, isEmpty);
        expect(box(tester), '/compact ');
        expect(find.text('/compact'), findsNothing);

        // Gboard's own send action, the list open again, sends nothing, even
        // with a whole command in the box.
        await tester.enterText(find.byType(TextField), '/compact');
        await tester.pump();
        expect(find.text('/compact'), findsWidgets);
        await tester.testTextInput.receiveAction(TextInputAction.send);
        await tester.pump();
        expect(shell.written, isEmpty);

        // The chord sends what is in the box, list open or not.
        await tester.enterText(find.byType(TextField), '/compact');
        await tester.pump();
        expect(find.text('/compact'), findsWidgets);
        await chord(tester, LogicalKeyboardKey.controlLeft);
        expect(shell.written, hasLength(1));
        expect(
          (((jsonDecode(shell.written.single.trim()) as Map)['message']
                      as Map)['content']
                  as List)
              .single['text'],
          '/compact',
        );
      });

      testWidgets('a list with nothing to pick leaves Enter to the box, so a '
          'command no one knows is refused there', (tester) async {
        chatEnterSends.value = true;
        addTearDown(() => chatEnterSends.value = false);
        final shell = await typed(tester, '/xyz');
        await tester.pump();
        expect(
          find.text('No command chat can run starts with /xyz'),
          findsOneWidget,
        );

        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.pump();
        expect(shell.written, isEmpty);
        expect(find.textContaining('run it in the terminal'), findsOneWidget);
        await tester.pump(const Duration(seconds: 6));
      });

      testWidgets('never with an IME\'s Enter, which confirms what it is '
          'composing', (tester) async {
        chatEnterSends.value = true;
        addTearDown(() => chatEnterSends.value = false);
        final shell = await typed(tester, 'nihao');
        tester.testTextInput.updateEditingValue(
          const TextEditingValue(
            text: 'nihao',
            selection: TextSelection.collapsed(offset: 5),
            composing: TextRange(start: 0, end: 5),
          ),
        );
        await tester.pump();
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await chord(tester, LogicalKeyboardKey.controlLeft);
        expect(shell.written, isEmpty);
      });
    });

    testWidgets('on a desktop the box has the focus once the chat is shown', (
      tester,
    ) async {
      final shell = _Shell();
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('a mermaid fence in it is drawn as a diagram, as in a reply', (
      tester,
    ) async {
      WebViewPlatform.instance = FakeWebViewPlatform();
      await send(tester, 'Like this:\n\n```mermaid\ngraph TD\n  A --> B\n```');

      final diagram = find.descendant(
        of: find.byType(TuiChatBubble),
        matching: find.byType(MermaidBlock),
      );
      expect(
        tester.widget<MermaidBlock>(diagram).source,
        'graph TD\n  A --> B\n',
      );
    });

    testWidgets('stray stars and underscores read as written', (tester) async {
      await send(tester, '2 * 3 * 4 is snake_case_name');
      expect(find.text('2 * 3 * 4 is snake_case_name'), findsOneWidget);
    });
  });

  group('the line under a turn in flight', () {
    const sessionId = '81badf4a-7e9f-4f01-b098-6968dbe5f070';
    Map<String, Object?> row({String? waitingFor}) => {
      'pid': 4079548,
      'id': '81badf4a',
      'cwd': '/srv/app',
      'kind': 'background',
      'sessionId': sessionId,
      'name': 'the nightly build',
      'status': waitingFor == null ? 'busy' : 'waiting',
      'state': waitingFor == null ? 'working' : 'blocked',
      'waitingFor': ?waitingFor,
    };

    Future<_Shell> watching(WidgetTester tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([row()]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await _settlePickUp(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      return shell;
    }

    String line(WidgetTester tester) =>
        tester.widgetList<Text>(find.textContaining('Working…')).single.data!;

    testWidgets('ticks its seconds here, counts tokens, names the tool, and '
        'goes when the turn ends', (tester) async {
      final shell = await watching(tester);
      // Between turns: nothing.
      expect(find.textContaining('Working…'), findsNothing);

      // The clock the line reads is this test's own, moved by hand, so no
      // second of real time or of a loaded machine reaches what is asserted.
      var now = DateTime.utc(2026, 10, 1, 12, 0, 10);
      final real = chatNow;
      chatNow = () => now;
      addTearDown(() => chatNow = real);

      // A turn typed at the terminal 3 s ago by the host's clock.
      shell.adds({
        'type': 'user',
        'timestamp': now.subtract(const Duration(seconds: 3)).toIso8601String(),
        'message': {'role': 'user', 'content': 'run the tests'},
      });
      shell.adds({
        'type': 'assistant',
        'message': {
          'id': 'msg_1',
          'stop_reason': 'tool_use',
          'usage': {'output_tokens': 1400},
          'content': [
            {
              'type': 'tool_use',
              'id': 'toolu_1',
              'name': 'Bash',
              'input': {'command': 'npm test'},
            },
          ],
        },
      });
      await _settlePickUp(tester);
      expect(line(tester), 'Working… (3s · ↓ 1.4k tokens) · Bash: npm test');

      // A second later by that clock, with nothing from the host: the same
      // line, a second on, and the host not asked again.
      final before = shell.commands.length;
      now = now.add(const Duration(seconds: 1));
      await tester.pump(const Duration(seconds: 1));
      expect(line(tester), 'Working… (4s · ↓ 1.4k tokens) · Bash: npm test');
      expect(
        shell.commands
            .skip(before)
            .where((command) => command.contains('agents --json')),
        isEmpty,
      );

      // Five seconds on, it is asked once.
      now = now.add(const Duration(seconds: 5));
      await tester.pump(const Duration(seconds: 1));
      expect(
        shell.commands
            .skip(before)
            .where((command) => command.contains('agents --json')),
        hasLength(1),
      );

      shell.adds({
        'type': 'system',
        'subtype': 'turn_duration',
        'durationMs': 5000,
      });
      await _settlePickUp(tester);
      expect(find.textContaining('Working…'), findsNothing);
    });

    testWidgets('waiting at a prompt says what for and where to answer, and '
        'does not spin', (tester) async {
      final shell = await watching(tester);
      shell.listing = jsonEncode([row(waitingFor: 'permission prompt')]);
      shell.adds({
        'type': 'user',
        'message': {'role': 'user', 'content': 'touch a file'},
      });
      await _settlePickUp(tester);
      // The first look goes at once, not after the first few seconds.
      expect(
        find.textContaining('Waiting for permission prompt on the host.'),
        findsOneWidget,
      );
      expect(find.textContaining('81badf4a'), findsOneWidget);
      expect(find.textContaining('Working…'), findsNothing);
      expect(find.byIcon(Icons.pause), findsOneWidget);
    });

    testWidgets('waiting at a question says it waits for an answer, in words '
        'and not as the CLI puts it', (tester) async {
      final shell = await watching(tester);
      shell.listing = jsonEncode([row(waitingFor: 'input needed')]);
      shell.adds({
        'type': 'user',
        'message': {'role': 'user', 'content': 'ask me something'},
      });
      await _settlePickUp(tester);
      expect(
        find.textContaining('Waiting for an answer on the host.'),
        findsOneWidget,
      );
      expect(find.textContaining('input needed'), findsNothing);
    });

    Future<_Shell> watchingOnScreen(WidgetTester tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([row()]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await _settlePickUp(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      return shell;
    }

    /// A reply of 25 lines, about 650 px: taller than the 240 px within which
    /// the reader counts as following.
    Future<void> longReply(WidgetTester tester, _Shell shell, int n) async {
      shell.adds({
        'type': 'assistant',
        'message': {
          'id': 'msg_long_$n',
          'content': [
            {
              'type': 'text',
              'text': [
                for (var line = 1; line <= 25; line++)
                  'Long answer $n, line $line',
              ].join('\n\n'),
            },
          ],
        },
      });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
    }

    /// The reader scrolling with a mouse wheel by [dy] (negative is up): the
    /// one input here that is the reader's and moves as little as a pixel.
    Future<void> wheel(WidgetTester tester, double dy) async {
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(
        pointer.hover(tester.getCenter(find.byType(CustomScrollView))),
      );
      await tester.sendEventToBinding(pointer.scroll(Offset(0, dy)));
      await tester.pump();
    }

    testWidgets('at the end, a reply taller than a screen is followed to '
        'its own end, one after another', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 6; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent, greaterThan(3000));
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    testWidgets('following keeps the end in view when the room shrinks, the '
        'keyboard coming up', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // The keyboard: the box and the list lose 300 px, no entry is added.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await _frames(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
      expect(find.textContaining('LATEST'), findsNothing);
    });

    testWidgets('following keeps the end in view when the last row grows in '
        'place, a tool row opened', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      shell
        ..adds({
          'type': 'assistant',
          'message': {
            'id': 'msg_tool',
            'stop_reason': 'tool_use',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_grow',
                'name': 'Bash',
                'input': {'command': 'echo grow'},
              },
            ],
          },
        })
        ..adds({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'toolu_grow',
                'content': [for (var i = 0; i < 40; i++) 'out $i'].join('\n'),
              },
            ],
          },
        });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // Opened: the row grows under a view already at the end.
      await tester.tap(find.text('echo grow'));
      await _frames(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    testWidgets('a reader scrolling inside a tool row\'s block is not '
        'scrolling the conversation: following goes on', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      shell
        ..adds({
          'type': 'assistant',
          'message': {
            'id': 'msg_tall',
            'stop_reason': 'tool_use',
            'content': [
              {
                'type': 'tool_use',
                'id': 'toolu_tall',
                'name': 'Bash',
                'input': {
                  'command': [for (var i = 0; i < 80; i++) 'echo tall $i']
                      .join('\n'),
                },
              },
            ],
          },
        })
        ..adds({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'toolu_tall',
                'content': 'ok',
              },
            ],
          },
        });
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // Opened: a block taller than its cap, scrolling inside the row.
      await tester.tap(find.textContaining('echo tall 0'));
      await _frames(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
      final block = find.byType(SingleChildScrollView).first;
      final pointer = TestPointer(1, PointerDeviceKind.mouse);
      await tester.sendEventToBinding(pointer.hover(tester.getCenter(block)));
      // Down inside it, then back up: an upward move in range, in the block.
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, 100)));
      await tester.pump();
      await tester.sendEventToBinding(pointer.scroll(const Offset(0, -40)));
      await tester.pump();

      expect(find.textContaining('LATEST'), findsNothing);
      await longReply(tester, shell, 4);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    /// A new chat whose first message is [tall] lines long, sent with the
    /// keyboard coming up, the started session's history holding it.
    Future<_Shell> newChatSent(WidgetTester tester, int tall) async {
      final said = [for (var i = 1; i <= tall; i++) 'said line $i'].join('\n');
      final shell = _Shell()
        ..listing = jsonEncode([
          {
            'pid': 7,
            'id': '9e1f2a3b',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '9e1f2a3b-0000-4000-8000-000000000000',
            'name': 'tall',
            'status': 'busy',
            'state': 'working',
          },
        ])
        ..history = _history([
          {
            'type': 'user',
            'message': {'role': 'user', 'content': said},
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      await tester.enterText(find.byType(TextField), said);
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      return shell;
    }

    testWidgets('a new chat\'s first send, a tall message with the keyboard '
        'up, follows the reply to its end', (tester) async {
      final shell = await newChatSent(tester, 60);
      await longReply(tester, shell, 1);
      await longReply(tester, shell, 2);
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
      expect(find.textContaining('LATEST'), findsNothing);
      expect(find.textContaining('Long answer 2, line 25'), findsOneWidget);
    });

    testWidgets('a reader scrolling up in a new chat\'s reply is held, and '
        'offered Latest', (tester) async {
      final shell = await newChatSent(tester, 60);
      await longReply(tester, shell, 1);
      await wheel(tester, -200);
      final kept = _conversationAt(tester).pixels;
      await longReply(tester, shell, 2);
      expect(_conversationAt(tester).pixels, kept);
      expect(find.textContaining('LATEST'), findsOneWidget);
    });

    testWidgets('a pixel up is enough to stop following, until the reader '
        'is back at the end', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // One pixel up: no longer following, whatever arrives.
      await wheel(tester, -1);
      final kept = position.pixels;
      await longReply(tester, shell, 4);
      await longReply(tester, shell, 5);
      expect(position.pixels, kept);

      // Back at the end by hand: following again.
      position.jumpTo(position.maxScrollExtent);
      await tester.pump();
      await longReply(tester, shell, 6);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    testWidgets('the jump button shows only away from the end, counts what '
        'came in, and tapping it lands at the end and follows', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      // At the end: no button.
      expect(find.textContaining('LATEST'), findsNothing);

      final position = _conversationAt(tester);
      await wheel(tester, -800);
      expect(find.text('LATEST'), findsOneWidget);
      await longReply(tester, shell, 4);
      expect(find.text('LATEST · 1 NEW'), findsOneWidget);
      // It sits over the list, clear of the box below.
      expect(
        tester.getRect(find.text('LATEST · 1 NEW')).bottom,
        lessThan(tester.getRect(find.byType(TextField)).top),
      );

      await tester.tap(find.text('LATEST · 1 NEW'));
      await _frames(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
      expect(find.textContaining('LATEST'), findsNothing);

      // Following from there on.
      await longReply(tester, shell, 5);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    testWidgets('a run back the layout makes is not the reader scrolling up: '
        'the view put back into range leaves it following', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position =
          _conversationAt(tester) as ScrollPositionWithSingleContext;
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // As a keyboard going away leaves the view past its new end: out of
      // range, and the list runs it back, upward, with no drag in it.
      // ignore: invalid_use_of_protected_member
      position.forcePixels(position.maxScrollExtent + 200);
      position.goBallistic(0);
      await _frames(tester);
      expect(find.textContaining('LATEST'), findsNothing);
      await longReply(tester, shell, 4);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });

    testWidgets('PageUp is the reader scrolling up, though it moves the view '
        'by animateTo or jumpTo', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // What the key does where it reaches the list: a ScrollAction.
      Actions.invoke(
        tester.element(find.byType(SliverList).last),
        const ScrollIntent(
          direction: AxisDirection.up,
          type: ScrollIncrementType.page,
        ),
      );
      await _frames(tester);
      expect(find.textContaining('LATEST'), findsOneWidget);
      final kept = position.pixels;
      await longReply(tester, shell, 4);
      expect(position.pixels, kept);
    });

    testWidgets('a PageUp key press, with a reply focused, is the reader '
        'scrolling up', (tester) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent - position.pixels, lessThan(2));

      // A click into a reply puts the focus on its selectable text.
      await tester.tapAt(tester.getCenter(find.byType(SelectionArea).last));
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.pageUp);
      await _frames(tester);
      expect(find.textContaining('LATEST'), findsOneWidget);
      final kept = position.pixels;
      await longReply(tester, shell, 4);
      expect(position.pixels, kept);
    });

    testWidgets('scrolled up, a long reply leaves the reader where they are', (
      tester,
    ) async {
      final shell = await watchingOnScreen(tester);
      for (var n = 1; n <= 3; n++) {
        await longReply(tester, shell, n);
      }
      final position = _conversationAt(tester);
      // Up well past where a new entry would still be followed.
      await wheel(tester, -900);
      final kept = position.pixels;
      await longReply(tester, shell, 4);
      expect(position.pixels, kept);
      expect(position.maxScrollExtent - position.pixels, greaterThan(1000));
    });

    testWidgets('hidden while following, the chat is at its end when shown '
        'again, however much was written meanwhile', (tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([row()]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      // What the tab strip does to a page it is not showing.
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: shown,
              builder: (context, on, child) =>
                  TickerMode(enabled: on, child: child!),
              child: ChatPage(session: session),
            ),
          ),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await _settlePickUp(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);

      shown.value = false;
      await tester.pump();
      // Claude writes several screens while the terminal tab is in front.
      for (var reply = 0; reply < 12; reply++) {
        shell.adds({
          'type': 'assistant',
          'message': {
            'id': 'msg_$reply',
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': List.filled(8, 'Reply $reply goes on.').join('\n\n'),
              },
            ],
          },
        });
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        await _frames(tester);
      }

      shown.value = true;
      await _frames(tester);
      final position = _conversationAt(tester);
      expect(position.maxScrollExtent, greaterThan(1000));
      expect(position.maxScrollExtent - position.pixels, lessThan(2));
    });
  });

  group('a chat takes what is typed or pasted without the box clicked', () {
    /// A finished session continued here, with one answer to select from.
    /// Returns the host, to see what was sent into it.
    Future<_Shell> pumpChat(
      WidgetTester tester, {
      String answer = 'hello world answer',
      bool isKey = true,
    }) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Notes')])
        ..history = _history([
          {
            'type': 'assistant',
            'message': {
              'role': 'assistant',
              'content': [
                {'type': 'text', 'text': answer},
              ],
            },
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        WindowKey(
          isKey: isKey,
          child: MaterialApp(
            home: Scaffold(body: ChatPage(session: session)),
          ),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Notes');
      return shell;
    }

    TextField box(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField));
    String typed(WidgetTester tester) => box(tester).controller!.text;

    /// Focus on the ⋮: a control that is not a text field.
    Future<void> focusAButton(WidgetTester tester) async {
      Focus.of(tester.element(_menuGlyph)).requestFocus();
      await tester.pump();
      expect(box(tester).focusNode!.hasFocus, isFalse);
    }

    /// Pastes [text]: what the clipboard answers to a read.
    void clipboardHolds(String text) {
      final messenger =
          TestDefaultBinaryMessengerBinding.instance.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': text};
        return null;
      });
      addTearDown(
        () => messenger.setMockMethodCallHandler(SystemChannels.platform, null),
      );
    }

    /// A paste looks for a picture first, which is real work off the frame
    /// clock: let it run out before reading the box.
    Future<void> pasteSettles(WidgetTester tester) async {
      await tester.runAsync(
        () => Future<void>.delayed(const Duration(milliseconds: 300)),
      );
      await tester.pump();
    }

    Future<void> chord(
      WidgetTester tester,
      LogicalKeyboardKey modifier,
      LogicalKeyboardKey key,
    ) async {
      await tester.sendKeyDownEvent(modifier);
      await tester.sendKeyEvent(key);
      await tester.sendKeyUpEvent(modifier);
      await tester.pump();
      await tester.pump();
    }

    /// Drags the mouse over the answer, as a person selects it.
    Future<void> selectTheAnswer(WidgetTester tester) async {
      final answer = find.textContaining('hello world', findRichText: true);
      final gesture = await tester.startGesture(
        tester.getTopLeft(answer.first) + const Offset(2, 6),
        kind: PointerDeviceKind.mouse,
      );
      await gesture.moveTo(
        tester.getTopRight(answer.first) + const Offset(-2, 6),
      );
      await gesture.up();
      await tester.pump();
    }

    testWidgets('a letter heard while the chat\'s window is not the key one '
        'is left alone: the box does not take the focus', (tester) async {
      await pumpChat(tester, isKey: false);
      await focusAButton(tester);
      final button = FocusManager.instance.primaryFocus;

      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();

      expect(typed(tester), '');
      expect(box(tester).focusNode!.hasFocus, isFalse);
      expect(FocusManager.instance.primaryFocus, same(button));
    });

    testWidgets('a letter, with focus on a button, goes into the box once', (
      tester,
    ) async {
      await pumpChat(tester);
      await focusAButton(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();

      expect(typed(tester), 'h');
      expect(box(tester).focusNode!.hasFocus, isTrue);
    });

    testWidgets('Backspace and the arrows, with focus on a button, are the '
        'button\'s: the box is left alone', (tester) async {
      await pumpChat(tester);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.pump();
      await focusAButton(tester);
      final button = FocusManager.instance.primaryFocus;

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(typed(tester), 'abc');
      expect(box(tester).focusNode!.hasFocus, isFalse);

      // The arrow moves between controls, as Flutter's own does.
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.pump();
      expect(typed(tester), 'abc');
      expect(box(tester).focusNode!.hasFocus, isFalse);
      expect(FocusManager.instance.primaryFocus, isNot(same(button)));
    });

    testWidgets('Backspace and an arrow, from a selection in a reply, go to '
        'the box', (tester) async {
      await pumpChat(tester);
      await tester.enterText(find.byType(TextField), 'abc');
      await tester.pump();
      await selectTheAnswer(tester);
      expect(box(tester).focusNode!.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.backspace);
      await tester.pump();
      expect(typed(tester), 'ab');
      expect(box(tester).focusNode!.hasFocus, isTrue);

      await selectTheAnswer(tester);
      expect(box(tester).focusNode!.hasFocus, isFalse);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowLeft);
      await tester.pump();
      expect(box(tester).focusNode!.hasFocus, isTrue);
      expect(
        box(tester).controller!.selection.baseOffset,
        lessThan(2),
        reason: 'the arrow moved the caret',
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Enter, with focus on a button, presses it and is not the '
        'box\'s', (tester) async {
      final shell = await pumpChat(tester);
      await tester.enterText(find.byType(TextField), 'one');
      await tester.pump();
      await focusAButton(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();

      // The button's: it opened the sessions drawer, and the box was left.
      expect(typed(tester), 'one');
      expect(shell.written, isEmpty);
      expect(box(tester).focusNode!.hasFocus, isFalse);
    });

    testWidgets('Enter, from a selection in a reply, is the box\'s: a new '
        'line by default, a send where Settings says so', (tester) async {
      final shell = await pumpChat(tester);
      await tester.enterText(find.byType(TextField), 'one');
      await tester.pump();
      await selectTheAnswer(tester);
      expect(box(tester).focusNode!.hasFocus, isFalse);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(typed(tester), 'one\n');
      expect(shell.written, isEmpty);

      chatEnterSends.value = true;
      addTearDown(() => chatEnterSends.value = false);
      await selectTheAnswer(tester);
      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      expect(shell.written, hasLength(1));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Enter from a selection into an empty box only focuses it', (
      tester,
    ) async {
      await pumpChat(tester);
      await selectTheAnswer(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();

      expect(typed(tester), isEmpty);
      expect(box(tester).focusNode!.hasFocus, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Enter on a reply\'s Copy button, inside its selection area, '
        'presses it and is not the box\'s', (tester) async {
      final copied = _useFakeClipboard();
      await pumpChat(tester, answer: 'Run:\n\n```sh\necho hi\n```\n');
      Focus.of(
        tester.element(
          find.descendant(
            of: find.byTooltip('Copy code'),
            matching: find.text('⎘'),
          ),
        ),
      ).requestFocus();
      await tester.pump();

      await tester.sendKeyEvent(LogicalKeyboardKey.enter);
      await tester.pump();
      await tester.pump();

      expect(copied, ['echo hi']);
      expect(typed(tester), isEmpty);
      expect(box(tester).focusNode!.hasFocus, isFalse);
      await tester.pump(const Duration(seconds: 2));
    });

    testWidgets('Ctrl+V of text, with the box unfocused, pastes into it', (
      tester,
    ) async {
      await pumpChat(tester);
      clipboardHolds('pasted text');
      await focusAButton(tester);

      await chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyV,
      );
      await pasteSettles(tester);

      expect(typed(tester), 'pasted text');
      expect(box(tester).focusNode!.hasFocus, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Shift+Insert pastes too, on Linux', (tester) async {
      await pumpChat(tester);
      clipboardHolds('pasted text');
      await focusAButton(tester);

      await chord(
        tester,
        LogicalKeyboardKey.shiftLeft,
        LogicalKeyboardKey.insert,
      );
      await pasteSettles(tester);

      expect(typed(tester), 'pasted text');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('⌘V of text, with the box unfocused, pastes into it', (
      tester,
    ) async {
      await pumpChat(tester);
      clipboardHolds('pasted text');
      // The Mac's native half answers that no picture is there.
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('sshbox/share'),
        (call) async => null,
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('sshbox/share'),
          null,
        ),
      );
      await focusAButton(tester);

      await chord(tester, LogicalKeyboardKey.metaLeft, LogicalKeyboardKey.keyV);
      await pasteSettles(tester);

      expect(typed(tester), 'pasted text');
      expect(box(tester).focusNode!.hasFocus, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('the first key after selecting text in a reply goes into '
        'the box', (tester) async {
      await pumpChat(tester);
      await selectTheAnswer(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.keyH);
      await tester.pump();

      expect(typed(tester), 'h');
      expect(box(tester).focusNode!.hasFocus, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Space after selecting text in a reply goes into the box '
        'too', (tester) async {
      await pumpChat(tester);
      await selectTheAnswer(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.space);
      await tester.pump();

      expect(typed(tester), ' ');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Ctrl+C on a selected reply still copies it', (tester) async {
      final copied = _useFakeClipboard();
      await pumpChat(tester);
      await selectTheAnswer(tester);

      await chord(
        tester,
        LogicalKeyboardKey.controlLeft,
        LogicalKeyboardKey.keyC,
      );

      expect(copied, isNotEmpty);
      expect(copied.last, contains('hello'));
      expect(typed(tester), isEmpty);
      expect(box(tester).focusNode!.hasFocus, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('⌘, is left to the app, not typed', (tester) async {
      await pumpChat(tester);
      await focusAButton(tester);

      await chord(
        tester,
        LogicalKeyboardKey.metaLeft,
        LogicalKeyboardKey.comma,
      );

      expect(typed(tester), isEmpty);
      expect(box(tester).focusNode!.hasFocus, isFalse);
    }, variant: TargetPlatformVariant.only(TargetPlatform.macOS));

    testWidgets('Escape and Tab are left alone', (tester) async {
      await pumpChat(tester);
      await focusAButton(tester);

      await tester.sendKeyEvent(LogicalKeyboardKey.escape);
      await tester.sendKeyEvent(LogicalKeyboardKey.f5);
      await tester.pump();

      expect(box(tester).focusNode!.hasFocus, isFalse);
      expect(typed(tester), isEmpty);
    });

    /// Sends [text] by [how] and says the turn is over, so the next send is
    /// open.
    Future<void> sendAndFinish(
      WidgetTester tester,
      _Shell shell,
      String text,
      Future<void> Function() how,
    ) async {
      await tester.enterText(find.byType(TextField), text);
      await tester.pump();
      await how();
      await tester.pump();
      await tester.pump();
      expect(typed(tester), isEmpty, reason: '$text was sent');
      shell.event({'type': 'result', 'subtype': 'success'});
      await tester.pump();
      await tester.pump();
    }

    testWidgets('a click on Send, which takes the focus off the box on a '
        'desktop, gives it back', (tester) async {
      final shell = await pumpChat(tester);
      final focus = box(tester).focusNode!;

      await sendAndFinish(
        tester,
        shell,
        'first',
        () => tester.tap(find.byIcon(Icons.send)),
      );

      expect(focus.hasFocus, isTrue);
      // And what is typed next reaches it through the platform's text input,
      // as on a desktop, with no click on the box.
      tester.testTextInput.updateEditingValue(
        const TextEditingValue(
          text: 'n',
          selection: TextSelection.collapsed(offset: 1),
        ),
      );
      await tester.pump();
      expect(typed(tester), 'n');
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('Ctrl+Enter leaves the focus in the box', (tester) async {
      final shell = await pumpChat(tester);
      final focus = box(tester).focusNode!;

      await sendAndFinish(
        tester,
        shell,
        'first',
        () => chord(
          tester,
          LogicalKeyboardKey.controlLeft,
          LogicalKeyboardKey.enter,
        ),
      );

      expect(focus.hasFocus, isTrue);
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('on a phone a send from the box keeps the focus, and one '
        'from outside it does not take it', (tester) async {
      final shell = await pumpChat(tester);
      final focus = box(tester).focusNode!;
      await sendAndFinish(
        tester,
        shell,
        'first',
        () => tester.tap(find.byIcon(Icons.send)),
      );
      expect(focus.hasFocus, isTrue);

      // The box let go, as when the keyboard was put away: a send from
      // elsewhere must not bring Gboard back.
      await tester.enterText(find.byType(TextField), 'second');
      await tester.pump();
      focus.unfocus();
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      await tester.pump();
      expect(focus.hasFocus, isFalse);
    });
  });

  testWidgets('the Send button reads in every theme, light and dark: its '
      'arrow on its fill, and its fill on the composer', (tester) async {
    final shell = _Shell();
    final session = LiveSession(host: _host, transport: (_, _) => shell);
    addTearDown(session.dispose);
    await session.connect(secrets: _NoSecrets());
    final failures = <String>[];
    for (final scheme in terminalSchemes) {
      for (final brightness in Brightness.values) {
        final palette = scheme.palette(brightness);
        await tester.pumpWidget(
          MaterialApp(
            key: ValueKey('${scheme.name} $brightness'),
            theme: jeanshTheme(palette),
            home: Scaffold(body: ChatPage(session: session)),
          ),
        );
        await tester.pump();
        await tester.enterText(find.byType(TextField), 'hi');
        // The button eases into its enabled colours.
        await tester.pump();
        await tester.pump(const Duration(seconds: 1));
        final send = find.widgetWithIcon(IconButton, Icons.send);
        expect(tester.widget<IconButton>(send).onPressed, isNotNull);
        final fill = tester
            .widget<Material>(
              find.descendant(of: send, matching: find.byType(Material)),
            )
            .color!;
        final arrow = tester
            .widget<RichText>(
              find.descendant(of: send, matching: find.byType(RichText)),
            )
            .text
            .style!
            .color!;
        final ground = jeanshTheme(palette).scaffoldBackgroundColor;
        final onFill = tuiContrast(arrow, fill);
        final onGround = tuiContrast(fill, ground);
        if (onFill < 3 || onGround < 3) {
          failures.add(
            '${scheme.name} $brightness: arrow ${onFill.toStringAsFixed(2)}, '
            'fill ${onGround.toStringAsFixed(2)}',
          );
        }
      }
    }
    expect(failures, isEmpty);
  });

  group('each session\'s mark in the sidebar', () {
    // A pinned background session, as `claude agents --json --all` lists it
    // at each point of a turn: working, at a permission prompt, then done.
    String listed({
      required String status,
      required String state,
      String? waitingFor,
    }) =>
        '${jsonEncode([
          {'pid': 4079548, 'id': '81badf4a', 'cwd': '/srv/app', 'kind': 'background', 'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070', 'name': 'the nightly build', 'status': status, 'state': state, 'waitingFor': ?waitingFor},
          {'pid': 4079549, 'id': 'cccc3333', 'cwd': '/srv/app', 'kind': 'background', 'sessionId': 'cccc3333-0000-4000-8000-000000000000', 'name': 'the other one', 'status': 'idle', 'state': 'done'},
        ])}\n--- pins\n["81badf4a"]\n';

    Finder mark(String label) => find.bySemanticsLabel(label);

    testWidgets('moves while it works, asks for attention while it waits, '
        'and is checked with a dot once done until it is opened', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final semantics = tester.ensureSemantics();
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = listed(status: 'busy', state: 'working');
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);

      // Pinned, and working: the pin kept, and a mark that moves.
      expect(find.text('★'), findsOneWidget);
      expect(mark('Working'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byType(TuiChatSessionList),
          matching: find.byType(TuiSpinner),
        ),
        findsOneWidget,
      );

      // At a permission prompt, by the next look, with nothing tapped.
      shell.listing = listed(
        status: 'waiting',
        state: 'blocked',
        waitingFor: 'permission prompt',
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(mark('Waiting for permission prompt'), findsOneWidget);
      expect(mark('Working'), findsNothing);

      // Held at a question of Claude's, which the CLI calls `input needed`:
      // the same mark, saying what it waits for.
      shell.listing = listed(
        status: 'waiting',
        state: 'blocked',
        waitingFor: 'input needed',
      );
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(mark('Waiting for an answer'), findsOneWidget);
      expect(mark('Waiting for input needed'), findsNothing);
      expect(mark('Waiting for permission prompt'), findsNothing);

      // Done while nobody had it open: checked, with the dot.
      shell.listing = listed(status: 'idle', state: 'done');
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(mark('Done, idle, not opened since'), findsOneWidget);
      // The other one was never seen working: no dot.
      expect(mark('Done, idle'), findsOneWidget);

      // Opened: the dot goes.
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      expect(mark('Done, idle, not opened since'), findsNothing);
      expect(mark('Done, idle'), findsNWidgets(2));
      semantics.dispose();
    });

    testWidgets('nothing is asked for while the tab is hidden', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = listed(status: 'busy', state: 'working');
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: ValueListenableBuilder<bool>(
              valueListenable: shown,
              builder: (context, on, child) =>
                  TickerMode(enabled: on, child: child!),
              child: ChatPage(session: session),
            ),
          ),
        ),
      );
      await _frames(tester);
      int asked() =>
          shell.commands.where((c) => c.contains('agents --json')).length;

      // On show, asked again every few seconds.
      final before = asked();
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(asked(), greaterThan(before));

      // Hidden: not once, however long.
      shown.value = false;
      await _frames(tester);
      final hidden = asked();
      for (var look = 0; look < 4; look++) {
        await tester.pump(const Duration(seconds: 6));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      expect(asked(), hidden);
    });
  });

  group('the checklist under the working line', () {
    Map<String, Object?> call(
      String id,
      String name,
      Map<String, Object?> input,
    ) => {
      'type': 'assistant',
      'message': {
        'id': 'msg_$id',
        'stop_reason': 'tool_use',
        'content': [
          {'type': 'tool_use', 'id': id, 'name': name, 'input': input},
        ],
      },
    };

    Map<String, Object?> created(String id, int n) => {
      'type': 'user',
      'message': {
        'role': 'user',
        'content': [
          {
            'type': 'tool_result',
            'tool_use_id': id,
            'content': 'Task #$n created successfully: x',
          },
        ],
      },
    };

    /// A TaskUpdate, and its result: it takes effect when that says it did.
    void update(_Shell shell, String id, Map<String, Object?> input) {
      shell
        ..adds(call(id, 'TaskUpdate', input))
        ..adds({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': id,
                'content': 'Updated task #${input['taskId']} status',
              },
            ],
          },
        });
    }

    Future<_Shell> watching(WidgetTester tester, {String tasks = ''}) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..tasksOut = tasks
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'busy',
            'state': 'working',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      return shell;
    }

    Future<void> make(WidgetTester tester, _Shell shell, int n) async {
      shell
        ..adds(
          call('c$n', 'TaskCreate', {
            'subject': 'Task $n',
            'description': 'd',
            'activeForm': 'Doing $n',
          }),
        )
        ..adds(created('c$n', n));
      await _settlePickUp(tester);
    }

    testWidgets('lists what is open, bold in progress with ■ and pending '
        'with □, and follows each update', (tester) async {
      final shell = await watching(tester);
      expect(find.textContaining('□'), findsNothing);

      await make(tester, shell, 1);
      await make(tester, shell, 2);
      expect(find.text('⎿ □ Task 1'), findsOneWidget);
      expect(find.text('  □ Task 2'), findsOneWidget);

      // Live: one becomes in progress, and reads as its active form.
      update(shell, 'u1', {'taskId': '1', 'status': 'in_progress'});
      await _settlePickUp(tester);
      expect(find.text('⎿ ■ Doing 1'), findsOneWidget);
      expect(find.text('  □ Task 2'), findsOneWidget);
      expect(
        tester
            .widget<TuiText>(find.widgetWithText(TuiText, '⎿ ■ Doing 1'))
            .bold,
        isTrue,
      );

      // Completed ones are counted, not listed.
      update(shell, 'u2', {'taskId': '1', 'status': 'completed'});
      await _settlePickUp(tester);
      expect(find.textContaining('Doing 1'), findsNothing);
      expect(find.text('  … 1 completed'), findsOneWidget);

      // All done: nothing left to show.
      update(shell, 'u3', {'taskId': '2', 'status': 'completed'});
      await _settlePickUp(tester);
      expect(find.text('  … 2 completed'), findsNothing);
      expect(find.textContaining('□'), findsNothing);
    });

    testWidgets('past a few lines it counts the rest, as Claude Code does', (
      tester,
    ) async {
      final shell = await watching(tester);
      for (var n = 1; n <= 10; n++) {
        await make(tester, shell, n);
      }
      update(shell, 'u1', {'taskId': '1', 'status': 'completed'});
      await _settlePickUp(tester);
      // 9 open, 6 shown, 3 more, 1 done.
      expect(find.text('  … +3 pending, 1 completed'), findsOneWidget);
      expect(find.text('⎿ □ Task 2'), findsOneWidget);
      expect(find.text('  □ Task 7'), findsOneWidget);
      expect(find.textContaining('Task 8'), findsNothing);
    });

    testWidgets('hidden rows are counted for what they are', (tester) async {
      final shell = await watching(tester);
      for (var n = 1; n <= 8; n++) {
        await make(tester, shell, n);
        update(shell, 'ip$n', {'taskId': '$n', 'status': 'in_progress'});
      }
      await _settlePickUp(tester);
      // 8 in progress, 6 shown: the 2 more are not called pending.
      expect(find.text('  … +2 in progress'), findsOneWidget);
    });

    testWidgets('lists the session\'s whole store under a header counting it, '
        'tasks the transcript never carried among them', (tester) async {
      String task(int n, String subject, String status) => jsonEncode({
        'id': '$n',
        'subject': subject,
        'description': 'd',
        'activeForm': 'Doing $subject',
        'status': status,
        'blocks': <String>[],
        'blockedBy': <String>[],
      });
      // Eight tasks, none of them in the transcript the chat read.
      final shell = await watching(
        tester,
        tasks: [
          task(1, 'early a', 'completed'),
          task(2, 'early b', 'completed'),
          task(3, 'early c', 'in_progress'),
          for (var n = 4; n <= 8; n++) task(n, 'early $n', 'pending'),
        ].join('\n'),
      );
      await _settlePickUp(tester);
      expect(shell.commands.any((c) => c.contains('/tasks')), isTrue);
      expect(
        find.text('8 tasks (2 done, 1 in progress, 5 open)'),
        findsOneWidget,
      );
      expect(find.text('⎿ ■ Doing early c'), findsOneWidget);
      expect(find.text('  □ early 4'), findsOneWidget);
      expect(find.text('  … 2 completed'), findsOneWidget);
    });

    testWidgets('its text is drawn as text, never read as anything else', (
      tester,
    ) async {
      final shell = await watching(tester);
      shell
        ..adds(
          call('c1', 'TaskCreate', {
            'subject': '[x](javascript:alert(1)) **b** <b>',
            'description': 'd',
          }),
        )
        ..adds(created('c1', 1));
      await _settlePickUp(tester);
      expect(
        find.text('⎿ □ [x](javascript:alert(1)) **b** <b>'),
        findsOneWidget,
      );
    });
  });

  group('pictures', () {
    /// A real picture, one pixel, so it decodes as one.
    final pixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
      '60e6kgAAAABJRU5ErkJggg==',
    );
    late Directory dir;
    setUp(
      () => dir = Directory.systemTemp.createTempSync('chat-pictures-test'),
    );
    tearDown(() => dir.deleteSync(recursive: true));

    /// What the clipboard holds next, as MainActivity hands a picture over:
    /// a file of the app's own, and its name. Null holds none.
    List<String?> clipboard(WidgetTester tester) {
      final next = <String?>[];
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        const MethodChannel('sshbox/share'),
        (call) async {
          if (call.method != 'clipboardImage' || next.isEmpty) return null;
          final name = next.removeAt(0);
          if (name == null) return null;
          final file = File('${dir.path}/$name')..writeAsBytesSync(pixel);
          return {'path': file.path, 'name': name};
        },
      );
      addTearDown(
        () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
          const MethodChannel('sshbox/share'),
          null,
        ),
      );
      return next;
    }

    /// Ctrl+V in the box, its file work let run.
    Future<void> paste(WidgetTester tester) async {
      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.keyV);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
    }

    String box(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    Future<_Shell> continued(WidgetTester tester, {String? history}) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      if (history != null) shell.history = history;
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      await tester.tap(find.byType(TextField));
      await tester.pump();
      return shell;
    }

    // What an earlier run left in the outbox for the session picked below.
    Future<void> leftBehind(
      WidgetTester tester,
      String text, {
      bool failed = false,
    }) async {
      await OutboxStore.shared.save(
        OutboxStore.keyOf(_host.id, 'cf58d27a-0000-4000-8000-000000000000'),
        OutboxBox(
          entries: [
            OutboxEntry(
              id: 'left-1',
              text: text,
              createdAt: DateTime.now().toUtc(),
              failed: failed,
              why: failed ? 'Not delivered: the connection dropped.' : null,
            ),
          ],
        ),
      );
    }

    testWidgets('a message an earlier run left failed is drawn failed with '
        'Retry and Remove, and is not sent by itself', (tester) async {
      await leftBehind(tester, 'left over', failed: true);
      final shell = await continued(tester);
      await tester.pump(const Duration(milliseconds: 300));

      expect(find.text('left over'), findsOneWidget);
      expect(find.textContaining('the connection dropped'), findsWidgets);
      expect(find.bySemanticsLabel('Retry'), findsOneWidget);
      expect(find.bySemanticsLabel('Remove'), findsOneWidget);
      expect(shell.written, isEmpty);
    });

    testWidgets('a message an earlier run left waiting is drawn as queued '
        'and sent by itself once the session is picked', (tester) async {
      await leftBehind(tester, 'left waiting');
      final shell = await continued(tester);
      // The host is asked first, then the message goes: real I/O.
      for (var turn = 0; turn < 8; turn++) {
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }

      expect(find.text('left waiting'), findsOneWidget);
      expect(shell.written, hasLength(1));
      expect(shell.written.single, contains('left waiting'));
      expect(find.bySemanticsLabel('Retry'), findsNothing);
    });

    testWidgets('Ctrl+V with the box unfocused and a picture on the '
        'clipboard focuses the box and makes the card', (tester) async {
      final next = clipboard(tester);
      await continued(tester);
      // The box let go: the focus on a button, as after a tab or a click.
      Focus.of(tester.element(find.byIcon(Icons.add_photo_alternate_outlined)))
          .requestFocus();
      await tester.pump();
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isFalse,
      );

      next.add('shot.png');
      await paste(tester);

      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] shot.png'), findsOneWidget);
      expect(
        tester.widget<TextField>(find.byType(TextField)).focusNode!.hasFocus,
        isTrue,
      );
    });

    testWidgets('a picture pasted becomes a card and an [Image #N] at the '
        'caret, and goes with the message as a picture', (tester) async {
      final next = clipboard(tester);
      final shell = await continued(tester);

      next.add('shot.png');
      await paste(tester);
      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] shot.png'), findsOneWidget);

      await tester.enterText(find.byType(TextField), '[Image #1] what is it?');
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byIcon(Icons.send));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      final content =
          ((jsonDecode(shell.written.single.trim()) as Map)['message']
                  as Map)['content']
              as List;
      expect(content.first, {'type': 'text', 'text': '[Image #1] what is it?'});
      expect((content.last as Map)['source'], {
        'type': 'base64',
        'media_type': 'image/png',
        'data': base64Encode(pixel),
      });
      // The card went with it, and the bubble holds the picture.
      expect(find.text('[Image #1] shot.png'), findsNothing);
      expect(find.bySemanticsLabel('View shot.png'), findsOneWidget);
    });

    testWidgets('a picture message that could not go has Retry and Remove, '
        'and Retry sends it again with its picture, through the one way in', (
      tester,
    ) async {
      final next = clipboard(tester);
      final shell = await continued(tester);
      next.add('shot.png');
      await paste(tester);
      // The page keeps its own copy of what was pasted, in a folder of its
      // own: that goes before Send, so the picture cannot be read.
      final copies = [
        for (final d in Directory.systemTemp.listSync().whereType<Directory>())
          if (d.path.contains('chat-pictures') && d.path != dir.path)
            for (final f in d.listSync().whereType<File>())
              if (f.path.endsWith('shot.png')) f,
      ]..sort((a, b) => a.statSync().modified.compareTo(b.statSync().modified));
      final file = copies.last;
      final bytes = file.readAsBytesSync();
      file.deleteSync();
      await tester.enterText(find.byType(TextField), '[Image #1] what is it?');
      await tester.pump();
      await tester.runAsync(() async {
        await tester.tap(find.byIcon(Icons.send));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      expect(shell.written, isEmpty);
      expect(find.textContaining('a picture could not be read'), findsWidgets);
      expect(find.bySemanticsLabel('Retry'), findsOneWidget);
      expect(find.bySemanticsLabel('Remove'), findsOneWidget);

      // Retry while the file is still gone: refused, said, nothing sent.
      await tester.tap(find.bySemanticsLabel('Retry'));
      await tester.pump();
      expect(find.textContaining('no longer on this device'), findsOneWidget);
      expect(shell.written, isEmpty);
      await tester.pump(const Duration(seconds: 6));

      // The file is back: Retry sends the message with its picture, once.
      file.writeAsBytesSync(bytes);
      await tester.runAsync(() async {
        await tester.tap(find.bySemanticsLabel('Retry'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      final content =
          ((jsonDecode(shell.written.single.trim()) as Map)['message']
                  as Map)['content']
              as List;
      expect(content.first, {'type': 'text', 'text': '[Image #1] what is it?'});
      expect((content.last as Map)['source'], {
        'type': 'base64',
        'media_type': 'image/png',
        'data': base64Encode(pixel),
      });
      expect(find.bySemanticsLabel('Retry'), findsNothing);
      expect(find.bySemanticsLabel('View shot.png'), findsOneWidget);
    });

    testWidgets('a picture message to a session being watched whose upload '
        'failed is retried from its bubble: the upload runs again through '
        'the page, and the message is sent once', (tester) async {
      final next = clipboard(tester);
      final shell = _Shell()
        ..history = _nightlyHistory
        ..failUploads = 1
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'idle',
            'state': 'done',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      await tester.tap(find.byType(TextField));
      await tester.pump();

      next.add('shot.png');
      await paste(tester);
      await tester.enterText(find.byType(TextField), '[Image #1] what is it?');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      Future<void> turns(int n) async {
        for (var turn = 0; turn < n; turn++) {
          await tester.pump(const Duration(milliseconds: 250));
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
        }
      }

      await turns(6);

      // The first upload failed: said, with Retry, and nothing typed.
      expect(shell.uploaded, hasLength(1));
      expect(find.textContaining('could not be put on the host'), findsWidgets);
      expect(shell.typed, isEmpty);
      expect(find.bySemanticsLabel('Retry'), findsOneWidget);

      await tester.tap(find.bySemanticsLabel('Retry'));
      await turns(24);

      // Uploaded again through the page, pasted as a path, sent once.
      expect(shell.uploaded, hasLength(2));
      expect(shell.typed, hasLength(1));
      expect(shell.typed.single.first, startsWith('\x1b[200~/tmp/'));
      expect(shell.typed.single.where((k) => k == '\r'), hasLength(1));
      expect(find.bySemanticsLabel('Retry'), findsNothing);

      // The session records it, and the bubble is delivered.
      shell.adds({
        'type': 'user',
        'message': {'role': 'user', 'content': '[Image #1] what is it?'},
      });
      await _settlePickUp(tester);
      expect(find.bySemanticsLabel('Retry'), findsNothing);
    });

    testWidgets('Ctrl+Enter in the box sends the message with its pictures', (
      tester,
    ) async {
      final next = clipboard(tester);
      final shell = await continued(tester);

      next.add('shot.png');
      await paste(tester);
      await tester.enterText(find.byType(TextField), '[Image #1] look');
      await tester.pump();
      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      final content =
          ((jsonDecode(shell.written.single.trim()) as Map)['message']
                  as Map)['content']
              as List;
      expect(content.first, {'type': 'text', 'text': '[Image #1] look'});
      expect((content.last as Map)['type'], 'image');
      expect(box(tester), isEmpty);
      expect(find.text('[Image #1] shot.png'), findsNothing);
    });

    testWidgets('an [Image #N] whose number no int holds draws, and is sent, '
        'as text', (tester) async {
      final shell = await continued(tester);
      await tester.enterText(
        find.byType(TextField),
        'see [Image #99999999999999999999]',
      );
      await tester.pump();
      expect(tester.takeException(), isNull);
      expect(box(tester), 'see [Image #99999999999999999999]');
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      final content =
          ((jsonDecode(shell.written.single.trim()) as Map)['message']
                  as Map)['content']
              as List;
      expect(content, [
        {'type': 'text', 'text': 'see [Image #99999999999999999999]'},
      ]);
    });

    testWidgets(
      'a picture dropped before the chat is ready becomes a card, and '
      'Send turns on once it is',
      (tester) async {
        final shell = _Shell();
        final session = LiveSession(host: _host, transport: (_, _) => shell);
        addTearDown(session.dispose);
        await tester.pumpWidget(
          MaterialApp(
            home: Scaffold(body: ChatPage(session: session)),
          ),
        );
        await tester.pump();
        final shot = File('${dir.path}/early.png')..writeAsBytesSync(pixel);

        // Not connected: nothing to send to yet, but the picture is kept.
        await tester.runAsync(() async {
          await dropOnTerminal(tester, [shot.path], on: find.byType(TextField));
          await Future<void>.delayed(const Duration(milliseconds: 200));
        });
        await tester.pump();
        expect(find.text('[Image #1] early.png'), findsOneWidget);
        IconButton send() => tester.widget<IconButton>(
          find.widgetWithIcon(IconButton, Icons.send),
        );
        expect(send().onPressed, isNull);

        await tester.runAsync(() => session.connect(secrets: _NoSecrets()));
        await tester.pump();
        await tester.pump();
        expect(find.text('[Image #1] early.png'), findsOneWidget);
        expect(send().onPressed, isNotNull);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );

    testWidgets('a session that is read-only from here refuses a picture, '
        'saying why', (tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          {
            'pid': 1259765,
            'cwd': '/home/me',
            'kind': 'interactive',
            'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
            'name': 'dev-e0',
            'status': 'idle',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'dev-e0');
      final shot = File('${dir.path}/ro.png')..writeAsBytesSync(pixel);

      await tester.runAsync(() async {
        await dropOnTerminal(tester, [shot.path], on: find.byType(TextField));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      // A drop target is off there, so the refusal is the + button's route:
      // no card either way.
      expect(find.text('[Image #1] ro.png'), findsNothing);
      expect(
        tester
            .widget<IconButton>(
              find.widgetWithIcon(
                IconButton,
                Icons.add_photo_alternate_outlined,
              ),
            )
            .onPressed,
        isNull,
      );
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));

    testWidgets('removing a card takes its token out, and deleting a token '
        'takes its card', (tester) async {
      final next = clipboard(tester);
      await continued(tester);

      next.addAll(['a.png', 'b.png']);
      await paste(tester);
      await paste(tester);
      expect(box(tester), '[Image #1] [Image #2] ');

      await tester.tap(find.byTooltip('Remove a.png'));
      await tester.pump();
      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] b.png'), findsOneWidget);

      await tester.enterText(find.byType(TextField), 'no picture now');
      await tester.pump();
      expect(find.textContaining('b.png'), findsNothing);
    });

    testWidgets('a card opens its picture large, and text on the clipboard is '
        'pasted as text', (tester) async {
      final next = clipboard(tester);
      await continued(tester);

      next.add('shot.png');
      await paste(tester);
      await tester.tap(find.bySemanticsLabel('View shot.png'));
      await tester.pump();
      await tester.pump(const Duration(milliseconds: 400));
      // Its size read from the file before anything is drawn.
      for (var turn = 0; turn < 10; turn++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }
      await tester.pumpAndSettle();
      expect(find.byType(PictureView), findsOneWidget);
      expect(find.byType(InteractiveViewer), findsOneWidget);
      await tester.tap(find.byTooltip('Close'));
      await tester.pumpAndSettle();

      // No picture: the field's own paste, which asks for text.
      final messenger = tester.binding.defaultBinaryMessenger;
      messenger.setMockMethodCallHandler(SystemChannels.platform, (call) async {
        if (call.method == 'Clipboard.getData') return {'text': 'plain words'};
        if (call.method == 'Clipboard.hasStrings') return {'value': true};
        return null;
      });
      await paste(tester);
      await tester.pump();
      expect(box(tester), '[Image #1] plain words');
    });

    testWidgets('the selection menu offers Paste with only a picture on the '
        'clipboard, and it takes the picture', (tester) async {
      final next = clipboard(tester);
      await continued(tester);

      next.add('shot.png');
      tester
          .state<EditableTextState>(
            find.descendant(
              of: find.byType(TextField),
              matching: find.byType(EditableText),
            ),
          )
          .showToolbar();
      await tester.pumpAndSettle();
      await tester.runAsync(() async {
        await tester.tap(find.text('Paste'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] shot.png'), findsOneWidget);
    });

    testWidgets('a long press on the empty box opens the selection menu with '
        'Paste, which puts the clipboard text in', (tester) async {
      clipboard(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': 'from the clipboard'};
          }
          if (call.method == 'Clipboard.hasStrings') return {'value': false};
          return null;
        },
      );
      tester.view
        ..physicalSize = const Size(700, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      await continued(tester);
      // Where a screen reader or a flow reaches the box: the centre of the
      // semantics node that names it. It must be the field's own, not the
      // whole composer's, or a press there lands between the controls.
      final sem = tester.ensureSemantics();
      final node = tester.getSemantics(find.bySemanticsLabel('Ask Claude…'));
      final centre = tester.getCenter(find.bySemanticsLabel('Ask Claude…'));
      expect(node.childrenCount, 0, reason: 'the field has no controls inside');
      expect(
        tester.getRect(find.byType(TextField)).contains(centre),
        isTrue,
        reason: 'the centre of its node is on the field',
      );
      await tester.longPressAt(centre);
      sem.dispose();
      // The soft keyboard comes up with the focus, as it does on a phone.
      tester.view.viewInsets = const FakeViewPadding(bottom: 300);
      addTearDown(tester.view.resetViewInsets);
      await tester.pumpAndSettle();
      expect(find.text('Paste'), findsOneWidget);
      await tester.runAsync(() async {
        await tester.tap(find.text('Paste'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(box(tester), 'from the clipboard');
    }, variant: TargetPlatformVariant.only(TargetPlatform.android));

    testWidgets('the selection menu\'s Paste with no picture logs a text paste '
        'and none of its words', (tester) async {
      clipboard(tester);
      await continued(tester);
      tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
        SystemChannels.platform,
        (call) async {
          if (call.method == 'Clipboard.getData') {
            return {'text': 'sekret clipboard words'};
          }
          if (call.method == 'Clipboard.hasStrings') return {'value': true};
          return null;
        },
      );
      tester
          .state<EditableTextState>(
            find.descendant(
              of: find.byType(TextField),
              matching: find.byType(EditableText),
            ),
          )
          .showToolbar();
      await tester.pumpAndSettle();
      final before = appLog.length;
      await tester.runAsync(() async {
        await tester.tap(find.text('Paste'));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      final added = appLog.current.split('\n').skip(before).join('\n');
      expect(added, contains('paste text (chat)'));
      expect(logMessages(added), isNot(contains('sekret')));
    });

    testWidgets('a transcript\'s picture that claims too many pixels is not '
        'drawn in its bubble, and one that does not is, decoded small', (
      tester,
    ) async {
      // 68 bytes of PNG that say they are 30000 × 30000.
      final huge = base64Decode(
        'iVBORw0KGgoAAAANSUhEUgAAdTAAAHUwCAYAAABmJ/i6AAAAC0lEQVR4nGNgQAUAABAA'
        'ATm9j2UAAAAASUVORK5CYII=',
      );
      Map<String, Object?> said(String text, List<int> bytes) => {
        'type': 'user',
        'imagePasteIds': [1],
        'message': {
          'role': 'user',
          'content': [
            {'type': 'text', 'text': text},
            {
              'type': 'image',
              'source': {'type': 'base64', 'data': base64Encode(bytes)},
            },
          ],
        },
      };
      await continued(
        tester,
        history: _history([
          said('[Image #1] the bomb', huge),
          said('[Image #1] a pixel', pixel),
        ]),
      );
      for (var turn = 0; turn < 10; turn++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 50)),
        );
        await tester.pump();
      }

      expect(find.text('[Image #1] the bomb'), findsOneWidget);
      final drawn = tester
          .widgetList<Image>(find.byType(Image))
          .map((image) => image.image)
          .whereType<ResizeImage>()
          .map((resized) => (resized.imageProvider as MemoryImage).bytes)
          .toList();
      expect(drawn, [pixel]);
      expect(find.byIcon(Icons.broken_image_outlined), findsOneWidget);
    });

    testWidgets('a file that is not a picture is refused, saying why', (
      tester,
    ) async {
      final next = clipboard(tester);
      await continued(tester);

      next.add('notes.txt');
      await paste(tester);
      await tester.pump();
      expect(
        find.textContaining('Not a picture Claude can read: notes.txt'),
        findsOneWidget,
      );
      expect(box(tester), isEmpty);
      // Long enough to read and act on, not the second a notice gets.
      await tester.pump(const Duration(seconds: 2));
      expect(
        find.textContaining('Not a picture Claude can read: notes.txt'),
        findsOneWidget,
      );
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('files dropped on a desktop chat become cards, a folder '
        'refused', (tester) async {
      await continued(tester);
      final shot = File('${dir.path}/drop.png')..writeAsBytesSync(pixel);
      final folder = Directory('${dir.path}/pics')..createSync();

      await tester.runAsync(() async {
        await dropOnTerminal(tester, [
          shot.path,
          folder.path,
        ], on: find.byType(TextField));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] drop.png'), findsOneWidget);
      expect(
        find.textContaining('A folder cannot be uploaded: pics'),
        findsOneWidget,
      );
      await tester.pumpAndSettle(const Duration(seconds: 6));
    }, variant: TargetPlatformVariant.only(TargetPlatform.linux));
  });

  group('the composer box and its model picker', () {
    String history() {
      final body = [
        {
          'type': 'user',
          'message': {'role': 'user', 'content': 'is the nightly build green?'},
        },
        {
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'model': 'claude-opus-5-5',
            'stop_reason': 'end_turn',
            'usage': {'input_tokens': 1, 'cache_read_input_tokens': 90000},
            'content': [
              {'type': 'text', 'text': 'It failed at the lint step.'},
            ],
          },
        },
      ].map(jsonEncode).join('\n');
      return '${utf8.encode(body).length}\n$body\n';
    }

    Future<_Shell> open(
      WidgetTester tester, {
      Map<String, Object?>? running,
      Map<String, Object?>? finished,
      Size size = const Size(1280, 800),
    }) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..history = history()
        ..listing = jsonEncode([?running, ?finished]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      return shell;
    }

    const running = {
      'pid': 4079548,
      'id': '81badf4a',
      'cwd': '/srv/app',
      'kind': 'background',
      'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
      'name': 'the nightly build',
      'status': 'idle',
      'state': 'done',
    };

    /// The info chip's details, then a row of them, then a pick of its list.
    Future<void> openRow(WidgetTester tester, String row) async {
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await _frames(tester);
      await tester.tap(find.byKey(ValueKey('detail-$row')));
      await tester.pump();
      await _frames(tester);
    }

    Future<void> pick(WidgetTester tester, String alias) async {
      await openRow(tester, 'Model');
      await tester.tap(find.byKey(ValueKey('choice-$alias')));
      await tester.pump();
    }

    Future<void> pickEffort(WidgetTester tester, String level) async {
      await openRow(tester, 'Effort');
      await tester.tap(find.byKey(ValueKey('choice-$level')));
      await tester.pump();
    }

    /// The row's pick marked with a check, among the list shown.
    Finder marked(String id) => find.descendant(
      of: find.byKey(ValueKey('choice-$id')),
      matching: find.byIcon(Icons.check),
    );

    Future<void> closePopup(WidgetTester tester) async {
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await _frames(tester);
    }

    testWidgets('one box holds the field and every control', (tester) async {
      await open(tester, running: running);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      final box = find.byKey(const ValueKey('composer'));
      expect(box, findsOneWidget);
      // The pane's own panel is the box: no frame of its own around the field.
      expect(
        find.ancestor(
          of: find.byType(TextField),
          matching: find.byType(TuiBox),
        ),
        findsNothing,
      );
      // No sessions toggle among them: the sidebar has its own «.
      expect(find.byIcon(Icons.view_sidebar), findsNothing);
      expect(find.byIcon(Icons.view_sidebar_outlined), findsNothing);
      for (final inside in <Finder>[
        find.byIcon(Icons.add_photo_alternate_outlined),
        find.byType(MenuButton<Object>),
        find.byType(ContextGauge),
        find.byKey(const ValueKey('mode-chip')),
        find.byKey(const ValueKey('info-chip')),
        find.byIcon(Icons.send),
      ]) {
        expect(
          find.descendant(of: box, matching: inside),
          findsOneWidget,
          reason: '$inside',
        );
      }
      // The field is on top, the controls along the bottom of the box.
      expect(
        tester.getTopLeft(find.byType(TextField)).dy,
        lessThan(tester.getTopLeft(find.byIcon(Icons.send)).dy),
      );
    });

    testWidgets("everything fits on one row at a phone's width", (
      tester,
    ) async {
      await open(tester, running: running, size: const Size(360, 740));
      await tester.tap(find.text('SESSIONS ON THIS HOST'));
      await _settlePickUp(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      final ys = {
        for (final f in <Finder>[
          find.byIcon(Icons.add_photo_alternate_outlined),
          find.byType(ContextGauge),
          find.byKey(const ValueKey('mode-chip')),
          find.byKey(const ValueKey('info-chip')),
          find.byIcon(Icons.send),
        ])
          tester.getCenter(f).dy.round(),
      };
      expect(ys, hasLength(1));
      expect(tester.takeException(), isNull);
    });

    testWidgets('the gauge is a symbol, its words only a label', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await open(tester, running: running);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      expect(find.text('Context 45%'), findsNothing);
      expect(
        find.bySemanticsLabel(RegExp(r'^Session: .*context 45%')),
        findsOneWidget,
      );
      expect(
        tester.widget<ContextGauge>(find.byType(ContextGauge)).warn,
        isFalse,
      );
      semantics.dispose();
    });

    /// Lets an attach come up and type, as [_deliver] waits for it to.
    Future<void> typing(WidgetTester tester) async {
      for (var turn = 0; turn < 12; turn++) {
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }

    testWidgets('a session watched live takes a model from the chip: '
        '/model <alias> typed into it, and the chip follows its record', (
      tester,
    ) async {
      final shell = await open(tester, running: running);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      expect(find.text('Opus 5.5'), findsOneWidget);
      await pick(tester, 'haiku');
      await typing(tester);
      // Into the session itself, through its attach, as a message goes; not
      // through a control request, which only chat's own Claude reads.
      expect(shell.commands.any((c) => c.contains('attach')), isTrue);
      expect(shell.typed.single.first, '/model haiku');
      expect(shell.written, isEmpty);
      // Not taken until the session records it.
      expect(find.text('Opus 5.5'), findsOneWidget);

      // As Claude Code 2.1.287 records it.
      shell.adds({
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '<command-name>/model</command-name>\n'
              '<command-message>model</command-message>\n'
              '<command-args>haiku</command-args>',
        },
      });
      shell.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Set model to Haiku 4.5 for this session '
            'only</local-command-stdout>',
      });
      await _settlePickUp(tester);
      expect(find.text('Haiku'), findsOneWidget);
      expect(find.text('Sending…'), findsNothing);
      // The picker marks it, and only it.
      await openRow(tester, 'Model');
      expect(marked('haiku'), findsOneWidget);
      expect(marked('opus'), findsNothing);
      await closePopup(tester);

      // And the next reply names the full model.
      shell.adds({
        'type': 'assistant',
        'message': {
          'id': 'm2',
          'model': 'claude-haiku-4-5-20251001',
          'stop_reason': 'end_turn',
          'content': [
            {'type': 'text', 'text': 'ok'},
          ],
        },
      });
      await _settlePickUp(tester);
      expect(find.text('Haiku 4.5'), findsOneWidget);
    });

    testWidgets('a /model the session refused leaves the chip as it was', (
      tester,
    ) async {
      final shell = await open(tester, running: running);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      shell.adds({
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '<command-name>/model</command-name>\n'
              '<command-args>fable</command-args>',
        },
      });
      shell.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Model not available</local-command-stdout>',
      });
      await _settlePickUp(tester);
      expect(find.text('Opus 5.5'), findsOneWidget);
      expect(find.text('Fable'), findsNothing);
    });

    testWidgets('a session that is only watched, open at a terminal in no '
        'pane, shows its model and cannot change it from here', (tester) async {
      final shell = await open(
        tester,
        running: {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
        size: const Size(700, 800),
      );
      await _continue(tester, 'dev-e0');
      expect(find.text('Opus 5.5'), findsOneWidget);
      final before = shell.commands.length;
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await _frames(tester);
      // The details say why it cannot be changed, and offer no list.
      expect(find.text(ClaudeChat.modelReadOnlyHint), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-Model')), findsNothing);
      expect(find.text('Haiku'), findsNothing);
      await typing(tester);
      expect(shell.commands.length, before);
      expect(shell.written, isEmpty);
      expect(shell.paneTyped, isEmpty);
      expect(shell.typed, isEmpty);
    });

    testWidgets('a new chat starts with the model picked', (tester) async {
      final shell = await open(tester);
      // Nothing is known of the model yet: no name is made up.
      expect(find.text('Session'), findsOneWidget);
      await pick(tester, 'sonnet');
      expect(find.text('Sonnet'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'why is nginx slow?');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      final started = shell.commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, contains('--permission-mode acceptEdits --model sonnet'));
    });

    testWidgets('a new chat whose --model the account cannot use says so', (
      tester,
    ) async {
      final shell = await open(tester);
      shell.background =
          "There's an issue with the selected model (fable). "
          'It may not exist or you may not have access to it.\n';
      await pick(tester, 'fable');
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      expect(
        shell.commands.firstWhere((c) => c.contains(' --bg ')),
        contains('--model fable'),
      );
      expect(find.textContaining('selected model (fable)'), findsWidgets);
    });

    testWidgets("Send sits at the box's right edge at every width", (
      tester,
    ) async {
      for (final size in [const Size(360, 740), const Size(1280, 800)]) {
        await open(tester, running: running, size: size);
        if (size.width < 840) {
          await tester.tap(find.text('SESSIONS ON THIS HOST'));
          await _settlePickUp(tester);
        }
        await tester.tap(find.text('the nightly build'));
        await _settlePickUp(tester);
        final box = find.byKey(const ValueKey('composer'));
        final send = tester.getTopRight(find.byIcon(Icons.send)).dx;
        expect(
          tester.getTopRight(box).dx - send,
          lessThan(30),
          reason: '$size',
        );
      }
    });

    testWidgets('a new chat with no model picked passes no --model', (
      tester,
    ) async {
      final shell = await open(tester);
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      final started = shell.commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, isNot(contains('--model')));
    });

    testWidgets("this chat's own Claude takes a pick as a set_model request "
        'and shows the model once the CLI accepts it', (tester) async {
      final shell = await open(
        tester,
        finished: _finished('cf58d27a', 'Zsh'),
        size: const Size(700, 800),
      );
      await _continue(tester, 'Zsh');
      shell.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'cf58d27a-0000-4000-8000-000000000000',
        'model': 'claude-opus-5-5',
      });
      await tester.pump();
      expect(find.text('Opus 5.5'), findsOneWidget);
      final process = shell.commands.length;
      await pick(tester, 'haiku');
      // No restart: the same process was written to.
      expect(shell.commands.length, process);
      final sent = jsonDecode(shell.written.last.trim()) as Map;
      expect(sent['type'], 'control_request');
      expect(sent['request'], {'subtype': 'set_model', 'model': 'haiku'});
      // Not claimed before the CLI said so.
      expect(find.text('Opus 5.5'), findsOneWidget);
      shell.event({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': sent['request_id']},
      });
      await tester.pump();
      expect(find.text('Haiku'), findsOneWidget);
    });

    testWidgets('a pick the CLI refuses is said, and the model stays', (
      tester,
    ) async {
      final shell = await open(
        tester,
        finished: _finished('cf58d27a', 'Zsh'),
        size: const Size(700, 800),
      );
      await _continue(tester, 'Zsh');
      shell.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'cf58d27a-0000-4000-8000-000000000000',
        'model': 'claude-opus-5-5',
      });
      await tester.pump();
      await pick(tester, 'haiku');
      final sent = jsonDecode(shell.written.last.trim()) as Map;
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'error',
          'request_id': sent['request_id'],
          'error': "Model 'haiku' not found",
        },
      });
      await tester.pump();
      expect(find.textContaining("Model 'haiku' not found"), findsOneWidget);
      expect(find.text('Opus 5.5'), findsOneWidget);
    });

    // Pictures of the composer for a review, written where COMPOSER_CAPTURES
    // names a folder and nowhere otherwise. Fonts are the test's own boxes: the
    // layout is the evidence, not the lettering.
    for (final (name, size, palette) in [
      ('phone_light', const Size(360, 740), TermulPalette.paper),
      ('phone_dark', const Size(360, 740), TermulPalette.mocha),
      ('desktop_light', const Size(1280, 800), TermulPalette.paper),
      ('desktop_dark', const Size(1280, 800), TermulPalette.mocha),
    ]) {
      testWidgets('captured: the composer, $name', (tester) async {
        final out = Platform.environment['COMPOSER_CAPTURES'];
        tester.view
          ..physicalSize = size
          ..devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        final shell = _Shell()
          ..history = history()
          ..listing = jsonEncode([running]);
        final session = LiveSession(host: _host, transport: (_, _) => shell);
        addTearDown(session.dispose);
        await session.connect(secrets: _NoSecrets());
        final key = GlobalKey();
        await tester.pumpWidget(
          MaterialApp(
            theme: TermulTheme.of(palette),
            home: RepaintBoundary(
              key: key,
              child: Scaffold(body: ChatPage(session: session)),
            ),
          ),
        );
        await _frames(tester);
        if (size.width < 840) {
          await tester.tap(find.text('SESSIONS ON THIS HOST'));
          await _settlePickUp(tester);
        }
        await tester.tap(find.text('the nightly build'));
        await _settlePickUp(tester);
        await tester.enterText(find.byType(TextField), 'is it **green** now?');
        await tester.pump();
        if (out != null) {
          final bytes = await tester.runAsync(() async {
            final boundary =
                key.currentContext!.findRenderObject()!
                    as RenderRepaintBoundary;
            final image = await boundary.toImage();
            final data = await image.toByteData(format: ui.ImageByteFormat.png);
            return data!.buffer.asUint8List();
          });
          File('$out/composer_$name.png').writeAsBytesSync(bytes!);
        }
        expect(find.byType(ContextGauge), findsOneWidget);
        expect(tester.takeException(), isNull);
      });
    }

    testWidgets('a refused pick is not what the menu marks or a restart '
        'passes', (tester) async {
      final shell = await open(
        tester,
        finished: _finished('cf58d27a', 'Zsh'),
        size: const Size(700, 800),
      );
      await _continue(tester, 'Zsh');
      shell.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'cf58d27a-0000-4000-8000-000000000000',
        'model': 'claude-sonnet-5-5',
      });
      await tester.pump();
      // Opus is accepted, then Haiku is refused.
      await pick(tester, 'opus');
      var sent = jsonDecode(shell.written.last.trim()) as Map;
      shell.event({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': sent['request_id']},
      });
      await tester.pump();
      await pick(tester, 'haiku');
      sent = jsonDecode(shell.written.last.trim()) as Map;
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'error',
          'request_id': sent['request_id'],
          'error': 'not allowed',
        },
      });
      await tester.pump();
      expect(find.text('Opus'), findsOneWidget);
      // The picker marks Opus, not Haiku.
      await openRow(tester, 'Model');
      expect(marked('opus'), findsOneWidget);
      expect(marked('haiku'), findsNothing);
      await closePopup(tester);
      // And a restart starts on Opus.
      await tester.tap(find.byType(MenuButton<Object>));
      await tester.pump();
      await _frames(tester);
      await tester.tap(find.text('Restart Claude'));
      await _settlePickUp(tester);
      final restarted = shell.commands.last;
      expect(restarted, contains('--model opus'));
      expect(restarted, isNot(contains('haiku')));
    });

    testWidgets('a read-only chip carries its hint for a screen reader', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await open(
        tester,
        running: {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
        size: const Size(700, 800),
      );
      await _continue(tester, 'dev-e0');
      expect(
        tester.getSemantics(find.byKey(const ValueKey('info-chip'))).hint,
        ClaudeChat.modelReadOnlyHint,
      );
      semantics.dispose();
    });

    test('a model id reads as a short name', () {
      expect(ChatModel.shortName('claude-opus-5-5'), 'Opus 5.5');
      expect(ChatModel.shortName('claude-haiku-4-5-20251001'), 'Haiku 4.5');
      expect(ChatModel.shortName('claude-fable-5-1'), 'Fable 5.1');
      expect(ChatModel.shortName('claude-opus-5'), 'Opus 5');
      expect(ChatModel.shortName('claude-opus-5-5[1m]'), 'Opus 5.5');
      expect(ChatModel.shortName('sonnet'), 'Sonnet');
      expect(ChatModel.shortName('<synthetic>'), isNull);
    });

    test('only an alias the picker offers reaches the command line', () {
      expect(
        ClaudeChat.command(model: 'opus'),
        contains('--permission-prompt-tool stdio --model opus'),
      );
      expect(ClaudeChat.command(model: 'default'), isNot(contains('--model')));
      expect(
        ClaudeChat.command(model: 'x; touch pwned'),
        isNot(contains('--model')),
      );
      expect(
        ClaudeChat.backgroundCommand('hi', model: r'$(touch pwned)'),
        isNot(contains('--model')),
      );
    });

    test('only a level the picker offers reaches the command line as '
        '--effort, and none passes no flag', () {
      expect(
        ClaudeChat.command(model: 'opus', effort: 'high'),
        contains('--permission-prompt-tool stdio --model opus --effort high'),
      );
      expect(
        ClaudeChat.command(effort: 'max'),
        contains('--permission-prompt-tool stdio --effort max'),
      );
      expect(ClaudeChat.command(), isNot(contains('--effort')));
      expect(
        ClaudeChat.command(effort: 'x; touch pwned'),
        isNot(contains('--effort')),
      );
      expect(
        ClaudeChat.backgroundCommand('hi', effort: 'low'),
        contains('--permission-mode acceptEdits --effort low -- '),
      );
      expect(
        ClaudeChat.backgroundCommand('hi', model: 'haiku', effort: 'xhigh'),
        contains('--model haiku --effort xhigh'),
      );
      expect(ClaudeChat.backgroundCommand('hi'), isNot(contains('--effort')));
      expect(
        ClaudeChat.backgroundCommand('hi', effort: r'$(touch pwned)'),
        isNot(contains('--effort')),
      );
    });

    testWidgets('a new chat starts with the effort picked', (tester) async {
      final shell = await open(tester);
      // Nothing says an effort yet: none is drawn.
      expect(find.text('high'), findsNothing);
      await pickEffort(tester, 'high');
      expect(find.text('high'), findsOneWidget);
      // The picker marks it, and only it, and lists the others.
      await openRow(tester, 'Effort');
      expect(marked('high'), findsOneWidget);
      expect(marked('low'), findsNothing);
      expect(find.byKey(const ValueKey('choice-xhigh')), findsOneWidget);
      await closePopup(tester);
      await tester.enterText(find.byType(TextField), 'why is nginx slow?');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      final started = shell.commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, contains('--effort high'));
    });

    testWidgets('a new chat with no effort picked passes no --effort', (
      tester,
    ) async {
      final shell = await open(tester);
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      final started = shell.commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, isNot(contains('--effort')));
    });

    testWidgets("this chat's own Claude takes an effort as an "
        'apply_flag_settings request, shows it once accepted, and a restart '
        'passes it', (tester) async {
      final shell = await open(
        tester,
        finished: _finished('cf58d27a', 'Zsh'),
        size: const Size(700, 800),
      );
      await _continue(tester, 'Zsh');
      shell.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'cf58d27a-0000-4000-8000-000000000000',
        'model': 'claude-opus-5-5',
      });
      await tester.pump();
      final process = shell.commands.length;
      await pickEffort(tester, 'high');
      // No restart: the same process was written to.
      expect(shell.commands.length, process);
      var sent = jsonDecode(shell.written.last.trim()) as Map;
      expect(sent['type'], 'control_request');
      expect(sent['request'], {
        'subtype': 'apply_flag_settings',
        'settings': {'effortLevel': 'high'},
      });
      // Not claimed before the CLI said so.
      expect(find.text('high'), findsNothing);
      shell.event({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': sent['request_id']},
      });
      await tester.pump();
      expect(find.text('high'), findsOneWidget);

      // A refusal is said, and the level stays.
      await pickEffort(tester, 'low');
      sent = jsonDecode(shell.written.last.trim()) as Map;
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'error',
          'request_id': sent['request_id'],
          'error': 'not allowed',
        },
      });
      await tester.pump();
      expect(find.textContaining('effort was not changed'), findsOneWidget);
      expect(find.text('high'), findsOneWidget);

      await tester.tap(find.byType(MenuButton<Object>));
      await tester.pump();
      await _frames(tester);
      await tester.tap(find.text('Restart Claude'));
      await _settlePickUp(tester);
      final restarted = shell.commands.last;
      expect(restarted, contains('--effort high'));
      expect(restarted, isNot(contains('low')));
    });

    testWidgets('a session watched live takes an effort from the chip: '
        '/effort <level> typed into it, and the chip follows its record', (
      tester,
    ) async {
      final shell = await open(tester, running: running);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      // Before the pick, the details say what it also does to the host.
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await _frames(tester);
      expect(
        find.text(
          'Typed as /effort into the session. '
          '${ClaudeChat.effortDefaultNotice}',
        ),
        findsOneWidget,
      );
      await closePopup(tester);
      await pickEffort(tester, 'high');
      await typing(tester);
      expect(shell.typed.single.first, '/effort high');
      expect(shell.written, isEmpty);
      // Not taken until the session records it.
      expect(find.text('high'), findsNothing);
      // As Claude Code 2.1.287 records it.
      shell.adds({
        'type': 'user',
        'message': {
          'role': 'user',
          'content':
              '<command-name>/effort</command-name>\n'
              '<command-message>effort</command-message>\n'
              '<command-args>high</command-args>',
        },
      });
      shell.adds({
        'type': 'system',
        'subtype': 'local_command',
        'content':
            '<local-command-stdout>Set effort level to high (saved as your '
            'default for new sessions): Comprehensive implementation'
            '</local-command-stdout>',
      });
      await _settlePickUp(tester);
      expect(find.text('high'), findsOneWidget);
      // And after it applies, said in the chat.
      expect(find.text(ClaudeChat.effortDefaultNotice), findsOneWidget);
    });

    testWidgets('a session that is only watched shows no effort to pick, says '
        'why, and types nothing', (tester) async {
      final shell = await open(
        tester,
        running: {
          'pid': 1259765,
          'cwd': '/home/me',
          'kind': 'interactive',
          'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
          'name': 'dev-e0',
          'status': 'idle',
        },
        size: const Size(700, 800),
      );
      await _continue(tester, 'dev-e0');
      final before = shell.commands.length;
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await _frames(tester);
      expect(find.text(ClaudeChat.effortReadOnlyHint), findsOneWidget);
      expect(find.byKey(const ValueKey('detail-Effort')), findsNothing);
      await typing(tester);
      expect(shell.commands.length, before);
      expect(shell.written, isEmpty);
      expect(shell.paneTyped, isEmpty);
      expect(shell.typed, isEmpty);
    });
  });

  group('a file dropped on a desktop chat goes into the box as a path', () {
    const local = HostProfile(
      id: localHostId,
      label: 'Local',
      host: 'local',
      username: 'me',
    );

    Future<_Shell> chatOn(WidgetTester tester, HostProfile host) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(host: host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      await tester.tap(find.byType(TextField));
      await tester.pump();
      return shell;
    }

    String box(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    Future<void> drop(WidgetTester tester, List<String> paths) async {
      await tester.runAsync(() async {
        await dropOnTerminal(tester, paths, on: find.byType(TextField));
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
    }

    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('chat-drop'));
    tearDown(() => dir.deleteSync(recursive: true));

    final linux = TargetPlatformVariant.only(TargetPlatform.linux);

    testWidgets('in a Local shell its own path goes in at the caret, '
        'nothing uploaded, and a folder too', (tester) async {
      final shell = await chatOn(tester, local);
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      final spaced = File('${dir.path}/my notes.txt')..writeAsStringSync('x');
      final folder = Directory('${dir.path}/sub')..createSync();
      await tester.enterText(find.byType(TextField), 'read  now');
      await tester.pump();
      tester.widget<TextField>(find.byType(TextField)).controller!.selection =
          const TextSelection.collapsed(offset: 5);
      await drop(tester, [file.path, spaced.path, folder.path]);
      expect(
        box(tester),
        'read ${file.path} "${spaced.path}" ${folder.path}  now',
      );
      expect(shell.uploaded, isEmpty);
    }, variant: linux);

    testWidgets('on an SSH host it is uploaded and the uploaded path goes '
        'in; a folder is refused', (tester) async {
      final shell = await chatOn(tester, _host);
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      final folder = Directory('${dir.path}/sub')..createSync();
      await drop(tester, [file.path, folder.path]);
      expect(shell.uploaded.single, matches(RegExp(r'^\d+-notes\.txt$')));
      expect(box(tester), matches(RegExp(r'^/tmp/\d+-notes\.txt $')));
      // What the desktop e2e reads back: the path in the box is exactly where
      // the host has the file, and the Transfers row names it plainly.
      expect(box(tester), '/tmp/${shell.uploaded.single} ');
      expect(transfers.items.first.name, 'notes.txt');
      expect(
        find.textContaining('A folder cannot be uploaded: sub'),
        findsOneWidget,
      );
      await tester.pumpAndSettle(const Duration(seconds: 6));
    }, variant: linux);

    testWidgets('a late upload goes in after a selection, never over it, '
        'and a quote in a spaced path is escaped', (tester) async {
      final shell = await chatOn(tester, _host);
      final file = File('${dir.path}/my "q" notes.txt')..writeAsStringSync('x');
      await tester.enterText(find.byType(TextField), 'keep this sentence');
      await tester.pump();
      final controller = tester
          .widget<TextField>(find.byType(TextField))
          .controller!;
      controller.selection = const TextSelection(
        baseOffset: 0,
        extentOffset: 18,
      );
      await drop(tester, [file.path]);
      expect(shell.uploaded.single, endsWith('-my "q" notes.txt'));
      expect(
        box(tester),
        matches(
          RegExp(r'^keep this sentence "/tmp/\d+-my \\"q\\" notes\.txt" $'),
        ),
      );
    }, variant: linux);

    for (final (label, host) in [
      ('a Local drop uploads', local),
      (
        'a WSL host uploads',
        const HostProfile(
          id: 'wsl:Ubuntu',
          label: 'WSL',
          host: 'wsl',
          username: 'me',
        ),
      ),
    ]) {
      testWidgets('on Windows $label', (tester) async {
        final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
        final shell = await chatOn(tester, host);
        await drop(tester, [file.path]);
        expect(shell.uploaded.single, matches(RegExp(r'^\d+-notes\.txt$')));
        expect(box(tester), matches(RegExp(r'^/tmp/\d+-notes\.txt $')));
      }, variant: TargetPlatformVariant.only(TargetPlatform.windows));
    }

    testWidgets('C1 and bidi controls in a name are refused', (tester) async {
      final shell = await chatOn(tester, local);
      final spoof = File('${dir.path}/a\u202egpj.txt')..writeAsStringSync('x');
      final c1 = File('${dir.path}/a\u0085b.txt')..writeAsStringSync('x');
      final png = File('${dir.path}/a\u202egnp.png')..writeAsBytesSync([1]);
      await drop(tester, [spoof.path, c1.path, png.path]);
      expect(box(tester), isEmpty);
      expect(
        find.textContaining('holds a control character'),
        findsNWidgets(3),
      );
      expect(shell.uploaded, isEmpty);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    }, variant: linux);

    testWidgets('a name holding a control character is refused, and a '
        'picture is still a card', (tester) async {
      final shell = await chatOn(tester, local);
      final odd = File('${dir.path}/a\nb.txt')..writeAsStringSync('x');
      final shot = File('${dir.path}/shot.png')
        ..writeAsBytesSync(
          base64Decode(
            'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR4nGP4z8DwHwAFAAH/q842iQAAAABJRU5ErkJggg==',
          ),
        );
      await drop(tester, [odd.path, shot.path]);
      expect(box(tester), '[Image #1] ');
      expect(find.textContaining('holds a control character'), findsOneWidget);
      expect(shell.uploaded, isEmpty);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    }, variant: linux);
  });

  group('a share arriving while a chat shows goes into its box', () {
    final pixel = base64Decode(
      'iVBORw0KGgoAAAANSUhEUgAAAAEAAAABCAYAAAAfFcSJAAAADUlEQVR42mNkYPhfDwAChwGA'
      '60e6kgAAAABJRU5ErkJggg==',
    );
    late Directory dir;
    setUp(() => dir = Directory.systemTemp.createTempSync('chat-share'));
    tearDown(() => dir.deleteSync(recursive: true));

    Future<(_Shell, LiveSession)> chatOn(WidgetTester tester) async {
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      return (shell, session);
    }

    String box(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField)).controller!.text;

    /// The share, and the file work it starts let run.
    Future<void> share(
      WidgetTester tester,
      LiveSession session,
      List<Object> shares,
    ) async {
      await tester.runAsync(() async {
        session.queueChatShares(shares);
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();
    }

    testWidgets('a picture becomes a card and an [Image #N], and nothing '
        'is sent', (tester) async {
      final (shell, session) = await chatOn(tester);
      final before = shell.commands.length;
      final file = File('${dir.path}/shot.png')..writeAsBytesSync(pixel);
      await share(tester, session, [(path: file.path, name: 'shot.png')]);
      expect(box(tester), '[Image #1] ');
      expect(find.text('[Image #1] shot.png'), findsOneWidget);
      expect(shell.commands.length, before);
      expect(session.hasPendingChatShares, isFalse);
    });

    testWidgets('a text lands at the caret, trimmed, and is not sent', (
      tester,
    ) async {
      final (shell, session) = await chatOn(tester);
      final before = shell.commands.length;
      await tester.enterText(find.byType(TextField), 'look:');
      await tester.pump();
      await share(tester, session, ['\nhttps://example.com/a\n']);
      expect(box(tester), 'look: https://example.com/a ');
      expect(shell.commands.length, before);
    });

    testWidgets('a file that is not a picture goes in as its uploaded path', (
      tester,
    ) async {
      final (shell, session) = await chatOn(tester);
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(shell.uploaded.single, matches(RegExp(r'^\d+-notes\.txt$')));
      expect(box(tester), matches(RegExp(r'^/tmp/\d+-notes\.txt $')));
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('a file shared to a host that takes no uploads is refused, '
        'and adds nothing', (tester) async {
      final inner = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh config fix')]);
      final session = LiveSession(
        host: _host,
        transport: (_, _) => _NoUploadShell(inner),
      );
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'Zsh config fix');
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(box(tester), isEmpty);
      expect(find.text('This session cannot take notes.txt.'), findsOneWidget);
      expect(inner.uploaded, isEmpty);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('an upload that fails says so, and adds nothing', (
      tester,
    ) async {
      final (shell, session) = await chatOn(tester);
      shell.failUploads = 1;
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(shell.uploaded.single, matches(RegExp(r'^\d+-notes\.txt$')));
      expect(box(tester), isEmpty);
      expect(find.textContaining('Upload failed:'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('an upload cancelled from Transfers says nothing and adds '
        'nothing', (tester) async {
      final (shell, session) = await chatOn(tester);
      shell.cancelUploads = true;
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(shell.uploaded.single, matches(RegExp(r'^\d+-notes\.txt$')));
      expect(box(tester), isEmpty);
      expect(find.textContaining('Upload failed'), findsNothing);
    });

    testWidgets('a text shared into a read-only session is refused, and adds '
        'nothing', (tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          {
            'pid': 1259765,
            'cwd': '/home/me',
            'kind': 'interactive',
            'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
            'name': 'dev-e0',
            'status': 'idle',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'dev-e0');
      await share(tester, session, ['https://example.com/a']);
      expect(box(tester), isEmpty);
      expect(find.textContaining('this session is read-only'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('a file shared into a read-only session is refused before it '
        'is uploaded, with a toast, and the box stays empty', (tester) async {
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          {
            'pid': 1259765,
            'cwd': '/home/me',
            'kind': 'interactive',
            'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
            'name': 'dev-e0',
            'status': 'idle',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.pump();
      await _continue(tester, 'dev-e0');
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(shell.uploaded, isEmpty, reason: 'nothing uploaded for nothing');
      expect(box(tester), isEmpty);
      expect(find.textContaining('this session is read-only'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('a file whose upload outlasts the chat being able to take it '
        'is said not added, with where it went, and the box stays empty', (
      tester,
    ) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          _finished('cf58d27a', 'Zsh config fix'),
          {
            'pid': 1259765,
            'cwd': '/home/me',
            'kind': 'interactive',
            'sessionId': '456d3c0e-2a17-4943-a2f4-6cdd25893a19',
            'name': 'dev-e0',
            'status': 'idle',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      await tester.tap(find.text('Zsh config fix'));
      await _settlePickUp(tester);

      // The upload starts while the chat takes files, and waits.
      shell.uploadGate = Completer<void>();
      final file = File('${dir.path}/notes.txt')..writeAsStringSync('x');
      await share(tester, session, [(path: file.path, name: 'notes.txt')]);
      expect(shell.uploaded, hasLength(1));

      // Meanwhile the chat goes to a session that is read-only from here.
      await tester.tap(find.text('dev-e0'));
      await _settlePickUp(tester);
      await tester.runAsync(() async {
        shell.uploadGate!.complete();
        await Future<void>.delayed(const Duration(milliseconds: 200));
      });
      await tester.pump();

      expect(box(tester), isEmpty);
      expect(
        find.textContaining('turned read-only while notes.txt was uploading'),
        findsOneWidget,
      );
      expect(find.textContaining('/tmp/'), findsWidgets);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('two shared files of one name are two files on the host, not '
        'one overwriting the other', (tester) async {
      final (shell, session) = await chatOn(tester);
      Directory('${dir.path}/a').createSync();
      Directory('${dir.path}/b').createSync();
      final one = File('${dir.path}/a/notes.txt')..writeAsStringSync('one');
      final two = File('${dir.path}/b/notes.txt')..writeAsStringSync('two');
      await share(tester, session, [
        (path: one.path, name: 'notes.txt'),
        (path: two.path, name: 'notes.txt'),
      ]);
      expect(shell.uploaded, hasLength(2));
      expect(shell.uploaded[0], isNot(shell.uploaded[1]));
      final paths = RegExp(r'/tmp/\d+-notes\.txt').allMatches(box(tester));
      expect(paths, hasLength(2));
      expect(paths.first.group(0), isNot(paths.last.group(0)));
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });

    testWidgets('a text over the limit and a name with a control character '
        'are refused, and add nothing', (tester) async {
      final (_, session) = await chatOn(tester);
      final odd = File('${dir.path}/a\u0085b.png')..writeAsBytesSync(pixel);
      await share(tester, session, [
        'x' * (64 * 1024 + 1),
        (path: odd.path, name: 'a\u0085b.png'),
      ]);
      expect(box(tester), isEmpty);
      expect(find.textContaining('too long to add'), findsOneWidget);
      expect(find.textContaining('control character'), findsOneWidget);
      await tester.pumpAndSettle(const Duration(seconds: 6));
    });
  });

  // Measurements for #215, run with CHAT_BENCH=1: debug-mode (JIT, asserts on)
  // widget-test numbers, so only their ratios and counts carry over to a
  // release build. No raster time is included.
  group('chat performance, measured', () {
    final on = Platform.environment['CHAT_BENCH'] != null;

    Map<String, Object?> text(
      String id,
      String body, {
      String role = 'assistant',
    }) => role == 'user'
        ? {
            'type': 'user',
            'message': {'role': 'user', 'content': body},
          }
        : {
            'type': 'assistant',
            'message': {
              'id': id,
              'role': 'assistant',
              'model': 'claude-opus-5-5',
              'stop_reason': 'end_turn',
              'usage': {'input_tokens': 1, 'cache_read_input_tokens': 50000},
              'content': [
                {'type': 'text', 'text': body},
              ],
            },
          };

    const prose =
        '## Findings\n\nThe **nightly** build fails at the `lint` step. See '
        '[the log](https://example.com/log).\n\n- first point about the cache\n'
        '- second point about the runner\n- third point with `code`\n';
    final code =
        '```dart\n${List.generate(8, (i) => 'final value$i = compute($i);').join('\n')}\n```';

    /// About [n] entries: user text, prose, code, and a tool call with its
    /// result, in turn.
    String longHistory(int n) {
      final lines = <Map<String, Object?>>[];
      var i = 0;
      while (lines.length < n) {
        lines.add(text('', 'question $i about the build?', role: 'user'));
        lines.add(text('p$i', prose));
        lines.add(text('c$i', 'Here is the change:\n\n$code'));
        lines.add({
          'type': 'assistant',
          'message': {
            'id': 't$i',
            'role': 'assistant',
            'model': 'claude-opus-5-5',
            'stop_reason': 'tool_use',
            'usage': {'input_tokens': 1, 'cache_read_input_tokens': 50000},
            'content': [
              {
                'type': 'tool_use',
                'id': 'tu$i',
                'name': 'Bash',
                'input': {'command': 'ls -la /srv/app', 'description': 'list'},
              },
            ],
          },
        });
        lines.add({
          'type': 'user',
          'message': {
            'role': 'user',
            'content': [
              {
                'type': 'tool_result',
                'tool_use_id': 'tu$i',
                'content': 'total 8\ndrwxr-xr-x 2 me me 4096 Oct 2 file$i',
              },
            ],
          },
        });
        i++;
      }
      return _history(lines.take(n).toList());
    }

    String pct(List<int> us, double q) {
      final sorted = [...us]..sort();
      return (sorted[((sorted.length - 1) * q).round()] / 1000).toStringAsFixed(
        1,
      );
    }

    String stats(List<int> us) =>
        'n=${us.length} mean=${(us.reduce((a, b) => a + b) / us.length / 1000).toStringAsFixed(1)}ms '
        'p95=${pct(us, 0.95)}ms max=${pct(us, 1)}ms';

    final rebuilds = <String, int>{};
    void count() => debugOnRebuildDirtyWidget = (element, _) {
      final name = element.widget.runtimeType.toString();
      rebuilds[name] = (rebuilds[name] ?? 0) + 1;
    };
    String top() {
      final rows = rebuilds.entries.toList()
        ..sort((a, b) => b.value.compareTo(a.value));
      return rows.take(8).map((e) => '${e.key}=${e.value}').join(' ');
    }

    Future<List<int>> frames(
      WidgetTester tester,
      int n, [
      Duration step = const Duration(milliseconds: 16),
    ]) async {
      final us = <int>[];
      for (var i = 0; i < n; i++) {
        final w = Stopwatch()..start();
        await tester.pump(step);
        us.add(w.elapsedMicroseconds);
      }
      return us;
    }

    Future<_Shell> pickUp(WidgetTester tester, String history) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..history = history
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'idle',
            'state': 'done',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      return shell;
    }

    testWidgets('a live event builds its own row only: every older reply '
        'keeps what it parsed', (tester) async {
      final shell = await pickUp(tester, longHistory(50));
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      // What each reply on screen drew with before the event.
      final was = {
        for (final element in find.byType(MarkdownBody).evaluate())
          element: element.widget,
      };
      expect(was, isNotEmpty);
      shell.follow!.add(
        Uint8List.fromList(
          utf8.encode('${jsonEncode(text('live1', 'a **new** reply'))}\n'),
        ),
      );
      await _frames(tester);
      expect(find.textContaining('new'), findsWidgets);
      final kept = was.entries.where((e) => e.key.mounted).toList();
      expect(kept, isNotEmpty, reason: 'some older replies are still shown');
      // The very same widget: nothing was parsed or built again for it.
      expect(
        kept.where((e) => !identical(e.key.widget, e.value)),
        isEmpty,
        reason: 'an older reply was handed a new Markdown to build',
      );
    });

    testWidgets('the sidebar of a session that is not connected says to '
        'connect it, and asks the host for nothing', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell();
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      expect(
        find.text('Connect this session to see its Claude sessions.'),
        findsOneWidget,
      );
      expect(shell.commands.where((c) => c.contains('agents --json')), isEmpty);
    });

    testWidgets('a poll that finds nothing new redraws nothing outside the '
        'sidebar, and one that does updates the sidebar', (tester) async {
      final shell = await pickUp(tester, longHistory(10));
      await _frames(tester);
      var page = 0;
      debugOnRebuildDirtyWidget = (element, _) {
        if (element.widget is ChatPage) page++;
      };
      addTearDown(() => debugOnRebuildDirtyWidget = null);
      final asked = shell.commands
          .where((c) => c.contains('agents --json'))
          .length;
      await tester.pump(const Duration(seconds: 6));
      await _frames(tester);
      expect(
        shell.commands.where((c) => c.contains('agents --json')).length,
        greaterThan(asked),
        reason: 'the poll ran',
      );
      expect(page, 0, reason: 'nothing changed, so nothing was redrawn');
      expect(find.textContaining('idle'), findsWidgets);

      // The session starts working: the sidebar shows it, the page still
      // is not rebuilt.
      shell.listing = jsonEncode([
        {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'busy',
          'state': 'working',
        },
      ]);
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      debugOnRebuildDirtyWidget = null;
      expect(find.textContaining('working ·'), findsOneWidget);
      expect(page, 0);
    });

    testWidgets(
      'open a long session',
      (tester) async {
        final history = longHistory(2000);
        final rss0 = ProcessInfo.currentRss;
        final shell = await pickUp(tester, history);
        rebuilds.clear();
        count();
        final w = Stopwatch()..start();
        await tester.tap(find.text('the nightly build'));
        await tester.pump();
        final first = w.elapsedMilliseconds;
        await _settlePickUp(tester);
        final total = w.elapsedMilliseconds;
        debugOnRebuildDirtyWidget = null;
        // ignore: avoid_print
        print(
          'BENCH open: transcript=${utf8.encode(history).length ~/ 1024}KB '
          'lines=2000 first-pump=${first}ms settled=${total}ms '
          'elements=${tester.allElements.length} '
          'rss+${(ProcessInfo.currentRss - rss0) ~/ (1024 * 1024)}MB '
          'commands=${shell.commands.length}\nBENCH open rebuilds: ${top()}',
        );
      },
      skip: !on,
      timeout: const Timeout(Duration(minutes: 5)),
    );

    testWidgets(
      'stream 200 events into a conversation, and scroll',
      (tester) async {
        final shell = await pickUp(tester, longHistory(500));
        await tester.tap(find.text('the nightly build'));
        await _settlePickUp(tester);
        await _frames(tester);
        rebuilds.clear();
        count();
        final per = <int>[];
        for (var i = 0; i < 200; i++) {
          final w = Stopwatch()..start();
          shell.follow?.add(
            Uint8List.fromList(
              utf8.encode(
                '${jsonEncode(text('s$i', '$prose\nstreamed event $i'))}\n',
              ),
            ),
          );
          await tester.pump(const Duration(milliseconds: 16));
          per.add(w.elapsedMicroseconds);
        }
        debugOnRebuildDirtyWidget = null;
        // ignore: avoid_print
        print(
          'BENCH stream (500-entry session, 200 events, follow on): '
          '${stats(per)}\nBENCH stream rebuilds (total over 200 events): ${top()}\n'
          'BENCH per event: ${rebuilds.entries.map((e) => '${e.key}=${(e.value / 200).toStringAsFixed(1)}').take(6).join(' ')}',
        );

        // Scrolling through it.
        rebuilds.clear();
        count();
        final scroll = <int>[];
        for (var i = 0; i < 8; i++) {
          await tester.fling(
            find.byType(CustomScrollView),
            const Offset(0, 600),
            2500,
          );
          scroll.addAll(await frames(tester, 40));
        }
        debugOnRebuildDirtyWidget = null;
        // ignore: avoid_print
        print(
          'BENCH scroll (8 flings): ${stats(scroll)}\n'
          'BENCH scroll rebuilds: ${top()}',
        );
      },
      skip: !on,
      timeout: const Timeout(Duration(minutes: 5)),
    );

    testWidgets(
      'an idle minute',
      (tester) async {
        final shell = await pickUp(tester, longHistory(200));
        await tester.tap(find.text('the nightly build'));
        await _settlePickUp(tester);
        final before = shell.commands.length;
        rebuilds.clear();
        count();
        final us = <int>[];
        for (var s = 0; s < 60; s++) {
          final w = Stopwatch()..start();
          await tester.pump(const Duration(seconds: 1));
          us.add(w.elapsedMicroseconds);
        }
        debugOnRebuildDirtyWidget = null;
        final polled = shell.commands.skip(before).toList();
        final kinds = <String, int>{};
        for (final c in polled) {
          final k = c.contains('agents --json')
              ? 'agents'
              : c.contains('/usage')
              ? 'usage'
              : c.contains('/tasks')
              ? 'tasks'
              : c.contains(' -f ')
              ? 'follow'
              : 'other';
          kinds[k] = (kinds[k] ?? 0) + 1;
        }
        // ignore: avoid_print
        print(
          'BENCH idle 60s: frames ${stats(us)} host commands=${polled.length} '
          '$kinds\nBENCH idle rebuilds: ${top()}',
        );
      },
      skip: !on,
      timeout: const Timeout(Duration(minutes: 5)),
    );
  });

  group('the folder a new chat starts in', () {
    const trust =
        'Workspace not trusted. The home directory is trusted one session at '
        'a time — start this from an interactive terminal there, or from a '
        'project directory.\n';

    Future<_BrowseShell> page(
      WidgetTester tester, {
      Map<String, Object> saved = const {},
      Size size = const Size(1280, 800),
      String? background,
      List<Map<String, Object?>> sessions = const [],
    }) async {
      SharedPreferences.setMockInitialValues(saved);
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _BrowseShell()..listing = jsonEncode(sessions);
      if (background != null) shell.background = background;
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await tester.pump();
      return shell;
    }

    Finder dialogField() => find.descendant(
      of: find.byType(TuiDialog),
      matching: find.byType(EditableText),
    );

    Future<void> openPicker(WidgetTester tester) async {
      await tester.tap(find.textContaining('▸ '));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
    }

    testWidgets('a new chat shows the host root as its folder', (tester) async {
      final semantics = tester.ensureSemantics();
      await page(tester);
      expect(find.text('▸ app'), findsOneWidget);
      expect(find.bySemanticsLabel('Folder /srv/app'), findsOneWidget);
      semantics.dispose();
    });

    testWidgets('a typed path is where the chat starts, remembered for the '
        'host', (tester) async {
      final shell = await page(tester);
      await openPicker(tester);
      await tester.enterText(dialogField(), '/srv/proj');
      await tester.tap(find.text('USE THIS FOLDER'));
      await _frames(tester);
      expect(find.text('▸ proj'), findsOneWidget);
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      final started = shell.commands.firstWhere((c) => c.contains(' --bg '));
      expect(started, contains('/srv/proj'));
      expect(
        (await SharedPreferences.getInstance()).getString(
          'sshbox.chat.folder.host-1',
        ),
        '/srv/proj',
      );
    });

    testWidgets('what was remembered for this host is used', (tester) async {
      await page(tester, saved: {'sshbox.chat.folder.host-1': '/srv/proj'});
      expect(find.text('▸ proj'), findsOneWidget);
    });

    testWidgets('what was remembered for another host is not', (tester) async {
      await page(tester, saved: {'sshbox.chat.folder.host-2': '/srv/proj'});
      expect(find.text('▸ app'), findsOneWidget);
      expect(find.text('▸ proj'), findsNothing);
    });

    testWidgets('the home folder is warned about beforehand, and browsing '
        'to a project folder clears it', (tester) async {
      await page(tester, saved: {'sshbox.chat.folder.host-1': '/home/me'});
      expect(find.text('⚠ ▸ me'), findsOneWidget);
      expect(
        find.textContaining('will not start in the home folder'),
        findsOneWidget,
      );
      await openPicker(tester);
      expect(find.byKey(const ValueKey('folder-dev')), findsOneWidget);
      await tester.tap(find.byKey(const ValueKey('folder-dev')));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(
        tester.widget<EditableText>(dialogField()).controller.text,
        '/home/me/dev',
      );
      await tester.tap(find.text('USE THIS FOLDER'));
      await _frames(tester);
      expect(find.text('▸ dev'), findsOneWidget);
      expect(
        find.textContaining('will not start in the home folder'),
        findsNothing,
      );
    });

    testWidgets('a folder an earlier session ran in is offered', (
      tester,
    ) async {
      await page(
        tester,
        sessions: [
          {..._finished('cf58d27a', 'Zsh'), 'cwd': '/srv/other'},
        ],
      );
      await openPicker(tester);
      expect(find.text('Earlier sessions ran in'), findsOneWidget);
      await tester.tap(find.text('/srv/other'));
      await _frames(tester);
      expect(find.text('▸ other'), findsOneWidget);
    });

    testWidgets('a path with a control character is not taken', (tester) async {
      await page(tester);
      await openPicker(tester);
      await tester.enterText(dialogField(), '/srv/a\x07b');
      await tester.tap(find.text('USE THIS FOLDER'));
      await tester.pump();
      expect(find.textContaining('control character'), findsOneWidget);
      expect(find.byType(TuiDialog), findsOneWidget);
    });

    testWidgets('a start refused as untrusted offers another folder beside '
        'Retry and Remove', (tester) async {
      await page(tester, background: trust);
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      expect(find.textContaining('Not started in /srv/app'), findsOneWidget);
      expect(find.text('RETRY'), findsOneWidget);
      expect(find.text('REMOVE'), findsOneWidget);
      await tester.tap(find.text('CHOOSE ANOTHER FOLDER'));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.byType(TuiDialog), findsOneWidget);
      await tester.enterText(dialogField(), '/srv/proj');
      await tester.tap(find.text('USE THIS FOLDER'));
      await _frames(tester);
      expect(find.textContaining('Retry to start it there'), findsOneWidget);
      expect(find.text('▸ proj'), findsOneWidget);
    });

    testWidgets('any other failed start has no folder button', (tester) async {
      await page(tester, background: 'claude: command not found\n');
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await _settlePickUp(tester);
      expect(find.text('RETRY'), findsOneWidget);
      expect(find.text('CHOOSE ANOTHER FOLDER'), findsNothing);
    });
  });

  group('↑ goes back to the last message to edit it', () {
    const parent = '22222222-2222-4222-8222-222222222222';
    String transcript(String prompt) {
      final row = jsonEncode({
        'type': 'user',
        'uuid': '33333333-3333-4333-8333-333333333333',
        'parentUuid': parent,
        'message': {'role': 'user', 'content': prompt},
      });
      return '${utf8.encode(row).length}\n$row\n';
    }

    Future<_Shell> ownChat(WidgetTester tester, {bool answered = true}) async {
      tester.view
        ..physicalSize = const Size(700, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([_finished('cf58d27a', 'Zsh')]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await _continue(tester, 'Zsh');
      shell.event({
        'type': 'system',
        'subtype': 'init',
        'session_id': 'cf58d27a-0000-4000-8000-000000000000',
      });
      await tester.enterText(find.byType(TextField), 'check nginx');
      await tester.pump();
      await tester.tap(find.byIcon(Icons.send));
      await tester.pump();
      if (answered) {
        shell.event({
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'stop_reason': 'end_turn',
            'content': [
              {'type': 'text', 'text': 'it is fine'},
            ],
          },
        });
        shell.event({'type': 'result', 'subtype': 'success'});
        await tester.pump();
      }
      shell.history = transcript('check nginx');
      return shell;
    }

    TextField box(WidgetTester tester) =>
        tester.widget<TextField>(find.byType(TextField));

    testWidgets('in an empty box it puts the last message there, as a fork '
        'cut before it', (tester) async {
      final shell = await ownChat(tester);
      await tester.tap(find.byType(TextField));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _settlePickUp(tester);
      expect(box(tester).controller!.text, 'check nginx');
      expect(shell.commands.last, contains('--resume-session-at'));
      expect(shell.commands.last, contains('--fork-session'));
      expect(find.text('it is fine'), findsNothing);
      expect(find.textContaining('earlier branch stays'), findsOneWidget);
    });

    testWidgets('over a draft it does nothing, so the draft is not lost', (
      tester,
    ) async {
      final shell = await ownChat(tester);
      final before = shell.commands.length;
      await tester.enterText(find.byType(TextField), 'half a thought');
      await tester.pump();
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _settlePickUp(tester);
      expect(box(tester).controller!.text, 'half a thought');
      expect(shell.commands.length, before);
      expect(find.text('it is fine'), findsOneWidget);
    });

    testWidgets('the Edit button on the newest message does the same, and '
        'older ones have none', (tester) async {
      await ownChat(tester);
      expect(find.byTooltip('Edit this message'), findsOneWidget);
      await tester.tap(find.byTooltip('Edit this message'));
      await _settlePickUp(tester);
      expect(box(tester).controller!.text, 'check nginx');
      expect(find.byTooltip('Edit this message'), findsNothing);
    });

    testWidgets('Ctrl+Enter while the chat cannot send says why and keeps '
        'what was typed, instead of doing nothing', (tester) async {
      final shell = await ownChat(tester, answered: false);
      final before = shell.written.length;
      await tester.enterText(find.byType(TextField), 'a second thought');
      await tester.pump();
      await tester.runAsync(() async {
        await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
        await tester.sendKeyEvent(LogicalKeyboardKey.enter);
        await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
        await Future<void>.delayed(const Duration(milliseconds: 100));
      });
      await tester.pump();
      expect(find.textContaining('Claude is still answering'), findsOneWidget);
      expect(box(tester).controller!.text, 'a second thought');
      expect(shell.written, hasLength(before));
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('the Edit button over a draft never writes over it: the draft '
        'stays and the message it went back to is said', (tester) async {
      await ownChat(tester);
      await tester.enterText(find.byType(TextField), 'half a thought');
      await tester.pump();
      await tester.tap(find.byTooltip('Edit this message'));
      await _settlePickUp(tester);
      expect(box(tester).controller!.text, 'half a thought');
      expect(find.textContaining('the box has a draft'), findsOneWidget);
      expect(find.textContaining('check nginx'), findsWidgets);
      await tester.pumpAndSettle(const Duration(seconds: 9));
    });

    testWidgets('the Edit button is a semantics node of its own, and the '
        "bubble's text stays only the message", (tester) async {
      final semantics = tester.ensureSemantics();
      await ownChat(tester);
      final message = tester.getSemantics(find.text('check nginx').first);
      expect(message.label, 'check nginx');
      expect(message.label, isNot(contains('Edit')));
      final edit = tester.getSemantics(
        find.bySemanticsLabel('Edit this message'),
      );
      expect(edit.label, 'Edit this message');
      expect(edit.id, isNot(message.id));
      semantics.dispose();
    });

    testWidgets('while Claude answers it says so and goes nowhere', (
      tester,
    ) async {
      final shell = await ownChat(tester, answered: false);
      final before = shell.commands.length;
      await tester.tap(find.byType(TextField));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _settlePickUp(tester);
      expect(find.textContaining('Claude is answering'), findsOneWidget);
      expect(box(tester).controller!.text, isEmpty);
      expect(shell.commands.length, before);
    });

    testWidgets('a session on the host is revised at its terminal, and '
        'nothing is typed into it', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..history = _history([
          {
            'type': 'user',
            'message': {'role': 'user', 'content': 'why is nginx slow?'},
          },
        ])
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'idle',
            'state': 'done',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      final before = shell.commands.length;
      await tester.tap(find.byType(TextField));
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowUp);
      await _settlePickUp(tester);
      expect(find.textContaining('Esc Esc'), findsOneWidget);
      expect(box(tester).controller!.text, isEmpty);
      expect(
        shell.commands
            .skip(before)
            .where(
              (c) =>
                  c.contains('stream-json') ||
                  c.contains('attach') ||
                  c.contains('paste-buffer') ||
                  c.contains('--resume'),
            ),
        isEmpty,
      );
      expect(shell.written, isEmpty);
      expect(shell.paneTyped, isEmpty);
    });
  });

  group('the sessions rail', () {
    Map<String, Object?> row(String id, String name, {bool live = true}) => {
      if (live) 'pid': 7,
      'id': id,
      'cwd': '/srv',
      'kind': 'background',
      'sessionId': '$id-0000-4000-8000-000000000000',
      'name': name,
      'status': 'idle',
      'state': 'done',
    };

    Future<_Shell> page(
      WidgetTester tester, {
      double width = 1280,
      String? listingText,
    }) async {
      tester.view
        ..physicalSize = Size(width, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing =
            listingText ??
            '${jsonEncode([row('aaaa1111', 'run one'), row('bbbb2222', 'pin one'), row('cccc3333', 'old one', live: false)])}'
                '\n--- pins\n["bbbb2222"]\n';
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      return shell;
    }

    Finder rail(String label) => find.bySemanticsLabel(RegExp('^$label'));

    testWidgets('collapsed, the sidebar is an icon rail: toggle, new chat, '
        'then pinned, running and finished in order', (tester) async {
      final semantics = tester.ensureSemantics();
      await page(tester);
      // Expanded first, as today; its toggle is at the top left.
      expect(find.byType(TuiChatSessionList), findsOneWidget);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      expect(find.byType(TuiChatSessionList), findsNothing);
      final ys = [
        for (final l in [
          'Expand the sessions',
          'New chat',
          'pin one',
          'run one',
          'old one',
        ])
          tester.getTopLeft(rail(l)).dy,
      ];
      expect([...ys]..sort(), ys, reason: 'in the user\'s order');
      // The toggle is the first icon, at the top left.
      expect(tester.getTopLeft(rail('Expand the sessions')).dx, lessThan(48));
      // A gap between New chat and the sessions, and a divider between groups.
      expect(ys[2] - ys[1], greaterThan(36));
      expect(find.byType(Divider), findsWidgets);
      semantics.dispose();
    });

    testWidgets('an icon names its session and state on a long press, and a '
        'tap picks it up', (tester) async {
      final shell = await page(tester);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      await tester.longPress(find.byTooltip('old one, Finished'));
      await _frames(tester);
      expect(find.text('old one, Finished'), findsWidgets);
      await tester.tap(find.byTooltip('old one, Finished'));
      await _settlePickUp(tester);
      expect(
        shell.commands.any((c) => c.contains('cccc3333')),
        isTrue,
        reason: 'the finished session was picked up',
      );
    });

    testWidgets('Expand brings the list back, and New chat starts a new one', (
      tester,
    ) async {
      await page(tester);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      await tester.tap(find.byTooltip('New chat'));
      await _frames(tester);
      expect(find.byTooltip('New chat'), findsOneWidget);
      await tester.tap(find.byTooltip('Expand the sessions'));
      await _frames(tester);
      expect(find.byType(TuiChatSessionList), findsOneWidget);
      expect(find.byTooltip('Expand the sessions'), findsNothing);
    });

    testWidgets('each state has its own icon: working spins, waiting asks, '
        'stopped is a square', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([
          {
            ...row('aaaa1111', 'busy one'),
            'status': 'busy',
            'state': 'working',
          },
          {...row('bbbb2222', 'asking one'), 'waitingFor': 'permission prompt'},
          {...row('cccc3333', 'dead one', live: false), 'state': 'stopped'},
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      expect(find.byTooltip('busy one, Working'), findsOneWidget);
      expect(
        find.descendant(
          of: find.byTooltip('busy one, Working'),
          matching: find.byType(TuiSpinner),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byTooltip('asking one, Waiting for permission prompt'),
          matching: find.text('!'),
        ),
        findsOneWidget,
      );
      expect(
        find.descendant(
          of: find.byTooltip('dead one, Stopped'),
          matching: find.text('■'),
        ),
        findsOneWidget,
      );
    });

    testWidgets('a session that finished while another was open has a dot on '
        'its rail icon, which opening it clears', (tester) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      String listed({required bool xDone}) => jsonEncode([
        {
          ...row('dot00001', 'x one'),
          'status': xDone ? 'idle' : 'busy',
          'state': xDone ? 'done' : 'working',
        },
        row('dot00002', 'y one'),
      ]);
      final shell = _Shell()..listing = listed(xDone: false);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _settlePickUp(tester);
      // Seen working, then finished by the next look, while y is the one open.
      await tester.tap(find.text('y one'));
      await _settlePickUp(tester);
      shell.listing = listed(xDone: true);
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      expect(
        find.byTooltip('x one, Done, idle, not opened since'),
        findsOneWidget,
      );
      expect(find.byTooltip('y one, Done, idle'), findsOneWidget);
      // Opened from its icon: the dot goes.
      await tester.tap(find.byTooltip('x one, Done, idle, not opened since'));
      await _settlePickUp(tester);
      expect(
        find.byTooltip('x one, Done, idle, not opened since'),
        findsNothing,
      );
      expect(find.byTooltip('x one, Done, idle'), findsOneWidget);
    });

    testWidgets('a listing that failed is an error in the rail, never an '
        'empty one, and tapping it asks again', (tester) async {
      final shell = await page(
        tester,
        listingText: 'claude: command not found',
      );
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      expect(find.byTooltip('old one, Finished'), findsNothing);
      final failed = find.byWidgetPredicate(
        (w) =>
            w is TuiTooltip &&
            w.message.startsWith('Could not list the sessions'),
      );
      expect(failed, findsOneWidget);

      shell.listing =
          '${jsonEncode([row('cccc3333', 'old one', live: false)])}\n';
      await tester.tap(failed);
      await _settlePickUp(tester);
      expect(failed, findsNothing);
      expect(find.byTooltip('old one, Finished'), findsOneWidget);
    });

    testWidgets('when a refresh fails the rows it had are marked out of '
        'date, and a good refresh clears the mark', (tester) async {
      final shell = await page(tester);
      shell.listing = 'claude: command not found';
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      await tester.tap(find.bySemanticsLabel('Collapse the sessions'));
      await _frames(tester);
      expect(find.byTooltip('old one, Finished'), findsOneWidget);
      final stale = find.byWidgetPredicate(
        (w) =>
            w is TuiTooltip &&
            w.message.startsWith('The list may be out of date'),
      );
      expect(stale, findsOneWidget);

      shell.listing =
          '${jsonEncode([row('cccc3333', 'old one', live: false)])}\n';
      await tester.tap(stale);
      await _settlePickUp(tester);
      expect(stale, findsNothing);
      expect(find.byTooltip('old one, Finished'), findsOneWidget);
    });

    testWidgets('the open sidebar says too when a refresh failed and its rows '
        'are old, and tapping that asks again', (tester) async {
      final shell = await page(tester);
      shell.listing = 'claude: command not found';
      await tester.pump(const Duration(seconds: 6));
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      final line = find.bySemanticsLabel(RegExp('The list may be out of date'));
      expect(line, findsOneWidget);
      expect(find.byType(TuiChatSessionList), findsOneWidget);
      expect(find.text('old one'), findsOneWidget, reason: 'rows kept');

      shell.listing =
          '${jsonEncode([row('cccc3333', 'old one', live: false)])}\n';
      await tester.tap(line);
      await _settlePickUp(tester);
      expect(
        find.bySemanticsLabel(RegExp('The list may be out of date')),
        findsNothing,
      );
    });

    testWidgets('a narrow screen has no rail, only the drawer', (tester) async {
      await page(tester, width: 600);
      expect(find.byTooltip('Expand the sessions'), findsNothing);
      expect(find.byTooltip('Collapse the sessions'), findsNothing);
    });
  });

  group('the usage chip and its popup', () {
    setUp(ClaudeChat.forgetQuotas);
    String history(int tokens) {
      final body = [
        {
          'type': 'user',
          'message': {'role': 'user', 'content': 'is the nightly build green?'},
        },
        {
          'type': 'assistant',
          'message': {
            'id': 'm1',
            'model': 'claude-opus-5-5',
            'stop_reason': 'end_turn',
            'usage': {'input_tokens': 1, 'cache_read_input_tokens': tokens},
            'content': [
              {'type': 'text', 'text': 'It failed at the lint step.'},
            ],
          },
        },
        {'type': 'system', 'subtype': 'turn_duration', 'durationMs': 9000},
      ].map(jsonEncode).join('\n');
      return '${utf8.encode(body).length}\n$body\n';
    }

    Future<_Shell> watching(
      WidgetTester tester, {
      int tokens = 90000,
      String usage = '',
      Widget Function(Widget page)? around,
    }) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..usageOut = usage
        ..history = history(tokens)
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'idle',
            'state': 'done',
          },
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      final page = ChatPage(session: session);
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: around?.call(page) ?? page)),
      );
      await _frames(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      return shell;
    }

    /// Lets an attach come up and type, as [_deliver] waits for it to.
    Future<void> typing(WidgetTester tester) async {
      for (var turn = 0; turn < 12; turn++) {
        await tester.pump(const Duration(milliseconds: 250));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }

    Future<void> openDetails(WidgetTester tester) async {
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
    }

    testWidgets('shows how much of the window the session uses', (
      tester,
    ) async {
      await watching(tester, tokens: 90000);
      // 90,001 of 200,000.
      expect(find.byType(ContextGauge), findsOneWidget);
      expect(find.text('45%'), findsOneWidget);
      expect(find.textContaining('Usage'), findsNothing);
    });

    testWidgets('a click opens the details: context with its model, the plan '
        'with its resets, and when it was read', (tester) async {
      final shell = await watching(
        tester,
        usage:
            'Current session: 65% used · resets Oct 2, 3:59pm (Asia/Example)\n'
            'Current week (all models): 28% used · resets Oct 9, 2:59am '
            '(Asia/Example)\n',
      );
      await openDetails(tester);
      expect(find.text('45%'), findsWidgets);
      expect(find.text('90k of 200k'), findsOneWidget);
      expect(find.text('claude-opus-5-5'), findsOneWidget);
      expect(find.text('Current session'), findsOneWidget);
      expect(find.text('65%'), findsOneWidget);
      expect(find.text('Current week (all models)'), findsOneWidget);
      expect(find.text('28%'), findsOneWidget);
      expect(find.text('resets Oct 2, 3:59pm (Asia/Example)'), findsOneWidget);
      expect(find.textContaining('as of '), findsOneWidget);
      expect(shell.commands.where((c) => c.contains('/usage')), hasLength(1));
    });

    testWidgets('on a phone the details are a sheet that stays on screen', (
      tester,
    ) async {
      await watching(tester, tokens: 170000);
      tester.view.physicalSize = const Size(320, 640);
      await _frames(tester);
      await openDetails(tester);
      expect(find.byType(BottomSheet), findsOneWidget);
      final sheet = tester.getRect(find.byType(BottomSheet));
      expect(sheet.left, greaterThanOrEqualTo(0));
      expect(sheet.right, lessThanOrEqualTo(320));
      expect(find.text('170k of 200k'), findsOneWidget);
    });

    testWidgets('on a wide screen the details end where the chip does', (
      tester,
    ) async {
      await watching(tester, tokens: 170000);
      await openDetails(tester);
      final chip = tester.getRect(find.byKey(const ValueKey('info-chip')));
      final popup = tester.getRect(
        find
            .ancestor(
              of: find.text('claude-opus-5-5'),
              matching: find.byType(Material),
            )
            .first,
      );
      expect(popup.right, moreOrLessEquals(chip.right, epsilon: 24));
      expect(popup.bottom, lessThanOrEqualTo(chip.top));
      expect(popup.left, greaterThanOrEqualTo(0));
    });

    // The chip and the rows a device reads: its label, and the details'
    // own rows as nodes of the tree.
    testWidgets('the chip and the details are in the semantics tree', (
      tester,
    ) async {
      final semantics = tester.ensureSemantics();
      await watching(tester, tokens: 170000);
      expect(
        find.bySemanticsLabel(RegExp(r'^Session: .*context 85%\. Details')),
        findsOneWidget,
      );
      await openDetails(tester);
      expect(find.bySemanticsLabel(RegExp('claude-opus-5-5')), findsOneWidget);
      expect(find.bySemanticsLabel('170k of 200k'), findsOneWidget);
      semantics.dispose();
    });

    for (final shown in [true, false]) {
      testWidgets(
        'a turn ending ${shown ? 'on a chat on show asks' : 'in a '
                  'chat nobody is looking at does not ask'} for the plan\'s usage',
        (tester) async {
          tester.view
            ..physicalSize = const Size(1280, 800)
            ..devicePixelRatio = 1;
          addTearDown(tester.view.reset);
          final shell = _Shell()
            ..usageOut = 'Current session: 10% used'
            ..history = history(90000)
            ..listing = jsonEncode([
              {
                'pid': 4079548,
                'id': '81badf4a',
                'cwd': '/srv/app',
                'kind': 'background',
                'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
                'name': 'the nightly build',
                'status': 'busy',
                'state': 'working',
              },
            ]);
          final session = LiveSession(host: _host, transport: (_, _) => shell);
          addTearDown(session.dispose);
          await session.connect(secrets: _NoSecrets());
          await tester.pumpWidget(
            MaterialApp(
              home: Scaffold(
                body: TickerMode(
                  enabled: shown,
                  child: ChatPage(session: session),
                ),
              ),
            ),
          );
          await _frames(tester);
          await tester.tap(find.text('the nightly build'));
          await _settlePickUp(tester);
          int asked() =>
              shell.commands.where((c) => c.contains('/usage')).length;
          expect(asked(), 0);

          // A turn, and its end.
          shell
            ..adds({
              'type': 'user',
              'message': {'role': 'user', 'content': 'run it'},
            })
            ..adds({
              'type': 'system',
              'subtype': 'turn_duration',
              'durationMs': 1000,
            });
          await _settlePickUp(tester);
          await tester.runAsync(() => Future<void>.delayed(Duration.zero));
          expect(asked(), shown ? 1 : 0);
        },
      );
    }

    testWidgets('a tap opens it, and a tap elsewhere closes it', (
      tester,
    ) async {
      await watching(tester);
      await openDetails(tester);
      expect(find.text('claude-opus-5-5'), findsOneWidget);
      await tester.tapAt(const Offset(40, 300));
      await tester.pump();
      await _frames(tester);
      expect(find.text('claude-opus-5-5'), findsNothing);
    });

    testWidgets('from 85% the ring is in the warning colour and a bar offers '
        'Compact, which sends /compact', (tester) async {
      final semantics = tester.ensureSemantics();
      final shell = await watching(tester, tokens: 170000);
      final gauge = tester.widget<ContextGauge>(find.byType(ContextGauge));
      expect(gauge.warn, isTrue);
      expect(gauge.fraction, closeTo(0.85, 0.01));
      expect(
        find.bySemanticsLabel(RegExp(r'^Session: .*context 85%')),
        findsOneWidget,
      );
      expect(
        find.text('Context 85% full · Compact frees space'),
        findsOneWidget,
      );
      await tester.tap(find.text('COMPACT'));
      await typing(tester);
      expect(shell.typed.single.first, '/compact');
      // The session never records it here: the wait for that ends.
      await tester.pump(const Duration(seconds: 31));
      semantics.dispose();
    });

    testWidgets('below 85% there is no bar, and no warning colour', (
      tester,
    ) async {
      await watching(tester, tokens: 169000);
      expect(tester.widget<ContextGauge>(find.byType(ContextGauge)).warn, false);
      expect(find.byKey(const ValueKey('context-full-bar')), findsNothing);
    });

    testWidgets('after a compaction the ring is empty and says it is counted '
        'at the next reply, which counts it', (tester) async {
      final semantics = tester.ensureSemantics();
      final shell = await watching(tester, tokens: 170000);
      shell.adds({
        'type': 'system',
        'subtype': 'compact_boundary',
        'compactMetadata': {'trigger': 'manual', 'postTokens': 7000},
      });
      await _settlePickUp(tester);
      var gauge = tester.widget<ContextGauge>(find.byType(ContextGauge));
      expect(gauge.fraction, 0);
      expect(gauge.warn, isFalse);
      expect(
        find.bySemanticsLabel(
          RegExp(r'context compacted, counted at the next reply'),
        ),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(RegExp('context 85%')), findsNothing);
      expect(find.byKey(const ValueKey('context-full-bar')), findsNothing);
      await openDetails(tester);
      expect(
        find.text('compacted · counted at the next reply'),
        findsOneWidget,
      );
      expect(find.textContaining('of 200k'), findsNothing);
      await tester.tapAt(const Offset(40, 300));
      await tester.pump();

      shell.adds({
        'type': 'assistant',
        'message': {
          'id': 'm2',
          'model': 'claude-opus-5-5',
          'stop_reason': 'end_turn',
          'usage': {'input_tokens': 2, 'cache_creation_input_tokens': 42000},
          'content': [
            {'type': 'text', 'text': 'Back.'},
          ],
        },
      });
      await _settlePickUp(tester);
      gauge = tester.widget<ContextGauge>(find.byType(ContextGauge));
      expect(gauge.fraction, closeTo(0.21, 0.01));
      expect(
        find.bySemanticsLabel(RegExp(r'context 21%')),
        findsOneWidget,
      );
      expect(find.bySemanticsLabel(RegExp('context compacted')), findsNothing);
      semantics.dispose();
    });

    testWidgets('a compaction is a marker, its summary shown only when asked '
        'and never as the user\'s bubble', (tester) async {
      final semantics = tester.ensureSemantics();
      const summary =
          'This session is being continued from a previous conversation '
          'that ran out of context.\n\nSummary:\n1. Fix the ring.';
      final shell = await watching(tester);
      shell
        ..adds({
          'type': 'system',
          'subtype': 'compact_boundary',
          'compactMetadata': {'trigger': 'manual'},
        })
        ..adds({
          'type': 'user',
          'isVisibleInTranscriptOnly': true,
          'isCompactSummary': true,
          'message': {'role': 'user', 'content': summary},
        })
        ..adds({
          'type': 'system',
          'subtype': 'compact_boundary',
          'compactMetadata': {'trigger': 'auto'},
        });
      await _settlePickUp(tester);

      expect(find.text('Conversation compacted ▸'), findsOneWidget);
      // The second has no summary yet, so nothing to open.
      expect(find.text('Conversation compacted automatically'), findsOneWidget);
      expect(
        find.bySemanticsLabel('Conversation compacted automatically'),
        findsOneWidget,
      );
      expect(
        find.textContaining('Fix the ring', findRichText: true),
        findsNothing,
      );
      // The history's own question is the only bubble.
      expect(find.byType(TuiChatBubble), findsOneWidget);
      expect(
        find.bySemanticsLabel('Conversation compacted. Show summary'),
        findsOneWidget,
      );

      await tester.tap(find.text('Conversation compacted ▸'));
      await _frames(tester);
      expect(find.text('Conversation compacted ▾'), findsOneWidget);
      final shown = find.textContaining('Fix the ring', findRichText: true);
      expect(shown, findsOneWidget);
      expect(
        find.ancestor(of: shown, matching: find.byType(TuiChatBubble)),
        findsNothing,
      );
      expect(find.byType(TuiChatBubble), findsOneWidget);
      expect(
        find.bySemanticsLabel('Conversation compacted. Hide summary'),
        findsOneWidget,
      );

      await tester.tap(find.text('Conversation compacted ▾'));
      await _frames(tester);
      expect(
        find.textContaining('Fix the ring', findRichText: true),
        findsNothing,
      );
      semantics.dispose();
    });

    testWidgets('a plan reading that is old says how old', (tester) async {
      var now = DateTime(2026, 10, 2, 12, 0);
      final real = chatNow;
      chatNow = () => now;
      addTearDown(() => chatNow = real);
      await watching(tester, usage: 'Current session: 10% used');
      await openDetails(tester);
      expect(find.text('as of 12:00'), findsOneWidget);
      now = DateTime(2026, 10, 2, 12, 5);
      await tester.pump(const Duration(seconds: 1));
      await _frames(tester);
      expect(find.text('as of 12:00 · 5 min ago'), findsOneWidget);
    });

    testWidgets('when Claude Code reports no usage, it says so', (
      tester,
    ) async {
      await watching(tester, usage: 'Usage is not available.');
      await openDetails(tester);
      expect(
        find.text("Claude Code didn't report plan usage."),
        findsOneWidget,
      );
      expect(find.text('90k of 200k'), findsOneWidget);
    });

    testWidgets('what the host says is drawn as text', (tester) async {
      await watching(
        tester,
        usage:
            'Current <b>session</b> **x**: 5% used · resets [a](javascript:1)',
      );
      await openDetails(tester);
      expect(find.textContaining('resets [a](javascript:1)'), findsOneWidget);
    });
  });

  group('the composer: mode, limits and what Claude reports', () {
    setUp(ClaudeChat.forgetQuotas);

    Future<_Shell> own(
      WidgetTester tester, {
      Map<String, Object?>? running,
      Size size = const Size(700, 800),
    }) async {
      tester.view
        ..physicalSize = size
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..listing = jsonEncode([
          if (running == null) _finished('cf58d27a', 'Zsh') else running,
        ]);
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(body: ChatPage(session: session)),
        ),
      );
      await _frames(tester);
      await _continue(tester, running == null ? 'Zsh' : '${running['name']}');
      return shell;
    }

    void init(_Shell shell, {String mode = 'acceptEdits'}) => shell.event({
      'type': 'system',
      'subtype': 'init',
      'session_id': 'cf58d27a-0000-4000-8000-000000000000',
      'model': 'claude-opus-5-5',
      'permissionMode': mode,
    });

    Map<String, Object?> lastRequest(_Shell shell) =>
        (jsonDecode(shell.written.last.trim()) as Map).cast<String, Object?>();

    Future<void> chooseMode(WidgetTester tester, String id) async {
      await tester.tap(find.byKey(const ValueKey('mode-chip')));
      await tester.pump();
      await _frames(tester);
      await tester.tap(find.byKey(ValueKey('choice-$id')));
      await tester.pump();
      await _frames(tester);
    }

    Future<void> shiftTab(WidgetTester tester) async {
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.pump();
      await _frames(tester);
    }

    String modeLabel(WidgetTester tester) => tester
        .widget<Text>(
          find.descendant(
            of: find.byKey(const ValueKey('mode-chip')),
            matching: find.byType(Text),
          ),
        )
        .data!;

    testWidgets('the chip shows the mode Claude reports, at start and when '
        'a status event changes it', (tester) async {
      final shell = await own(tester);
      init(shell, mode: 'plan');
      await tester.pump();
      await _frames(tester);
      expect(modeLabel(tester), 'Plan');
      shell.event({
        'type': 'system',
        'subtype': 'status',
        'status': null,
        'permissionMode': 'auto',
      });
      await tester.pump();
      await _frames(tester);
      expect(modeLabel(tester), 'Auto');
      // A mode this app does not offer changes nothing.
      shell.event({
        'type': 'system',
        'subtype': 'status',
        'permissionMode': 'dontAsk',
      });
      await tester.pump();
      await _frames(tester);
      expect(modeLabel(tester), 'Auto');
    });

    testWidgets('a pick is a set_permission_mode request, taken once the CLI '
        'says so, with no restart', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      final process = shell.commands.length;
      await chooseMode(tester, 'plan');
      expect(shell.commands.length, process);
      final sent = lastRequest(shell);
      expect(sent['type'], 'control_request');
      expect(sent['request'], {
        'subtype': 'set_permission_mode',
        'mode': 'plan',
      });
      // Not claimed before the CLI said so.
      expect(modeLabel(tester), 'Accept edits');
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': sent['request_id'],
          'response': {'mode': 'plan'},
        },
      });
      await tester.pump();
      await _frames(tester);
      expect(modeLabel(tester), 'Plan');
    });

    testWidgets('a refused mode is said, with the way out, and the mode '
        'stays', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      await chooseMode(tester, 'auto');
      final sent = lastRequest(shell);
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'error',
          'request_id': sent['request_id'],
          'error': 'Cannot set permission mode to auto',
        },
      });
      await tester.pump();
      await _frames(tester);
      expect(
        find.textContaining('The mode was not changed: Cannot set permission '
            'mode to auto. Restart Claude to apply it.'),
        findsOneWidget,
      );
      expect(modeLabel(tester), 'Accept edits');
    });

    testWidgets('Shift+Tab in the box goes to the next mode, and a plain Tab '
        'does nothing', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      await tester.tap(find.byType(TextField));
      await tester.pump();
      final before = shell.written.length;
      await tester.sendKeyEvent(LogicalKeyboardKey.tab);
      await tester.pump();
      expect(shell.written.length, before);
      // A plain Tab moved the focus on, as it does anywhere; back to the box.
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await shiftTab(tester);
      final sent = lastRequest(shell);
      expect((sent['request'] as Map)['mode'], 'plan');
      shell.event({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': sent['request_id']},
      });
      await tester.pump();
      await _frames(tester);
      expect(modeLabel(tester), 'Plan');
      // Plan → Auto → Manual: Bypass is never reached by cycling.
      await shiftTab(tester);
      var next = lastRequest(shell);
      expect((next['request'] as Map)['mode'], 'auto');
      shell.event({
        'type': 'control_response',
        'response': {'subtype': 'success', 'request_id': next['request_id']},
      });
      await tester.pump();
      await _frames(tester);
      await shiftTab(tester);
      next = lastRequest(shell);
      expect((next['request'] as Map)['mode'], 'default');
    });

    testWidgets('Bypass always asks first: cancel changes nothing, turning it '
        'on restarts Claude with the flag', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      final written = shell.written.length;
      final process = shell.commands.length;

      await chooseMode(tester, 'bypass');
      expect(find.text('TURN ON BYPASS?'), findsOneWidget);
      await tester.tap(find.text('CANCEL'));
      await tester.pump();
      await _frames(tester);
      expect(find.text('TURN ON BYPASS?'), findsNothing);
      expect(shell.written.length, written);
      expect(shell.commands.length, process);
      expect(modeLabel(tester), 'Accept edits');

      await chooseMode(tester, 'bypass');
      await tester.tap(find.text('TURN ON BYPASS'));
      await _settlePickUp(tester);
      // Not a live request: the live one is refused unless started with it.
      expect(shell.commands.length, process + 1);
      expect(
        shell.commands.last,
        contains('--permission-mode bypassPermissions'),
      );
      expect(shell.commands.last, contains('--resume'));
      init(shell, mode: 'bypassPermissions');
      await tester.pump();
      expect(modeLabel(tester), 'Bypass');
    });

    testWidgets('a session watched live cannot change mode from here: the '
        'chip opens nothing and Shift+Tab says why', (tester) async {
      final shell = await own(
        tester,
        running: {
          'pid': 4079548,
          'id': '81badf4a',
          'cwd': '/srv/app',
          'kind': 'background',
          'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
          'name': 'the nightly build',
          'status': 'idle',
          'state': 'done',
        },
      );
      await tester.tap(find.byKey(const ValueKey('mode-chip')));
      await tester.pump();
      await _frames(tester);
      expect(find.byKey(const ValueKey('choice-plan')), findsNothing);
      await tester.tap(find.byType(TextField));
      await tester.pump();
      await shiftTab(tester);
      expect(find.text(ClaudeChat.permissionReadOnlyHint), findsOneWidget);
      expect(shell.written, isEmpty);
      expect(shell.typed, isEmpty);
    });

    Future<void> limitEvent(
      WidgetTester tester,
      _Shell shell, {
      required double five,
      double week = 0.12,
      bool rejected = false,
      Duration reset = const Duration(minutes: 50, seconds: 30),
    }) async {
      final at = chatNow().add(reset).millisecondsSinceEpoch ~/ 1000;
      shell.event({
        'type': 'rate_limit_event',
        'rate_limit_info': {
          'status': rejected ? 'rejected' : 'allowed',
          'resetsAt': at,
          'rateLimitType': 'five_hour',
          'unifiedWindows': {
            'five_hour': {
              'utilization': five,
              'resetsAt': at,
              'status': rejected ? 'rejected' : 'allowed',
            },
            'seven_day': {
              'utilization': week,
              'resetsAt': at + 86400 * 3,
              'status': 'allowed',
            },
          },
        },
      });
      await tester.pump();
      await _frames(tester);
    }

    Color? dot(WidgetTester tester) {
      final dots = find.byKey(const ValueKey('limit-dot'));
      if (dots.evaluate().isEmpty) return null;
      return (tester.widget<Container>(dots).decoration! as BoxDecoration)
          .color;
    }

    testWidgets('a limit at 70% shows an amber dot, at 90% a red one, below '
        'none; and the details give each window with its reset', (
      tester,
    ) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      final p = TermulThemeData.of(tester.element(find.byType(ChatPage)))
          .palette;
      await limitEvent(tester, shell, five: 0.28);
      expect(dot(tester), isNull);
      await limitEvent(tester, shell, five: 0.70);
      expect(dot(tester), p.yellow);
      await limitEvent(tester, shell, five: 0.90);
      expect(dot(tester), p.red);
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.text('5-hour limit'), findsOneWidget);
      expect(find.text('Weekly limit'), findsOneWidget);
      expect(find.text('90%'), findsOneWidget);
      expect(find.text('12%'), findsOneWidget);
      expect(find.text('resets in 50m'), findsOneWidget);
      expect(find.text('resets in 3d 0h').evaluate().length, lessThanOrEqualTo(1));
    });

    testWidgets('a limit reached shuts the box, says when it lifts, and '
        'opens again once an event says it is allowed', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      await tester.enterText(find.byType(TextField), 'hello');
      await tester.pump();
      bool sendable() =>
          tester.widget<IconButton>(find.byType(IconButton).last).onPressed !=
          null;
      expect(sendable(), isTrue);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);

      await limitEvent(tester, shell, five: 1.0, rejected: true);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
      expect(sendable(), isFalse);
      expect(find.text('Limit resets in 50m'), findsOneWidget);
      expect(
        find.textContaining('limit reached. Limit resets in 50m · weekly 12%'),
        findsOneWidget,
      );

      await limitEvent(tester, shell, five: 0.2);
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
      expect(find.textContaining('limit reached'), findsNothing);
    });

    testWidgets('a limit that has lifted by its own time opens the box '
        'without an event', (tester) async {
      var now = DateTime(2026, 12, 12, 12, 0);
      final real = chatNow;
      chatNow = () => now;
      addTearDown(() => chatNow = real);
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      await limitEvent(
        tester,
        shell,
        five: 1.0,
        rejected: true,
        reset: const Duration(minutes: 10),
      );
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isFalse);
      now = DateTime(2026, 12, 12, 12, 11);
      await tester.pump(const Duration(minutes: 11));
      expect(tester.widget<TextField>(find.byType(TextField)).enabled, isTrue);
    });

    testWidgets('a result gives the cost and the tokens, and the effort the '
        'session applies is read, not guessed', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      // Nothing is asked of the process for a chip nobody has looked into.
      expect(shell.written, isEmpty);
      expect(find.text('med'), findsNothing);
      // Asked when the details open, and answered with what applies.
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await _frames(tester);
      final ask = lastRequest(shell);
      expect((ask['request'] as Map)['subtype'], 'get_settings');
      expect(
        shell.written.where((l) => l.contains('get_settings')),
        hasLength(1),
      );
      shell.event({
        'type': 'control_response',
        'response': {
          'subtype': 'success',
          'request_id': ask['request_id'],
          'response': {
            'applied': {'model': 'claude-opus-5-5', 'effort': 'medium'},
          },
        },
      });
      await tester.pump();
      await _frames(tester);
      await tester.tapAt(const Offset(5, 5));
      await tester.pump();
      await _frames(tester);
      expect(find.text('med'), findsOneWidget);
      shell.event({
        'type': 'result',
        'subtype': 'success',
        'total_cost_usd': 0.42,
        'usage': {
          'input_tokens': 2,
          'cache_creation_input_tokens': 0,
          'cache_read_input_tokens': 48100,
          'output_tokens': 8100,
        },
        'modelUsage': {
          'claude-opus-5-5': {'contextWindow': 200000},
        },
      });
      await tester.pump();
      await _frames(tester);
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.text(r'$0.42'), findsOneWidget);
      expect(find.text('↑ 48k in'), findsOneWidget);
      expect(find.text('↓ 8.1k out'), findsOneWidget);
    });

    testWidgets('with nothing reported there is no cost, no tokens, no '
        'limits and no context ring', (tester) async {
      final shell = await own(tester);
      init(shell);
      await tester.pump();
      expect(find.byType(ContextGauge), findsNothing);
      expect(find.byKey(const ValueKey('limit-dot')), findsNothing);
      await tester.tap(find.byKey(const ValueKey('info-chip')));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      for (final row in ['Context', 'Tokens', '5-hour limit', 'Session cost']) {
        expect(find.text(row), findsNothing, reason: row);
      }
    });
  });

  group('a sub-agent\'s work', () {
    String meta(
      String toolUseId,
      String description, {
      String type = 'Explore',
    }) => jsonEncode({
      'agentType': type,
      'description': description,
      'toolUseId': toolUseId,
    });
    String listLine(String file, String json) =>
        [file, json, '4', '2000', '2026-10-02T08:23:25.503Z'].join('\t');
    Map<String, Object?> side(Map<String, Object?> event) => {
      ...event,
      'isSidechain': true,
    };
    Map<String, Object?> agentCall(String id, String description) => {
      'type': 'assistant',
      'message': {
        'id': 'msg_$id',
        'stop_reason': 'tool_use',
        'content': [
          {
            'type': 'tool_use',
            'id': id,
            'name': 'Agent',
            'input': {'description': description, 'prompt': 'p'},
          },
        ],
      },
    };

    /// The session the last [watching] opened, for a test to act on its chat.
    LiveSession? current;

    Future<_Shell> watching(
      WidgetTester tester, {
      Widget Function(Widget page)? wrap,
    }) async {
      tester.view
        ..physicalSize = const Size(1280, 800)
        ..devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      final shell = _Shell()
        ..history = _nightlyHistory
        ..listing = jsonEncode([
          {
            'pid': 4079548,
            'id': '81badf4a',
            'cwd': '/srv/app',
            'kind': 'background',
            'sessionId': '81badf4a-7e9f-4f01-b098-6968dbe5f070',
            'name': 'the nightly build',
            'status': 'busy',
            'state': 'working',
          },
        ])
        ..subAgentsOut = [
          listLine('agent-aaa111', meta('toolu_one', 'survey the repo')),
          listLine(
            'agent-bbb222',
            meta('toolu_two', 'dig deeper', type: 'general-purpose'),
          ),
        ].join('\n')
        ..subAgentLines['agent-aaa111'] = [
          side({
            'type': 'user',
            'message': {'role': 'user', 'content': 'survey it for me'},
          }),
          side(agentCall('toolu_two', 'dig deeper')),
          side({
            'type': 'assistant',
            'message': {
              'id': 'sa1',
              'content': [
                {'type': 'text', 'text': 'Surveying the repo now.'},
              ],
            },
          }),
        ].map(jsonEncode).toList()
        ..subAgentLines['agent-bbb222'] = [
          side({
            'type': 'assistant',
            'message': {
              'id': 'sb1',
              'content': [
                {'type': 'text', 'text': 'Digging in the nested one.'},
              ],
            },
          }),
        ].map(jsonEncode).toList();
      final session = LiveSession(host: _host, transport: (_, _) => shell);
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      current = session;
      final page = ChatPage(session: session);
      await tester.pumpWidget(
        MaterialApp(home: Scaffold(body: wrap == null ? page : wrap(page))),
      );
      await _frames(tester);
      await tester.tap(find.text('the nightly build'));
      await _settlePickUp(tester);
      shell.adds(agentCall('toolu_one', 'survey the repo'));
      await _settlePickUp(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      return shell;
    }

    void fixedClock(WidgetTester tester) {
      final real = chatNow;
      chatNow = () => DateTime.utc(2026, 10, 2, 8, 25, 25, 503);
      addTearDown(() => chatNow = real);
    }

    Future<void> openFirst(WidgetTester tester) async {
      await tester.tap(find.text('Open sub-agent: survey the repo'));
      await tester.pump();
      await _frames(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
    }

    testWidgets('an Agent row offers the way into its sub-agent, with what it '
        'is and how it is doing', (tester) async {
      fixedClock(tester);
      await watching(tester);
      expect(find.text('Open sub-agent: survey the repo'), findsOneWidget);
      expect(find.text('Explore · running · 4 tools · 2m ago'), findsOneWidget);
    });

    testWidgets('opening it shows its work as chat draws one, read-only, under '
        'a breadcrumb', (tester) async {
      await watching(tester);
      await openFirst(tester);
      expect(find.text('Surveying the repo now.'), findsOneWidget);
      expect(find.text('survey it for me'), findsOneWidget);
      // The breadcrumb: the session, then this sub-agent.
      expect(find.text('survey the repo'), findsOneWidget);
      expect(find.textContaining('Read-only'), findsOneWidget);
      // No box to type in.
      expect(find.byType(TextField), findsNothing);
    });

    testWidgets('live: what the sub-agent adds while it runs shows, and back '
        'is the conversation as it was left', (tester) async {
      final shell = await watching(tester);
      await openFirst(tester);
      shell.subAgentLines['agent-aaa111']!.add(
        jsonEncode(
          side({
            'type': 'assistant',
            'message': {
              'id': 'sa2',
              'content': [
                {'type': 'text', 'text': 'Found the thing.'},
              ],
            },
          }),
        ),
      );
      await tester.pump(
        ClaudeChat.subAgentEvery + const Duration(milliseconds: 100),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.text('Found the thing.'), findsOneWidget);

      // Back: the session, with its own box.
      // Back: the breadcrumb's first crumb, the session.
      await tester.tap(find.text('box'));
      await _frames(tester);
      expect(find.text('Found the thing.'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
    });

    testWidgets('back keeps the place the conversation was scrolled to', (
      tester,
    ) async {
      final shell = await watching(tester);
      // Enough after the row that it is scrolled off, above the view.
      for (var n = 1; n <= 4; n++) {
        shell.adds({
          'type': 'assistant',
          'message': {
            'id': 'pad$n',
            'stop_reason': 'end_turn',
            'content': [
              {
                'type': 'text',
                'text': List.filled(12, 'Padding $n goes on.').join('\n\n'),
              },
            ],
          },
        });
      }
      await _settlePickUp(tester);
      // Up with the reader's own wheel until the row is on screen.
      final row = find.text('Open sub-agent: survey the repo');
      for (var i = 0; i < 40 && row.evaluate().isEmpty; i++) {
        await _wheel(tester, -200);
        await _frames(tester);
      }
      expect(row, findsOneWidget);
      final placed = _conversationAt(tester).pixels;
      expect(placed, greaterThan(0));
      await tester.tap(row);
      await tester.pump();
      await _frames(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.text('Surveying the repo now.'), findsOneWidget);
      // Back: the breadcrumb's first crumb, the session.
      await tester.tap(find.text('box'));
      await _frames(tester);
      expect(_conversationAt(tester).pixels, placed);
    });

    testWidgets('a sub-agent\'s view follows what it adds while the reader '
        'is at its end, and leaves a reader who scrolled up where they are', (
      tester,
    ) async {
      final shell = await watching(tester);
      Map<String, Object?> tall(int n) => side({
        'type': 'assistant',
        'message': {
          'id': 'tall$n',
          'content': [
            {
              'type': 'text',
              'text': List.filled(14, 'Tall $n goes on.').join('\n\n'),
            },
          ],
        },
      });
      shell.subAgentLines['agent-aaa111']!
        ..add(jsonEncode(tall(0)))
        ..add(jsonEncode(tall(1)));
      await openFirst(tester);
      final view = find.byType(ListView).last;
      ScrollPosition position() => tester
          .state<ScrollableState>(
            find.descendant(of: view, matching: find.byType(Scrollable)).first,
          )
          .position;
      expect(position().maxScrollExtent - position().pixels, lessThan(2));

      // More arrives while the reader is at the end: followed.
      shell.subAgentLines['agent-aaa111']!.add(jsonEncode(tall(2)));
      await tester.pump(
        ClaudeChat.subAgentEvery + const Duration(milliseconds: 100),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.textContaining('Tall 2 goes on.'), findsWidgets);
      expect(position().maxScrollExtent - position().pixels, lessThan(2));

      // Scrolled up: what arrives next leaves the view where it is.
      position().jumpTo(position().pixels - 600);
      await tester.pump();
      final kept = position().pixels;
      shell.subAgentLines['agent-aaa111']!.add(jsonEncode(tall(3)));
      await tester.pump(
        ClaudeChat.subAgentEvery + const Duration(milliseconds: 100),
      );
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(position().pixels, kept);
    });

    testWidgets('a sub-agent\'s own sub-agent can be entered the same way, '
        'with a breadcrumb back to any level', (tester) async {
      await watching(tester);
      await openFirst(tester);
      expect(find.text('Open sub-agent: dig deeper'), findsOneWidget);
      await tester.tap(find.text('Open sub-agent: dig deeper'));
      await tester.pump();
      await _frames(tester);
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      await _frames(tester);
      expect(find.text('Digging in the nested one.'), findsOneWidget);
      // Three levels: the session, the sub-agent, its sub-agent.
      expect(find.text('survey the repo'), findsOneWidget);
      expect(find.text('dig deeper'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);

      // The first level of the trail goes back to the session at once.
      await tester.tap(find.text('box'));
      await _frames(tester);
      expect(find.text('Digging in the nested one.'), findsNothing);
      expect(find.text('Surveying the repo now.'), findsNothing);
      expect(find.byType(TextField), findsOneWidget);
    });

    int reads(_Shell shell) => shell.commands
        .where((c) => c.contains('/subagents/') && c.contains('wc -c'))
        .length;

    Future<void> ticks(WidgetTester tester, int n) async {
      for (var i = 0; i < n; i++) {
        await tester.pump(
          ClaudeChat.subAgentEvery + const Duration(milliseconds: 100),
        );
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    }

    testWidgets('a hidden tab asks the host for nothing, and asks once at once '
        'when it is shown again', (tester) async {
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      final shell = await watching(
        tester,
        wrap: (page) => ValueListenableBuilder<bool>(
          valueListenable: shown,
          builder: (context, on, _) => TickerMode(enabled: on, child: page),
        ),
      );
      await openFirst(tester);
      await ticks(tester, 1);
      final before = reads(shell);

      shown.value = false;
      await tester.pump();
      final asked = reads(shell);
      await ticks(tester, 3);
      expect(reads(shell), asked);

      shown.value = true;
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(reads(shell), asked + 1);
      expect(asked, greaterThanOrEqualTo(before));
      await ticks(tester, 1);
      expect(reads(shell), greaterThan(asked + 1));
    });

    testWidgets('a retry for a sub-agent with no files yet waits while the '
        'tab is hidden, and asks when it is shown', (tester) async {
      final real = ClaudeChat.subAgentRetry;
      ClaudeChat.subAgentRetry = const Duration(milliseconds: 500);
      addTearDown(() => ClaudeChat.subAgentRetry = real);
      final shown = ValueNotifier(true);
      addTearDown(shown.dispose);
      final shell = await watching(
        tester,
        wrap: (page) => ValueListenableBuilder<bool>(
          valueListenable: shown,
          builder: (context, on, _) => TickerMode(enabled: on, child: page),
        ),
      );
      int lists() =>
          shell.commands.where((c) => c.contains('ls "\$dir"')).length;
      // A call whose sub-agent the host does not list, so it is retried.
      shell.adds(agentCall('toolu_ghost', 'ghost'));
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      shown.value = false;
      await tester.pump();
      final before = lists();
      for (var i = 0; i < 4; i++) {
        await tester.pump(const Duration(milliseconds: 600));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      expect(lists(), before);
      shown.value = true;
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(lists(), before + 1);
      // Out the rest of the retries, so no timer outlives the test.
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 600));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
    });

    testWidgets('an app that is not in front asks the host for nothing', (
      tester,
    ) async {
      final shell = await watching(tester);
      await openFirst(tester);
      await ticks(tester, 1);
      // Away, the way an app goes: inactive, hidden, paused.
      for (final state in [
        AppLifecycleState.inactive,
        AppLifecycleState.hidden,
        AppLifecycleState.paused,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      final asked = reads(shell);
      await ticks(tester, 3);
      expect(reads(shell), asked);
      for (final state in [
        AppLifecycleState.hidden,
        AppLifecycleState.inactive,
        AppLifecycleState.resumed,
      ]) {
        tester.binding.handleAppLifecycleStateChanged(state);
      }
      await tester.pump();
      await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      expect(reads(shell), asked + 1);
    });

    testWidgets('a session that is replaced under its sub-agent view stops '
        'being asked about, and the view says so', (tester) async {
      final shell = await watching(tester);
      await openFirst(tester);
      await ticks(tester, 1);
      expect(find.textContaining('Read-only'), findsOneWidget);

      // Another chat started: the Agent row is gone, with no result.
      var done = false;
      unawaited(current!.chat.newChat().whenComplete(() => done = true));
      for (var i = 0; i < 20 && !done; i++) {
        await tester.runAsync(
          () => Future<void>.delayed(const Duration(milliseconds: 20)),
        );
        await tester.pump(const Duration(milliseconds: 50));
      }
      expect(done, isTrue, reason: 'newChat did not complete');
      await ticks(tester, 1);
      await _frames(tester);
      expect(find.textContaining('This session was replaced'), findsOneWidget);
      final asked = reads(shell);
      await ticks(tester, 3);
      expect(reads(shell), asked);
    });

    testWidgets('the sub-agent view is part of the chat tab: the strip stays '
        'in reach, and the tab comes back to the view as it was left', (
      tester,
    ) async {
      final tab = ValueNotifier(0);
      addTearDown(tab.dispose);
      final shell = await watching(
        tester,
        wrap: (page) => Column(
          children: [
            // Stands for the tab strip.
            ValueListenableBuilder<int>(
              valueListenable: tab,
              builder: (context, _, _) => Row(
                children: [
                  TextButton(
                    onPressed: () => tab.value = 1,
                    child: const Text('other tab'),
                  ),
                  TextButton(
                    onPressed: () => tab.value = 0,
                    child: const Text('chat tab'),
                  ),
                ],
              ),
            ),
            Expanded(
              child: ValueListenableBuilder<int>(
                valueListenable: tab,
                builder: (context, index, _) => IndexedStack(
                  index: index,
                  children: [
                    TickerMode(enabled: index == 0, child: page),
                    const Center(child: Text('the other tab')),
                  ],
                ),
              ),
            ),
          ],
        ),
      );
      await openFirst(tester);
      expect(find.text('Surveying the repo now.'), findsOneWidget);
      // The strip is on screen and answers while the sub-agent's work shows.
      expect(find.text('other tab'), findsOneWidget);
      await tester.tap(find.text('other tab'));
      await _frames(tester);
      expect(find.text('the other tab'), findsOneWidget);
      expect(find.text('Surveying the repo now.'), findsNothing);

      await tester.tap(find.text('chat tab'));
      await _frames(tester);
      expect(find.text('Surveying the repo now.'), findsOneWidget);
      expect(find.byType(TextField), findsNothing);
      expect(reads(shell), greaterThan(0));
    });

    testWidgets('a sub-agent\'s text is drawn as text, and a row for a '
        'sub-agent the host does not know offers nothing', (tester) async {
      final shell = await watching(tester);
      shell.adds(agentCall('toolu_unknown', 'ghost'));
      await _settlePickUp(tester);
      expect(find.text('Open sub-agent: ghost'), findsNothing);
      expect(find.text('Open sub-agent: survey the repo'), findsOneWidget);
      // The host is asked about it a handful of times, and then not any more.
      for (var i = 0; i < 12; i++) {
        await tester.pump(const Duration(milliseconds: 2100));
        await tester.runAsync(() => Future<void>.delayed(Duration.zero));
      }
      expect(find.text('Open sub-agent: ghost'), findsNothing);
    });
  });
}
