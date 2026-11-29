@TestOn('vm')
library;

import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import 'package:chickinfry/chickinfry.dart' show SessionCredentials;
import 'package:chickinfry/src/device/bridge.dart';
import 'package:chickinfry/src/device/files.dart';
import 'package:chickinfry/src/device/native.dart';
import 'package:chickinfry/src/device/read_cache.dart';
import 'package:chickinfry/src/errors.dart';
import 'package:chickinfry/src/offline_read.dart';
import 'package:test/test.dart';

import 'support.dart';

void main() {
  final unsupported = !Platform.isMacOS && !Platform.isLinux;
  test(
    'a successful read stays online while the same session refreshes',
    () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final store = device(root, 'http://127.0.0.1:${server.port}');
      final issued = credentials();
      await store.write(issued);
      final arrived = Completer<void>();
      final release = Completer<void>();
      addTearDown(() {
        if (!release.isCompleted) release.complete();
      });
      server.listen((request) async {
        await request.drain<void>();
        arrived.complete();
        await release.future;
        request.response.headers.contentType = ContentType.json;
        request.response.write('{"items":[]}');
        await request.response.close();
      });
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      final pending = read(transport);
      await arrived.future;
      expect(await store.claimRefresh(issued), isNotNull);
      release.complete();
      final online = await pending;
      expect(online.items, isEmpty);
      expect(online.metadata.storedAt, isNull);
      expect(await File('${store.directory}/$readCacheFile').exists(), isFalse);
    },
    skip: unsupported,
  );

  test('OFFLINE-04 logout clears a concurrently refreshed session', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final store = device(root, 'http://127.0.0.1:1');
    final issued = credentials();
    await store.write(issued);
    final before = await store.load();
    await store.write(
      SessionCredentials.fromJson({
        ...issued.toJson(),
        'access_token': randomToken(),
      }),
    );
    await store.clear(before);
    expect(await store.read(), isNull);
  }, skip: unsupported);

  test('OFFLINE-01 storage failures report their reason', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    var reads = 0;
    server.listen((request) async {
      await request.drain<void>();
      reads++;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"items":[]}');
      await request.response.close();
    });
    final files = _FailCacheFiles();
    final store = NativeDeviceStore(
      scope(origin),
      directory: root,
      files: files,
    );
    await store.write(credentials());
    final transport = DeviceTransport(store);
    addTearDown(transport.close);

    files.full = true;
    await expectLater(read(transport), throwsA(_storageFailure('capacity')));
    expect(reads, 1);
    final cacheFile = File('${store.directory}/$readCacheFile');
    expect(await cacheFile.exists(), isFalse);
    files.full = false;
    await read(transport);

    files.denied = true;
    await expectLater(read(transport), throwsA(_storageFailure('permission')));
    files.denied = false;
    await cacheFile.writeAsString('broken JSON');
    await expectLater(read(transport), throwsA(_storageFailure('corrupt')));
    expect((await read(transport)).metadata.storedAt, isNotNull);
    expect(reads, 5);

    await cacheFile.writeAsBytes(Uint8List(readCacheByteLimit + 1));
    await expectLater(read(transport), throwsA(_storageFailure('corrupt')));
    expect(reads, 6);
    expect(await cacheFile.length(), lessThanOrEqualTo(readCacheByteLimit));
    await server.close(force: true);
    final restored = DeviceTransport(device(root, origin));
    addTearDown(restored.close);
    final cached = await read(restored);
    expect(cached.items, isEmpty);
    expect(cached.metadata.fromCache, isTrue);
    expect(cached.metadata.storedAt, isNotNull);
  }, skip: unsupported);

  test('OFFLINE-04 failed cache deletion revokes local access', () async {
    final root = await scratch();
    addTearDown(() => Directory(root).delete(recursive: true));
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    var logout = 0;
    server.listen((request) async {
      await request.drain<void>();
      if (request.uri.path == '/auth.logout') logout++;
      request.response.headers.contentType = ContentType.json;
      request.response.write('{"items":[]}');
      await request.response.close();
    });
    final files = _FailCacheFiles();
    final store = NativeDeviceStore(
      scope(origin),
      directory: root,
      files: files,
    );
    final issued = credentials();
    await store.write(issued);
    final transport = DeviceTransport(store);
    addTearDown(transport.close);
    await read(transport);

    files.denyDelete = true;
    await expectLater(
      transport.invoke('auth.logout', {}),
      throwsA(_storageFailure('permission')),
    );
    expect(logout, 1);
    expect(await File('${store.directory}/$readCacheFile').exists(), isTrue);
    final restored = device(root, origin);
    expect(await restored.read(), isNull);
    await restored.write(issued);
    await server.close(force: true);
    final restarted = DeviceTransport(restored);
    addTearDown(restarted.close);
    await expectLater(
      read(restarted),
      throwsA(
        isA<ClientError>().having(
          (error) => error.code,
          'code',
          'offline_cache_miss',
        ),
      ),
    );
  }, skip: unsupported);

  test(
    'OFFLINE-01 persists only declared fields, including nested items',
    () async {
      final root = await scratch();
      addTearDown(() => Directory(root).delete(recursive: true));
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final origin = 'http://127.0.0.1:${server.port}';
      server.listen((request) async {
        await request.drain<void>();
        request.response.headers.contentType = ContentType.json;
        request.response.write(
          jsonEncode({
            'items': [
              {'label': 'book', 'extra': 'omit nested field'},
            ],
            'metadata': {'fromCache': true, 'storedAt': 'omit wire metadata'},
          }),
        );
        await request.response.close();
      });
      final store = device(root, origin);
      final issued = credentials();
      await store.write(issued);
      final transport = DeviceTransport(store);
      addTearDown(transport.close);
      await read(transport);
      final saved = await File('${store.directory}/$readCacheFile')
          .readAsString();
      expect(saved, contains('"items":[{"label":"book"}]'));
      expect(saved, isNot(contains('omit')));
      expect(saved, isNot(contains(issued.accessToken)));
      expect(saved, isNot(contains(issued.refreshToken)));
    },
    skip: unsupported,
  );
}

Future<({List<Object?> items, ReadMetadata metadata})> read(
  DeviceTransport transport,
) => invokeOffline(
  transport,
  'notes.list',
  const {},
  const OfflineReadDefinition(
    'test-revision',
    fields: {
      'items': {'label': true},
    },
  ),
  (value, metadata) => (
    items: (value as Map<String, Object?>)['items']! as List<Object?>,
    metadata: metadata,
  ),
);

Matcher _storageFailure(String reason) => isA<ClientError>()
    .having((error) => error.code, 'code', 'offline_storage_error')
    .having((error) => error.reason, 'reason', reason);

final class _FailCacheFiles extends PosixFiles {
  bool full = false;
  bool denied = false;
  bool denyDelete = false;

  @override
  Uint8List? readBounded(int dir, String name, int limit) {
    if (name == readCacheFile && denied) {
      throw const ClientError('failed_precondition', reason: 'permission');
    }
    return super.readBounded(dir, name, limit);
  }

  @override
  void writeAtomic(int dir, String name, Uint8List bytes) {
    if (name == readCacheFile && full) {
      throw const ClientError('resource_exhausted');
    }
    super.writeAtomic(dir, name, bytes);
  }

  @override
  void remove(int dir, String name) {
    if (name == readCacheFile && denyDelete) {
      throw const ClientError('failed_precondition', reason: 'permission');
    }
    super.remove(dir, name);
  }
}
