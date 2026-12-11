import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/agent/agent_ensure.dart';
import 'package:sshbox/src/agent/agent_install.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';

/// jeansh-agent's install (#483): the pure parts, then the real install
/// script and removal run by a real `sh` over a private home, against a
/// local HTTP server standing in for the release.

const _fakeAgent = r'''#!/bin/sh
case "$1" in
  version) echo '{"version":"1.2.3","protocol":1}' ;;
  list) echo '{"agents":[{"ws":"w1","tab":"t1","alive":true},{"ws":"w2","tab":"t2","alive":false},{"ws":"BAD ws","tab":"t3","alive":true}]}' ;;
  stop) echo "$*" >> "$HOME/stops.log" ;;
esac
''';

/// A host that is only a script of answers, for the widget tests, which
/// cannot wait on a real process. It knows the words the real script says.
class FakeRemote implements AgentRemote {
  FakeRemote({this.installed, this.uname = 'Linux x86_64'});
  String? installed;
  final String uname;
  final List<String> modes = [];
  String afterInstall = '1.2.3';

  @override
  Future<String> exec(
    String command, {
    String stdin = '',
    Duration timeout = const Duration(seconds: 150),
  }) async {
    if (command == agentUnameCommand) return '$uname\n';
    if (command == agentVersionCommand) {
      return installed == null ? 'none\n' : '{"version":"$installed"}\n';
    }
    if (command == agentInstallScript()) {
      modes.add(stdin.split('\n').first);
      installed = afterInstall;
      return 'installed\n';
    }
    return '';
  }

  @override
  Future<String> home() async => '/home/me';

  @override
  Future<void> upload(String localPath, String remotePath) async {}
}

/// A host that is this machine's own `sh`, in a home of its own, with PATH
/// cut down to [tools] (so no curl or wget when they are left out).
class ShellRemote implements AgentRemote {
  ShellRemote(this.homePath, {this.path, this.unameOverride});
  final String homePath;
  final String? path;
  final String? unameOverride;
  int uploads = 0;

  @override
  Future<String> exec(
    String command, {
    String stdin = '',
    Duration timeout = const Duration(seconds: 150),
  }) async {
    if (unameOverride != null && command == agentUnameCommand) {
      return '$unameOverride\n';
    }
    final p = await Process.start(
      '/bin/sh',
      ['-c', command],
      environment: {
        'HOME': homePath,
        'PATH': path ?? Platform.environment['PATH'] ?? '/usr/bin:/bin',
      },
      includeParentEnvironment: false,
    );
    p.stdin.write(stdin);
    unawaited(p.stdin.close().catchError((_) {}));
    final out = await utf8.decoder.bind(p.stdout).join();
    unawaited(p.stderr.drain<void>());
    await p.exitCode;
    return out;
  }

  @override
  Future<String> home() async => homePath;

  @override
  Future<void> upload(String localPath, String remotePath) async {
    uploads++;
    final target = File(remotePath);
    if (target.existsSync()) throw StateError('exists');
    File(localPath).copySync(remotePath);
  }
}

void main() {
  setUpAll(() => HttpOverrides.global = null);
  group('pure parts', () {
    test('uname maps to the four builds and nothing else', () {
      expect(agentTargetFor('Linux x86_64\n'), AgentTarget.linuxAmd64);
      expect(agentTargetFor('Linux aarch64'), AgentTarget.linuxArm64);
      expect(agentTargetFor('Darwin arm64\n'), AgentTarget.darwinArm64);
      expect(agentTargetFor('Darwin x86_64'), AgentTarget.darwinAmd64);
      expect(
        agentTargetFor('motd noise\nLinux x86_64\n'),
        AgentTarget.linuxAmd64,
      );
      expect(agentTargetFor('FreeBSD amd64'), isNull);
      expect(agentTargetFor('Linux armv7l'), isNull);
      expect(agentTargetFor('Linux i686'), isNull);
      expect(agentTargetFor('Windows_NT x86_64'), isNull);
      expect(agentTargetFor(''), isNull);
      expect(AgentTarget.linuxArm64.asset, 'jeansh-agent-linux-arm64');
    });

    test('SHA256SUMS: text and binary mode, junk and odd names skipped', () {
      final h = 'a' * 64;
      final sums = parseSha256Sums(
        '$h  jeansh-agent-linux-amd64\n'
        '${'B' * 64} *jeansh-agent-darwin-arm64\n'
        'short  jeansh-agent-x\n'
        '$h  ../evil\n'
        '$h  dir/evil\n'
        '\n',
      );
      expect(sums, {
        'jeansh-agent-linux-amd64': h,
        'jeansh-agent-darwin-arm64': 'b' * 64,
      });
    });

    test('the trust key is login, address, port and sorted fingerprints', () {
      expect(
        agentTrustKey(
          username: 'me',
          address: 'box',
          port: 22,
          fingerprints: ['SHA256:b', 'SHA256:a', 'SHA256:b'],
        ),
        'me@box:22|SHA256:a,SHA256:b',
      );
      expect(
        agentTrustKey(
          username: 'me',
          address: 'box',
          port: 22,
          fingerprints: const [],
        ),
        isNull,
      );
    });

    test('install, update and leave alone: never a silent downgrade', () {
      AgentAction go(String? installed, String wanted, bool yes) =>
          decideAgentAction(
            installed: installed,
            wanted: wanted,
            consented: yes,
          );
      expect(go(null, '1.0.5', false), AgentAction.ask);
      expect(go(null, '1.0.5', true), AgentAction.install);
      expect(go('1.0.4', '1.0.5', false), AgentAction.update);
      expect(go('1.0.9', '1.0.10', false), AgentAction.update);
      expect(go('1.0.5', '1.0.5', true), AgentAction.none);
      expect(go('1.0.6', '1.0.5', true), AgentAction.none);
      expect(go('1.0.10', '1.0.9', false), AgentAction.none);
    });

    test('jeansh-agent version is read from its JSON, and only that', () {
      expect(parseAgentVersion('{"protocol":1,"version":"0.3.1"}\n'), '0.3.1');
      expect(parseAgentVersion('none\n'), isNull);
      expect(parseAgentVersion('{"version":"x; rm -rf /"}'), isNull);
      expect(parseAgentVersion(''), isNull);
    });

    test('an unstamped dev agent is not a version: it is replaced, never "up to date"', () {
      expect(parseAgentVersion('{"protocol":1,"version":"dev"}\n'), isNull);
      expect(
        decideAgentAction(
          installed: parseAgentVersion('{"protocol":1,"version":"dev"}'),
          wanted: '1.0.70',
          consented: true,
        ),
        AgentAction.install,
      );
      // a release-stamped agent older than the app is updated
      expect(
        decideAgentAction(
          installed: parseAgentVersion('{"protocol":2,"version":"1.0.69"}'),
          wanted: '1.0.70',
          consented: false,
        ),
        AgentAction.update,
      );
    });

    test('a debug build has no release to pin to', () {
      expect(currentAgentRelease(), isNull);
    });

    test('yes is remembered per host key across runs, no is not', () async {
      SharedPreferences.setMockInitialValues({});
      final a = AgentConsent();
      await a.load();
      const key = 'me@box:22|SHA256:a';
      expect(a.accepted(key), isFalse);
      a.decline(key);
      expect(a.declinedThisRun(key), isTrue);
      await a.accept(key);
      expect(a.declinedThisRun(key), isFalse);
      await a.record('h1', '1.2.3');
      // Next run.
      final b = AgentConsent();
      await b.load();
      expect(b.accepted(key), isTrue);
      expect(b.accepted('me@box:22|SHA256:CHANGED'), isFalse);
      expect(b.declinedThisRun(key), isFalse);
      expect(b.installedVersion('h1'), '1.2.3');
      await b.forget(key);
      await b.record('h1', null);
      final c = AgentConsent();
      await c.load();
      expect(c.accepted(key), isFalse);
      expect(c.installedVersion('h1'), isNull);
    });
  });

  group('the install, run by a real sh', () {
    late Directory dir;
    late String home;
    late HttpServer server;
    late AgentRelease release;
    late Map<String, Uint8List> files;
    var hits = <String>[];
    late AgentTarget target;

    Uint8List bytes(String text) => Uint8List.fromList(utf8.encode(text));

    setUp(() async {
      dir = Directory.systemTemp.createTempSync('jeansh-agent-test');
      home = '${dir.path}/home';
      Directory(home).createSync();
      final probe = await Process.run('uname', ['-sm']);
      final t = agentTargetFor('${probe.stdout}');
      if (t == null) {
        markTestSkipped('this machine is not a build target');
      }
      target = t ?? AgentTarget.linuxAmd64;
      files = {
        target.asset: bytes(_fakeAgent),
        AgentRelease.sumsName: bytes(
          '${sha256.convert(bytes(_fakeAgent))}  ${target.asset}\n',
        ),
      };
      hits = [];
      server = await HttpServer.bind('127.0.0.1', 0);
      server.listen((request) {
        hits.add(request.uri.path);
        final name = request.uri.pathSegments.last;
        final body = files[name];
        if (body == null) {
          request.response.statusCode = 404;
        } else {
          request.response.add(body);
        }
        request.response.close();
      });
      release = AgentRelease(
        version: '1.2.3',
        baseUrl: 'http://127.0.0.1:${server.port}/v1.2.3/',
      );
    });

    tearDown(() async {
      await server.close(force: true);
      dir.deleteSync(recursive: true);
    });

    AgentInstaller installer(ShellRemote remote) =>
        AgentInstaller(remote: remote, release: release);

    String binary() => '$home/.local/share/jeansh/jeansh-agent';

    List<String> leftovers() =>
        Directory('$home/.local/share/jeansh')
            .listSync()
            .map((e) => e.path.split('/').last)
            .where((n) => n != 'jeansh-agent')
            .toList();

    test('the host downloads, verifies and installs it 0700', () async {
      final remote = ShellRemote(home);
      await installer(remote).install(target);
      expect(File(binary()).readAsStringSync(), _fakeAgent);
      expect(File(binary()).statSync().mode & 0x1ff, 0x1c0);
      expect(
        Directory('$home/.local/share/jeansh').statSync().mode & 0x1ff,
        0x1c0,
      );
      expect(leftovers(), isEmpty);
      expect(remote.uploads, 0);
      expect(await installer(remote).installedVersion(), '1.2.3');
    });

    test(
      'a host with no curl or wget gets it over SFTP, verified twice',
      () async {
        // Only what the script needs, none of curl, wget.
        final bin = Directory('${dir.path}/bin')..createSync();
        for (final tool in [
          'sh',
          'uname',
          'od',
          'tr',
          'cut',
          'mktemp',
          'chmod',
          'mv',
          'rm',
          'mkdir',
          'cat',
          'rmdir',
          'sha256sum',
          'shasum',
          'echo',
          'test',
          'env',
        ]) {
          final found = await Process.run('/bin/sh', [
            '-c',
            'command -v $tool',
          ]);
          final path = '${found.stdout}'.trim();
          if (found.exitCode == 0 && path.startsWith('/')) {
            Link('${bin.path}/$tool').createSync(path);
          }
        }
        expect(File('${bin.path}/curl').existsSync(), isFalse);
        final remote = ShellRemote(home, path: bin.path);
        await installer(remote).install(target);
        expect(remote.uploads, 1);
        expect(File(binary()).readAsStringSync(), _fakeAgent);
        expect(File(binary()).statSync().mode & 0x1ff, 0x1c0);
        expect(leftovers(), isEmpty);
        // The app fetched the file itself, over HTTP here, once.
        expect(hits.where((p) => p.endsWith(target.asset)), isNotEmpty);
      },
    );

    test(
      'a download that does not match its checksum is never installed',
      () async {
        files[target.asset] = bytes('#!/bin/sh\necho tampered\n');
        final remote = ShellRemote(home);
        await expectLater(
          installer(remote).install(target),
          throwsA(
            isA<AgentInstallException>().having(
              (e) => e.message,
              'message',
              contains('checksum'),
            ),
          ),
        );
        expect(File(binary()).existsSync(), isFalse);
        expect(leftovers(), isEmpty);
        expect(remote.uploads, 0);
      },
    );

    test('the app refuses a tampered download before sending it', () async {
      files[target.asset] = bytes('#!/bin/sh\necho tampered\n');
      final bin = Directory('${dir.path}/bin')..createSync();
      for (final tool in [
        'sh',
        'uname',
        'od',
        'tr',
        'cut',
        'mktemp',
        'chmod',
        'mv',
        'rm',
        'mkdir',
        'cat',
        'rmdir',
        'sha256sum',
        'shasum',
      ]) {
        final found = await Process.run('/bin/sh', ['-c', 'command -v $tool']);
        final path = '${found.stdout}'.trim();
        if (found.exitCode == 0 && path.startsWith('/')) {
          Link('${bin.path}/$tool').createSync(path);
        }
      }
      final remote = ShellRemote(home, path: bin.path);
      await expectLater(
        installer(remote).install(target),
        throwsA(isA<AgentInstallException>()),
      );
      expect(remote.uploads, 0);
      expect(File(binary()).existsSync(), isFalse);
    });

    test(
      'a release with no checksum for this build installs nothing',
      () async {
        files[AgentRelease.sumsName] = bytes('${'a' * 64}  other-file\n');
        final remote = ShellRemote(home);
        await expectLater(
          installer(remote).install(target),
          throwsA(isA<AgentInstallException>()),
        );
        expect(Directory('$home/.local').existsSync(), isFalse);
      },
    );

    test(
      'a symlinked folder is refused and nothing is written through it',
      () async {
        final elsewhere = Directory('${dir.path}/elsewhere')..createSync();
        Directory('$home/.local/share').createSync(recursive: true);
        Link('$home/.local/share/jeansh').createSync(elsewhere.path);
        await expectLater(
          installer(ShellRemote(home)).install(target),
          throwsA(
            isA<AgentInstallException>().having(
              (e) => e.message,
              'message',
              contains('is a link'),
            ),
          ),
        );
        expect(elsewhere.listSync(), isEmpty);
      },
    );

    test('a symlinked target is refused', () async {
      Directory('$home/.local/share/jeansh').createSync(recursive: true);
      File('${dir.path}/victim').writeAsStringSync('mine');
      Link(binary()).createSync('${dir.path}/victim');
      await expectLater(
        installer(ShellRemote(home)).install(target),
        throwsA(isA<AgentInstallException>()),
      );
      expect(File('${dir.path}/victim').readAsStringSync(), 'mine');
    });

    test('an unsupported host says so and writes nothing', () async {
      final remote = ShellRemote(home, unameOverride: 'FreeBSD amd64');
      await expectLater(
        installer(remote).inspect(),
        throwsA(
          isA<AgentInstallException>().having(
            (e) => e.message,
            'message',
            'jeansh-agent is not supported on FreeBSD amd64.',
          ),
        ),
      );
      expect(Directory('$home/.local').existsSync(), isFalse);
      expect(hits, isEmpty);
    });

    test(
      'Remove stops running agents, deletes it, keeps workspaces by default',
      () async {
        final remote = ShellRemote(home);
        await installer(remote).install(target);
        Directory('$home/.local/state/jeansh/agents/w1/t1')
            .createSync(recursive: true);
        Directory('$home/.local/share/jeansh/workspaces').createSync();
        File('$home/.local/share/jeansh/workspaces/a.json')
            .writeAsStringSync('{}');
        await installer(remote).remove(deleteWorkspaces: false);
        // Only the live agent with a valid name was stopped.
        expect(
          File('$home/stops.log').readAsStringSync().trim(),
          'stop --ws w1 --tab t1',
        );
        expect(File(binary()).existsSync(), isFalse);
        expect(
          Directory('$home/.local/state/jeansh/agents').existsSync(),
          isFalse,
        );
        expect(
          File('$home/.local/share/jeansh/workspaces/a.json').existsSync(),
          isTrue,
        );
        // And with the second box ticked.
        await installer(remote).install(target);
        await installer(remote).remove(deleteWorkspaces: true);
        expect(Directory('$home/.local/share/jeansh').existsSync(), isFalse);
      },
    );
  });

  group('ensureAgent', () {
    late AgentConsent consent;
    late LiveSession session;
    late List<Uri> fetched;
    final release = AgentRelease(
      version: '1.2.3',
      baseUrl: 'http://127.0.0.1:1/v1.2.3/',
    );
    const key = 'me@box.example:22|SHA256:one';

    Future<Uint8List> fetch(Uri uri, {required int maxBytes}) async {
      fetched.add(uri);
      return Uint8List.fromList(
        utf8.encode('${'a' * 64}  jeansh-agent-linux-amd64\n'),
      );
    }

    setUp(() async {
      SharedPreferences.setMockInitialValues({});
      consent = AgentConsent();
      await consent.load();
      fetched = [];
      agentPinsFor = (host) async => [
        (
          host: host.host,
          port: host.port,
          keyType: 'ed25519',
          fingerprint: 'SHA256:one',
        ),
      ];
      session = SessionManager().create(
        const HostProfile(
          id: 'h1',
          label: 'box',
          host: 'box.example',
          username: 'me',
        ),
      );
    });

    tearDown(() => agentPinsFor = null);

    Future<void> settle(WidgetTester tester) async {
      for (var i = 0; i < 5; i++) {
        await tester.pump(const Duration(milliseconds: 50));
      }
      await tester.pumpAndSettle();
    }

    Future<BuildContext> mount(WidgetTester tester) async {
      late BuildContext ctx;
      await tester.pumpWidget(
        MaterialApp(
          home: Builder(
            builder: (c) {
              ctx = c;
              return const Scaffold(body: SizedBox());
            },
          ),
        ),
      );
      return ctx;
    }

    Future<AgentInstall> ensure(BuildContext ctx, FakeRemote remote) =>
        ensureAgent(
          session,
          ctx: ctx,
          release: release,
          installer: AgentInstaller(
            remote: remote,
            release: release,
            fetch: fetch,
            size: (_) async => 3 * 1024 * 1024,
          ),
          consent: consent,
        );

    testWidgets('asks first and says what and where; Install installs and '
        'is remembered', (tester) async {
      final ctx = await mount(tester);
      final remote = FakeRemote();
      final result = ensure(ctx, remote);
      await settle(tester);
      expect(
        find.textContaining('INSTALL JEANSH-AGENT ON BOX', findRichText: true),
        findsOneWidget,
      );
      expect(
        find.textContaining('~/.local/share/jeansh/', findRichText: true),
        findsWidgets,
      );
      expect(
        find.textContaining('No sudo', findRichText: true),
        findsOneWidget,
      );
      expect(find.textContaining('3.0 MB', findRichText: true), findsOneWidget);
      expect(
        find.textContaining(
          'github.com/triasbrata/sshbox/releases',
          findRichText: true,
        ),
        findsOneWidget,
      );
      // Nothing was fetched or run on the host before the answer.
      expect(remote.modes, isEmpty);
      expect(fetched, isEmpty);
      await tester.tap(find.text('INSTALL', findRichText: true));
      await tester.pumpAndSettle();
      final done = await result;
      expect(done.status, AgentStatus.installed, reason: '${done.message}');
      expect(done.version, '1.2.3');
      expect(done.path, '/home/me/.local/share/jeansh/jeansh-agent');
      expect(remote.modes, ['fetch']);
      expect(consent.accepted(key), isTrue);
      expect(consent.installedVersion('h1'), '1.2.3');
    });

    testWidgets('Not now installs nothing and is not asked again this run', (
      tester,
    ) async {
      final ctx = await mount(tester);
      final remote = FakeRemote();
      final first = ensure(ctx, remote);
      await settle(tester);
      await tester.tap(find.text('NOT NOW', findRichText: true));
      await tester.pumpAndSettle();
      expect((await first).status, AgentStatus.declined);
      expect(remote.modes, isEmpty);
      expect(fetched, isEmpty);
      expect(consent.accepted(key), isFalse);
      final second = await ensure(ctx, remote);
      await tester.pumpAndSettle();
      expect(find.text('NOT NOW', findRichText: true), findsNothing);
      expect(second.status, AgentStatus.declined);
      expect(remote.modes, isEmpty);
      // A new run starts with no memory of it.
      final next = AgentConsent();
      await next.load();
      expect(next.declinedThisRun(key), isFalse);
    });

    testWidgets('a yes for another host key does not carry over', (
      tester,
    ) async {
      await consent.accept('me@box.example:22|SHA256:old');
      final ctx = await mount(tester);
      final remote = FakeRemote();
      final result = ensure(ctx, remote);
      await settle(tester);
      expect(find.text('NOT NOW', findRichText: true), findsOneWidget);
      await tester.tap(find.text('NOT NOW', findRichText: true));
      await tester.pumpAndSettle();
      expect((await result).status, AgentStatus.declined);
      expect(remote.modes, isEmpty);
    });

    testWidgets('after a yes it installs without asking', (tester) async {
      await consent.accept(key);
      final ctx = await mount(tester);
      final remote = FakeRemote();
      final done = await ensure(ctx, remote);
      await tester.pump();
      expect(find.text('INSTALL', findRichText: true), findsNothing);
      expect(done.status, AgentStatus.installed);
      expect(remote.modes, ['fetch']);
    });

    testWidgets('an older agent is updated without asking, with a notice', (
      tester,
    ) async {
      final ctx = await mount(tester);
      final remote = FakeRemote(installed: '1.2.0');
      final done = await ensure(ctx, remote);
      await tester.pump();
      expect(find.text('INSTALL', findRichText: true), findsNothing);
      expect(done.status, AgentStatus.installed);
      expect(done.updated, isTrue);
      expect(done.version, '1.2.3');
      expect(remote.modes, ['fetch']);
      expect(
        find.text('jeansh-agent updated to 1.2.3 on box', findRichText: true),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 6));
    });

    testWidgets('a current or newer agent is left alone: nothing fetched', (
      tester,
    ) async {
      final ctx = await mount(tester);
      for (final v in ['1.2.3', '9.0.0']) {
        final remote = FakeRemote(installed: v);
        final done = await ensure(ctx, remote);
        expect(done.status, AgentStatus.installed);
        expect(done.version, v);
        expect(done.updated, isFalse);
        expect(remote.modes, isEmpty);
      }
      expect(fetched, isEmpty);
    });

    testWidgets('an unsupported host fails plainly and asks nothing', (
      tester,
    ) async {
      final ctx = await mount(tester);
      final remote = FakeRemote(uname: 'SunOS sun4v');
      final done = await ensure(ctx, remote);
      await tester.pump();
      expect(done.status, AgentStatus.failed);
      expect(done.message, 'jeansh-agent is not supported on SunOS sun4v.');
      expect(find.text('INSTALL', findRichText: true), findsNothing);
      expect(remote.modes, isEmpty);
      expect(fetched, isEmpty);
    });

    testWidgets('a host that installs but will not run it is a failure', (
      tester,
    ) async {
      await consent.accept(key);
      final ctx = await mount(tester);
      final remote = FakeRemote()..afterInstall = 'garbage';
      final done = await ensure(ctx, remote);
      expect(done.status, AgentStatus.failed);
    });

    testWidgets(
      'a debug build with no release fails without touching the host',
      (tester) async {
        final ctx = await mount(tester);
        final done = await ensureAgent(session, ctx: ctx, consent: consent);
        expect(done.status, AgentStatus.failed);
        expect(done.message, contains('no release version'));
      },
    );

    testWidgets('a local shell is not a server to install on', (tester) async {
      final ctx = await mount(tester);
      final local = SessionManager().create(
        const HostProfile(id: 'local', label: 'Local', host: '', username: ''),
      );
      final done = await ensureAgent(
        local,
        ctx: ctx,
        release: release,
        consent: consent,
      );
      expect(done.status, AgentStatus.failed);
    });
  });

  group('host settings row', () {
    testWidgets('shows only once installed, and Remove asks to connect first', (
      tester,
    ) async {
      SharedPreferences.setMockInitialValues({});
      final consent = AgentConsent();
      await consent.load();
      await tester.pumpWidget(
        MaterialApp(
          home: Scaffold(
            body: AgentHostRow(hostId: 'h1', session: null, consent: consent),
          ),
        ),
      );
      expect(
        find.textContaining('jeansh-agent', findRichText: true),
        findsNothing,
      );
      await consent.record('h1', '1.2.3');
      await tester.pump();
      expect(
        find.text('jeansh-agent: installed, version 1.2.3', findRichText: true),
        findsOneWidget,
      );
      await tester.tap(find.text('REMOVE FROM SERVER', findRichText: true));
      await tester.pump();
      expect(
        find.textContaining('Connect to the host first', findRichText: true),
        findsOneWidget,
      );
      await tester.pump(const Duration(seconds: 6));
    });
  });
}
