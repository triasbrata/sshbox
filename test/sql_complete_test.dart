import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/sql_complete.dart';

void main() {
  const tables = ['users', 'orders', 'order_items'];
  List<String> cols(String t) => switch (t) {
    'users' => ['id', 'name', 'email'],
    'orders' => ['id', 'user_id', 'total'],
    _ => [],
  };
  List<String> at(String s, {String? mark}) {
    final o = mark == null ? s.length : s.indexOf(mark);
    return suggest(
      s.replaceAll('|', ''),
      o == -1 ? s.length : o,
      tables: tables,
      columnsOf: cols,
    );
  }

  test('aliases and unaliased tables, quotes and schemas dropped', () {
    expect(
      aliasesIn(
        'SELECT * FROM public.users u JOIN "orders" AS o ON o.user_id = u.id '
        'WHERE u.id > 1',
      ),
      {'users': 'users', 'u': 'users', 'orders': 'orders', 'o': 'orders'},
    );
    // A keyword after the table is not an alias.
    expect(aliasesIn('select * from users where id = 1'), {'users': 'users'});
    expect(aliasesIn('update users set name = 1'), {'users': 'users'});
  });

  test('after alias. the columns of that table, narrowed by the prefix', () {
    const q = 'SELECT u. FROM users u JOIN orders o ON o.id = u.id';
    expect(suggest(q, 9, tables: tables, columnsOf: cols), [
      'id',
      'name',
      'email',
    ]);
    const q2 = 'SELECT o.us FROM users u JOIN orders o ON o.id = u.id';
    expect(suggest(q2, 11, tables: tables, columnsOf: cols), ['user_id']);
    // A table's own name works as the qualifier, an unknown one gives nothing.
    expect(suggest('SELECT users.n', 14, tables: tables, columnsOf: cols), [
      'name',
    ]);
    expect(suggest('SELECT zz.', 10, tables: tables, columnsOf: cols), isEmpty);
  });

  test('a bare word: columns of the statement, then tables, then keywords', () {
    expect(at('SELECT * FROM users WHERE e').first, 'email');
    final r = at('SELECT * FROM o');
    expect(r.first, 'orders');
    expect(r.indexOf('order_items') < r.indexOf('ORDER BY'), isTrue);
    expect(at('sel'), ['SELECT']);
  });

  test('nothing for an empty word or an exact match', () {
    expect(at('SELECT * FROM users '), isEmpty);
    expect(at('SELECT'), isEmpty);
  });

  test('only the statement at the cursor lends its columns', () {
    const q = 'SELECT * FROM orders; SELECT n';
    final r = suggest(q, q.length, tables: tables, columnsOf: cols);
    expect(r.contains('name'), isFalse);
    expect(r.contains('NULL'), isTrue);
    const q2 = 'SELECT * FROM users; SELECT n';
    expect(
      suggest(q2, q2.length, tables: tables, columnsOf: cols).contains('name'),
      isFalse,
      reason: 'the users statement ended at its semicolon',
    );
  });

  test('wordAt reads the word, its start and a qualifier', () {
    final w = wordAt('SELECT u.na', 11);
    expect((w.word, w.start, w.qualifier), ('na', 9, 'u'));
    expect(wordAt('abc', 0).word, '');
  });
}
