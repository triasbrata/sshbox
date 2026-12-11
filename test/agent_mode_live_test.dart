import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_chat.dart';
import 'package:sshbox/src/agent/agent_cli.dart';
import 'package:sshbox/src/agent/agent_ensure.dart';
import 'package:sshbox/src/agent/agent_search.dart';
import 'package:sshbox/src/agent/agent_terminals.dart';
import 'package:sshbox/src/agent/agent_workspaces.dart';
import 'package:sshbox/src/chat/claude_chat.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/isolate_transport.dart';
import 'package:sshbox/src/session/session_manager.dart';

/// Agent mode against the REAL jeansh-agent (built from agent/) with its fake
/// claude, over a private sshd and the app's real transport: two clients, as
/// two devices. Skipped where there is no sshd, ssh-keygen or go.
void main() {
  final sshd = _which('sshd');
  final keygen = _which('ssh-keygen');
  final go = _which('go');
  final skip = sshd == null || keygen == null || go == null
      ? 'needs sshd, ssh-keygen and go'
      : false;

  late Directory tools;
  setUpAll(() async {
    if (skip != false) return;
    tools = Directory.systemTemp.createTempSync('jeansh-agent-build');
    for (final (out, pkg) in [
      ('jeansh-agent', '.'),
      ('claude', './internal/fakeclaude'),
    ]) {
      final r = await Process.run(go!, [
        'build',
        '-o',
        '${tools.path}/$out',
        pkg,
      ], workingDirectory: 'agent');
      expect(r.exitCode, 0, reason: '${r.stderr}');
    }
  });
  tearDownAll(() {
    if (skip == false) tools.deleteSync(recursive: true);
  });

  late Directory dir;
  late Process server;
  late int port;
  late String userKey;
  late String home;
  final sessions = <LiveSession>[];

  setUp(() async {
    if (skip != false) return;
    dir = Directory.systemTemp.createTempSync('jeansh-live');
    home = '${dir.path}/home';
    Directory('$home/.local/share/jeansh').createSync(recursive: true);
    Directory('${dir.path}/state').createSync();
    Directory('${dir.path}/sock').createSync();
    Directory('${dir.path}/fakebin').createSync();
    File('${tools.path}/jeansh-agent')
        .copySync('$home/.local/share/jeansh/jeansh-agent');
    File('${tools.path}/claude').copySync('${dir.path}/fakebin/claude');
    for (final f in [
      '$home/.local/share/jeansh/jeansh-agent',
      '${dir.path}/fakebin/claude',
    ]) {
      Process.runSync('chmod', ['755', f]);
    }
    final holder = await ServerSocket.bind('127.0.0.1', 0);
    port = holder.port;
    await holder.close();
    for (final name in ['hostkey', 'userkey']) {
      final made = await Process.run(keygen!, [
        '-q',
        '-t',
        'ed25519',
        '-N',
        '',
        '-f',
        '${dir.path}/$name',
      ]);
      expect(made.exitCode, 0, reason: '${made.stderr}');
    }
    userKey = File('${dir.path}/userkey').readAsStringSync();
    File('${dir.path}/authorized_keys')
        .writeAsStringSync(File('${dir.path}/userkey.pub').readAsStringSync());
    Process.runSync('chmod', ['600', '${dir.path}/authorized_keys']);
    File('${dir.path}/wrap.sh').writeAsStringSync('''#!/bin/sh
export HOME="$home"
export PATH="${dir.path}/fakebin:/usr/local/bin:/usr/bin:/bin:/usr/sbin:/sbin"
export FAKE_CLAUDE_STATE="${dir.path}/state"
export JEANSH_AGENT_IDLE=3s
export FAKE_CLAUDE_ARGS="${dir.path}/state/args"
export TMUX_TMPDIR="${dir.path}/sock"
cd "\$HOME"
if [ -n "\$SSH_ORIGINAL_COMMAND" ]; then exec sh -c "\$SSH_ORIGINAL_COMMAND"; fi
exec sh
''');
    Process.runSync('chmod', ['755', '${dir.path}/wrap.sh']);
    File('${dir.path}/conf').writeAsStringSync('''
Port $port
ListenAddress 127.0.0.1
HostKey ${dir.path}/hostkey
PidFile ${dir.path}/sshd.pid
AuthorizedKeysFile ${dir.path}/authorized_keys
PasswordAuthentication no
UsePAM no
StrictModes no
AcceptEnv LANG LC_*
ForceCommand ${dir.path}/wrap.sh
Subsystem sftp ${_sftpServer()}
''');
    server = await Process.start(sshd!, ['-D', '-e', '-f', '${dir.path}/conf']);
    unawaited(server.stdout.drain<void>());
    unawaited(server.stderr.drain<void>());
    for (var i = 0; i < 100; i++) {
      try {
        (await Socket.connect('127.0.0.1', port)).destroy();
        break;
      } on SocketException {
        await Future<void>.delayed(const Duration(milliseconds: 50));
      }
    }
  });

  tearDown(() async {
    if (skip != false) return;
    for (final s in sessions) {
      s.dispose();
    }
    sessions.clear();
    // The agents this test started, by the pids they wrote down.
    final agents = Directory('$home/.local/state/jeansh/agents');
    if (agents.existsSync()) {
      for (final f in agents.listSync(recursive: true)) {
        if (f is File && f.path.endsWith('/pid')) {
          for (final pid in f.readAsStringSync().split(RegExp(r'\s+'))) {
            if (int.tryParse(pid) != null) {
              Process.killPid(int.parse(pid));
            }
          }
        }
      }
    }
    // The tmux server this test's terminals made, on its own socket.
    Process.runSync(
      'tmux',
      ['kill-server'],
      environment: {
        'TMUX_TMPDIR': '${dir.path}/sock',
        'PATH': Platform.environment['PATH']!,
      },
    );
    server.kill();
    await server.exitCode;
    dir.deleteSync(recursive: true);
  });

  /// One more device: its own connection to the host.
  Future<LiveSession> device() async {
    final session = SessionManager().create(
      HostProfile(
        id: 'live',
        label: 'live',
        host: '127.0.0.1',
        port: port,
        username: Platform.environment['USER'] ?? 'claude',
        authMethod: SshAuthMethod.privateKey,
        installOpenCommand: false,
        agentMode: true,
      ),
      transport: (confirm, banner) =>
          IsolateTransport(knownHosts: _TrustAll(), onAuthBanner: banner),
    );
    await session.connect(
      secrets: InMemorySecretStore()
        ..write(SecretKeys.privateKey('live'), userKey),
    );
    sessions.add(session);
    return session;
  }

  AgentWorkspaces workspaces(LiveSession s, String name) =>
      AgentWorkspaces(AgentCli(LiveAgentRemote(s).exec, device: name));

  AgentChat attach(
    LiveSession s,
    String name,
    String ws,
    String tab, {
    int lastSeq = 0,
  }) => AgentChat(
    open: s.openChannel,
    ws: ws,
    tab: tab,
    device: name,
    lastSeq: lastSeq,
    reconnectDelay: const Duration(milliseconds: 200),
  );

  Future<void> until(
    bool Function() ok, {
    int seconds = 15,
    String? what,
  }) async {
    final end = DateTime.now().add(Duration(seconds: seconds));
    while (!ok()) {
      if (DateTime.now().isAfter(end))
        fail('timed out waiting for ${what ?? 'it'}');
      await Future<void>.delayed(const Duration(milliseconds: 50));
    }
  }

  List<String> texts(AgentChat c, {required bool mine}) => [
    for (final e in c.entries)
      if (e is ChatSaid && e.mine == mine) e.text,
  ];

  test(
    'a workspace and an agent on the host: a message gets its answer, and '
    'a second device sees the same workspace and conversation',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'live', path: home);
      expect(made, isNotNull);
      final tab = made!.projects.single.tabs.single;
      // The file on the host is v2, with the project's folder.
      final file = File('$home/.local/share/jeansh/workspaces/live.json')
          .readAsStringSync();
      expect(file, contains('"projects"'));
      expect(file, contains('"v":2'));
      final session = await wa.ensureStarted('live', tab.id);
      expect(session, isNotNull);
      expect(wa.selected!.projects.single.tabs.single.session, session);

      final chatA = attach(a, 'mac', 'live', tab.id);
      await chatA.connect();
      await until(() => chatA.link == AgentLink.live, what: 'attach');
      expect(chatA.send('hello'), isTrue);
      await until(() => texts(chatA, mine: false).contains('echo: hello'));
      expect(texts(chatA, mine: true), ['hello']);

      // Device B: its own connection.
      final b = await device();
      final wb = workspaces(b, 'tablet');
      await wb.load();
      expect(wb.workspaces.single.id, 'live');
      expect(wb.workspaces.single.projects.single.path, home);
      expect(wb.workspaces.single.projects.single.tabs.single.session, session);
      expect(wb.stateOf('live', tab.id), 'running');
      final chatB = attach(b, 'tablet', 'live', tab.id);
      await chatB.connect();
      await until(() => texts(chatB, mine: false).contains('echo: hello'));
      expect(texts(chatB, mine: true), ['hello']);
      chatA.dispose();
      chatB.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'an ask reaches both devices; the first answer wins, the card closes '
    'on both, and Claude gets exactly one answer',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'ask', path: home);
      final tab = made!.projects.single.tabs.single;
      await wa.ensureStarted('ask', tab.id);
      final b = await device();
      final chatA = attach(a, 'mac', 'ask', tab.id);
      final chatB = attach(b, 'tablet', 'ask', tab.id);
      await chatA.connect();
      await chatB.connect();
      await until(
        () => chatA.link == AgentLink.live && chatB.link == AgentLink.live,
      );
      chatA.send('ASK please');
      ChatPermissionRequest? card(AgentChat c) =>
          c.entries.whereType<ChatPermissionRequest>().firstOrNull;
      await until(
        () => card(chatA) != null && card(chatB) != null,
        what: 'both cards',
      );
      expect(card(chatA)!.tool, 'Write');
      expect(card(chatA)!.pending && card(chatB)!.pending, isTrue);

      // The tablet answers first.
      expect(chatB.allow(card(chatB)!), isTrue);
      await until(
        () => card(chatA)!.state == PermissionState.answeredElsewhere,
        what: 'A closing',
      );
      expect(card(chatA)!.answeredBy, 'tablet');
      expect(card(chatB)!.state, PermissionState.allowed);
      // Late presses on A write nothing.
      expect(chatA.allow(card(chatA)!), isFalse);
      expect(chatA.deny(card(chatA)!), isFalse);
      await until(
        () =>
            texts(chatA, mine: false).contains('allowed') &&
            texts(chatB, mine: false).contains('allowed'),
        what: 'the tool going on',
      );
      final log = File('${dir.path}/state/responses.log').readAsLinesSync();
      expect(log.where((l) => l.trim().isNotEmpty), hasLength(1));
      expect(log.single, contains('"allow"'));
      chatA.dispose();
      chatB.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a device that left and comes back reattaches from where it was and '
    'gets only what it missed',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'back', path: home);
      final tab = made!.projects.single.tabs.single;
      await wa.ensureStarted('back', tab.id);
      final first = attach(a, 'mac', 'back', tab.id);
      await first.connect();
      await until(() => first.link == AgentLink.live);
      first.send('one');
      await until(() => texts(first, mine: false).contains('echo: one'));
      final seen = first.lastSeq;
      expect(seen, greaterThan(0));
      first.dispose();

      // While it was away, another device talks to the agent.
      final b = await device();
      final other = attach(b, 'tablet', 'back', tab.id);
      await other.connect();
      await until(() => other.link == AgentLink.live);
      other.send('two');
      await until(() => texts(other, mine: false).contains('echo: two'));

      final again = attach(a, 'mac', 'back', tab.id, lastSeq: seen);
      await again.connect();
      await until(() => texts(again, mine: false).contains('echo: two'));
      // Only what came after: the first exchange is not replayed.
      expect(texts(again, mine: false), ['echo: two']);
      expect(texts(again, mine: true), ['two']);
      // And it goes on live.
      again.send('three');
      await until(() => texts(again, mine: false).contains('echo: three'));
      again.dispose();
      other.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'an agent that fell asleep says so, and a message wakes it and is '
    'answered',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'zz', path: home);
      final tab = made!.projects.single.tabs.single;
      await wa.ensureStarted('zz', tab.id);
      final chat = attach(a, 'mac', 'zz', tab.id);
      await chat.connect();
      await until(() => chat.link == AgentLink.live);
      chat.send('hi');
      await until(() => texts(chat, mine: false).contains('echo: hi'));
      await until(() => chat.sleep == 'sleeping', seconds: 25, what: 'sleep');
      await wa.refreshStates();
      expect(wa.stateOf('zz', tab.id), 'sleeping');
      // Starting an agent that sleeps does not wake it.
      await wa.ensureStarted('zz', tab.id);
      await Future<void>.delayed(const Duration(milliseconds: 500));
      expect(chat.sleep, 'sleeping');

      chat.send('wake up');
      await until(
        () => texts(chat, mine: false).contains('echo: wake up'),
        what: 'the answer after waking',
      );
      expect(chat.sleep, isNull);
      chat.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'search finds a message in a transcript on the host, with its uuid, '
    'and the chat can scroll to it by reading the transcript',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'find', path: home);
      final tab = made!.projects.single.tabs.single;
      final session = (await wa.ensureStarted('find', tab.id))!;
      // What Claude Code would have written for this session.
      final folder = Directory('$home/.claude/projects/-live')
        ..createSync(recursive: true);
      String line(String uuid, String role, String text, int minute) =>
          jsonEncode({
            'type': role,
            'uuid': uuid,
            'timestamp': '2026-12-10T10:0$minute:00.000Z',
            'message': {
              'role': role,
              'content': role == 'user'
                  ? text
                  : [
                      {'type': 'text', 'text': text},
                    ],
            },
          });
      File('${folder.path}/$session.jsonl').writeAsStringSync(
        [
              line('u-1', 'user', 'please plan the zebra export', 1),
              line(
                'u-2',
                'assistant',
                'The zebra export plan has three steps.',
                2,
              ),
              line('u-3', 'user', 'unrelated chatter', 3),
            ].join('\n') +
            '\n',
      );

      final search = AgentSearch(a.openChannel);
      search.query('zebra export');
      await until(
        () => !search.state.searching && search.state.hits.isNotEmpty,
        what: 'hits',
      );
      final hits = search.state.hits;
      expect(hits.map((h) => h.uuid), containsAll(['u-1', 'u-2']));
      expect(hits.map((h) => h.uuid), isNot(contains('u-3')));
      final plan = hits.firstWhere((h) => h.uuid == 'u-2');
      expect(plan.role, 'assistant');
      expect(plan.ws, 'find');
      expect(plan.tab, tab.id);
      expect(plan.where, contains('find'));
      expect(plan.match, isNotEmpty);
      expect(
        plan.snippet
            .substring(plan.match.first.$1, plan.match.first.$2)
            .toLowerCase(),
        'zebra',
      );
      // Nothing woke or started the agent: search only reads.
      search.query('');
      search.query('no such words anywhere');
      await until(
        () => !search.state.searching && search.state.query.isNotEmpty,
      );
      expect(search.state.hits, isEmpty);

      // The message the relay never had is read from the transcript.
      final chat = AgentChat(
        open: a.openChannel,
        ws: 'find',
        tab: tab.id,
        device: 'mac',
        sessionId: session,
        history: (id) async {
          final out = await LiveAgentRemote(a)
              .exec(ClaudeChat.historyCommand(id));
          return const LineSplitter().convert(out).skip(1).toList();
        },
      );
      expect(await chat.reveal('u-2'), isTrue);
      expect(
        (chat.entryOfUuid('u-2') as ChatSaid).text,
        'The zebra export plan has three steps.',
      );
      expect(await chat.reveal('missing'), isFalse);
      chat.dispose();
      search.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'the permission an agent was made with is saved by the real ws put and '
    'given to claude again when the agent is resumed',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      await wa.create(name: 'perm', path: home);
      final tab = await wa.addTab(
        'perm',
        wa.selected!.projects.single.id,
        name: 'edit',
        permissionMode: 'acceptEdits',
      );
      expect(tab, isNotNull);
      final plain = await wa.addTab(
        'perm',
        wa.selected!.projects.single.id,
        name: 'ask',
      );
      final file = File('$home/.local/share/jeansh/workspaces/perm.json')
          .readAsStringSync();
      expect(file, contains('"permission":"acceptEdits"'));
      // The default is not written at all.
      expect('"permission"'.allMatches(file), hasLength(1));

      List<String> claudeArgs() =>
          File('${dir.path}/state/args').readAsLinesSync();
      // The last start was the plain agent's.
      expect(plain, isNotNull);
      expect(claudeArgs(), isNot(contains('--permission-mode')));

      // Stop the editing agent, then open it again from another device.
      await wa.cli.stop('perm', tab!.id);
      await Future<void>.delayed(const Duration(seconds: 2));
      final b = await device();
      final wb = workspaces(b, 'tablet');
      await wb.load();
      await wb.ensureStarted('perm', tab.id);
      final args = claudeArgs();
      expect(args, containsAllInOrder(['--permission-mode', 'acceptEdits']));
      expect(args, contains('--resume'));
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a project\'s terminal is a real tmux session on the host: a pty in it '
    'runs commands, and a second device sees the same tabs',
    () async {
      final a = await device();
      final b = await device();
      TerminalRun runOn(LiveSession s) => LiveAgentRemote(s).exec;
      final ta = AgentTerminals(runOn(a), 'blur', 'svc', home);
      await ta.ensureOne();
      expect(ta.tabs.single.session, 'ade_blur_svc_1');
      await ta.add();
      final tb = AgentTerminals(runOn(b), 'blur', 'svc', home);
      await tb.refresh();
      expect([for (final t in tb.tabs) t.n], [1, 2]);
      await ta.rename(ta.tabs.first, 'server');
      await tb.refresh();
      expect(tb.tabs.first.label, 'server');

      // A pty in the first: its shell is in the folder and answers.
      final pty = await a.openPty(
        terminalAttachCommand('ade_blur_svc_1', home),
        columns: 100,
        rows: 20,
      );
      final seen = StringBuffer();
      final sub = utf8.decoder.bind(pty.output).listen(seen.write);
      await Future<void>.delayed(const Duration(milliseconds: 800));
      pty.write(utf8.encode('echo from_the_pty_\$((6*7))\n'));
      await until(
        () => seen.toString().contains('from_the_pty_42'),
        what: 'the shell',
      );
      // Hanging the client up leaves the session, and so does a pty of device B.
      pty.close();
      await sub.cancel();
      await Future<void>.delayed(const Duration(milliseconds: 500));
      await tb.refresh();
      expect(tb.tabs.map((t) => t.n), [1, 2]);

      expect(await tb.busy(tb.tabs.first), isFalse);
      await tb.close(tb.tabs.last);
      await ta.refresh();
      expect(ta.tabs.map((t) => t.n), [1]);
    },
    skip: skip == false && _which('tmux') == null ? 'no tmux here' : skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );

  test(
    'a sleeping agent still wakes for a message after the same '
    'connection read a file over SFTP and ran commands',
    () async {
      final a = await device();
      final wa = workspaces(a, 'mac');
      final made = await wa.create(name: 'peek', path: home);
      final tab = made!.projects.single.tabs.single;
      await wa.ensureStarted('peek', tab.id);
      final chat = attach(a, 'mac', 'peek', tab.id);
      await chat.connect();
      await until(() => chat.link == AgentLink.live);
      chat.send('hi');
      await until(() => texts(chat, mine: false).contains('echo: hi'));
      File('$home/notes.txt').writeAsStringSync('hello\n');

      // What a peek does, while the agent is awake: a file over SFTP and a
      // command; then the agent goes to sleep and a message is sent.
      final text = await a.fileBrowser.readText('$home/notes.txt');
      expect(text.text, contains('hello'));
      await LiveAgentRemote(a).exec('echo probe');
      await until(() => chat.sleep == 'sleeping', seconds: 25, what: 'sleep');
      await Future<void>.delayed(const Duration(seconds: 1));

      expect(chat.link, AgentLink.live);
      expect(chat.send('after the peek'), isTrue);
      await until(
        () => texts(chat, mine: false).contains('echo: after the peek'),
        what: 'the answer after the peek',
      );
      chat.dispose();
    },
    skip: skip,
    timeout: const Timeout(Duration(seconds: 90)),
  );
}

String _sftpServer() {
  for (final path in [
    '/usr/libexec/sftp-server',
    '/usr/lib/openssh/sftp-server',
    '/usr/lib/ssh/sftp-server',
    '/usr/libexec/openssh/sftp-server',
  ]) {
    if (File(path).existsSync()) return path;
  }
  return 'internal-sftp';
}

String? _which(String name) {
  for (final dir in [
    '/usr/sbin',
    '/usr/bin',
    '/sbin',
    '/bin',
    '/usr/local/bin',
    '/usr/local/sbin',
    '/opt/homebrew/bin',
  ]) {
    if (File('$dir/$name').existsSync()) return '$dir/$name';
  }
  return null;
}

class _TrustAll extends KnownHostStore {
  @override
  Future<bool> trust(
    HostProfile host,
    String address,
    String fingerprint,
    Future<bool> Function(HostKeyCheck check)? confirm, {
    String keyType = KnownHostStore.legacyType,
  }) async => true;

  @override
  Future<String?> pinnedKey(String host, int port, {String? keyType}) async =>
      null;
}
