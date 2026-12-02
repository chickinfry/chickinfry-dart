import 'dart:async';

import 'package:chickinfry/server.dart';
import 'package:test/test.dart';

const table = TableDefinition(
  'records',
  ['id', 'part'],
  [
    ColumnDefinition('id', 'id'),
    ColumnDefinition('part', 'integer'),
    ColumnDefinition('name', 'string'),
    ColumnDefinition('note', 'string', nullable: true, optional: true),
  ],
);
const id = '00000000-0000-0000-0000-000000000001';
const name = Field<String>('records', ColumnDefinition('name', 'string'));
const part = Field<int>('records', ColumnDefinition('part', 'integer'));

void main() {
  test('absent differs from explicit null', () {
    expect(const Value<String?>.absent().isPresent, isFalse);
    expect(const Value<String?>(null).isPresent, isTrue);
    expect(const Value<String?>(null).value, isNull);
    expect(() => const Value<String>.absent().value, throwsStateError);
  });
  test('parameterized conditions reject foreign columns and invalid values before I/O', () async {
    final frames = <Map<String, Object?>>[];
    final repository = Repository(
      DatabaseConnection((frame) async {
        frames.add(frame);
        return {'rows': <Object?>[]};
      }),
      table,
    );
    await repository.findMany(
      where: Filter.and([
        name.eq("quote'--"),
        Filter.not(part.isIn([1, 2])),
      ]),
      orderBy: [part.desc()],
      limit: 4,
      offset: 1,
    );
    expect(frames.single['params'], ["quote'--", 1, 2, 4, 1]);
    expect(
      frames.single['sql'],
      'SELECT "id", "part", "name", "note" FROM "records" WHERE ("name" = \$1 AND NOT ("part" IN (\$2, \$3))) ORDER BY "part" DESC LIMIT \$4 OFFSET \$5',
    );
    frames.clear();
    await expectLater(
      repository.insert({'id': id, 'part': 2147483648, 'name': 'x'}),
      throwsArgumentError,
    );
    await expectLater(
      repository.insert({'id': id, 'part': 1.5, 'name': 'x'}),
      throwsArgumentError,
    );
    await expectLater(
      repository.insert({'id': 'invalid', 'part': 1, 'name': 'x'}),
      throwsArgumentError,
    );
    await expectLater(repository.findById({'id': id}), throwsArgumentError);
    await expectLater(
      repository.findById({'id': id, 'part': null}),
      throwsArgumentError,
    );
    await expectLater(
      repository.update({'id': id, 'part': 1}, {'part': 2}),
      throwsArgumentError,
    );
    expect(() => repository.findMany(limit: -1), throwsArgumentError);
    expect(
      () => repository.findMany(limit: 9007199254740992),
      throwsArgumentError,
    );
    expect(
      () => repository.findMany(
        where: const Field<String>(
          'other',
          ColumnDefinition('name', 'string'),
        ).eq('x'),
      ),
      throwsArgumentError,
    );
    expect(frames, isEmpty);
  });
  test('omitted insert and unchanged patch preserve defaults', () async {
    final frames = <Map<String, Object?>>[];
    final repository = Repository(
      DatabaseConnection((frame) async {
        frames.add(frame);
        return {
          'rows': [
            {'id': id, 'part': 1, 'name': 'x', 'note': 'default'},
          ],
        };
      }),
      table,
    );
    await repository.insert({'id': id, 'part': 1, 'name': 'x'});
    expect(frames.last['params'], [id, 1, 'x']);
    await repository.insert({'id': id, 'part': 1, 'name': 'x', 'note': null});
    expect(frames.last['params'], [id, 1, 'x', null]);
    await repository.update({'id': id, 'part': 1}, {});
    expect((frames.last['sql'] as String).startsWith('SELECT'), isTrue);
  });
  test('delete returns the removed row or null', () async {
    final row = {'id': id, 'part': 1, 'name': 'x', 'note': null};
    var rows = <Map<String, Object?>>[row];
    final repository = Repository(
      DatabaseConnection((_) async => {'rows': rows}),
      table,
    );
    final key = {'id': id, 'part': 1};
    expect(await repository.delete(key), row);
    rows = [];
    expect(await repository.delete(key), isNull);
  });
  test('missing update target returns not_found', () async {
    final repository = Repository(
      DatabaseConnection((_) async => {'rows': <Object?>[]}),
      table,
    );
    final key = {'id': id, 'part': 1};
    for (final patch in <Map<String, Object?>>[
      {},
      {'name': 'changed'},
    ]) {
      await expectLater(
        repository.update(key, patch),
        throwsA(
          isA<DatabaseError>().having((e) => e.code, 'code', 'not_found'),
        ),
      );
    }
  });
  test('conditional writes and upsert use one parameterized statement and preserve results', () async {
    const writes = TableDefinition(
      'records',
      ['id', 'part'],
      [
        ColumnDefinition('id', 'id'),
        ColumnDefinition('part', 'integer'),
        ColumnDefinition('name', 'string'),
        ColumnDefinition('count', 'integer'),
        ColumnDefinition('note', 'string', nullable: true, optional: true),
      ],
    );
    final row = {'id': id, 'part': 1, 'name': 'new', 'count': 8, 'note': null};
    final frames = <Map<String, Object?>>[];
    var rows = <Map<String, Object?>>[row];
    String? error;
    final repository = Repository(
      DatabaseConnection((frame) async {
        frames.add(frame);
        return error == null ? {'rows': rows} : {'error': error};
      }),
      writes,
    );
    final key = {'id': id, 'part': 1};
    final condition = part.isIn([1]);
    final calls = <Future<Object?> Function()>[
      () => repository.updateIf(key, condition, {'name': 'new'}),
      () => repository.upsert({'id': id, 'part': 1, 'name': 'new', 'count': 8}),
      () => repository.increment(key, {'count': 1}),
      () =>
          repository.incrementIf(key, condition, {'count': 1}, {'name': 'new'}),
    ];
    final sql = [
      'UPDATE "records" SET "name" = \$1 WHERE "id" = \$2 AND "part" = \$3 AND ("part" IN (\$4)) RETURNING "id", "part", "name", "count", "note"',
      'INSERT INTO "records" ("id", "part", "name", "count") VALUES (\$1, \$2, \$3, \$4) ON CONFLICT ("id", "part") DO UPDATE SET "name" = EXCLUDED."name", "count" = EXCLUDED."count" RETURNING "id", "part", "name", "count", "note"',
      'UPDATE "records" SET "count" = "count" + \$1 WHERE "id" = \$2 AND "part" = \$3 RETURNING "id", "part", "name", "count", "note"',
      'UPDATE "records" SET "count" = "count" + \$1, "name" = \$2 WHERE "id" = \$3 AND "part" = \$4 AND ("part" IN (\$5)) RETURNING "id", "part", "name", "count", "note"',
    ];
    final params = [
      ['new', id, 1, 1],
      [id, 1, 'new', 8],
      [1, id, 1],
      [1, 'new', id, 1, 1],
    ];
    for (var index = 0; index < calls.length; index++) {
      rows = [row];
      expect(await calls[index](), row);
      expect(frames.last['sql'], sql[index]);
      expect(frames.last['params'], params[index]);
      rows = [];
      if (index == 0 || index == 3) {
        expect(await calls[index](), isNull);
      } else if (index == 2) {
        await expectLater(
          calls[index](),
          throwsA(
            isA<DatabaseError>().having((e) => e.code, 'code', 'not_found'),
          ),
        );
      } else {
        // An absent upsert target is inserted by the same statement.
        rows = [row];
        expect(await calls[index](), row);
      }
      error = '23505';
      await expectLater(
        calls[index](),
        throwsA(isA<DatabaseError>().having((e) => e.code, 'code', '23505')),
      );
      error = null;
    }
    frames.clear();
    final invalid = <Future<Object?> Function()>[
      () => repository.upsert({'id': id, 'name': 'new', 'count': 8}),
      () => repository.updateIf(key, condition, {'part': 2}),
      () => repository.increment(key, {'name': 1}),
      () => repository.increment(key, {'part': 1}),
      () => repository.increment(key, {'count': 0}),
      () => repository.increment(key, {'count': 9007199254740992}),
      () => repository.increment(key, <String, int>{}),
      () => repository.incrementIf(key, condition, {'count': 1}, {'count': 2}),
      () => repository.incrementIf(key, condition, {
        'count': 1,
      }, <String, Object?>{}),
      () => repository.updateIf(
        key,
        const Field<int>(
          'other',
          ColumnDefinition('count', 'integer'),
        ).isIn([1]),
        {'name': 'x'},
      ),
    ];
    for (final call in invalid) {
      await expectLater(Future.sync(call), throwsArgumentError);
    }
    expect(frames, isEmpty);
  });
  test(
    'count aggregates with a typed filter and rejects inexact results',
    () async {
      final frames = <Map<String, Object?>>[];
      Object? reply = '2';
      final repository = Repository(
        DatabaseConnection((frame) async {
          frames.add(frame);
          return {
            'rows': [
              {'count': reply},
            ],
          };
        }),
        table,
      );
      expect(await repository.count(where: name.eq('x')), 2);
      expect(
        frames.last['sql'],
        'SELECT count(*)::text AS count FROM "records" WHERE "name" = \$1',
      );
      expect(frames.last['params'], ['x']);
      reply = '9007199254740991';
      expect(await repository.count(), 9007199254740991);
      expect(
        frames.last['sql'],
        'SELECT count(*)::text AS count FROM "records"',
      );
      for (final invalid in <Object?>['9007199254740992', 2, '-1', null]) {
        reply = invalid;
        await expectLater(
          repository.count(),
          throwsA(
            isA<DatabaseError>().having(
              (e) => e.code,
              'code',
              'database_failed',
            ),
          ),
        );
      }
      frames.clear();
      await expectLater(
        repository.count(
          where: const Field<String>(
            'other',
            ColumnDefinition('name', 'string'),
          ).eq('x'),
        ),
        throwsArgumentError,
      );
      expect(frames, isEmpty);
    },
  );
  test('insertMany writes one statement with defaults, nulls and the bound-value limit', () async {
    final frames = <Map<String, Object?>>[];
    final repository = Repository(
      DatabaseConnection((frame) async {
        frames.add(frame);
        return {'rows': <Object?>[]};
      }),
      table,
    );
    await repository.insertMany([]);
    expect(frames, isEmpty);
    await repository.insertMany([
      {'id': id, 'part': 1, 'name': 'a'},
      {'id': id, 'part': 2, 'name': 'b', 'note': null},
    ]);
    expect(
      frames.single['sql'],
      'INSERT INTO "records" ("id", "part", "name", "note") VALUES (\$1, \$2, \$3, DEFAULT), (\$4, \$5, \$6, \$7)',
    );
    expect(frames.single['params'], [id, 1, 'a', id, 2, 'b', null]);
    // Three bound values per row: 21845 rows fill the 65535-value limit.
    final rows = List.filled(21845, <String, Object?>{
      'id': id,
      'part': 1,
      'name': 'x',
    });
    await repository.insertMany(rows);
    expect((frames.last['params'] as List).length, 65535);
    frames.clear();
    for (final invalid in <List<Map<String, Object?>>>[
      [...rows, rows.first],
      [
        {'id': id, 'part': 1, 'name': 'x'},
        {'id': id, 'part': 1},
      ],
      [
        {'id': id, 'part': 1, 'name': 'x', 'unknown': 1},
      ],
    ]) {
      await expectLater(repository.insertMany(invalid), throwsArgumentError);
    }
    expect(frames, isEmpty);
  });
  test('share locks run only in transactions that advertise them', () async {
    final frames = <Map<String, Object?>>[];
    var advertise = false;
    final connection = DatabaseConnection((frame) async {
      frames.add(frame);
      if (frame['op'] == 'begin') {
        // A legacy host rejects unknown begin fields and replies only {lease}.
        if (!advertise && frame.length != 1) {
          return {'error': 'invalid_host_call'};
        }
        return {'lease': 3, if (advertise) 'supportsShareLock': true};
      }
      return {'rows': <Object?>[]};
    });
    final key = {'id': id, 'part': 1};
    await expectLater(
      Repository(connection, table).findById(key, lock: RowLock.share),
      throwsStateError,
    );
    expect(
      () => Repository(connection, table).findMany(lock: RowLock.share),
      throwsStateError,
    );
    await connection.transaction((tx) async {
      await expectLater(
        Repository(tx, table).findById(key, lock: RowLock.share),
        throwsStateError,
      );
    });
    expect(frames.map((frame) => frame['op']), ['begin', 'begin', 'commit']);
    expect(frames[0], {'op': 'begin', 'includeCapabilities': true});
    expect(frames[1], {'op': 'begin'});
    frames.clear();
    advertise = true;
    await connection.transaction((tx) async {
      final repository = Repository(tx, table);
      await repository.findById(key, lock: RowLock.share);
      await repository.findMany(
        where: part.eq(1),
        limit: 1,
        lock: RowLock.share,
      );
      await repository.findById(key);
    });
    expect(
      frames
          .where((frame) => frame['op'] == 'exec')
          .map((frame) => frame['sql']),
      [
        'SELECT "id", "part", "name", "note" FROM "records" WHERE "id" = \$1 AND "part" = \$2 FOR SHARE',
        'SELECT "id", "part", "name", "note" FROM "records" WHERE "part" = \$1 LIMIT \$2 FOR SHARE',
        'SELECT "id", "part", "name", "note" FROM "records" WHERE "id" = \$1 AND "part" = \$2',
      ],
    );
  });
  test(
    'capability begin retries only an explicit invalid_host_call reply',
    () async {
      final failures = <Future<Map<String, Object?>> Function()>[
        () async => {'error': 'database_failed'},
        () async => {'error': 'unexpected'},
        () async => {'lease': 'invalid'},
        () async => throw StateError('transport lost'),
        () async => throw const DatabaseError('invalid_host_call'),
      ];
      for (final failure in failures) {
        var begins = 0;
        final connection = DatabaseConnection((frame) {
          begins++;
          return failure();
        });
        await expectLater(
          connection.transaction((_) async {}),
          throwsA(anyOf(isA<DatabaseError>(), isStateError)),
        );
        expect(begins, 1);
      }
    },
  );
  test(
    'mixed begin replies roll back without retrying or calling work',
    () async {
      for (final legacy in [false, true]) {
        final frames = <Map<String, Object?>>[];
        final connection = DatabaseConnection((frame) async {
          frames.add(frame);
          if (legacy && frame['includeCapabilities'] == true) {
            return {'error': 'invalid_host_call'};
          }
          if (frame['op'] == 'begin') {
            return {'error': 'invalid_host_call', 'lease': 7};
          }
          return {};
        });
        await expectLater(
          connection.transaction(
            (_) async => fail('Unexpected transaction work'),
          ),
          throwsA(
            isA<DatabaseError>().having(
              (error) => error.code,
              'code',
              'database_failed',
            ),
          ),
        );
        expect(frames, [
          {'op': 'begin', 'includeCapabilities': true},
          if (legacy) {'op': 'begin'},
          {'op': 'rollback', 'lease': 7},
        ]);
      }
    },
  );
  test(
    'legacy begin rejects unrequested capabilities and rolls back',
    () async {
      final frames = <Map<String, Object?>>[];
      final connection = DatabaseConnection((frame) async {
        frames.add(frame);
        if (frame['includeCapabilities'] == true) {
          return {'error': 'invalid_host_call'};
        }
        if (frame['op'] == 'begin') {
          return {'lease': 3, 'supportsShareLock': false};
        }
        return {};
      });
      await expectLater(
        connection.transaction((_) async {}),
        throwsA(
          isA<DatabaseError>().having(
            (error) => error.code,
            'code',
            'database_failed',
          ),
        ),
      );
      expect(frames, [
        {'op': 'begin', 'includeCapabilities': true},
        {'op': 'begin'},
        {'op': 'rollback', 'lease': 3},
      ]);
    },
  );
  test('timestamp preserves microseconds and normalizes offset; invalid dates fail', () {
    const timestamp = ColumnDefinition('at', 'timestamp');
    expect(
      () => timestamp.validate('0001-01-01T00:00:00+01:00'),
      throwsArgumentError,
    );
    expect(
      () => timestamp.validate('9999-12-31T23:59:59-01:00'),
      throwsArgumentError,
    );
    expect(
      () => timestamp.validate('2026-10-15T00:00:00+99:99'),
      throwsArgumentError,
    );
    expect(
      () => const ColumnDefinition('day', 'date').validate('0000-01-01'),
      throwsArgumentError,
    );
    expect(
      timestamp.validate('2026-10-15T09:00:00.123456+09:00'),
      '2026-10-15T00:00:00.123456Z',
    );
    expect(
      timestamp.validate('2026-10-15T00:00:00.000001Z'),
      '2026-10-15T00:00:00.000001Z',
    );
    for (final (input, expected) in [
      ('2026-10-15T00:00:00.120000Z', '2026-10-15T00:00:00.120Z'),
      ('2026-10-15T00:00:00.123400Z', '2026-10-15T00:00:00.1234Z'),
      ('2026-10-15T00:00:00.123450Z', '2026-10-15T00:00:00.12345Z'),
      ('2026-10-15T00:00:00Z', '2026-10-15T00:00:00.000Z'),
    ]) {
      expect(timestamp.validate(input), expected);
    }
    expect(
      () => timestamp.validate('2026-10-15T00:00:00.1234567Z'),
      throwsArgumentError,
    );
    expect(
      () => const ColumnDefinition('day', 'date').validate('2026-02-30'),
      throwsArgumentError,
    );
    expect(
      () => const ColumnDefinition('name', 'string').validate('x\u0000'),
      throwsArgumentError,
    );
  });
  test('transaction uses exec and seals connection and repository aliases before commit', () async {
    final frames = <Map<String, Object?>>[];
    late DatabaseConnection retained;
    late Repository alias;
    var nestedCalls = 0;
    final connection = DatabaseConnection((frame) async {
      frames.add(frame);
      if (frame['op'] == 'begin') return {'lease': 7};
      if (frame['op'] == 'commit') {
        await expectLater(
          Repository(retained, table).findMany(),
          throwsStateError,
        );
      }
      return {'rows': <Object?>[]};
    });
    expect(
      await connection.transaction((tx) async {
        retained = tx;
        alias = Repository(tx, table);
        await expectLater(
          tx.transaction((_) async {
            nestedCalls++;
          }),
          throwsStateError,
        );
        await alias.findMany();
        return 42;
      }),
      42,
    );
    expect(nestedCalls, 0);
    expect(frames.map((frame) => frame['op']), ['begin', 'exec', 'commit']);
    expect(frames[1]['lease'], 7);
    expect(frames[2]['lease'], 7);
    await expectLater(alias.findMany(), throwsStateError);
    await expectLater(Repository(retained, table).findMany(), throwsStateError);
    expect(frames.length, 3);
  });
  test('callback failure rolls back once; unknown commit never retries or compensates', () async {
    for (final unknown in [false, true]) {
      final operations = <Object?>[];
      var callbacks = 0;
      final connection = DatabaseConnection((frame) async {
        operations.add(frame['op']);
        if (frame['op'] == 'begin') return {'lease': 1};
        if (unknown && frame['op'] == 'commit') {
          return {'error': 'commit_unknown'};
        }
        return <String, Object?>{};
      });
      await expectLater(
        connection.transaction((_) async {
          callbacks++;
          if (!unknown) throw StateError('callback failed');
        }),
        unknown
            ? throwsA(
                isA<DatabaseError>().having(
                  (error) => error.code,
                  'code',
                  'commit_unknown',
                ),
              )
            : throwsStateError,
      );
      expect(callbacks, 1);
      expect(operations, ['begin', unknown ? 'commit' : 'rollback']);
    }
  });
  test('request close rejects late results and new calls', () async {
    final barrier = Completer<Map<String, Object?>>();
    var calls = 0;
    final connection = DatabaseConnection((_) {
      calls++;
      return barrier.future;
    });
    final pending = Repository(connection, table).findMany();
    connection.close();
    barrier.complete({'rows': <Object?>[]});
    await expectLater(pending, throwsStateError);
    await expectLater(
      Repository(connection, table).findMany(),
      throwsStateError,
    );
    expect(calls, 1);
  });
}
