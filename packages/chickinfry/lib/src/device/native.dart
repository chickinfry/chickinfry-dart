import 'dart:convert';
import 'dart:io';
import 'dart:typed_data';

import '../errors.dart';
import '../offline_read.dart';
import '../session.dart';
import 'files.dart';
import 'persist.dart';
import 'read_cache.dart';
import 'store.dart';
import 'write_queue.dart';

String resolveDirectory(String directory) {
  if (directory.isEmpty || directory.contains('\x00')) {
    throw const ClientError('failed_precondition');
  }
  try {
    return Directory(directory).absolute.uri.normalizePath().toFilePath();
  } catch (_) {
    throw const ClientError('failed_precondition');
  }
}

DeviceStore openDevice(DeviceScope scope, Persist? persist) {
  if (!Platform.isMacOS && !Platform.isLinux) {
    throw const ClientError('failed_precondition');
  }
  return NativeDeviceStore(scope, directory: persist?.directory);
}

typedef _AuthRecord = ({
  DeviceState state,
  String? pendingDelete,
  String? writeEpoch,
});

final _writeEpochPattern = RegExp(r'^[0-9a-f]{32}$');

final class NativeDeviceStore extends DeviceStore
    implements ReadCacheStore, WriteQueueStore {
  NativeDeviceStore(super.scope, {String? directory, PosixFiles? files})
    : _base = directory,
      _files = files ?? PosixFiles();
  final String? _base;
  final PosixFiles _files;
  late final String _slot = _scopePath(scope.owner);

  static String _scopePath(List<String> owner) {
    final encoded = utf8
        .encode(jsonEncode(owner))
        .map((value) => value.toRadixString(16).padLeft(2, '0'))
        .join();
    return [
      for (var i = 0; i < encoded.length; i += 96)
        encoded.substring(i, i + 96 < encoded.length ? i + 96 : encoded.length),
    ].join('/');
  }

  String get directory => '$_root/$_slot';

  String get _root {
    final base = _base;
    if (base != null) {
      if (!base.startsWith('/') || base.isEmpty) {
        throw const ClientError('failed_precondition');
      }
      return base;
    }
    if (scope.app == '.' ||
        scope.app == '..' ||
        scope.app.contains('/') ||
        scope.app.contains('\x00')) {
      throw const ClientError('failed_precondition');
    }
    if (Platform.isLinux) {
      final xdg = Platform.environment['XDG_STATE_HOME'];
      if (xdg != null && xdg.startsWith('/')) {
        return '$xdg/chickinfry/${scope.app}';
      }
    }
    final home = Platform.environment['HOME'];
    if (home == null || !home.startsWith('/')) {
      throw const ClientError('failed_precondition');
    }
    return Platform.isLinux
        ? '$home/.local/state/chickinfry/${scope.app}'
        : '$home/Library/Application Support/${scope.app}';
  }

  @override
  String get coordinationKey => '$directory/auth.json';

  DeviceState _load(int dir) => _loadRecord(dir).state;

  _AuthRecord _loadRecord(int dir) {
    final bytes = _files.read(dir, 'auth.json');
    if (bytes == null) {
      return (state: DeviceState(), pendingDelete: null, writeEpoch: null);
    }
    try {
      final envelope = jsonDecode(utf8.decode(bytes));
      if (envelope is! Map<String, Object?> || envelope['version'] is! int) {
        throw const ClientError('data_loss');
      }
      if ((envelope['version']! as int) > 1) {
        throw const ClientError('unimplemented');
      }
      if (envelope['version'] != 1 ||
          jsonEncode(envelope['owner']) != jsonEncode(scope.owner)) {
        throw const ClientError('data_loss');
      }
      final state = DeviceState.fromJson(envelope['auth']);
      if (state.attempts.length > deviceAttemptLimit) {
        throw const ClientError('data_loss');
      }
      final pendingDelete = envelope['pendingWriteDeletion'];
      if (pendingDelete != null && !validDeviceId(pendingDelete)) {
        throw const ClientError('data_loss');
      }
      final writeEpoch = envelope['writeEpoch'];
      if (writeEpoch != null &&
          (writeEpoch is! String || !_writeEpochPattern.hasMatch(writeEpoch))) {
        throw const ClientError('data_loss');
      }
      return (
        state: state,
        pendingDelete: pendingDelete as String?,
        writeEpoch: writeEpoch as String?,
      );
    } on ClientError {
      rethrow;
    } catch (_) {
      throw const ClientError('data_loss');
    }
  }

  @override
  Future<DeviceState> load() async {
    requireAvailable();
    if (!Platform.isMacOS && !Platform.isLinux) {
      throw const ClientError('failed_precondition');
    }
    try {
      return await _files.locked(directory, (dir) async {
        final record = _loadRecord(dir);
        final current = record.state;
        final memory = transientState;
        if (memory == null) return lastPersistentState = current;
        var recovered = reconcileRecovery(current, memory);
        if (transientState == null) {
          return lastPersistentState = current;
        }
        recovered = prepareWrite(recovered);
        _write(dir, record, recovered);
        return recovered;
      }, root: _root);
    } on ClientError catch (error) {
      final memory = transientState;
      if (memory == null ||
          (error.code != 'failed_precondition' &&
              error.code != 'resource_exhausted')) {
        rethrow;
      }
      return memory;
    }
  }

  @override
  Future<SessionCredentials?> read({bool requireKnown = false}) async {
    requireAvailable();
    if (transientState?.session != null) {
      final DeviceState current;
      try {
        current = await _files.locked(
          directory,
          (dir) async => _load(dir),
          root: _root,
        );
      } on ClientError {
        return super.read(requireKnown: requireKnown);
      }
      if (recoveryReadInvalidated(current)) {
        if (requireKnown) throw const ClientError('failed_precondition');
        return null;
      }
    }
    return super.read(requireKnown: requireKnown);
  }

  @override
  Future<bool> commit(DeviceState expected, DeviceState next) =>
      _commit(expected, next, clearCache: false);

  @override
  Future<bool> commitClear(DeviceState expected, DeviceState next) =>
      _commit(expected, next, clearCache: true);

  Future<bool> _commit(
    DeviceState expected,
    DeviceState next, {
    required bool clearCache,
  }) {
    requireAvailable();
    final memory = transientState;
    if (memory == null) {
      return _commitPersistent(expected, next, clearCache: clearCache);
    }
    if (memory.generation != expected.generation ||
        memory.authGeneration != expected.authGeneration ||
        jsonEncode(memory.toJson()) != jsonEncode(expected.toJson())) {
      return Future.value(false);
    }
    if (next.generation != expected.generation + 1 ||
        next.authGeneration < expected.authGeneration) {
      throw const ClientError('internal');
    }
    return _files.locked(directory, (dir) async {
      if (!identical(memory, transientState)) return false;
      final record = _loadRecord(dir);
      final current = record.state;
      final recovered = reconcileRecovery(current, next);
      if (transientState == null) {
        return false;
      }
      if (clearCache && recovered.session != null) return false;
      if (next.authTransitionUnknown &&
          next.authTransitionId != memory.authTransitionId &&
          recovered.authTransitionId != next.authTransitionId) {
        return false;
      }
      final purge = clearCache
          ? expected.session?.userId ?? record.pendingDelete
          : null;
      _write(dir, record, prepareWrite(recovered), purge: purge);
      if (clearCache) _removeOfflineData(dir, purge);
      return true;
    }, root: _root);
  }

  @override
  Future<DeviceState?> claimRefresh(SessionCredentials expected) async {
    await load();
    if (transientState != null) {
      throw const ClientError('failed_precondition');
    }
    return super.claimRefresh(expected);
  }

  Future<bool> _commitPersistent(
    DeviceState expected,
    DeviceState next, {
    required bool clearCache,
  }) {
    requireAvailable();
    if (!Platform.isMacOS && !Platform.isLinux) {
      throw const ClientError('failed_precondition');
    }
    return _files.locked(directory, (dir) async {
      final record = _loadRecord(dir);
      final current = record.state;
      if (clearCache &&
          current.authGeneration == expected.authGeneration &&
          current.session?.userId == expected.session?.userId &&
          current.session?.sessionId == expected.session?.sessionId) {
        // A refresh or signup update cannot keep the session being cleared alive.
        next = DeviceState(
          generation: current.generation + 1,
          authGeneration: next.authGeneration,
        );
      } else if (current.generation != expected.generation ||
          current.authGeneration != expected.authGeneration ||
          jsonEncode(current.toJson()) != jsonEncode(expected.toJson())) {
        return false;
      }
      if (next.generation != current.generation + 1 ||
          next.authGeneration < current.authGeneration) {
        throw const ClientError('internal');
      }
      next = prepareWrite(next);
      final purge = clearCache
          ? expected.session?.userId ?? record.pendingDelete
          : null;
      _write(dir, record, next, purge: purge);
      if (clearCache) _removeOfflineData(dir, purge);
      return true;
    }, root: _root);
  }

  void _removeOfflineData(int dir, String? userId) {
    try {
      try {
        if (userId != null) _files.remove(dir, writeJournalFile(userId));
      } finally {
        _files.remove(dir, readCacheFile);
      }
    } on ClientError catch (error) {
      throw offlineStorageFailure(error);
    }
  }

  @override
  Future<T> updateReadCache<T>(
    DeviceState expected,
    T Function(DeviceState, Uint8List? Function(), void Function(Uint8List))
    update, {
    required T Function() withoutCache,
  }) async {
    try {
      return await _files.locked(directory, (dir) async {
        final current = _load(dir);
        final local = transientState;
        bool matches(DeviceState state) =>
            state.authGeneration == expected.authGeneration &&
            state.session?.userId == expected.session?.userId &&
            state.session?.sessionId == expected.session?.sessionId;
        if (blocked ||
            !matches(current) ||
            (local != null && !matches(local))) {
          throw const ClientError('unauthenticated');
        }
        if (local != null ||
            current.authTransitionUnknown ||
            current.refreshSent) {
          return withoutCache();
        }
        return update(
          current,
          () => _files.readBounded(dir, readCacheFile, readCacheByteLimit),
          (bytes) => _files.writeAtomic(dir, readCacheFile, bytes),
        );
      }, root: _root);
    } on ClientError catch (error) {
      if (const {
        'failed_precondition',
        'resource_exhausted',
        'data_loss',
        'unimplemented',
      }.contains(error.code)) {
        throw offlineStorageFailure(error);
      }
      rethrow;
    }
  }

  SessionCredentials _writeSession(_AuthRecord record, DeviceState expected) {
    final current = record.state;
    final session = current.session;
    if (blocked ||
        transientState != null ||
        current.authTransitionUnknown ||
        current.refreshSent ||
        session == null ||
        current.authGeneration != expected.authGeneration ||
        session.userId != expected.session?.userId ||
        session.sessionId != expected.session?.sessionId ||
        record.pendingDelete != null ||
        !DateTime.parse(session.refreshExpiresAt).isAfter(DateTime.now())) {
      throw const ClientError('unauthenticated');
    }
    return session;
  }

  @override
  Future<T> updateWriteQueue<T>(
    DeviceState expected,
    T Function(SessionCredentials, String, Uint8List?, void Function(Uint8List))
    update,
  ) => _lockedWriteQueue((dir) {
    final record = _loadRecord(dir);
    final session = _writeSession(record, expected);
    final name = writeJournalFile(session.userId);
    final epoch = record.writeEpoch ?? newDeviceRequestId();
    return update(
      session,
      epoch,
      _files.readBounded(dir, name, writeJournalByteLimit),
      (bytes) {
        if (record.writeEpoch == null) {
          _writeAuth(dir, record.state, epoch, null);
        }
        _files.writeAtomic(dir, name, bytes);
      },
    );
  });

  @override
  Future<void> checkWriteSession(
    DeviceState expected, [
    SessionCredentials? credentials,
  ]) => _lockedWriteQueue((dir) {
    final actual = _writeSession(_loadRecord(dir), expected);
    if (credentials != null && actual != credentials) {
      throw const ClientError('unauthenticated');
    }
  });

  Future<T> _lockedWriteQueue<T>(T Function(int) work) async {
    try {
      return await _files.locked(
        directory,
        (dir) async => work(dir),
        root: _root,
      );
    } on ClientError catch (error) {
      if (const {
            'resource_exhausted',
            'data_loss',
            'unimplemented',
          }.contains(error.code) ||
          (error.code == 'failed_precondition' && error.reason != 'clock')) {
        throw offlineStorageFailure(error);
      }
      rethrow;
    }
  }

  void _write(int dir, _AuthRecord record, DeviceState next, {String? purge}) {
    final current = record.state;
    var pendingDelete = record.pendingDelete;
    if (pendingDelete != null &&
        (next.session != null || (purge != null && purge != pendingDelete))) {
      _files.remove(dir, writeJournalFile(pendingDelete));
      pendingDelete = null;
    }
    if (next.session != null &&
        next.session!.userId != current.session?.userId) {
      _files.remove(dir, readCacheFile);
    }
    try {
      _writeAuth(dir, next, record.writeEpoch, purge ?? pendingDelete);
      finishRecovery(current);
      lastPersistentState = next;
    } on ClientError {
      uncertainWrite = next;
      if (consumedAttemptEmails.isNotEmpty) {
        try {
          recoveryWasApplied(_load(dir));
        } on ClientError catch (error) {
          if (error.code != 'failed_precondition' &&
              error.code != 'resource_exhausted') {
            rethrow;
          }
        }
      }
      rethrow;
    }
  }

  void _writeAuth(
    int dir,
    DeviceState state,
    String? epoch,
    String? pendingDelete,
  ) {
    final bytes = utf8.encode(
      jsonEncode({
        ...bundle(state),
        'writeEpoch': ?epoch,
        // Sign-in retries incomplete logout deletion before restoring durable access.
        'pendingWriteDeletion': ?pendingDelete,
      }),
    );
    if (bytes.length > devicePayloadLimit) {
      throw const ClientError('resource_exhausted');
    }
    _files.writeAtomic(dir, 'auth.json', bytes);
  }
}
