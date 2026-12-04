import 'package:chickinfry/server.dart';
import 'package:chickinfry/src/server/auth/password.dart';
import 'package:test/test.dart';

final _context = Context(
  ServerRequest(method: 'POST', uri: Uri(), headers: {}),
);
const _token = 'AAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA';
const _invalidInput = OperationError('invalid_input', 400);

Matcher _operationError(OperationError error) => isA<OperationError>()
    .having((actual) => actual.code, 'code', error.code)
    .having((actual) => actual.status, 'status', error.status);

void main() {
  test(
    'native signup and reset enforce the same new password limits',
    () async {
      final reachedDatabase = StateError('reached database after validation');
      final auth = Authentication(
        DatabaseConnection((_) async => throw reachedDatabase),
        SessionPolicy(3600, 0),
      );
      for (final operation in ['auth.signup', 'auth.reset_password']) {
        for (final (password, accepted) in [
          ('😀abcdef', false),
          ('😀abcdefg', true),
          ('😀abcdefgh', true),
          ('😀' * 256, true),
          ('${'😀' * 256}a', false),
        ]) {
          await expectLater(
            auth.handle(operation, _context, {
              'password': password,
              if (operation == 'auth.signup') 'email': 'test@example.com',
              if (operation == 'auth.reset_password') 'token': _token,
            }),
            throwsA(
              accepted ? same(reachedDatabase) : _operationError(_invalidInput),
            ),
          );
        }
      }
    },
  );

  test(
    'native signin verifies a stored password below the new minimum',
    () async {
      const email = 'test@example.com';
      const password = '😀abcdef';
      const timestamp = '2024-01-01T00:00:00.000000Z';
      final storedHash = hashPassword(password);
      final reachedSession = StateError('reached session issuance');
      final auth = Authentication(
        DatabaseConnection((frame) async {
          if (frame['op'] == 'begin') throw reachedSession;
          final sql = frame['sql'] as String;
          if (sql.startsWith('SELECT') && sql.contains('"app_auth_users"')) {
            return {
              'rows': [
                {
                  'id': '00000000-0000-0000-0000-000000000001',
                  'email': email,
                  'password_hash': storedHash,
                  'session_version': 1,
                  'created_at': timestamp,
                  'disabled_at': null,
                  'email_verified_at': null,
                },
              ],
            };
          }
          if (sql.startsWith('SELECT') &&
              sql.contains('"app_auth_rate_limits"')) {
            return {'rows': []};
          }
          expect(sql, startsWith('INSERT INTO "app_auth_rate_limits"'));
          return {
            'rows': [
              {
                'action': 'signin',
                'key_hash': 'test-key',
                'attempt_count': 1,
                'expires_at': timestamp,
              },
            ],
          };
        }),
        SessionPolicy(3600, 0),
      );

      await expectLater(
        auth.handle('auth.signin', _context, {
          'email': email,
          'password': password,
        }),
        throwsA(same(reachedSession)),
      );
      await expectLater(
        auth.handle('auth.signin', _context, {
          'email': email,
          'password': '😀abcdex',
        }),
        throwsA(
          _operationError(const OperationError('invalid_credentials', 401)),
        ),
      );
    },
  );

  test(
    'native signin rate limits a short password before user lookup',
    () async {
      final auth = Authentication(
        DatabaseConnection((frame) async {
          expect(frame['sql'], startsWith('SELECT'));
          expect(frame['sql'], contains('FROM "app_auth_rate_limits"'));
          return {
            'rows': [
              {
                'action': 'signin',
                'key_hash': 'test-key',
                'attempt_count': 10,
                'expires_at': DateTime.now()
                    .toUtc()
                    .add(const Duration(minutes: 10))
                    .toIso8601String(),
              },
            ],
          };
        }),
        SessionPolicy(3600, 0),
      );
      await expectLater(
        auth.handle('auth.signin', _context, {
          'email': 'test@example.com',
          'password': '😀abcdef',
        }),
        throwsA(_operationError(const OperationError('rate_limited', 429))),
      );
    },
  );

  test('native signin rejects empty and oversized passwords before database access', () async {
    final auth = Authentication(
      DatabaseConnection(
        (_) async => fail('signin must reject before database access'),
      ),
      SessionPolicy(3600, 0),
    );
    for (final password in ['', '${'😀' * 256}a']) {
      await expectLater(
        auth.handle('auth.signin', _context, {
          'email': 'test@example.com',
          'password': password,
        }),
        throwsA(_operationError(_invalidInput)),
      );
    }
  });

  test(
    'native reset rolls back when the action token loses the race',
    () async {
      const userId = '00000000-0000-0000-0000-000000000001';
      const timestamp = '2024-01-01T00:00:00.000000Z';
      final expiry = DateTime.now()
          .toUtc()
          .add(const Duration(minutes: 10))
          .toIso8601String();
      final actions = <String>[];
      final auth = Authentication(
        DatabaseConnection((frame) async {
          switch (frame['op']) {
            case 'begin':
              actions.add('begin');
              return {'lease': 1};
            case 'rollback':
              actions.add('rollback');
              return {};
          }
          final sql = frame['sql'] as String;
          if (sql.startsWith('SELECT') &&
              sql.contains('FROM "app_auth_action_tokens"')) {
            return {
              'rows': [
                {
                  'id': '00000000-0000-0000-0000-000000000002',
                  'user_id': userId,
                  'kind': 'password_reset',
                  'token_hash': (frame['params'] as List<Object?>).first,
                  'expires_at': expiry,
                  'consumed_at': null,
                  'created_at': timestamp,
                  'attempts': 0,
                },
              ],
            };
          }
          expect(frame['lease'], 1);
          if (sql.startsWith('UPDATE "app_auth_users"')) {
            actions.add('update user');
            return {
              'rows': [
                {
                  'id': userId,
                  'email': 'test@example.com',
                  'password_hash': null,
                  'session_version': 1,
                  'created_at': timestamp,
                  'disabled_at': null,
                  'email_verified_at': null,
                },
              ],
            };
          }
          expect(sql, startsWith('UPDATE "app_auth_action_tokens"'));
          expect(sql, contains('"consumed_at" IS NULL'));
          actions.add('consume token');
          return {'rows': []};
        }),
        SessionPolicy(3600, 0),
      );
      await expectLater(
        auth.handle('auth.reset_password', _context, {
          'token': _token,
          'password': '😀abcdefg',
        }),
        throwsA(_operationError(const OperationError('invalid_token', 400))),
      );
      expect(actions, ['begin', 'update user', 'consume token', 'rollback']);
    },
  );

  test('accepts the shared scrypt wire vector', () {
    const password = 'public test vector';
    const vector =
        r'scrypt$32768$8$3$00000000000000000000000000000000'
        r'$5bfe0288362511a467ab22d2e7756cf7c4af8a82aecedbf80a5e68c478a48807';
    expect(verifyPassword(password, vector), isTrue);
    expect(verifyPassword('different test vector', vector), isFalse);
    expect(verifyPassword(password, null), isFalse);
    expect(verifyPassword(password, r'scrypt$2$8$3$00$00'), isFalse);
    final encoded = hashPassword(password);
    expect(encoded, isNot(vector));
    expect(verifyPassword(password, encoded), isTrue);
  });
}
