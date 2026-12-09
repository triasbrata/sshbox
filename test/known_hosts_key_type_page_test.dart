import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/ui/known_hosts_page.dart';
import 'package:sshbox/src/ui/tui.dart';

// One test only: the store's writes chain on a static future, and a chain
// begun in one test's fake-async zone never runs again in the next.
void main() {
  final store = KnownHostStore();
  final repository = HostRepository(InMemorySecretStore());

  Future<void> open(WidgetTester tester) async {
    await tester.pumpWidget(
      MaterialApp(home: KnownHostsPage(repository: repository)),
    );
    await tester.pumpAndSettle();
  }

  testWidgets('shows the key type a pin is for, and Forget drops that type '
      'only', (tester) async {
    SharedPreferences.setMockInitialValues({
      'sshbox.knownhosts.v2': jsonEncode({
        'box:22': {'ssh-ed25519': 'SHA256:ed', 'ssh-rsa': 'SHA256:rsa'},
      }),
    });
    await open(tester);
    expect(find.text('ssh-ed25519'), findsOneWidget);
    expect(find.text('ssh-rsa'), findsOneWidget);

    await tester.tap(
      find.descendant(
        of: find.ancestor(
          of: find.text('ssh-rsa'),
          matching: find.byType(ListTile),
        ),
        matching: find.byTooltip('Forget'),
      ),
    );
    await tester.pumpAndSettle();
    await tester.tap(
      find.descendant(
        of: find.byType(TuiDialog),
        matching: find.bySemanticsLabel('Forget'),
      ),
    );
    await tester.pumpAndSettle();
    expect(find.text('ssh-rsa'), findsNothing);
    expect(
      await store.pinnedKey('box', 22, keyType: 'ssh-ed25519'),
      'SHA256:ed',
    );
  });
}
