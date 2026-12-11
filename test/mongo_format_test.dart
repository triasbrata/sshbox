import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo_format.dart';

void main() {
  test('values in the shell\'s spelling', () {
    expect(mongoValueText({r'$oid': 'abc'}), 'ObjectId("abc")');
    expect(
      mongoValueText({r'$date': '2026-01-01T00:00:00Z'}),
      'ISODate("2026-01-01T00:00:00Z")',
    );
    expect(mongoValueText('hi'), '"hi"');
    expect(mongoValueText(5), '5');
    expect(mongoValueText(null), 'null');
    expect(mongoValueText([1, 2, 3]), 'Array(3)');
    expect(
      mongoValueText({'name': 'Sari', 'city': 'Bandung'}),
      '{ name: "Sari", city: "Bandung" }',
    );
    expect(mongoValueText({r'$numberLong': '5'}), 'NumberLong("5")');
  });

  test('long values are cut, nested ones too', () {
    final long = mongoValueText('x' * 200, max: 20);
    expect(long.length, 20);
    expect(long.endsWith('…'), isTrue);
    final nested = mongoValueText({
      for (var i = 0; i < 20; i++) 'field$i': 'value$i',
    }, max: 60);
    expect(nested.length, lessThanOrEqualTo(60));
    expect(nested, startsWith('{ field0: "value0"'));
  });

  test('a table cell shows a string as itself and null as null', () {
    expect(mongoCellText('x'), 'x');
    expect(mongoCellText(null), isNull);
    expect(mongoCellText({r'$oid': 'a'}), 'ObjectId("a")');
  });

  test('columns: _id first, then first-seen order, capped', () {
    final cols = mongoColumns([
      {'a': 1, '_id': 1},
      {'b': 2, 'a': 3},
    ]);
    expect(cols, ['_id', 'a', 'b']);
    expect(
      mongoColumns([
        {for (var i = 0; i < 30; i++) 'f$i': i},
      ]),
      hasLength(12),
    );
  });
}
