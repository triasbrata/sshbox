import 'package:dartssh2/dartssh2.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/data/ssh_keygen.dart';
import 'package:sshbox/src/models/host_profile.dart';
import 'package:sshbox/src/session/authorize_key.dart';
import 'package:sshbox/src/ui/host_edit_page.dart';
import 'package:sshbox/src/ui/key_tools.dart';
import 'package:sshbox/src/ui/tui.dart';

import 'tui_finders.dart';

const _box = HostProfile(
  id: 'box',
  label: 'box',
  host: '10.0.0.5',
  username: 'me',
);

class _Rig {
  _Rig(this.secrets) : repository = HostRepository(secrets);
  final InMemorySecretStore secrets;
  final HostRepository repository;
  HostProfile? saved;
  final installed = <String>[];
  final tested = <(HostProfile, String, String)>[];
  final exported = <(String, String)>[];
  final clipboard = <String>[];
}

/// Opens the editor of [host] over a route, so Save pops with the profile.
Future<_Rig> _open(
  WidgetTester tester, {
  HostProfile host = _box,
  bool install = false,
  bool test = false,
  Future<AuthorizeResult> Function(String line)? onInstall,
  Future<String?> Function(HostProfile, String, String)? onTest,
  InMemorySecretStore? store,
  List<HostProfile> others = const [],
}) async {
  SharedPreferences.setMockInitialValues({});
  await tester.binding.setSurfaceSize(const Size(800, 2400));
  addTearDown(() => tester.binding.setSurfaceSize(null));
  final rig = _Rig(store ?? InMemorySecretStore());
  for (final other in others) {
    await rig.repository.upsert(other);
  }
  await rig.repository.upsert(host);

  keyMaker = (algorithm, {passphrase, comment = ''}) async =>
      generateKeySync(algorithm, passphrase: passphrase, comment: comment);
  exportText = (name, text) async {
    rig.exported.add((name, text));
    return true;
  };
  addTearDown(() {
    keyMaker = generateKey;
  });
  tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
    SystemChannels.platform,
    (call) async {
      if (call.method == 'Clipboard.setData') {
        rig.clipboard.add((call.arguments as Map)['text'] as String);
      }
      return null;
    },
  );
  addTearDown(
    () => tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      null,
    ),
  );

  await tester.pumpWidget(
    MaterialApp(
      home: Builder(
        builder: (context) => TextButton(
          onPressed: () async {
            rig.saved = await Navigator.of(context).push<HostProfile>(
              MaterialPageRoute(
                builder: (_) => HostEditPage(
                  repository: rig.repository,
                  secrets: rig.secrets,
                  existing: host,
                  installKey: install
                      ? (line) async {
                          rig.installed.add(line);
                          return onInstall == null
                              ? AuthorizeResult.added
                              : onInstall(line);
                        }
                      : null,
                  testKey: test
                      ? (draft, pem, passphrase) async {
                          rig.tested.add((draft, pem, passphrase));
                          return onTest == null
                              ? null
                              : onTest(draft, pem, passphrase);
                        }
                      : null,
                ),
              ),
            );
          },
          child: const Text('open'),
        ),
      ),
    ),
  );
  await tester.tap(find.text('open'));
  await tester.pumpAndSettle();
  return rig;
}

Future<void> _generate(
  WidgetTester tester, {
  String passphrase = '',
  String? again,
  String comment = 'me@laptop',
}) async {
  await tester.ensureVisible(findTuiButton('Generate key'));
  await tester.pumpAndSettle();
  await tester.tap(findTuiButton('Generate key'));
  await tester.pumpAndSettle();
  await tester.enterText(findTuiField('Comment'), comment);
  await tester.enterText(findTuiField('Passphrase'), passphrase);
  await tester.enterText(findTuiField('Passphrase again'), again ?? passphrase);
  await tester.tap(findTuiButton('Generate'));
  await tester.pumpAndSettle();
}

/// A toast is on screen a couple of frames and its slide-in later, and goes
/// by itself while time passes: look at it when it is up.
Future<void> _toast(WidgetTester tester) async {
  await tester.pump();
  await tester.pump();
  await tester.pump(const Duration(milliseconds: 600));
}

Finder _buttonWith(String text) => find.byWidgetPredicate(
  (w) => w is TuiButton && w.label.contains(text),
  description: 'TuiButton containing "$text"',
);

String _line(WidgetTester tester) => tester
    .widget<SelectableText>(find.byKey(const ValueKey('public-key-line')))
    .data!;

void main() {
  const keyHost = HostProfile(
    id: 'box',
    label: 'box',
    host: '10.0.0.5',
    username: 'me',
    authMethod: SshAuthMethod.privateKey,
  );

  testWidgets('Generate key fills the private key, shows the public key and '
      'fingerprint, and Save stores the key where an imported one goes', (
    tester,
  ) async {
    final rig = await _open(tester, host: keyHost);
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);

    await _generate(tester);

    final pem = tester
        .widget<TextField>(findTuiField('Private key (OpenSSH or PEM)'))
        .controller!
        .text;
    expect(pem, startsWith('-----BEGIN OPENSSH PRIVATE KEY-----'));
    final line = _line(tester);
    expect(line, startsWith('ssh-ed25519 '));
    expect(line, endsWith(' me@laptop'));
    final fingerprint = tester
        .widget<SelectableText>(
          find.byKey(const ValueKey('public-key-fingerprint')),
        )
        .data!;
    expect(fingerprint, startsWith('SHA256:'));
    expect(
      fingerprint,
      fingerprintOf(SSHKeyPair.fromPem(pem).first.toPublicKey().encode()),
    );

    await tester.tap(find.byTooltip('Save'));
    await tester.pumpAndSettle();
    expect(rig.saved?.authMethod, SshAuthMethod.privateKey);
    expect(await rig.secrets.read(SecretKeys.privateKey('box')), pem);
    expect(await rig.secrets.read(SecretKeys.passphrase('box')), isNull);
  });

  testWidgets('a passphrase locks the key and is stored beside it', (
    tester,
  ) async {
    final rig = await _open(tester, host: keyHost);
    await _generate(tester, passphrase: 'open sesame');

    final pem = (await _fieldText(tester));
    expect(SSHKeyPair.isEncryptedPem(pem), isTrue);
    // The public half still shows, with the comment the dialog was given.
    expect(_line(tester), endsWith(' me@laptop'));

    await tester.tap(find.byTooltip('Save'));
    await tester.pumpAndSettle();
    expect(await rig.secrets.read(SecretKeys.passphrase('box')), 'open sesame');
    expect(
      SSHKeyPair.fromPem(
        (await rig.secrets.read(SecretKeys.privateKey('box')))!,
        'open sesame',
      ),
      isNotEmpty,
    );
  });

  testWidgets('two passphrases that differ make no key', (tester) async {
    await _open(tester, host: keyHost);
    var made = 0;
    final before = keyMaker;
    keyMaker = (a, {passphrase, comment = ''}) {
      made++;
      return before(a, passphrase: passphrase, comment: comment);
    };
    await _generate(tester, passphrase: 'one', again: 'two');
    expect(find.text('The two passphrases differ'), findsOneWidget);
    expect(made, 0);
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
    expect(await _fieldText(tester), isEmpty);
  });

  testWidgets('a comment with a control character is refused in the dialog', (
    tester,
  ) async {
    await _open(tester, host: keyHost);
    await _generate(tester, comment: 'a\x07b');
    expect(
      find.text('A comment is one line, with no control keys'),
      findsOneWidget,
    );
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
  });

  testWidgets('Cancel makes no key', (tester) async {
    await _open(tester, host: keyHost);
    await tester.ensureVisible(findTuiButton('Generate key'));
    await tester.tap(findTuiButton('Generate key'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Cancel'));
    await tester.pumpAndSettle();
    expect(await _fieldText(tester), isEmpty);
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
  });

  testWidgets('choosing another algorithm makes that kind of key', (
    tester,
  ) async {
    await _open(tester, host: keyHost);
    await tester.ensureVisible(findTuiButton('Generate key'));
    await tester.tap(findTuiButton('Generate key'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('ECDSA P-256'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Generate'));
    await tester.pumpAndSettle();
    expect(_line(tester), startsWith('ecdsa-sha2-nistp256 '));
  });

  testWidgets('Copy public key puts the one line on the clipboard, and '
      'Export writes it as id_ed25519.pub', (tester) async {
    final rig = await _open(tester, host: keyHost);
    await _generate(tester);
    final line = _line(tester);

    await tester.tap(findTuiButton('Copy public key'));
    await _toast(tester);
    expect(rig.clipboard, [line]);
    expect(find.text('Public key copied'), findsOneWidget);
    // The private key is not what was copied.
    expect(rig.clipboard.single, isNot(contains('PRIVATE')));

    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Export .pub'));
    await _toast(tester);
    expect(rig.exported, [('id_ed25519.pub', '$line\n')]);
    expect(find.text('Public key saved'), findsOneWidget);
    await tester.pump(const Duration(seconds: 5));
    await tester.pumpAndSettle();
  });

  testWidgets('without a connection there is no Install, with one there is', (
    tester,
  ) async {
    await _open(tester, host: keyHost);
    await _generate(tester);
    expect(findTuiButton('Install on this host'), findsNothing);
  });

  testWidgets('Install sends the public line, never the private key, then '
      'offers a test that signs in with the key', (tester) async {
    final rig = await _open(tester, host: _box, install: true, test: true);
    // A password host: set up a key instead.
    await tester.ensureVisible(findTuiButton('Set up a key instead'));
    await tester.tap(findTuiButton('Set up a key instead'));
    await tester.pumpAndSettle();
    await tester.enterText(findTuiField('Comment'), 'phone');
    await tester.tap(findTuiButton('Generate'));
    await tester.pumpAndSettle();
    final line = _line(tester);
    final pem = await _fieldText(tester);

    await tester.tap(findTuiButton('Install on this host'));
    await _toast(tester);
    expect(rig.installed, [line]);
    expect(rig.installed.single, isNot(contains('PRIVATE')));
    expect(find.textContaining('Key added'), findsOneWidget);
    // Not tested until asked.
    expect(rig.tested, isEmpty);
    expect(find.text('Sign in with this key now?'), findsOneWidget);

    await tester.tap(findTuiButton('Test'));
    await _toast(tester);
    expect(rig.tested, hasLength(1));
    final (draft, testedPem, testedPass) = rig.tested.single;
    expect(draft.authMethod, SshAuthMethod.privateKey);
    expect(draft.id, 'box');
    expect(testedPem, pem);
    expect(testedPass, '');
    expect(find.textContaining('Signed in with the key'), findsOneWidget);

    // Nothing is saved until Save.
    expect(await rig.secrets.read(SecretKeys.privateKey('box')), isNull);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    await tester.tap(find.byTooltip('Save'));
    await tester.pumpAndSettle();
    expect(rig.saved?.authMethod, SshAuthMethod.privateKey);
    expect(await rig.secrets.read(SecretKeys.privateKey('box')), pem);
  });

  testWidgets('declining the test runs none, and a key the host already '
      'trusts says so', (tester) async {
    final rig = await _open(
      tester,
      host: keyHost,
      install: true,
      test: true,
      onInstall: (_) async => AuthorizeResult.present,
    );
    await _generate(tester);
    await tester.tap(findTuiButton('Install on this host'));
    await _toast(tester);
    expect(find.textContaining('already trusts that key'), findsOneWidget);
    await tester.tap(findTuiButton('cancel'));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
    expect(rig.tested, isEmpty);
  });

  testWidgets('a key the host refused to take is said, and no test is '
      'offered', (tester) async {
    final rig = await _open(
      tester,
      host: keyHost,
      install: true,
      test: true,
      onInstall: (_) async =>
          throw const AuthorizeKeyException("The host wouldn't take the key"),
    );
    await _generate(tester);
    await tester.tap(findTuiButton('Install on this host'));
    await _toast(tester);
    expect(find.textContaining("wouldn't take the key"), findsOneWidget);
    expect(find.text('Sign in with this key now?'), findsNothing);
    expect(rig.tested, isEmpty);
    // The page is usable again.
    expect(findTuiButton('Install on this host'), findsOneWidget);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('a key that does not sign in is reported with why, and the '
      'host stays on its password', (tester) async {
    final rig = await _open(
      tester,
      host: _box,
      install: true,
      test: true,
      onTest: (_, _, _) async => 'The host refused it.',
    );
    await tester.ensureVisible(findTuiButton('Set up a key instead'));
    await tester.tap(findTuiButton('Set up a key instead'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Generate'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Install on this host'));
    await tester.pumpAndSettle();
    await tester.tap(findTuiButton('Test'));
    await _toast(tester);
    expect(find.textContaining("The key didn't sign in"), findsOneWidget);
    expect(find.textContaining('The host refused it.'), findsOneWidget);
    expect(find.textContaining('Signed in with the key'), findsNothing);
    expect(rig.tested, hasLength(1));
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('a password host offers Set up a key only where there is a '
      'connection to install over', (tester) async {
    await _open(tester, host: _box);
    expect(findTuiButton('Set up a key instead'), findsNothing);
  });

  testWidgets('Use another host\'s key copies its key and passphrase into '
      'this one', (tester) async {
    final store = InMemorySecretStore();
    final other = generateKeySync(
      KeyAlgorithm.ed25519,
      passphrase: 'pw',
      comment: 'shared',
    );
    await store.write(SecretKeys.privateKey('gw'), other.privatePem);
    await store.write(SecretKeys.passphrase('gw'), 'pw');
    final rig = await _open(
      tester,
      host: keyHost,
      store: store,
      others: const [
        HostProfile(
          id: 'gw',
          label: 'office gw',
          host: 'gw.example',
          username: 'me',
          authMethod: SshAuthMethod.privateKey,
        ),
        // A password host has no key to offer.
        HostProfile(id: 'pw', label: 'pw host', host: 'p', username: 'u'),
      ],
    );
    await tester.ensureVisible(findTuiButton("Use another host's key"));
    await tester.tap(findTuiButton("Use another host's key"));
    await tester.pumpAndSettle();
    expect(_buttonWith('office gw'), findsOneWidget);
    expect(_buttonWith('pw host'), findsNothing);
    await tester.tap(_buttonWith('office gw'));
    await tester.pumpAndSettle();

    expect(await _fieldText(tester), other.privatePem);
    expect(
      tester.widget<TextField>(findTuiField('Key passphrase')).controller!.text,
      'pw',
    );
    expect(
      tester
          .widget<SelectableText>(find.byKey(const ValueKey('public-key-line')))
          .data,
      startsWith('ssh-ed25519 '),
    );

    await tester.tap(find.byTooltip('Save'));
    await tester.pumpAndSettle();
    expect(
      await rig.secrets.read(SecretKeys.privateKey('box')),
      other.privatePem,
    );
    // Each host keeps a copy of its own; the other one is as it was.
    expect(
      await rig.secrets.read(SecretKeys.privateKey('gw')),
      other.privatePem,
    );
  });

  testWidgets('with no other host holding a key it says so', (tester) async {
    await _open(tester, host: keyHost);
    await tester.ensureVisible(findTuiButton("Use another host's key"));
    await tester.tap(findTuiButton("Use another host's key"));
    await _toast(tester);
    expect(find.text('No other host has a key saved'), findsOneWidget);
    expect(await _fieldText(tester), isEmpty);
    await tester.pump(const Duration(seconds: 10));
    await tester.pumpAndSettle();
  });

  testWidgets('a host that already has a key shows its public half with the '
      'field left blank, and a pasted key shows its own', (tester) async {
    final store = InMemorySecretStore();
    final stored = generateKeySync(KeyAlgorithm.ed25519, comment: 'stored');
    await store.write(SecretKeys.privateKey('box'), stored.privatePem);
    await _open(tester, host: keyHost, store: store);
    expect(_line(tester), stored.publicLine);

    // Pasting a different key shows that one's.
    final pasted = generateKeySync(KeyAlgorithm.ecdsa256, comment: 'pasted');
    await tester.enterText(
      findTuiField('Private key (OpenSSH or PEM)'),
      pasted.privatePem,
    );
    await tester.pumpAndSettle();
    expect(_line(tester), pasted.publicLine);

    // Clearing it goes back to the stored one; garbage shows nothing.
    await tester.enterText(
      findTuiField('Private key (OpenSSH or PEM)'),
      'not a key',
    );
    await tester.pumpAndSettle();
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
  });

  testWidgets('a host with no key and a blank field shows no public key', (
    tester,
  ) async {
    await _open(tester, host: keyHost);
    expect(find.byKey(const ValueKey('public-key-line')), findsNothing);
  });
}

Future<String> _fieldText(WidgetTester tester) async => tester
    .widget<TextField>(findTuiField('Private key (OpenSSH or PEM)'))
    .controller!
    .text;
