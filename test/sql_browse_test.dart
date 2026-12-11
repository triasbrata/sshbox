import 'package:flutter_test/flutter_test.dart';
import 'package:sshbox/src/db/db_session.dart';
import 'package:sshbox/src/db/sql_browse.dart';
import 'package:sshbox/src/db/wire.dart' show DbException;

void main() {
  const view = SqlTableView(schema: 'public', table: 'orders');

  test('a page reads one row more than it holds, from its offset', () {
    expect(
      view.pageQuery((size: 100, index: 0)),
      'SELECT * FROM public.orders LIMIT 101 OFFSET 0;',
    );
    expect(
      view.pageQuery((size: 50, index: 3)),
      'SELECT * FROM public.orders LIMIT 51 OFFSET 150;',
    );
  });

  test('a table with an odd name is quoted, a value escaped', () {
    const odd = SqlTableView(
      schema: 'My Schema',
      table: 'Order"s',
      filters: [(on: true, column: 'Name', op: PgOp.eq, value: "o'brien")],
    );
    expect(
      odd.pageQuery((size: 10, index: 0)),
      'SELECT * FROM "My Schema"."Order""s" WHERE "Name" = E\'o\'\'brien\' '
      'LIMIT 11 OFFSET 0;',
    );
  });

  test('filters join by AND or OR, and a switched-off row asks nothing', () {
    const filters = [
      (on: true, column: 'status', op: PgOp.eq, value: 'paid'),
      (on: false, column: 'city', op: PgOp.eq, value: 'x'),
      (on: true, column: 'total', op: PgOp.gt, value: '100'),
    ];
    final v = view.copyWith(filters: filters);
    expect(
      v.pageQuery((size: 10, index: 0)),
      contains("WHERE status = E'paid' AND total > E'100' LIMIT"),
    );
    expect(
      v.copyWith(any: true).pageQuery((size: 10, index: 0)),
      contains("status = E'paid' OR total > E'100'"),
    );
    expect(v.filtered, isTrue);
    expect(
      view
          .copyWith(
            filters: [(on: false, column: 'a', op: PgOp.eq, value: 'b')],
          )
          .filtered,
      isFalse,
    );
    // The blank row the filter bar always holds asks nothing.
    expect(
      view
          .copyWith(filters: [(on: true, column: '', op: PgOp.eq, value: '')])
          .filtered,
      isFalse,
    );
  });

  test('a half-filled row is named before anything is sent', () {
    final v = view.copyWith(
      filters: [(on: true, column: 'a', op: PgOp.eq, value: '')],
    );
    expect(
      () => v.pageQuery((size: 10, index: 0)),
      throwsA(isA<DbException>()),
    );
  });

  test('a header orders ascending, then descending, then not at all', () {
    final a = nextSort(null, 'id');
    expect(a, (column: 'id', desc: false));
    final d = nextSort(a, 'id');
    expect(d, (column: 'id', desc: true));
    expect(nextSort(d, 'id'), isNull);
    // Another column starts over.
    expect(nextSort(d, 'city'), (column: 'city', desc: false));
    final sorted = view.copyWith(sort: () => d);
    expect(
      sorted.pageQuery((size: 10, index: 0)),
      'SELECT * FROM public.orders ORDER BY id DESC LIMIT 11 OFFSET 0;',
    );
    expect(sorted.copyWith(sort: () => null).sort, isNull);
  });

  test('counts: exact under the filters, an estimate from the catalog', () {
    expect(view.countQuery(), 'SELECT count(*) FROM public.orders;');
    expect(
      view
          .copyWith(
            filters: [(on: true, column: 'a', op: PgOp.eq, value: '1')],
          )
          .countQuery(),
      "SELECT count(*) FROM public.orders WHERE a = E'1';",
    );
    expect(
      const PostgresDialect().estimateQuery('public', 'orders'),
      contains("to_regclass(E'public.orders')"),
    );
  });

  test('a count that reads is a number, a reltuples of -1 is none', () {
    expect(
      readCount(
        const DbResult(
          rows: [
            ['12400'],
          ],
        ),
      ),
      12400,
    );
    expect(
      readCount(
        const DbResult(
          rows: [
            ['-1'],
          ],
        ),
      ),
      isNull,
    );
    expect(readCount(const DbResult(rows: [])), isNull);
    expect(
      readCount(
        const DbResult(
          rows: [
            [null],
          ],
        ),
      ),
      isNull,
    );
  });

  test('the page label says estimated, and never fewer pages than seen', () {
    expect(pageLabel(0, 100, const SqlTotal(12400)), '≈ 1 / 124');
    expect(pageLabel(0, 100, const SqlTotal(12400, exact: true)), '1 / 124');
    expect(pageLabel(4, 100, const SqlTotal(120)), '≈ 5 / 5');
    expect(pageLabel(2, 100, const SqlTotal.unknown()), '3');
  });
}
