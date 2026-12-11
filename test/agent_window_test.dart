import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/agent/agent_install.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/session_manager.dart';
import 'package:sshbox/src/ui/agent_window.dart';
import 'package:sshbox/src/ui/tui.dart';

const _host = HostProfile(
  id: 'box',
  label: 'dev box',
  host: 'box.example',
  username: 'me',
  agentMode: true,
);

Widget _page({
  required AgentConnect connect,
  required AgentEnsure ensure,
  required VoidCallback onClose,
  Widget Function(BuildContext, LiveSession)? body,
}) {
  final sessions = SessionManager();
  return MaterialApp(
    theme: jeanshTheme(TermulPalette.paper),
    home: AgentWindowPage(
      host: _host,
      sessions: sessions,
      secrets: InMemorySecretStore(),
      onClose: onClose,
      connect: connect,
      ensure: ensure,
      body: body,
    ),
  );
}

void main() {
  late LiveSession session;
  late SessionManager manager;
  setUp(() {
    manager = SessionManager();
    session = manager.create(_host);
  });

  testWidgets('declining the install explains, installs nothing, and the '
      'only way on is closing the window', (tester) async {
    var closed = 0;
    var ensured = 0;
    await tester.pumpWidget(
      _page(
        connect: (_, _, _) async => session,
        ensure: (_, _) async {
          ensured++;
          return const AgentInstall.declined();
        },
        onClose: () => closed++,
      ),
    );
    await tester.pumpAndSettle();
    expect(ensured, 1);
    expect(
      find.textContaining('Nothing was installed on dev box'),
      findsOneWidget,
    );
    // Negative: no workspaces, no body.
    expect(find.text('body'), findsNothing);
    expect(closed, 0);
    await tester.tap(find.bySemanticsLabel('Close window'));
    await tester.pump();
    expect(closed, 1);
  });

  testWidgets('an installed helper opens the window\'s body on the one '
      'session', (tester) async {
    LiveSession? seen;
    await tester.pumpWidget(
      _page(
        connect: (_, _, _) async => session,
        ensure: (_, _) async => const AgentInstall.installed(
          path: '/h/jeansh-agent',
          version: '1.0.1',
        ),
        onClose: () {},
        body: (_, s) {
          seen = s;
          return const Text('body');
        },
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('body'), findsOneWidget);
    expect(seen, same(session));
    expect(find.textContaining('Nothing was installed'), findsNothing);
  });

  testWidgets('a failed install says why and Try again asks once more', (
    tester,
  ) async {
    var ensured = 0;
    await tester.pumpWidget(
      _page(
        connect: (_, _, _) async => session,
        ensure: (_, _) async {
          ensured++;
          return ensured == 1
              ? const AgentInstall.failed('The host will not run it.')
              : const AgentInstall.installed(path: '/p', version: '1.0.1');
        },
        onClose: () {},
        body: (_, _) => const Text('body'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('The host will not run it.'), findsOneWidget);
    expect(find.text('body'), findsNothing);
    await tester.tap(find.bySemanticsLabel('Try again'));
    await tester.pumpAndSettle();
    expect(ensured, 2);
    expect(find.text('body'), findsOneWidget);
  });

  testWidgets('a connect sheet closed before connecting closes the window '
      'without asking about the helper', (tester) async {
    var closed = 0;
    var ensured = 0;
    await tester.pumpWidget(
      _page(
        connect: (_, _, _) async => null,
        ensure: (_, _) async {
          ensured++;
          return const AgentInstall.declined();
        },
        onClose: () => closed++,
      ),
    );
    await tester.pumpAndSettle();
    expect(closed, 1);
    expect(ensured, 0);
  });
}
