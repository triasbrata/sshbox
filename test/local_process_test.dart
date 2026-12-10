import 'dart:convert';
import 'dart:typed_data';

import 'package:flutter/foundation.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/duplicate_command.dart';
import 'package:sshbox/src/session/local_process.dart';
import 'package:sshbox/src/session/local_transport.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';

Uint8List _procArgs2(int argc, String exec, List<String> rest) {
  final b = BytesBuilder()
    ..add((ByteData(4)..setInt32(0, argc, Endian.host)).buffer.asUint8List())
    ..add(utf8.encode(exec))
    // The padding the kernel leaves after the path.
    ..add([0, 0, 0])
    ..add(rest.expand((a) => [...utf8.encode(a), 0]).toList());
  return b.toBytes();
}

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;
  @override
  Future<void> write(String key, String? value) async {}
  @override
  Future<void> purgeHost(String hostId) async {}
}

class _Local
    implements SessionTransport, TerminalSession, LocalProcessCapable {
  @override
  int? shellPid = 4242;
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
  void send(String data) {}
  @override
  void resize(int columns, int rows, int pixelWidth, int pixelHeight) {}
  @override
  Future<void> dispose() async {}
}

void main() {
  group('macOS KERN_PROCARGS2', () {
    test('argc, the exec path, padding, then the arguments as passed', () {
      final r = parseProcArgs2(
        _procArgs2(4, '/usr/bin/python3', [
          'python3',
          '-c',
          'import time; time.sleep(9)',
          'a b',
          // The environment follows and is never read.
          'HOME=/Users/me',
        ]),
      )!;
      expect(r.exec, '/usr/bin/python3');
      expect(r.argv, ['python3', '-c', 'import time; time.sleep(9)', 'a b']);
    });

    test('an empty argument and non-ASCII survive', () {
      final r = parseProcArgs2(_procArgs2(3, '/bin/x', ['x', '', 'café 🚀']))!;
      expect(r.argv, ['x', '', 'café 🚀']);
    });

    test('a buffer cut short, or an absurd argc, says nothing', () {
      expect(parseProcArgs2(Uint8List(3)), isNull);
      expect(parseProcArgs2(_procArgs2(5, '/bin/x', ['x'])), isNull);
      expect(parseProcArgs2(_procArgs2(-1, '/bin/x', ['x'])), isNull);
    });
  });

  test("proc_bsdinfo gives the process group and the terminal's", () {
    final data = ByteData(bsdInfoSize)
      ..setUint32(100, 77, Endian.host)
      ..setUint32(112, 99, Endian.host);
    final r = parseBsdInfo(data.buffer.asUint8List())!;
    expect((r.pgid, r.tpgid), (77, 99));
    expect(parseBsdInfo(Uint8List(10)), isNull);
  });

  test("proc_vnodepathinfo gives the current directory's path", () {
    final data = Uint8List(vnodePathInfoSize)
      ..setRange(152, 152 + 8, utf8.encode('/tmp/a b'));
    expect(parseVnodePath(data), '/tmp/a b');
    expect(parseVnodePath(Uint8List(vnodePathInfoSize)), isNull);
    expect(parseVnodePath(Uint8List(5)), isNull);
  });

  group('Linux /proc', () {
    test('stat after a command name with spaces and parentheses', () {
      final r = parseProcStat(
        '123 (my (odd) sh) S 1 500 500 34816 777 4194560',
      )!;
      expect((r.pgrp, r.tpgid), (500, 777));
      expect(parseProcStat('garbage'), isNull);
      expect(parseProcStat('1 (x) S 1'), isNull);
    });

    test('cmdline is NUL-ended arguments, spaces kept', () {
      expect(
        parseCmdline(utf8.encode('sleep\u0000999\u0000--x\u0000a b\u0000')),
        ['sleep', '999', '--x', 'a b'],
      );
      expect(parseCmdline(const []), isEmpty);
    });
  });

  group('a local session reads the kernel, exactly', () {
    late bool saved;
    late ForegroundReading? Function(int) savedReader;
    setUp(() {
      saved = localForegroundAvailable;
      savedReader = readLocalForeground;
      localForegroundAvailable = true;
    });
    tearDown(() {
      localForegroundAvailable = saved;
      readLocalForeground = savedReader;
    });

    Future<LiveSession> open() async {
      final session = LiveSession(
        host: localHost(),
        transport: (_, _) => _Local(),
      );
      addTearDown(session.dispose);
      await session.connect(secrets: _NoSecrets());
      return session;
    }

    test('a Local shell with no tmux has exact argv and its folder', () async {
      int? asked;
      readLocalForeground = (pid) {
        asked = pid;
        return (
          pid: pid,
          shellInForeground: false,
          program: 'sleep',
          cwd: '/tmp/a b',
          argv: ['sleep', '999', '--x'],
          exact: true,
        );
      };
      final fg = await (await open()).foregroundCommand();
      expect(asked, 4242);
      expect(fg!.exact, isTrue);
      expect(fg.argv, ['sleep', '999', '--x']);
      expect(fg.cwd, '/tmp/a b');
    });

    test('at its prompt there is no command, only the folder', () async {
      readLocalForeground = (pid) => (
        pid: pid,
        shellInForeground: true,
        program: 'zsh',
        cwd: '/Users/me',
        argv: null,
        exact: false,
      );
      final fg = await (await open()).foregroundCommand();
      expect(fg!.argv, isNull);
      expect(fg.cwd, '/Users/me');
    });

    test('a kernel that will not say is a host that cannot say', () async {
      readLocalForeground = (_) => null;
      expect(await (await open()).foregroundCommand(), isNull);
    });
  });
}
