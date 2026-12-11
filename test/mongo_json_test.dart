import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/mongo_json.dart';

void main() {
  test('plain JSON reads as itself', () {
    expect(
      parseRelaxedJson('{"a": 1, "b": [true, null, 2.5], "c": {"d": "x"}}'),
      {
        'a': 1,
        'b': [true, null, 2.5],
        'c': {'d': 'x'},
      },
    );
  });

  test('shell-style: bare keys, single quotes, trailing commas, comments', () {
    expect(
      parseRelaxedJson(
        "{ status: 'A', n: { \$gt: 5, }, /* c */ tags: ['x',], }",
      ),
      {
        'status': 'A',
        'n': {r'$gt': 5},
        'tags': ['x'],
      },
    );
    expect(parseRelaxedJson('{a: 1} // end'), {'a': 1});
  });

  test('empty text is the empty object', () {
    expect(parseJsonObject(''), isEmpty);
    expect(parseJsonObject('  \n '), isEmpty);
  });

  test('the shell constructors become Extended JSON', () {
    expect(parseRelaxedJson('ObjectId("6571F0C2E4B0A1D2C3F4A5B1")'), {
      r'$oid': '6571f0c2e4b0a1d2c3f4a5b1',
    });
    expect(parseRelaxedJson('ISODate("2026-12-11T08:40:12Z")'), {
      r'$date': '2026-12-11T08:40:12.000Z',
    });
    expect(parseRelaxedJson('new Date(1700000000000)'), {
      r'$date': 1700000000000,
    });
    expect(parseRelaxedJson('NumberLong("9007199254740993")'), {
      r'$numberLong': '9007199254740993',
    });
    expect(parseRelaxedJson('NumberInt(7)'), 7);
    expect(parseRelaxedJson('NumberDecimal("1.50")'), {
      r'$numberDecimal': '1.50',
    });
    expect(parseRelaxedJson('/^ab+c/i'), {
      r'$regularExpression': {'pattern': '^ab+c', 'options': 'i'},
    });
  });

  test('numbers keep int and double apart', () {
    expect(parseRelaxedJson('[1, 1.0, -3, 2e3]'), [1, 1.0, -3, 2000.0]);
    expect((parseRelaxedJson('[1.0]') as List).single, isA<double>());
  });

  group('errors say where', () {
    JsonProblem problem(String text) {
      try {
        parseJsonObject(text);
      } on JsonProblem catch (e) {
        return e;
      }
      fail('no problem found in $text');
    }

    test('a missing colon', () {
      final p = problem('{"a" 1}');
      expect(p.message, contains('Expected ":"'));
      expect((p.line, p.column), (1, 6));
    });

    test('an unclosed object', () {
      final p = problem('{"a": 1');
      expect(p.message, contains('never closed'));
    });

    test('a bare word is not a value, and is named', () {
      final p = problem('{status: pending}');
      expect(p.message, contains('"pending" is not a value'));
      expect(p.column, 10);
    });

    test('the line and column count newlines', () {
      final p = problem('{\n  "a": 1,\n  "b": oops\n}');
      expect(p.line, 3);
      expect(p.column, 8);
    });

    test('a string that never ends points at its start', () {
      final p = problem('{"a": "abc}');
      expect(p.message, contains('never ends'));
      expect(p.offset, 6);
    });

    test('a value that is not an object', () {
      expect(problem('[1, 2]').message, contains('Expected an object'));
      expect(problem('5').message, contains('Expected an object'));
    });

    test('what follows the value', () {
      expect(problem('{} x').message, contains('Unexpected "x"'));
    });

    test('a bad ObjectId and a bad date', () {
      expect(problem('{_id: ObjectId("12")}').message, contains('24 hex'));
      expect(
        problem('{d: ISODate("yesterday")}').message,
        contains('ISO date'),
      );
      expect(problem('{d: foo(1)}').message, contains('Unknown function'));
    });
  });
}
