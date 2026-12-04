import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:sshbox/src/data/draft_store.dart';
import 'package:sshbox/src/data/host_repository.dart';
import 'package:sshbox/src/data/secret_store.dart';
import 'package:sshbox/src/models/host_profile.dart';

void main() {
  late InMemorySecretStore secrets;
  late DraftStore drafts;

  setUp(() {
    SharedPreferences.setMockInitialValues({});
    secrets = InMemorySecretStore();
    drafts = DraftStore(secrets);
  });

  test('a draft goes to the secret store and never to preferences', () async {
    await drafts.write('h1:/home/me/.env', (
      text: 'TOKEN=abc\n',
      modified: 5,
      size: 10,
    ));
    final read = await drafts.read('h1:/home/me/.env');
    expect(read?.text, 'TOKEN=abc\n');
    expect(read?.modified, 5);
    expect(await secrets.read(SecretKeys.drafts('h1')), contains('TOKEN=abc'));
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys().where((k) => k.contains('draft')), isEmpty);
  });

  test("remove drops one path and keeps the host's others", () async {
    await drafts.write('h1:/a', (text: 'a', modified: null, size: null));
    await drafts.write('h1:/b', (text: 'b', modified: null, size: null));
    await drafts.remove('h1:/a');
    expect(await drafts.read('h1:/a'), isNull);
    expect((await drafts.read('h1:/b'))?.text, 'b');
    await drafts.remove('h1:/b');
    expect(await secrets.read(SecretKeys.drafts('h1')), isNull);
  });

  test('a key with no host is neither kept nor read', () async {
    await drafts.write('nohost', (text: 'x', modified: null, size: null));
    await drafts.remove('nohost');
    expect(await drafts.read('nohost'), isNull);
  });

  test('plaintext drafts of an earlier build move once and are deleted', () async {
    SharedPreferences.setMockInitialValues({
      'editor.draft.h1:/home/me/authorized_keys': jsonEncode({
        'text': 'ssh-ed25519 AAAA',
        'modified': 7,
        'size': 3,
      }),
      'editor.draft.h2:/x:y': 'not json',
      'other': 'kept',
    });
    expect(
      (await drafts.read('h1:/home/me/authorized_keys'))?.text,
      'ssh-ed25519 AAAA',
    );
    final prefs = await SharedPreferences.getInstance();
    expect(prefs.getKeys(), {'other'});
    expect(await drafts.read('h2:/x:y'), isNull);
  });

  test('deleting a host purges its drafts, secret and plaintext', () async {
    final repo = HostRepository(secrets);
    await repo.upsert(
      const HostProfile(
        id: 'h1',
        label: 'box',
        host: 'example.test',
        username: 'me',
      ),
    );
    await drafts.write('h1:/a', (text: 'a', modified: null, size: null));
    await drafts.write('h2:/a', (text: 'other', modified: null, size: null));
    // A plaintext one an unmigrated build left behind.
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('editor.draft.h1:/b', '{"text":"b"}');

    await repo.delete('h1');

    expect(await secrets.read(SecretKeys.drafts('h1')), isNull);
    expect(
      prefs.getKeys().where((k) => k.startsWith('editor.draft.h1:')),
      isEmpty,
    );
    expect((await drafts.read('h2:/a'))?.text, 'other');
  });
}
