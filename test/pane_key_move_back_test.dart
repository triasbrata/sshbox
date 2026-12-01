import 'dart:async';
import 'dart:convert';

import 'package:flutter/foundation.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/session/terminal_session.dart';
import 'package:sshbox/src/ui/tabs_shell.dart';

class _NoSecrets implements SecretStore {
  @override
  Future<String?> read(String key) async => null;

  @override
  Future<void> write(String key, String? value) async {}

  @override
  Future<void> purgeHost(String hostId) async {}
}

const _leftIs1 = 'b25d,80x24,0,0{40x24,0,0,1,39x24,41,0,2}';
const _leftIs2 = 'b25d,80x24,0,0{40x24,0,0,2,39x24,41,0,1}';

/// A host with tmux whose control mode swaps panes %1 and %2 on every
/// swap-pane and tells the client by %layout-change, as tmux does.
class _Host implements SessionTransport, TerminalSession, ChannelCapable {
  _Host({required this.announce, this.refuseLayout = false});

  /// Whether tmux turns down the question about the layout.
  final bool refuseLayout;

  /// Whether tmux says so by %layout-change after a swap, as it does not
  /// always.
  final bool announce;

  final _output = StreamController<Uint8List>();
  final commands = <String>[];
  var _number = 0;
  var _layout = _leftIs1;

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
    status.value = SessionStatus.connected;
    return this;
  }

  void _say(String line) =>
      _output.add(Uint8List.fromList(utf8.encode('$line\n')));

  @override
  Future<CommandChannel> open(String command) async {
    _say('%session-changed \$1 sshbox-test');
    return (
      output: _output.stream,
      write: (data) {
        for (final command in utf8.decode(data).trim().split('\n')) {
          commands.add(command);
          final number = ++_number;
          _say('%begin 1789000000 $number 1');
          if (command.startsWith('display -p "#{window_visible_layout}')) {
            if (refuseLayout) {
              _say('no such window');
              _say('%error 1789000000 $number 1');
              continue;
            }
            _say(_layout);
          }
          if (command.startsWith('display -p "#{window_id}')) {
            _say('@1\t$_layout\t%1');
          }
          _say('%end 1789000000 $number 1');
          if (command.startsWith('swap-pane')) {
            _layout = _layout == _leftIs1 ? _leftIs2 : _leftIs1;
            if (announce) _say('%layout-change @1 $_layout $_layout *');
          }
        }
      },
      close: () {},
    );
  }

  @override
  final ValueNotifier<SessionStatus> status = ValueNotifier(
    SessionStatus.connecting,
  );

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
  for (final announce in [true, false]) {
    testWidgets(
      'Ctrl+Shift+Right then Ctrl+Shift+Left moves a tmux pane there and back, '
      '${announce ? 'tmux announcing the new layout' : 'tmux saying nothing of it'}',
      (tester) async {
        tester.view.physicalSize = const Size(1200, 800);
        tester.view.devicePixelRatio = 1;
        addTearDown(tester.view.reset);
        SharedPreferences.setMockInitialValues({});
        final manager = SessionManager();
        addTearDown(manager.closeAll);
        final host = _Host(announce: announce);
        const profile = HostProfile(
          id: 'box',
          label: 'box',
          host: '10.0.2.2',
          username: 'me',
          useTmux: true,
        );
        await manager
            .open(profile, transport: (_, _) => host)
            .connect(secrets: _NoSecrets());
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
        await tester.pumpAndSettle();
        Iterable<String> swaps() =>
            host.commands.where((c) => c.startsWith('swap-pane'));

        Future<void> chord(LogicalKeyboardKey key) async {
          await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
          await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyEvent(key);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
          await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
          await tester.pumpAndSettle();
        }

        // %1, the focused pane, is on the left: right moves it.
        await chord(LogicalKeyboardKey.arrowRight);
        expect(swaps(), ['swap-pane -d -s %1 -t %2']);
        // Now it is on the right, and left must move it back.
        await chord(LogicalKeyboardKey.arrowLeft);
        expect(swaps(), [
          'swap-pane -d -s %1 -t %2',
          'swap-pane -d -s %1 -t %2',
        ]);
      },
      variant: TargetPlatformVariant.only(TargetPlatform.linux),
    );
  }

  testWidgets(
    'a layout tmux will not give after a move is let go: no crash, and the '
    'panes stay as the tab last drew them',
    (tester) async {
      tester.view.physicalSize = const Size(1200, 800);
      tester.view.devicePixelRatio = 1;
      addTearDown(tester.view.reset);
      SharedPreferences.setMockInitialValues({});
      final manager = SessionManager();
      addTearDown(manager.closeAll);
      final host = _Host(announce: false, refuseLayout: true);
      const profile = HostProfile(
        id: 'box',
        label: 'box',
        host: '10.0.2.2',
        username: 'me',
        useTmux: true,
      );
      await manager
          .open(profile, transport: (_, _) => host)
          .connect(secrets: _NoSecrets());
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
      await tester.pumpAndSettle();
      await tester.sendKeyDownEvent(LogicalKeyboardKey.controlLeft);
      await tester.sendKeyDownEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyEvent(LogicalKeyboardKey.arrowRight);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.shiftLeft);
      await tester.sendKeyUpEvent(LogicalKeyboardKey.controlLeft);
      await tester.pumpAndSettle();
      expect(tester.takeException(), isNull);
      expect(host.commands.where((c) => c.startsWith('swap-pane')), [
        'swap-pane -d -s %1 -t %2',
      ]);
      expect(
        host.commands.where(
          (c) => c.startsWith('display -p "#{window_visible'),
        ),
        hasLength(1),
      );
    },
    variant: TargetPlatformVariant.only(TargetPlatform.linux),
  );
}
