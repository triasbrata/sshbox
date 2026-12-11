import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import 'package:crypto/crypto.dart';
import 'package:pointycastle/export.dart';
import 'package:pointycastle/asn1.dart';

import '../session/terminal_session.dart' show Tunnel;
import 'ed25519.dart';
import 'wire.dart';

/// One statement's result as the MySQL protocol gives it: columns with the
/// type each is declared as, rows as text (null for NULL), and for a write
/// the rows it changed and the id it made.
typedef MysqlResult = ({
  List<String> columns,
  List<String> types,
  List<List<String?>> rows,
  int affected,
  int insertId,
  String info,
  bool truncated,
  bool isResultSet,
});

/// The MySQL and MariaDB client/server protocol: handshake v10 with
/// `mysql_native_password` and `caching_sha2_password`, then `COM_QUERY`
/// with the text protocol, several statements to a query. No TLS: it runs
/// inside the SSH connection, to a server the host reaches, so a
/// `caching_sha2_password` sign-in the server has not cached asks for the
/// server's RSA key and sends the password encrypted with it.
class MysqlClient {
  MysqlClient._(this._wire);

  /// How many rows a result keeps. The rest are still read, and dropped.
  static const maxRows = 1000;

  static const _longPassword = 0x1;
  static const _longFlag = 0x4;
  static const _connectWithDb = 0x8;
  static const _protocol41 = 0x200;
  static const _transactions = 0x2000;
  static const _secureConnection = 0x8000;
  static const _multiStatements = 0x10000;
  static const _multiResults = 0x20000;
  static const _pluginAuth = 0x80000;
  static const _lenencClientData = 0x200000;

  static const _moreResults = 0x0008;

  final Wire _wire;
  int _seq = 0;

  /// `8.4.3`, `11.4.2-MariaDB`: what the server's handshake called itself,
  /// without the `5.5.5-` MariaDB puts in front for old clients.
  String serverVersion = '';

  /// The server's id for this connection, which `KILL QUERY` names.
  int connectionId = 0;

  bool get isMariadb => serverVersion.toLowerCase().contains('mariadb');

  /// Signed in as [user] to [database] (blank for none).
  static Future<MysqlClient> connect(
    Tunnel tunnel, {
    required String user,
    String password = '',
    String database = '',
  }) async {
    final client = MysqlClient._(Wire(tunnel));
    try {
      await client._handshake(user, password, database);
      return client;
    } catch (_) {
      await client.close();
      rethrow;
    }
  }

  // --- packets ---

  Future<Uint8List> _read() async {
    final out = BytesBuilder(copy: false);
    while (true) {
      final header = await _wire.read(4);
      final length = header[0] | header[1] << 8 | header[2] << 16;
      _seq = (header[3] + 1) & 0xff;
      out.add(await _wire.read(length));
      if (length < 0xffffff) return out.toBytes();
    }
  }

  void _write(List<int> payload) {
    var at = 0;
    do {
      final take = min(payload.length - at, 0xffffff);
      _wire.write([
        take & 0xff,
        take >> 8 & 0xff,
        take >> 16 & 0xff,
        _seq,
        ...payload.sublist(at, at + take),
      ]);
      _seq = (_seq + 1) & 0xff;
      at += take;
    } while (at < payload.length);
  }

  // --- handshake ---

  Future<void> _handshake(String user, String password, String database) async {
    var packet = await _read();
    if (packet.isEmpty) throw const DbException('Empty greeting.');
    if (packet[0] == 0xff) throw DbException(_error(packet));
    final r = _Reader(packet);
    final protocol = r.byte();
    if (protocol != 10) {
      throw DbException('MySQL protocol $protocol is not one this app speaks.');
    }
    serverVersion = r.cString();
    if (serverVersion.startsWith('5.5.5-')) {
      serverVersion = serverVersion.substring(6);
    }
    connectionId = r.uint(4);
    final scramble = BytesBuilder()..add(r.bytes(8));
    r.skip(1);
    var caps = r.uint(2);
    r.skip(1 + 2); // charset, status
    caps |= r.uint(2) << 16;
    final dataLength = r.byte();
    r.skip(10);
    if (caps & _secureConnection != 0) {
      scramble.add(r.bytes(max(13, dataLength - 8)));
    }
    var plugin = caps & _pluginAuth != 0
        ? r.cString()
        : 'mysql_native_password';
    var nonce = Uint8List.fromList(scramble.toBytes().take(20).toList());

    final flags =
        _longPassword |
        _longFlag |
        _protocol41 |
        _transactions |
        _secureConnection |
        _multiStatements |
        _multiResults |
        _pluginAuth |
        _lenencClientData |
        (database.isEmpty ? 0 : _connectWithDb);
    final token = _token(plugin, password, nonce);
    final body = BytesBuilder()
      ..add(_le(flags, 4))
      ..add(_le(0x40000000, 4))
      ..addByte(45) // utf8mb4_general_ci
      ..add(Uint8List(23))
      ..add(utf8.encode(user))
      ..addByte(0)
      ..addByte(token.length)
      ..add(token);
    if (database.isNotEmpty) {
      body
        ..add(utf8.encode(database))
        ..addByte(0);
    }
    body
      ..add(utf8.encode(plugin))
      ..addByte(0);
    _write(body.takeBytes());

    while (true) {
      packet = await _read();
      switch (packet[0]) {
        case 0x00:
          return;
        case 0xff:
          throw DbException(_error(packet));
        case 0xfe:
          // The server wants another plugin.
          final s = _Reader(packet)..skip(1);
          plugin = s.cString();
          // MariaDB's ed25519 nonce is 32 bytes, the others' 20.
          nonce = Uint8List.fromList(
            s.rest().take(plugin == 'client_ed25519' ? 32 : 20).toList(),
          );
          _write(_token(plugin, password, nonce));
        case 0x01:
          final status = packet.length > 1 ? packet[1] : 0;
          if (status == 0x03) continue; // fast path: an OK follows
          if (status == 0x04) {
            _write([0x02]); // ask for the server's public key
            final key = await _read();
            if (key[0] != 0x01) throw DbException(_errorOr(key));
            _write(_rsa(utf8.decode(key.sublist(1)), password, nonce));
            continue;
          }
          throw DbException('The sign-in went an unexpected way ($status).');
        default:
          throw DbException(
            'The server answered the sign-in oddly (0x${packet[0].toRadixString(16)}).',
          );
      }
    }
  }

  static Uint8List _token(String plugin, String password, Uint8List nonce) {
    if (password.isEmpty) return Uint8List(0);
    final pw = utf8.encode(password);
    switch (plugin) {
      case 'mysql_native_password':
        final stage1 = sha1.convert(pw).bytes;
        final stage2 = sha1.convert(stage1).bytes;
        final mix = sha1.convert([...nonce, ...stage2]).bytes;
        return Uint8List.fromList([
          for (var i = 0; i < 20; i++) stage1[i] ^ mix[i],
        ]);
      case 'caching_sha2_password':
        final a = sha256.convert(pw).bytes;
        final b = sha256.convert(sha256.convert(a).bytes).bytes;
        final c = sha256.convert([...b, ...nonce]).bytes;
        return Uint8List.fromList([for (var i = 0; i < 32; i++) a[i] ^ c[i]]);
      case 'client_ed25519':
        // MariaDB's: an Ed25519 signature of the server's nonce under a key
        // made from the password.
        return Ed25519.sign(pw, nonce);
      default:
        throw DbException(
          'The server signs in with $plugin, which this app does not do. '
          'Use mysql_native_password, caching_sha2_password or (MariaDB) ed25519 for the user.',
        );
    }
  }

  /// [password] and a NUL, XORed with the nonce, under the server's RSA
  /// public key [pem] with OAEP.
  static Uint8List _rsa(String pem, String password, Uint8List nonce) {
    final der = base64.decode(
      pem.replaceAll(RegExp(r'-----[A-Z ]+-----|\s'), ''),
    );
    final spki =
        ASN1Parser(Uint8List.fromList(der)).nextObject() as ASN1Sequence;
    final bits = spki.elements![1] as ASN1BitString;
    final key =
        ASN1Parser(Uint8List.fromList(bits.stringValues!)).nextObject()
            as ASN1Sequence;
    final modulus = (key.elements![0] as ASN1Integer).integer!;
    final exponent = (key.elements![1] as ASN1Integer).integer!;
    final plain = [...utf8.encode(password), 0];
    final mixed = Uint8List.fromList([
      for (var i = 0; i < plain.length; i++) plain[i] ^ nonce[i % nonce.length],
    ]);
    final cipher = OAEPEncoding(RSAEngine())
      ..init(
        true,
        PublicKeyParameter<RSAPublicKey>(RSAPublicKey(modulus, exponent)),
      );
    return cipher.process(mixed);
  }

  // --- queries ---

  /// Runs [sql], which may be several statements: a result for each that
  /// ran. Throws with the server's error when one fails; statements before
  /// it stay done unless it was in a transaction.
  Future<List<MysqlResult>> query(String sql) => _wire.serial(() async {
    _seq = 0;
    _write([0x03, ...utf8.encode(sql)]);
    final results = <MysqlResult>[];
    while (true) {
      final first = await _read();
      switch (first[0]) {
        case 0xff:
          throw DbException(_error(first));
        case 0xfb:
          // LOCAL INFILE would have the client send a file of its own.
          _write(const []);
          await _read();
          throw const DbException('LOAD DATA LOCAL INFILE is not supported.');
        case 0x00:
          final r = _Reader(first)..skip(1);
          final affected = r.lenenc() ?? 0;
          final insertId = r.lenenc() ?? 0;
          final status = r.uint(2);
          r.skip(2);
          var info = r.rest();
          // Some servers length-prefix the info text.
          if (info.isNotEmpty && info[0] == info.length - 1) {
            info = Uint8List.sublistView(info, 1);
          }
          results.add((
            columns: const [],
            types: const [],
            rows: const [],
            affected: affected,
            insertId: insertId,
            info: utf8.decode(info, allowMalformed: true),
            truncated: false,
            isResultSet: false,
          ));
          if (status & _moreResults == 0) return results;
        default:
          final count = _Reader(first).lenenc()!;
          final columns = <String>[];
          final types = <String>[];
          final binary = <bool>[];
          for (var i = 0; i < count; i++) {
            final c = _Reader(await _read());
            for (var skip = 0; skip < 4; skip++) {
              c.lenencBytes();
            }
            columns.add(utf8.decode(c.lenencBytes()!, allowMalformed: true));
            c.lenencBytes(); // org_name
            c.skip(1);
            final charset = c.uint(2);
            c.skip(4);
            final type = c.byte();
            binary.add(charset == 63);
            types.add(_typeName(type, charset == 63));
          }
          await _read(); // EOF after the definitions
          final rows = <List<String?>>[];
          var truncated = false;
          int status;
          while (true) {
            final row = await _read();
            if (row[0] == 0xfe && row.length < 9) {
              status = _Reader(row).skipThen(3).uint(2);
              break;
            }
            if (row[0] == 0xff) throw DbException(_error(row));
            if (rows.length >= maxRows) {
              truncated = true;
              continue;
            }
            final r = _Reader(row);
            rows.add([
              for (var c = 0; c < count; c++)
                _cell(r.lenencBytes(), binary[c], types[c]),
            ]);
          }
          results.add((
            columns: columns,
            types: types,
            rows: rows,
            affected: 0,
            insertId: 0,
            info: '',
            truncated: truncated,
            isResultSet: true,
          ));
          if (status & _moreResults == 0) return results;
      }
    }
  });

  static String? _cell(Uint8List? bytes, bool binary, String type) {
    if (bytes == null) return null;
    if (binary &&
        (type.endsWith('blob') ||
            type == 'binary' ||
            type == 'varbinary' ||
            type == 'geometry')) {
      final hex = [
        for (final b in bytes.take(256)) b.toRadixString(16).padLeft(2, '0'),
      ].join();
      return '0x$hex${bytes.length > 256 ? '…' : ''}';
    }
    return utf8.decode(bytes, allowMalformed: true);
  }

  static String _typeName(int type, bool binary) => switch (type) {
    0 || 246 => 'decimal',
    1 => 'tinyint',
    2 => 'smallint',
    3 => 'int',
    4 => 'float',
    5 => 'double',
    6 => 'null',
    7 => 'timestamp',
    8 => 'bigint',
    9 => 'mediumint',
    10 => 'date',
    11 => 'time',
    12 => 'datetime',
    13 => 'year',
    15 || 253 => binary ? 'varbinary' : 'varchar',
    16 => 'bit',
    245 => 'json',
    247 => 'enum',
    248 => 'set',
    249 => 'tinyblob',
    250 => 'mediumblob',
    251 => 'longblob',
    252 => binary ? 'blob' : 'text',
    254 => binary ? 'binary' : 'char',
    255 => 'geometry',
    _ => 'type$type',
  };

  /// An ERR packet as the mysql client shows it:
  /// `ERROR 1062 (23000): Duplicate entry…`.
  static String _error(Uint8List packet) {
    final r = _Reader(packet)..skip(1);
    final code = r.uint(2);
    var state = '';
    if (r.peek() == 0x23) {
      r.skip(1);
      state = ' (${ascii.decode(r.bytes(5), allowInvalid: true)})';
    }
    return 'ERROR $code$state: ${utf8.decode(r.rest(), allowMalformed: true)}';
  }

  static String _errorOr(Uint8List packet) => packet[0] == 0xff
      ? _error(packet)
      : 'The server answered the sign-in oddly.';

  Future<void> close() async {
    try {
      _seq = 0;
      _write([0x01]); // COM_QUIT
    } catch (_) {}
    await _wire.close();
  }

  static Uint8List _le(int value, int bytes) {
    final out = Uint8List(bytes);
    for (var i = 0; i < bytes; i++) {
      out[i] = value >> (8 * i) & 0xff;
    }
    return out;
  }
}

class _Reader {
  _Reader(this._data);

  final Uint8List _data;
  int _at = 0;

  int byte() => _data[_at++];

  int peek() => _data[_at];

  void skip(int n) => _at += n;

  _Reader skipThen(int n) {
    _at += n;
    return this;
  }

  int uint(int bytes) {
    var v = 0;
    for (var i = 0; i < bytes; i++) {
      v |= _data[_at + i] << (8 * i);
    }
    _at += bytes;
    return v;
  }

  Uint8List bytes(int n) {
    final out = Uint8List.sublistView(_data, _at, min(_at + n, _data.length));
    _at += n;
    return out;
  }

  Uint8List rest() => Uint8List.sublistView(_data, min(_at, _data.length));

  String cString() {
    final end = _data.indexOf(0, _at);
    final stop = end < 0 ? _data.length : end;
    final s = utf8.decode(_data.sublist(_at, stop), allowMalformed: true);
    _at = stop + 1;
    return s;
  }

  /// A length-encoded integer, or null for the NULL marker 0xFB.
  int? lenenc() {
    final first = byte();
    if (first < 0xfb) return first;
    if (first == 0xfb) return null;
    if (first == 0xfc) return uint(2);
    if (first == 0xfd) return uint(3);
    return uint(8);
  }

  Uint8List? lenencBytes() {
    final length = lenenc();
    return length == null ? null : bytes(length);
  }
}
