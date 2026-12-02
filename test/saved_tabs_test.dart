import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';

/// A host that is up the moment it is asked for, answers the check for a tmux
/// session with [tmuxThere], and cannot start tmux itself, so a tab that gets
/// past the check falls back to a plain shell.
class _Host
    implements
        SessionTransport,
        TerminalSession,
        CommandCapable,
        ChannelCapable {
  _Host({this.tmuxThere = true});

  final bool tmuxThere;
  final ran = <String>[];
  final opened = <String>[];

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
  Stream<String> run(String command, {bool pty = false}) {
    ran.add(command);
    return Stream.value(
      command.contains('has-session') ? (tmuxThere ? 'yes' : 'no') : '',
    );
  }

  @override
  Future<CommandChannel> open(String command) async {
    opened.add(command);
    throw const SshSessionException('tmux will not start here');
  }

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

/// A database with nothing in it.
class _Db extends DbSession {
  @override
  String get hint => '';

  @override
  Future<Map<String, List<DbObject>>> objects(
    String filter, {
    String? type,
  }) async => {};

  @override
  Future<String> queryFor(String group, String name) async => '';

  @override
  Future<DbResult> run(String query) async => const DbResult();
}

const _box = HostProfile(
  id: 'box',
  label: 'box',
  host: 'box.example',
  username: 'me',
  useTmux: true,
);
const _plain = HostProfile(
  id: 'plain',
  label: 'plain',
  host: 'plain.example',
  username: 'me',
);
const _redis = DbConnection(
  id: 'db1',
  kind: DbKind.redis,
  hostId: 'box',
  port: 6379,
);

Future<Object?> _saved() async {
  final raw = (await SharedPreferences.getInstance()).getString(
    'sshbox.tabs.v1',
  );
  return raw == null ? null : jsonDecode(raw);
}

/// What the host is asked to run for a tab that starts, or joins, the tmux
/// session called [name]: the name is an argument to the script, never part
/// of it.
Matcher _startsSession(String name) => allOf(
  contains('new-session -A -s "\$n"'),
  endsWith("sh '$name'"),
);

void _saveBefore(Map<String, Object?> tabs) =>
    SharedPreferences.setMockInitialValues({
      'sshbox.tabs.v1': jsonEncode(tabs),
    });

void main() {
  setUp(() => SharedPreferences.setMockInitialValues({}));

  test('open tabs are saved as they change, with nothing secret in them', () async {
    final manager = SessionManager();
    await manager.restoreTabs(hosts: [_box], databases: [_redis]);
    final session = manager.open(_box);
    manager
      ..openFile(session.id, '/etc/hosts')
      ..openWeb(
        session.id,
        Uri.parse('https://me:pw@dev.example:8443/app?token=abc#top'),
      )
      ..openWeb(session.id, Uri.parse('https://login.tailscale.com/a/123'))
      ..openDb(_redis, 'Redis on box');
    await pumpEventQueue();
    expect(await _saved(), {
      'sessions': [
        {
          'hostId': 'box',
          'tmux': session.tmuxName,
          'files': ['/etc/hosts'],
          'web': ['https://dev.example:8443/app'],
        },
      ],
      'databases': ['db1'],
    });

    // Closing a tab takes it off the list.
    await manager.close(session.id);
    manager.closeDb(manager.dbTabs.single);
    await pumpEventQueue();
    expect(await _saved(), {'sessions': [], 'databases': []});
  });

  test('an HTML file tab is not saved: its address dies with the tab', () async {
    final manager = SessionManager();
    await manager.restoreTabs(hosts: [_box], databases: []);
    final session = manager.open(_box);
    manager.openHtml(session.id, '/home/me/site/index.html');
    // The tab's page moves to its loopback address, which holds a token that
    // means nothing after the app is closed.
    session.updateWeb(
      session.webTabs.single,
      url: Uri.parse('http://127.0.0.1:41234/abcdef/index.html'),
    );
    await pumpEventQueue();
    expect(await _saved(), {
      'sessions': [
        {
          'hostId': 'box',
          'tmux': session.tmuxName,
          'files': <String>[],
          'web': <String>[],
        },
      ],
      'databases': <String>[],
    });
  });

  test('a chat tab is saved and comes back, without a word of what was '
      'said in it', () async {
    final manager = SessionManager();
    await manager.restoreTabs(hosts: [_box], databases: []);
    final session = manager.open(_box);
    manager.openChat(session.id);
    await pumpEventQueue();
    expect(await _saved(), {
      'sessions': [
        {
          'hostId': 'box',
          'tmux': session.tmuxName,
          'chat': true,
          'files': <String>[],
          'web': <String>[],
        },
      ],
      'databases': <String>[],
    });

    // Closing the chat takes it off the strip and off the list.
    manager.closeChat(session.id);
    await pumpEventQueue();
    expect(session.chatOpen, isFalse);
    expect(
      (((await _saved())! as Map)['sessions'] as List).single,
      isNot(contains('chat')),
    );
  });

  test('a chat tab brought back is on the strip, and starts nothing until '
      'it is shown', () async {
    _saveBefore({
      'sessions': [
        {'hostId': 'box', 'tmux': 'sshbox-abc', 'chat': true},
      ],
      'databases': <String>[],
    });
    final host = _Host();
    final manager = SessionManager();
    await manager.restoreTabs(
      hosts: [_box],
      databases: [],
      transport: (_, _) => host,
    );
    final session = manager.sessions.single;
    expect(session.chatOpen, isTrue);
    // Nothing has run on the host: the page starts Claude when it first
    // shows, and it has not.
    expect(host.opened, isEmpty);
  });

  test('saved tabs come back unconnected, and each connects when asked, '
      'checking once that its tmux session is still there', () async {
    _saveBefore({
      'sessions': [
        {
          'hostId': 'box',
          'tmux': 'sshbox-abc',
          'files': ['/etc/hosts'],
          'web': ['https://dev.example/app'],
        },
        {'hostId': 'deleted', 'tmux': 'sshbox-def'},
        {'hostId': 'plain', 'tmux': 'x; rm -rf ~'},
      ],
      'databases': ['db1', 'deleted'],
    });
    final host = _Host();
    final manager = SessionManager();
    await manager.restoreTabs(
      hosts: [_box, _plain],
      databases: [_redis],
      transport: (_, _) => host,
    );
    final [box, plain] = manager.sessions;
    expect(box.tmuxName, 'sshbox-abc');
    // A name that is not one of ours is kept — Attach picks whatever the
    // host calls its sessions — and goes to the host as one quoted argument
    // rather than as script; a real shell proves that in tmux_live_test.
    expect(plain.tmuxName, 'x; rm -rf ~');
    expect(plain.ownTmux, isFalse);
    // A name tmux itself could never hold, though, is a file that has been
    // meddled with: tmux writes a control character out as an escape. And
    // one starting with `$` is one tmux takes for an id, however asked.
    expect(LiveSession.tmuxNameAllowed('two\nlines'), isFalse);
    expect(LiveSession.tmuxNameAllowed(''), isFalse);
    expect(LiveSession.tmuxNameAllowed(r'$1'), isFalse);
    expect(LiveSession.tmuxNameAllowed(r'\$HOME'), isTrue);
    expect(box.isConnected, isFalse);
    expect([for (final web in box.webTabs) '${web.url}'], [
      'https://dev.example/app',
    ]);
    // A file tab reads through the connection, so it waits for one.
    expect(box.openFiles, isEmpty);
    expect([for (final tab in manager.dbTabs) tab.title], ['Redis on box']);
    expect(manager.activeId, isNull);
    expect(box.takeAutoConnect(), isTrue);
    expect(box.takeAutoConnect(), isFalse);

    await box.connect(secrets: InMemorySecretStore());
    expect(
      host.ran.where(
        (run) =>
            run.contains('has-session -t "=\$1"') &&
            run.endsWith("sh 'sshbox-abc'"),
      ),
      hasLength(1),
    );
    expect(host.opened.single, _startsSession('sshbox-abc'));
    expect(box.isConnected, isTrue);
    expect(box.openFiles, ['/etc/hosts']);

    // Once connected, a reconnect attaches without asking first.
    await box.reconnect(secrets: InMemorySecretStore());
    expect(host.ran.where((run) => run.contains('has-session')), hasLength(1));
  });

  test('a tab brought back whose tmux session has gone says so, and makes a '
      'new one only when asked', () async {
    _saveBefore({
      'sessions': [
        {'hostId': 'box', 'tmux': 'sshbox-abc'},
      ],
    });
    final host = _Host(tmuxThere: false);
    final manager = SessionManager();
    await manager.restoreTabs(
      hosts: [_box],
      databases: const [],
      transport: (_, _) => host,
    );
    final box = manager.sessions.single;

    await box.connect(secrets: InMemorySecretStore());
    expect(box.tmuxGone, isTrue);
    expect(box.error, contains('sshbox-abc is no longer on box'));
    expect(box.isConnected, isFalse);
    expect(host.opened, isEmpty);

    box.startNewTmux();
    await box.connect(secrets: InMemorySecretStore());
    expect(box.tmuxGone, isFalse);
    expect(host.opened.single, _startsSession('sshbox-abc'));
  });

  test('a tab brought back on a session somebody made by hand only joins '
      'it, and given a new session makes one under a name of its own', () async {
    Future<(LiveSession, _Host)> restore({required bool there}) async {
      _saveBefore({
        'sessions': [
          {'hostId': 'box', 'tmux': "my build; it's"},
        ],
      });
      final host = _Host(tmuxThere: there);
      final manager = SessionManager();
      await manager.restoreTabs(
        hosts: [_box],
        databases: const [],
        transport: (_, _) => host,
      );
      return (manager.sessions.single, host);
    }

    // Still there: joined, never made — `new-session -A` would make it
    // again, empty, were it to go — and the name quoted as one argument.
    final (kept, host) = await restore(there: true);
    expect(kept.ownTmux, isFalse);
    await kept.connect(secrets: InMemorySecretStore());
    expect(
      host.opened.single,
      allOf(
        contains('attach-session -t "=\$n"'),
        isNot(contains('new-session')),
        endsWith("sh 'my build; it'\\''s'"),
      ),
    );

    // Gone, and a new one asked for: the app's own, under its own name, so
    // it is recorded and its ✕ ends it like any other.
    final (gone, again) = await restore(there: false);
    await gone.connect(secrets: InMemorySecretStore());
    expect(gone.tmuxGone, isTrue);
    gone.startNewTmux();
    expect(gone.tmuxName, matches(LiveSession.tmuxNamePattern));
    expect(gone.ownTmux, isTrue);
    await gone.connect(secrets: InMemorySecretStore());
    expect(again.opened.single, _startsSession(gone.tmuxName));
  });

  test('a tab Resume opened on a host with tmux off is saved with its tmux '
      'flag, and comes back attached to the same session, the host unchanged',
      () async {
    // Resume on a tmux-off host: the tab alone uses tmux.
    final first = SessionManager();
    await first.restoreTabs(hosts: [_plain], databases: const []);
    final resumed = first.create(
      _plain.copyWith(useTmux: true),
      transport: (_, _) => _Host(),
      tmuxName: 'work',
    )..tmuxForced = true;
    first.add(resumed);
    final plain = first.open(_plain);
    await pumpEventQueue();
    final saved = ((await _saved())! as Map)['sessions'] as List;
    expect(saved.first, containsPair('tmuxForced', true));
    expect(saved.first, containsPair('tmux', 'work'));
    // A plain tab on the same host saves no such flag.
    expect(
      saved.where((tab) => (tab as Map)['tmux'] == plain.tmuxName).single,
      isNot(contains('tmuxForced')),
    );

    // The next start: the same session joined, nothing made, host as saved.
    final host = _Host();
    final second = SessionManager();
    await second.restoreTabs(
      hosts: [_plain],
      databases: const [],
      transport: (_, _) => host,
    );
    final back = second.sessions.firstWhere((s) => s.tmuxName == 'work');
    expect(_plain.useTmux, isFalse);
    expect(back.host.useTmux, isTrue);
    await back.connect(secrets: InMemorySecretStore());
    expect(
      host.opened.single,
      allOf(
        contains('attach-session -t "=\$n"'),
        isNot(contains('new-session')),
        endsWith("sh 'work'"),
      ),
    );
  });

  test('a saved tab without the flag behaves as before on a tmux-off host',
      () async {
    _saveBefore({
      'sessions': [
        {'hostId': 'plain', 'tmux': 'work'},
      ],
    });
    final manager = SessionManager();
    await manager.restoreTabs(hosts: [_plain], databases: const []);
    expect(manager.sessions.single.host.useTmux, isFalse);
  });

  test('the app going away leaves the saved tabs as they were', () async {
    final manager = SessionManager();
    await manager.restoreTabs(hosts: [_box], databases: const []);
    final session = manager.open(_box);
    await pumpEventQueue();
    final saved = await _saved();
    expect(saved, isNotNull);

    await manager.shutdown();
    // What closing every tab would save, were it still saving.
    await manager.close(session.id);
    await pumpEventQueue();
    expect(await _saved(), saved);
  });

  testWidgets('a tab brought back connects the first time it shows, and a '
      'database tab opens its connection only then', (tester) async {
    _saveBefore({
      'sessions': [
        {'hostId': 'plain', 'tmux': 'sshbox-abc'},
      ],
      'databases': ['db2'],
    });
    const db = DbConnection(
      id: 'db2',
      kind: DbKind.redis,
      hostId: 'plain',
      port: 6379,
    );
    final host = _Host();
    final manager = SessionManager();
    addTearDown(manager.closeAll);
    await manager.restoreTabs(
      hosts: [_plain],
      databases: [db],
      transport: (_, _) => host,
    );
    var opens = 0;
    await tester.pumpWidget(
      MaterialApp(
        home: TabsShell(
          repository: HostRepository(InMemorySecretStore()),
          secrets: InMemorySecretStore(),
          sessions: manager,
          onOpenHost: (_) async {},
          openDatabase: (db, {required confirmHostKey, required onSignIn}) async {
            opens++;
            return _Db();
          },
        ),
      ),
    );
    await tester.pumpAndSettle();
    final session = manager.sessions.single;
    expect(session.isConnected, isFalse);
    expect(opens, 0);

    await tester.tap(find.text('plain'));
    await tester.pumpAndSettle();
    expect(session.isConnected, isTrue);

    await tester.tap(find.text('Redis on plain'));
    await tester.pumpAndSettle();
    expect(opens, 1);
  });
}
