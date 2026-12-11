import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:crypto/crypto.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mysql.dart';
import 'package:sshbox/src/db/wire.dart';

/// A scripted server: packets as the protocol frames them, so the client's
/// reading of a greeting, an OK, a result set and an error is held to the
/// bytes and not to a live server's mood.
List<int> _packet(int seq, List<int> body) => [
  body.length & 0xff,
  body.length >> 8 & 0xff,
  body.length >> 16 & 0xff,
  seq,
  ...body,
];

List<int> _lenenc(String s) => [utf8.encode(s).length, ...utf8.encode(s)];

List<int> _def(String name, int type, {int charset = 45}) => [
  ..._lenenc('def'),
  ..._lenenc('db'),
  ..._lenenc('t'),
  ..._lenenc('t'),
  ..._lenenc(name),
  ..._lenenc(name),
  0x0c,
  charset,
  0,
  255,
  0,
  0,
  0,
  type,
  0,
  0,
  0,
  0,
  0,
];

void main() {
  test('reads a greeting, signs in natively, runs queries', () async {
    final server = await ServerSocket.bind('127.0.0.1', 0);
    addTearDown(server.close);
    final nonce = List<int>.generate(20, (i) => i + 1);
    List<int>? token;
    server.listen((socket) {
      final queue = StreamController<List<int>>();
      socket.listen(queue.add);
      final input = StreamIterator(queue.stream);
      var buffer = <int>[];
      Future<List<int>> read() async {
        while (true) {
          if (buffer.length >= 4) {
            final n = buffer[0] | buffer[1] << 8 | buffer[2] << 16;
            if (buffer.length >= 4 + n) {
              final body = buffer.sublist(4, 4 + n);
              buffer = buffer.sublist(4 + n);
              return body;
            }
          }
          if (!await input.moveNext()) return [];
          buffer = [...buffer, ...input.current];
        }
      }

      () async {
        socket.add(
          _packet(0, [
            10,
            ...utf8.encode('5.5.5-10.11.2-MariaDB'),
            0,
            7,
            0,
            0,
            0,
            ...nonce.take(8),
            0,
            0xff,
            0xf7,
            45,
            2,
            0,
            0xff,
            0x81,
            21,
            ...List.filled(10, 0),
            ...nonce.skip(8),
            0,
            ...utf8.encode('mysql_native_password'),
            0,
          ]),
        );
        final response = await read();
        // caps(4) max(4) charset(1) filler(23) user\0 len token
        var at = 32;
        final end = response.indexOf(0, at);
        expect(utf8.decode(response.sublist(at, end)), 'root');
        at = end + 1;
        token = response.sublist(at + 1, at + 1 + response[at]);
        socket.add(_packet(2, [0, 0, 0, 2, 0, 0, 0]));
        // SELECT: two columns, one NULL, a blob, then a second result
        // set that an OK follows.
        final query = await read();
        expect(utf8.decode(query.sublist(1)), 'SELECT a, b');
        socket.add([
          ..._packet(1, [2]),
          ..._packet(2, _def('a', 3)),
          ..._packet(3, _def('b', 252, charset: 63)),
          ..._packet(4, [0xfe, 0, 0, 0x02, 0]),
          ..._packet(5, [..._lenenc('42'), 0xfb]),
          ..._packet(6, [..._lenenc('héllo'), 2, 0xde, 0xad]),
          ..._packet(7, [0xfe, 0, 0, 0x02, 0]),
        ]);
        await read();
        socket.add(
          _packet(1, [0, 3, 9, 2, 0, 0, 0, ...utf8.encode('Rows matched: 3')]),
        );
        await read();
        // ERR 1062 with a SQL state.
        socket.add(
          _packet(1, [
            0xff,
            0x26,
            0x04,
            0x23,
            ...utf8.encode('23000'),
            ...utf8.encode("Duplicate entry '1' for key 'PRIMARY'"),
          ]),
        );
        await read();
      }();
    });

    final tunnel = await Socket.connect('127.0.0.1', server.port);
    final client = await MysqlClient.connect(
      (output: tunnel, input: tunnel),
      user: 'root',
      password: 'secret',
    );
    addTearDown(client.close);
    expect(client.serverVersion, '10.11.2-MariaDB');
    expect(client.isMariadb, isTrue);
    expect(client.connectionId, 7);
    // mysql_native_password: SHA1(pw) xor SHA1(nonce + SHA1(SHA1(pw))).
    final s1 = sha1.convert(utf8.encode('secret')).bytes;
    final s2 = sha1.convert(s1).bytes;
    final mix = sha1.convert([...nonce, ...s2]).bytes;
    expect(token, [for (var i = 0; i < 20; i++) s1[i] ^ mix[i]]);

    final result = (await client.query('SELECT a, b')).single;
    expect(result.columns, ['a', 'b']);
    expect(result.types, ['int', 'blob']);
    expect(result.rows, [
      ['42', null],
      ['héllo', '0xdead'],
    ]);

    final write = (await client.query('UPDATE t SET x = 1')).single;
    expect((write.affected, write.insertId, write.isResultSet), (3, 9, false));
    expect(write.info, 'Rows matched: 3');

    await expectLater(
      client.query('INSERT'),
      throwsA(
        isA<DbException>().having(
          (e) => e.message,
          'message',
          "ERROR 1062 (23000): Duplicate entry '1' for key 'PRIMARY'",
        ),
      ),
    );
  });
}
