import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo.dart';
import 'package:sshbox/src/db/wire.dart';

Object? roundTrip(Object? v) =>
    bsonDecode(bsonEncode({'v': v}))['v'];

void main() {
  test('Decimal128 goes out as Decimal128 and reads back as itself', () {
    for (final d in [
      '0',
      '1',
      '1.5',
      '-1.5',
      '0.001',
      '123456789.123456789',
      '1E+2',
      '-0.5',
      'NaN',
      'Infinity',
      '-Infinity',
    ]) {
      expect(roundTrip({r'$numberDecimal': d}), {r'$numberDecimal': d}, reason: d);
    }
  });

  test('a Decimal128 it cannot hold is refused, not sent as an object', () {
    expect(() => bsonEncode({'v': {r'$numberDecimal': 'abc'}}), throwsA(isA<DbException>()));
    expect(
      () => bsonEncode({'v': {r'$numberDecimal': '1' * 40}}),
      throwsA(isA<DbException>()),
    );
  });

  test('the other wrappers keep their type', () {
    expect(roundTrip({r'$oid': '6571f0c2e4b0a1d2c3f4a5b1'}), {r'$oid': '6571f0c2e4b0a1d2c3f4a5b1'});
    expect(
      roundTrip({r'$regularExpression': {'pattern': '^a', 'options': 'i'}}),
      {r'$regularExpression': {'pattern': '^a', 'options': 'i'}},
    );
    expect(roundTrip(1.5), 1.5);
    expect(roundTrip(7), 7);
  });
}
