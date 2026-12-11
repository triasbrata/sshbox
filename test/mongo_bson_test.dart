import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo.dart';
import 'package:sshbox/src/db/wire.dart';

Object? roundTrip(Object? v) => bsonDecode(bsonEncode({'v': v}))['v'];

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
      expect(roundTrip({r'$numberDecimal': d}), {
        r'$numberDecimal': d,
      }, reason: d);
    }
  });

  test('a Decimal128 it cannot hold is refused, not sent as an object', () {
    expect(
      () => bsonEncode({
        'v': {r'$numberDecimal': 'abc'},
      }),
      throwsA(isA<DbException>()),
    );
    expect(
      () => bsonEncode({
        'v': {r'$numberDecimal': '1' * 40},
      }),
      throwsA(isA<DbException>()),
    );
  });

  test('the other wrappers keep their type', () {
    expect(roundTrip({r'$oid': '6571f0c2e4b0a1d2c3f4a5b1'}), {
      r'$oid': '6571f0c2e4b0a1d2c3f4a5b1',
    });
    expect(
      roundTrip({
        r'$regularExpression': {'pattern': '^a', 'options': 'i'},
      }),
      {
        r'$regularExpression': {'pattern': '^a', 'options': 'i'},
      },
    );
    expect(roundTrip(1.5), 1.5);
    expect(roundTrip(7), 7);
  });

  group('numbers keep their BSON type', () {
    Object? typed(Object? v) =>
        bsonDecode(bsonEncode({'v': v}), typedLongs: true)['v'];

    test(
      'an Int64 that fits an Int32 comes typed, and is written as Int64',
      () {
        expect(typed({r'$numberLong': '7'}), {r'$numberLong': '7'});
        expect(typed({r'$numberLong': '-5'}), {r'$numberLong': '-5'});
        expect(typed({r'$numberLong': '2147483647'}), {
          r'$numberLong': '2147483647',
        });
      },
    );

    test('an Int32 stays an Int32, a double a double', () {
      expect(typed(7), 7);
      expect(typed(7), isA<int>());
      expect(typed(7.0), isA<double>());
      expect(typed(-2147483648), -2147483648);
    });

    test('an Int64 past Int32 is a plain int, and goes back as Int64', () {
      expect(typed({r'$numberLong': '9007199254740993'}), 9007199254740993);
      expect(typed(9007199254740993), 9007199254740993);
      expect(typed({r'$numberLong': '2147483648'}), 2147483648);
    });

    test('without the flag an Int64 is the plain int it always was', () {
      expect(roundTrip({r'$numberLong': '7'}), 7);
    });
  });
}
