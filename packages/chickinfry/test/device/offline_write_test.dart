@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chickinfry/src/device/bridge.dart';
import 'package:chickinfry/src/device/files.dart';
import 'package:chickinfry/src/device/native.dart';
import 'package:chickinfry/src/device/store.dart'
    show DeviceAttempt, DeviceState, devicePayloadLimit;
import 'package:chickinfry/src/device/write_queue.dart';
import 'package:chickinfry/src/errors.dart';
import 'package:test/test.dart';

import 'support.dart';

const revision =
    'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';

Matcher failure(String code, [String? reason]) => isA<ClientError>()
    .having((error) => error.code, 'code', code)
    .having((error) => error.reason, 'reason', reason);

Future<String> accept(DeviceTransport transport) async =>
    (await writeQueue(transport))
        .accept('notes.create', revision, {'title': 'offline 🐣'});

void validate(WriteRequest request, Object? output) {
  expect(request.operation, 'notes.create');
  expect(output, {'id': 'saved'});
}

void main() {
  final unsupported = !Platform.isMacOS && !Platform.isLinux;

  test(
    'OFFLINE-02 restores the exact write and refreshes through HTTP',
    () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final store = device(root, origin);
      final initial = credentials();
      final refreshed = credentials(
        user: initial.userId,
        session: initial.sessionId,
      );
      await store.write(initial);
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      final key = await accept(transport);
      final journal = File(
        '${store.directory}/${writeJournalFile(initial.userId)}',
      );
      final disk = await journal.readAsString();
      expect(disk, contains('offline 🐣'));
      expect(disk, isNot(contains(initial.accessToken)));
      expect(disk, isNot(contains(initial.refreshToken)));
      expect(
        key,
        matches(
          r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
        ),
      );
      expect(await child('queued-write', root, origin), 0);

      final bodies = <String>[];
      var refreshes = 0;
      server.listen((request) async {
        final bytes = await utf8.decoder.bind(request).join();
        if (request.uri.path == '/auth.refresh') {
          expect(jsonDecode(bytes), {'refresh_token': initial.refreshToken});
          expect(request.headers.value('content-type'), 'application/json');
          refreshes++;
          request.response.headers.contentType = ContentType.json;
          request.response.write(jsonEncode(refreshed.toJson()));
        } else {
          expect(request.uri.path, '/notes.create');
          expect(request.headers.value('content-type'), offlineWriteMediaType);
          final state =
              jsonDecode(await journal.readAsString()) as Map<String, Object?>;
          final entry =
              (state['entries'] as List<Object?>).first as Map<String, Object?>;
          expect(entry['attempts'] as int, greaterThan(0));
          bodies.add(bytes);
          final bearer = request.headers.value('authorization');
          if (bodies.length == 1) {
            expect(bearer, 'Bearer ${initial.accessToken}');
            final socket = await request.response.detachSocket(
              writeHeaders: false,
            );
            socket.destroy();
            return;
          }
          request.response.headers.set(
            'content-type',
            '${offlineWriteMediaType.toUpperCase()} ; charset=utf-8',
          );
          if (bearer == 'Bearer ${initial.accessToken}') {
            request.response.statusCode = 401;
            request.response.write(
              jsonEncode({
                'key': key,
                'outcome': 'not_started',
                'error': 'invalid_token',
              }),
            );
          } else {
            expect(bearer, 'Bearer ${refreshed.accessToken}');
            request.response.write(
              jsonEncode({
                'key': key,
                'outcome': 'committed',
                'output': {'id': 'saved'},
              }),
            );
          }
        }
        await request.response.close();
      });

      await replayWrites(transport, validate);
      expect(
        (await (await writeQueue(transport)).results()).single.outcome.kind,
        WriteOutcome.pending,
      );
      final reopened = DeviceTransport(device(root, origin));
      addTearDown(reopened.close);
      await replayWrites(reopened, validate);
      expect(refreshes, 1);
      expect(bodies, hasLength(3));
      expect(bodies.toSet(), hasLength(1));
      final envelope = jsonDecode(bodies.first);
      expect(envelope, {
        'key': key,
        'userId': initial.userId,
        'revision': revision,
        'input': {'title': 'offline 🐣'},
      });
      final receipt = (await (await writeQueue(reopened)).results()).single;
      expect(receipt.outcome.kind, WriteOutcome.applied);
      expect(
        receipt.acceptedAt,
        int.parse(key.substring(0, 13).replaceAll('-', ''), radix: 16),
      );
      expect(await journal.readAsString(), isNot(contains('offline 🐣')));
    },
    skip: unsupported,
  );

  test('a committed reply settles a write after a concurrent retry', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final store = device(root, 'http://127.0.0.1:1');
    await store.write(credentials());
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    final queue = await writeQueue(transport);
    final key = await accept(transport);
    final reached = Completer<void>();
    final release = Completer<void>();
    final first = queue.drain((request, _) async {
      expect(request.key, key);
      reached.complete();
      await release.future;
      return (kind: WriteOutcome.applied, status: null, code: null);
    });
    await reached.future;
    try {
      await queue.drain((request, _) async {
        expect(request.key, key);
        return (kind: WriteOutcome.retry, status: null, code: null);
      });
    } finally {
      release.complete();
      await first;
    }
    expect((await queue.results()).single.outcome.kind, WriteOutcome.applied);
  }, skip: unsupported);

  test('OFFLINE-02 a failed durable acceptance never sends', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final files = _FaultFiles();
    final store = NativeDeviceStore(
      scope('http://127.0.0.1:1'),
      directory: root,
      files: files,
    );
    await store.write(credentials());
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    files.denyWrite = true;
    await expectLater(
      accept(transport),
      throwsA(failure('offline_storage_error', 'capacity')),
    );
    expect(await (await writeQueue(transport)).results(), isEmpty);
    await replayWrites(transport, (_, _) => fail('unaccepted write'));
  }, skip: unsupported);

  test('a write epoch cannot make stored credentials unreadable', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final store = NativeDeviceStore(
      scope('http://127.0.0.1:1', app: '\x01' * 320),
      directory: root,
      files: _ShortSlotFiles(),
    );
    final session = credentials();
    final now = DateTime.now().millisecondsSinceEpoch;
    final attempts = {
      for (final screen in ['first', 'second', 'third'])
        screen: DeviceAttempt(randomId(), '\x01' * 320, now),
    };
    final current = await store.load();
    final full = DeviceState(
      generation: 1,
      session: session,
      attempts: attempts,
    );
    final excess =
        utf8.encode(jsonEncode(store.bundle(full))).length - devicePayloadLimit;
    final trim = (excess + 10) ~/ 6;
    attempts['third'] = DeviceAttempt(
      attempts['third']!.id,
      '\x01' * (320 - trim),
      now,
    );
    expect(
      await store.commit(
        current,
        DeviceState(generation: 1, session: session, attempts: attempts),
      ),
      isTrue,
    );
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    await expectLater(
      accept(transport),
      throwsA(failure('offline_storage_error', 'capacity')),
    );
    expect(await store.read(), session);
    expect(await (await writeQueue(transport)).results(), isEmpty);
  }, skip: unsupported);

  test('a nearly full journal reserves room for settlement', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final store = device(root, 'http://127.0.0.1:1');
    final session = credentials();
    await store.write(session);
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    final queue = await writeQueue(transport);
    for (var i = 0; i < 3; i++) {
      await queue.accept('notes.create', revision, {
        'title': 'x' * (writeRequestByteLimit - 256),
      });
    }
    final journal = File(
      '${store.directory}/${writeJournalFile(session.userId)}',
    );
    final remaining = writeJournalByteLimit - await journal.length();
    await expectLater(
      queue.accept('notes.create', revision, {
        'title': 'x' * (remaining - 400),
      }),
      throwsA(failure('offline_storage_error', 'capacity')),
    );
    await queue.accept('notes.create', revision, {
      'title': 'x' * (remaining - 1024),
    });
    await queue.drain(
      (_, _) async =>
          (kind: WriteOutcome.rejected, status: 403, code: 'a' * 96),
    );
    final receipts = await queue.results();
    expect(receipts, hasLength(4));
    expect(receipts.first.outcome.kind, WriteOutcome.rejected);
    expect(receipts.first.outcome.code, 'a' * 96);
  }, skip: unsupported);

  test('a journal sync failure exposes the recoverable receipt key', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final origin = 'http://127.0.0.1:1';
    final files = _FaultFiles();
    final store = NativeDeviceStore(
      scope(origin),
      directory: root,
      files: files,
    );
    await store.write(credentials());
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    files.denyJournalSync = true;
    String? key;
    try {
      await accept(transport);
      fail('acceptance hid a sync failure');
    } on ClientError catch (error) {
      expect(error, failure('offline_storage_error', 'capacity'));
      if (error.cause case (
        key: final String acceptedKey,
        error: ClientError(),
      )) {
        key = acceptedKey;
      }
    }
    final reopened = DeviceTransport(device(root, origin));
    addTearDown(reopened.close);
    final queue = await writeQueue(reopened);
    expect((await queue.results()).single.key, key);
    await queue.drain((request, _) async {
      expect(request.key, key);
      return (kind: WriteOutcome.applied, status: null, code: null);
    });
    expect((await queue.results()).single.outcome.kind, WriteOutcome.applied);
  }, skip: unsupported);

  test(
    'OFFLINE-04 deletion failure cannot resurrect a write after sign-in',
    () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final origin = 'http://127.0.0.1:1';
      final files = _FaultFiles();
      final store = NativeDeviceStore(
        scope(origin),
        directory: root,
        files: files,
      );
      final initial = credentials();
      await store.write(initial);
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      await accept(transport);
      final queue = await writeQueue(transport);
      files.denyDelete = true;
      await expectLater(
        store.clear(await store.load()),
        throwsA(failure('offline_storage_error', 'permission')),
      );
      await expectLater(queue.results(), throwsA(failure('unauthenticated')));
      final restored = device(root, origin);
      expect(await restored.read(), isNull);
      await restored.write(credentials(user: initial.userId));
      final reauthenticated = DeviceTransport(restored);
      addTearDown(reauthenticated.close);
      expect(await (await writeQueue(reauthenticated)).results(), isEmpty);
    },
    skip: unsupported,
  );
  test('OFFLINE-02 expires the original receipt and keeps the input', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final store = device(root, 'http://127.0.0.1:1');
    final session = credentials();
    await store.write(session);
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    final queue = await writeQueue(transport);
    await expectLater(
      queue.accept('notes.create', revision, {
        'title': 'x' * writeRequestByteLimit,
      }),
      throwsA(failure('resource_exhausted')),
    );
    await expectLater(
      queue.accept('auth.signin', revision, {'password': 'fixture'}),
      throwsA(failure('invalid_argument')),
    );
    final key = await accept(transport);
    final file = File('${store.directory}/${writeJournalFile(session.userId)}');
    final document =
        jsonDecode(await file.readAsString()) as Map<String, Object?>;
    final entry =
        (document['entries'] as List<Object?>).single as Map<String, Object?>;
    final expiredTime = DateTime.now()
        .subtract(writeReplayPeriod)
        .millisecondsSinceEpoch;
    final timestamp = expiredTime.toRadixString(16).padLeft(12, '0');
    entry['acceptedAt'] = expiredTime;
    entry['key'] =
        '${timestamp.substring(0, 8)}-${timestamp.substring(8)}${key.substring(13)}';
    await file.writeAsString(jsonEncode(document));

    await queue.drain((_, _) async => fail('expired write was transmitted'));
    final result = (await queue.results()).single;
    expect(result.acceptedAt, expiredTime);
    expect(result.outcome.kind, WriteOutcome.expired);
    expect(await file.readAsString(), contains('offline 🐣'));
  }, skip: unsupported);

  test('a replaced auth file cannot reactivate an orphan journal', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    var sends = 0;
    server.listen((request) async {
      await request.drain<void>();
      sends++;
      request.response.statusCode = 503;
      await request.response.close();
    });
    final original = device(root, origin);
    final initial = credentials();
    await original.write(initial);
    final transport = DeviceTransport(original);
    addTearDown(transport.close);
    await accept(transport);
    final auth = File('${original.directory}/auth.json');
    await auth.delete();

    final replacement = device(root, origin);
    await replacement.write(credentials(user: initial.userId));
    final reopened = DeviceTransport(replacement);
    addTearDown(reopened.close);
    await expectLater(
      replayWrites(reopened, (_, _) => fail('orphan write was replayed')),
      throwsA(failure('offline_storage_error', 'corrupt')),
    );
    expect(sends, 0);
    await replacement.clear(await replacement.load());
    expect(
      await File('${original.directory}/${writeJournalFile(initial.userId)}')
          .exists(),
      isFalse,
    );
  }, skip: unsupported);

  for (final (label, responseLost, status, code, outcome) in [
    ('denial before execution', false, 403, 'permission_denied', 'not_started'),
    (
      'denial after an unmarked gateway failure',
      true,
      403,
      'permission_denied',
      'not_started',
    ),
    ('proved rollback', false, 409, 'rolled_back', 'rolled_back'),
    (
      'rollback after an unmarked gateway failure',
      true,
      409,
      'rolled_back',
      'rolled_back',
    ),
  ]) {
    test('OFFLINE-05 $label', () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final store = device(root, origin);
      final initial = credentials();
      await store.write(initial);
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      final key = await accept(transport);
      await accept(transport);
      var sends = 0;
      server.listen((request) async {
        final body = jsonDecode(
          await utf8.decoder.bind(request).join(),
        ) as Map<String, Object?>;
        expect(
          request.headers.value('authorization'),
          'Bearer ${initial.accessToken}',
        );
        expect(body['key'], key);
        sends++;
        if (responseLost && sends == 1) {
          request.response.statusCode = 503;
          request.response.headers.contentType = ContentType.html;
          request.response.write('<h1>Temporarily unavailable</h1>');
          await request.response.close();
          return;
        }
        request.response.statusCode = status;
        request.response.headers.set('content-type', offlineWriteMediaType);
        request.response.write(
          jsonEncode({'key': key, 'error': code, 'outcome': outcome}),
        );
        await request.response.close();
      });
      if (responseLost) {
        await replayWrites(transport, (_, _) => fail('response was lost'));
      }

      // Account replacement fences an already opened queue and preserves its owner.
      final old = await writeQueue(transport);
      await store.write(credentials());
      await expectLater(old.results(), throwsA(failure('unauthenticated')));
      await replayWrites(
        transport,
        (_, _) => fail('another user has no queued writes'),
      );
      expect(sends, responseLost ? 1 : 0);
      await store.write(initial);

      await replayWrites(
        transport,
        (_, _) => fail('denied write exposed an output'),
      );
      await replayWrites(
        transport,
        (_, _) => fail('write passed a terminal receipt'),
      );
      expect(sends, responseLost ? 2 : 1);
      final receipts = await (await writeQueue(transport)).results();
      expect(receipts.first.outcome, (
        kind: responseLost ? WriteOutcome.unknown : WriteOutcome.rejected,
        status: status,
        code: code,
      ));
      expect(receipts.last.outcome.kind, WriteOutcome.pending);
    }, skip: unsupported);
  }
  test(
    'OFFLINE-04 a committed reply after logout cannot restore the journal',
    () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      final store = device(root, origin);
      final initial = credentials();
      await store.write(initial);
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      final key = await accept(transport);
      final reached = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      server.listen((request) async {
        await request.drain<void>();
        if (request.uri.path == '/auth.logout') {
          request.response.headers.contentType = ContentType.json;
          request.response.write('{}');
        } else {
          expect(request.uri.path, '/notes.create');
          reached.complete();
          await release.future;
          request.response.headers.set('content-type', offlineWriteMediaType);
          request.response.write(
            jsonEncode({
              'key': key,
              'outcome': 'committed',
              'output': {'id': 'saved'},
            }),
          );
        }
        await request.response.close();
      });
      final replay = expectLater(
        replayWrites(
          transport,
          (_, _) => fail('old output reached the decoder'),
        ),
        throwsA(failure('unauthenticated')),
      );
      await reached.future;
      await transport.invoke('auth.logout', {});
      await store.write(credentials());
      release.complete();
      await replay;
      expect(
        await File('${store.directory}/${writeJournalFile(initial.userId)}')
            .exists(),
        isFalse,
      );
      expect(await (await writeQueue(transport)).results(), isEmpty);
    },
    skip: unsupported,
  );
}

class _FaultFiles extends PosixFiles {
  bool denyWrite = false;
  bool denyDelete = false;
  bool denyJournalSync = false;
  bool _journalRenamed = false;

  @override
  void rename(int dir, String from, String to) {
    super.rename(dir, from, to);
    _journalRenamed = to.endsWith('.writes');
  }

  @override
  void syncDirectory(int fd) {
    if (_journalRenamed && denyJournalSync) {
      _journalRenamed = false;
      throw const ClientError('resource_exhausted');
    }
    super.syncDirectory(fd);
  }

  @override
  void writeAtomic(int dir, String name, Uint8List bytes) {
    if (denyWrite && name.endsWith('.writes')) {
      throw const ClientError('resource_exhausted');
    }
    super.writeAtomic(dir, name, bytes);
  }

  @override
  void remove(int dir, String name) {
    if (denyDelete && name.endsWith('.writes')) {
      throw const ClientError('failed_precondition', reason: 'permission');
    }
    super.remove(dir, name);
  }
}

class _ShortSlotFiles extends PosixFiles {
  @override
  Future<T> locked<T>(
    String directory,
    Future<T> Function(int directoryFd) body, {
    required String root,
  }) {
    // Keep the large test owner independent of the host's path length limit.
    return super.locked('$root/slot', body, root: root);
  }
}
