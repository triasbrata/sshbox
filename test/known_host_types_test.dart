import 'dart:convert';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/known_host_store.dart';
import 'package:sshbox/src/models/host_profile.dart';

void main() {
  const host = HostProfile(id: 'h', label: '', host: 'box', username: 'me');
  const ed = 'ssh-ed25519';
  const rsa = 'ssh-rsa';
  Future<bool> yes(HostKeyCheck _) async => true;

  setUp(() => SharedPreferences.setMockInitialValues({}));

  group('key types', () {
    test('a pin made before types were kept stands for the type the host '
        'shows, and is kept under it', () async {
      SharedPreferences.setMockInitialValues({
        'sshbox.knownhosts.v1': jsonEncode({'box:22': 'SHA256:a'}),
      });
      final store = KnownHostStore();
      expect(await store.pinnedKey('box', 22), 'SHA256:a');
      expect(await store.pinnedKey('box', 22, keyType: ed), 'SHA256:a');
      // Same key: no question, and the pin gains its type.
      expect(
        await store.trust(host, 'box', 'SHA256:a', null, keyType: ed),
        isTrue,
      );
      expect(await store.pins(), [
        (host: 'box', port: 22, keyType: ed, fingerprint: 'SHA256:a'),
      ]);
      final prefs = await SharedPreferences.getInstance();
      expect(prefs.getString('sshbox.knownhosts.v1'), isNull);
    });

    test(
      'a pin made before types were kept refuses another key, as before',
      () async {
        SharedPreferences.setMockInitialValues({
          'sshbox.knownhosts.v1': jsonEncode({'box:22': 'SHA256:a'}),
        });
        final store = KnownHostStore();
        final asked = <HostKeyCheck>[];
        expect(
          await store.trust(host, 'box', 'SHA256:b', (check) async {
            asked.add(check);
            return false;
          }, keyType: ed),
          isFalse,
        );
        expect(asked.single.pinned, 'SHA256:a');
        expect(await store.pinnedKey('box', 22), 'SHA256:a');
      },
    );

    test('each type has its own pin: a new type asks as a first connection, '
        'a changed one is refused', () async {
      final store = KnownHostStore();
      await store.trust(host, 'box', 'SHA256:ed', yes, keyType: ed);
      final asked = <HostKeyCheck>[];
      Future<bool> ask(HostKeyCheck check) async {
        asked.add(check);
        return true;
      }

      // dartssh2 names the RSA signature, `rsa-sha2-512`; the key is ssh-rsa.
      expect(
        await store.trust(
          host,
          'box',
          'SHA256:rsa',
          ask,
          keyType: 'rsa-sha2-512',
        ),
        isTrue,
      );
      expect(asked.single.pinned, isNull);
      expect(await store.pinnedKey('box', 22, keyType: rsa), 'SHA256:rsa');
      expect(await store.pinnedKey('box', 22, keyType: ed), 'SHA256:ed');

      asked.clear();
      expect(
        await store.trust(host, 'box', 'SHA256:other', (check) async {
          asked.add(check);
          return false;
        }, keyType: ed),
        isFalse,
      );
      expect(asked.single.pinned, 'SHA256:ed');
      // The right one of each still goes without a question.
      expect(
        await store.trust(host, 'box', 'SHA256:rsa', null, keyType: rsa),
        isTrue,
      );
    });

    test(
      'forgetting one type leaves the others, and no type forgets all',
      () async {
        final store = KnownHostStore();
        await store.trust(host, 'box', 'SHA256:ed', yes, keyType: ed);
        await store.trust(host, 'box', 'SHA256:rsa', yes, keyType: rsa);
        await store.forget('box', 22, keyType: ed);
        expect((await store.pins()).map((p) => p.keyType), [rsa]);
        await store.forget('box', 22, keyType: rsa);
        expect(await store.pins(), isEmpty);
        await store.trust(host, 'box', 'SHA256:ed', yes, keyType: ed);
        await store.trust(host, 'box', 'SHA256:rsa', yes, keyType: rsa);
        await store.forget('box', 22);
        expect(await store.pins(), isEmpty);
      },
    );

    test(
      'the pins that stand for a host are its addresses on its port',
      () async {
        final store = KnownHostStore();
        const twoAddresses = HostProfile(
          id: 'h2',
          label: '',
          host: 'box.tailnet',
          altHost: '192.168.1.20',
          username: 'me',
        );
        await store.trust(twoAddresses, 'box.tailnet', 'SHA256:a', yes);
        await store.trust(twoAddresses, '192.168.1.20', 'SHA256:a', yes);
        await store.trust(host, 'box', 'SHA256:z', yes);
        expect((await store.pinsFor(twoAddresses)).map((p) => p.host), [
          'box.tailnet',
          '192.168.1.20',
        ]);
      },
    );
  });

  group('importing a known_hosts file', () {
    List<int> blob(String seed) => utf8.encode('key blob $seed');
    String b64(String seed) => base64.encode(blob(seed));
    String fp(String seed) =>
        'SHA256:${base64.encode(sha256.convert(blob(seed)).bytes).replaceAll('=', '')}';

    test('pins what it names in the clear, with the fingerprint of its key, '
        'and says what it left out', () async {
      final store = KnownHostStore();
      final result = await store.importKnownHosts('''
# a comment

box,192.168.1.20 ssh-ed25519 ${b64('a')} me@laptop
[fe80::1]:2222 ecdsa-sha2-nistp256 ${b64('b')}
other.example rsa-sha2-512 ${b64('c')}
|1|c2FsdA==|aGFzaA== ssh-ed25519 ${b64('d')}
*.example.com ssh-ed25519 ${b64('e')}
!box ssh-ed25519 ${b64('e')}
@cert-authority *.example ssh-ed25519 ${b64('f')}
@revoked box ssh-ed25519 ${b64('g')}
sk.example sk-ssh-ed25519@openssh.com ${b64('h')}
bad.example ssh-ed25519 not*base64
short ssh-ed25519
''');
      expect(result.added, 4);
      expect(result.unchanged, 0);
      expect(result.hashed, 1);
      expect(result.conflicts, isEmpty);
      expect(result.skipped, 7);

      expect(await store.pinnedKey('box', 22, keyType: ed), fp('a'));
      expect(await store.pinnedKey('192.168.1.20', 22, keyType: ed), fp('a'));
      expect(
        await store.pinnedKey('fe80::1', 2222, keyType: 'ecdsa-sha2-nistp256'),
        fp('b'),
      );
      expect(await store.pinnedKey('other.example', 22, keyType: rsa), fp('c'));
      expect(await store.pinnedKey('sk.example', 22), isNull);
    });

    test('a second import changes nothing, and a different key is a conflict '
        'that replaces nothing', () async {
      final store = KnownHostStore();
      await store.importKnownHosts('box ssh-ed25519 ${b64('a')}');
      final again = await store.importKnownHosts('box ssh-ed25519 ${b64('a')}');
      expect((again.added, again.unchanged), (0, 1));
      expect(again.conflicts, isEmpty);

      final clash = await store.importKnownHosts(
        '[box]:22 ssh-ed25519 ${b64('z')}\nbox ssh-rsa ${b64('r')}',
      );
      expect(clash.added, 1);
      expect(clash.conflicts, ['box (ssh-ed25519)']);
      expect(await store.pinnedKey('box', 22, keyType: ed), fp('a'));
    });

    test('an imported key is then trusted without a question, a different one '
        'refused', () async {
      final store = KnownHostStore();
      await store.importKnownHosts('box ssh-ed25519 ${b64('a')}');
      expect(
        await store.trust(host, 'box', fp('a'), null, keyType: ed),
        isTrue,
      );
      expect(
        await store.trust(host, 'box', fp('x'), null, keyType: ed),
        isFalse,
      );
    });
  });
}
