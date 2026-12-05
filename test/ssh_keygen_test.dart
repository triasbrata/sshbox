import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:dartssh2/dartssh2.dart';
import 'package:dartssh2/src/hostkey/hostkey_ecdsa.dart';
import 'package:dartssh2/src/hostkey/hostkey_ed25519.dart';
import 'package:dartssh2/src/hostkey/hostkey_rsa.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/data/ssh_keygen.dart';
import 'package:sshbox/src/session/authorize_key.dart';
import 'package:sshbox/src/session/terminal_session.dart';

import 'ssh_key_vectors.dart';

/// Signs a message with [pair] and checks its public half verifies it, and
/// only it: a key that parses but signs wrongly would be refused by sshd.
void expectSignsAndVerifies(SSHKeyPair pair) {
  final message = Uint8List.fromList(utf8.encode('jeansh keygen test'));
  final other = Uint8List.fromList(utf8.encode('something else'));
  final pub = pair.toPublicKey();
  final sig = pair.sign(message);
  switch (pub) {
    case SSHEd25519PublicKey():
      sig as SSHEd25519Signature;
      expect(pub.verify(message, sig), isTrue);
      // pinenacl throws for a signature that is not this message's.
      expect(() => pub.verify(other, sig), throwsA(isA<Object>()));
    case SSHEcdsaPublicKey():
      sig as SSHEcdsaSignature;
      expect(pub.verify(message, sig), isTrue);
      expect(pub.verify(other, sig), isFalse);
    case SSHRsaPublicKey():
      sig as SSHRsaSignature;
      expect(pub.verify(message, sig), isTrue);
      expect(pub.verify(other, sig), isFalse);
    default:
      fail('unexpected key ${pub.runtimeType}');
  }
}

/// A host that runs what it is asked in a real `sh`, with HOME in [home].
class _ShHost implements ChannelCapable {
  _ShHost(this.home);
  final Directory home;
  final commands = <String>[];

  @override
  Future<CommandChannel> open(String command) async {
    commands.add(command);
    final process = await Process.start(
      'sh',
      ['-c', command],
      environment: {'HOME': home.path},
      includeParentEnvironment: true,
    );
    return (
      output: process.stdout.cast<Uint8List>().map(Uint8List.fromList),
      write: (data) => process.stdin.add(data),
      close: () => process.kill(),
    );
  }
}

void main() {
  group('fingerprints match ssh-keygen for known vectors', () {
    for (final v in keyVectors) {
      test(v.name, () {
        final info = publicInfoFromPem(v.pem)!;
        expect(info.fingerprint, v.fingerprint);
        expect(info.line, v.publicLine);
        // The pair dartssh2 reads from it is the same key.
        final pair = SSHKeyPair.fromPem(v.pem).first;
        expect(fingerprintOf(pair.toPublicKey().encode()), v.fingerprint);
        expectSignsAndVerifies(pair);
      });
    }

    test('a wrong fingerprint is what a different key would give', () {
      expect(
        publicInfoFromPem(keyVectors[0].pem)!.fingerprint,
        isNot(keyVectors[1].fingerprint),
      );
    });

    test('text that is no key has no public half', () {
      expect(publicInfoFromPem('not a key'), isNull);
      expect(publicInfoFromPem(''), isNull);
    });
  });

  group('generated keys', () {
    for (final algorithm in [
      KeyAlgorithm.ed25519,
      KeyAlgorithm.ecdsa256,
      KeyAlgorithm.ecdsa384,
      KeyAlgorithm.rsa3072,
    ]) {
      test('${algorithm.label} parses, signs, verifies, and has its '
          'fingerprint', () {
        final key = generateKeySync(algorithm, comment: 'me@box');
        final pair = SSHKeyPair.fromPem(key.privatePem).first;
        expectSignsAndVerifies(pair);
        expect(key.privatePem, startsWith('-----BEGIN OPENSSH PRIVATE KEY'));
        expect(key.publicLine, endsWith(' me@box'));
        expect(
          key.publicLine,
          publicLineOf(pair.toPublicKey().encode(), 'me@box'),
        );
        expect(key.fingerprint, startsWith('SHA256:'));
        expect(key.fingerprint, isNot(contains('=')));
        expect(publicInfoFromPem(key.privatePem)!.fingerprint, key.fingerprint);
        expect(checkedPublicLine(key.publicLine), key.publicLine);
      }, timeout: const Timeout(Duration(minutes: 2)));
    }

    test('RSA 4096 has a 4096-bit modulus and signs', () {
      final key = generateKeySync(KeyAlgorithm.rsa4096);
      final pair = SSHKeyPair.fromPem(key.privatePem).first;
      expect((pair as OpenSSHRsaKeyPair).n.bitLength, 4096);
      expectSignsAndVerifies(pair);
    }, timeout: const Timeout(Duration(minutes: 5)));

    test('two keys are never the same', () {
      final a = generateKeySync(KeyAlgorithm.ed25519);
      final b = generateKeySync(KeyAlgorithm.ed25519);
      expect(a.publicLine, isNot(b.publicLine));
      expect(a.privatePem, isNot(b.privatePem));
    });

    test(
      'a passphrase encrypts the private half and the right one opens it',
      () {
        final key = generateKeySync(
          KeyAlgorithm.ed25519,
          passphrase: 'correct horse',
          comment: 'enc',
        );
        expect(SSHKeyPair.isEncryptedPem(key.privatePem), isTrue);
        expect(
          () => SSHKeyPair.fromPem(key.privatePem, 'wrong'),
          throwsA(isA<Object>()),
        );
        final pair = SSHKeyPair.fromPem(key.privatePem, 'correct horse').first;
        expectSignsAndVerifies(pair);
        // The public half shows without the passphrase.
        expect(publicInfoFromPem(key.privatePem)!.fingerprint, key.fingerprint);
        // And nothing readable of the private half is in the text.
        final plain = generateKeySync(KeyAlgorithm.ed25519);
        expect(SSHKeyPair.isEncryptedPem(plain.privatePem), isFalse);
      },
    );

    test('no passphrase means an unencrypted key', () {
      final key = generateKeySync(KeyAlgorithm.ed25519, passphrase: '');
      expect(SSHKeyPair.isEncryptedPem(key.privatePem), isFalse);
    });

    test(
      'generateKey runs on another isolate and gives the same shape',
      () async {
        final key = await generateKey(KeyAlgorithm.ed25519, comment: 'iso');
        expectSignsAndVerifies(SSHKeyPair.fromPem(key.privatePem).first);
        expect(key.publicLine, endsWith(' iso'));
      },
    );

    test('a comment with a line break is refused before any work', () {
      expect(
        () => generateKeySync(KeyAlgorithm.ed25519, comment: 'a\nb'),
        throwsFormatException,
      );
      expect(
        () => generateKey(KeyAlgorithm.ed25519, comment: 'a\x00b'),
        throwsFormatException,
      );
      expect(cleanKeyComment('  me@box  '), 'me@box');
      expect(() => cleanKeyComment('x' * 201), throwsFormatException);
    });

    test(
      'ssh-keygen itself reads the key and prints the same fingerprint',
      () async {
        if (Process.runSync('ssh-keygen', ['-?']).exitCode == -1) return;
        final dir = Directory.systemTemp.createTempSync('keygen');
        addTearDown(() => dir.deleteSync(recursive: true));
        for (final algorithm in [
          KeyAlgorithm.ed25519,
          KeyAlgorithm.ecdsa256,
          KeyAlgorithm.ecdsa384,
          KeyAlgorithm.rsa3072,
        ]) {
          final key = generateKeySync(
            algorithm,
            passphrase: 'pw',
            comment: 'x@y',
          );
          final file = File('${dir.path}/${algorithm.name}')
            ..writeAsStringSync(key.privatePem);
          Process.runSync('chmod', ['600', file.path]);
          final pub = Process.runSync('ssh-keygen', [
            '-y',
            '-P',
            'pw',
            '-f',
            file.path,
          ]);
          expect(pub.exitCode, 0, reason: '${pub.stderr}');
          // OpenSSH reads the key, comment and all, and prints what we do.
          expect((pub.stdout as String).trim(), key.publicLine);
          File('${dir.path}/${algorithm.name}.pub')
              .writeAsStringSync('${key.publicLine}\n');
          final fp = Process.runSync('ssh-keygen', [
            '-lf',
            '${dir.path}/${algorithm.name}.pub',
          ]);
          expect((fp.stdout as String).split(' ')[1], key.fingerprint);
        }
      },
      timeout: const Timeout(Duration(minutes: 3)),
    );
  });

  group('checkedPublicLine', () {
    final good = keyVectors[0].publicLine;

    test('takes a key line, with or without a comment', () {
      expect(checkedPublicLine(good), good);
      expect(checkedPublicLine('$good\n'), good);
      expect(
        checkedPublicLine(good.substring(0, good.lastIndexOf(' '))),
        isNotNull,
      );
      expect(checkedPublicLine(keyVectors[1].publicLine), isNotNull);
      expect(checkedPublicLine(keyVectors[2].publicLine), isNotNull);
    });

    test('refuses more than one line, options, other types and junk', () {
      expect(checkedPublicLine('$good\n$good'), isNull);
      expect(checkedPublicLine('$good\nssh-rsa AAAA'), isNull);
      expect(checkedPublicLine('command="rm -rf /" $good'), isNull);
      expect(checkedPublicLine('ssh-dss AAAAB3NzaC1kc3MAAAA'), isNull);
      expect(checkedPublicLine('ssh-ed25519 not base64!!'), isNull);
      expect(checkedPublicLine('ssh-ed25519 AAAA'), isNull);
      expect(checkedPublicLine(''), isNull);
      expect(checkedPublicLine('$good \x07bell'), isNull);
    });

    test('refuses a blob that says another type than the line does', () {
      final blob = good.split(' ')[1];
      expect(checkedPublicLine('ssh-rsa $blob'), isNull);
    });
  });

  group('authorizeKey, through a real sh', () {
    late Directory home;
    late _ShHost host;
    setUp(() {
      home = Directory.systemTemp.createTempSync('authkeys');
      host = _ShHost(home);
    });
    tearDown(() => home.deleteSync(recursive: true));

    File authorized() => File('${home.path}/.ssh/authorized_keys');
    String mode(FileSystemEntity e) =>
        (e.statSync().mode & 0x1ff).toRadixString(8);

    final a = keyVectors[0].publicLine;
    final b = keyVectors[1].publicLine;

    test(
      'creates ~/.ssh as 0700 and the file as 0600 and adds the key',
      () async {
        expect(await authorizeKey(host, a), AuthorizeResult.added);
        expect(authorized().readAsStringSync(), '$a\n');
        expect(mode(Directory('${home.path}/.ssh')), '700');
        expect(mode(authorized()), '600');
      },
    );

    test('a second time adds nothing: the file is unchanged', () async {
      await authorizeKey(host, a);
      final before = authorized().readAsStringSync();
      expect(await authorizeKey(host, a), AuthorizeResult.present);
      expect(authorized().readAsStringSync(), before);
    });

    test('the same key under another comment is not added again', () async {
      await authorizeKey(host, a);
      final renamed = '${a.substring(0, a.lastIndexOf(' '))} other-comment';
      expect(await authorizeKey(host, renamed), AuthorizeResult.present);
      expect(authorized().readAsLinesSync(), [a]);
    });

    test('a key the file holds behind options counts as there', () async {
      Directory('${home.path}/.ssh').createSync();
      authorized().writeAsStringSync('from="10.0.0.1" $a\n');
      expect(await authorizeKey(host, a), AuthorizeResult.present);
      expect(authorized().readAsLinesSync(), ['from="10.0.0.1" $a']);
    });

    test('a different key is added after the first, one a line', () async {
      await authorizeKey(host, a);
      expect(await authorizeKey(host, b), AuthorizeResult.added);
      expect(authorized().readAsLinesSync(), [a, b]);
    });

    test('a file with no last newline is not glued to the new key', () async {
      Directory('${home.path}/.ssh').createSync();
      authorized().writeAsStringSync('ssh-rsa OLDKEYWITHOUTNEWLINE old');
      await authorizeKey(host, a);
      expect(authorized().readAsLinesSync(), [
        'ssh-rsa OLDKEYWITHOUTNEWLINE old',
        a,
      ]);
    });

    test(
      'a looser ~/.ssh and file are put right, and what was there stays',
      () async {
        final dir = Directory('${home.path}/.ssh')..createSync();
        authorized().writeAsStringSync('ssh-rsa KEEPME keep\n');
        Process.runSync('chmod', ['777', dir.path]);
        Process.runSync('chmod', ['666', authorized().path]);
        await authorizeKey(host, a);
        expect(mode(dir), '700');
        expect(mode(authorized()), '600');
        expect(authorized().readAsLinesSync(), ['ssh-rsa KEEPME keep', a]);
      },
    );

    test('nothing in a comment is run: it is data, quoted', () async {
      final line =
          r'''${a.substring(0, a.lastIndexOf(' '))} $(touch PWNED) `touch PWNED2`; touch PWNED3 '"quote"''';
      final evil =
          '${a.substring(0, a.lastIndexOf(' '))} '
          r'''$(touch PWNED) `touch PWNED2`; touch PWNED3 'q' "d" \n %s''';
      expect(line, isNotEmpty);
      expect(await authorizeKey(host, evil), AuthorizeResult.added);
      expect(authorized().readAsStringSync(), '$evil\n');
      for (final name in ['PWNED', 'PWNED2', 'PWNED3']) {
        expect(File('${home.path}/$name').existsSync(), isFalse);
        expect(File(name).existsSync(), isFalse);
      }
    });

    test(
      'a second key cannot ride behind a newline, and nothing is sent',
      () async {
        await expectLater(
          authorizeKey(host, '$a\n$b'),
          throwsA(isA<AuthorizeKeyException>()),
        );
        expect(host.commands, isEmpty);
        expect(authorized().existsSync(), isFalse);
      },
    );

    test('the command is one sh -c whatever the login shell is, and the key '
        'is never on it', () async {
      await authorizeKey(host, a);
      final command = host.commands.single;
      expect(command, startsWith("sh -c '"));
      expect(command, isNot(contains(a.split(' ')[1])));
    });

    test('a host that cannot write ~/.ssh says so', () async {
      File('${home.path}/.ssh').writeAsStringSync('a file, not a folder');
      await expectLater(
        authorizeKey(host, a),
        throwsA(
          isA<AuthorizeKeyException>().having(
            (e) => e.message,
            'message',
            contains("wouldn't take the key"),
          ),
        ),
      );
    });

    test(
      'a connection that cannot run commands says to add it by hand',
      () async {
        await expectLater(
          authorizeKey(Object(), a),
          throwsA(
            isA<AuthorizeKeyException>().having(
              (e) => e.message,
              'message',
              contains('authorized_keys yourself'),
            ),
          ),
        );
      },
    );

    test('a host that never answers is given up on', () async {
      final silent = _SilentHost();
      await expectLater(
        authorizeKey(silent, a, timeout: const Duration(milliseconds: 100)),
        throwsA(
          isA<AuthorizeKeyException>().having(
            (e) => e.message,
            'message',
            contains('did not answer in time'),
          ),
        ),
      );
      expect(silent.closed, isTrue);
    });
  });
}

class _SilentHost implements ChannelCapable {
  bool closed = false;
  final _out = StreamController<Uint8List>();

  @override
  Future<CommandChannel> open(String command) async =>
      (output: _out.stream, write: (_) {}, close: () => closed = true);
}
