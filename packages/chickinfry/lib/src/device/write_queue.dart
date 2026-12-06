import 'dart:convert';
import 'dart:math';
import 'dart:typed_data';

import '../errors.dart';
import '../offline_read.dart';
import '../session.dart';
import 'store.dart';

const offlineWriteMediaType =
    'application/vnd.chickinfry.offline-write.v1+json';
const writeJournalByteLimit = 16 << 20;
const writeRequestByteLimit = 4 << 20;
const writeReplayPeriod = Duration(days: 7);
// Covers attempt counter growth, the outcome name, status, and a 96-byte code.
const _settlementBytesPerPending = 144;
final _operation = RegExp(r'^[a-z][a-z0-9_]*\.[a-z][a-z0-9_]*$');
final _revision = RegExp(r'^[0-9a-f]{64}$');
final _key = RegExp(
  r'^[0-9a-f]{8}-[0-9a-f]{4}-7[0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
);
final _code = RegExp(r'^[a-z_]{1,96}$');
final _random = Random.secure();

bool writeErrorCode(String value) => _code.hasMatch(value);

String writeJournalFile(String userId) => '${userId.toLowerCase()}.writes';

abstract interface class WriteQueueStore {
  Future<T> updateWriteQueue<T>(
    DeviceState expected,
    T Function(SessionCredentials, String, Uint8List?, void Function(Uint8List))
    update,
  );
  Future<void> checkWriteSession(
    DeviceState expected, [
    SessionCredentials? credentials,
  ]);
}

enum WriteOutcome { pending, applied, rejected, unknown, expired, retry }

typedef WriteReply = ({WriteOutcome kind, int? status, String? code});
typedef WriteAcceptanceUncertain = ({String key, ClientError error});
typedef WriteReceipt = ({
  String operation,
  String revision,
  String key,
  String userId,
  int acceptedAt,
  WriteReply outcome,
});

final class WriteRequest {
  const WriteRequest(
    this.operation,
    this.revision,
    this.key,
    this.userId,
    this.acceptedAt,
    this.body,
  );

  final String operation;
  final String revision;
  final String key;
  final String userId;
  final int acceptedAt;
  final String body;

  bool validAt(int now) =>
      now >= acceptedAt && now - acceptedAt < writeReplayPeriod.inMilliseconds;

  Uint8List payload() {
    final header = jsonEncode({
      'key': key,
      'userId': userId,
      'revision': revision,
    });
    final payload = utf8.encode(
      '${header.substring(0, header.length - 1)},"input":$body}',
    );
    if (payload.length > writeRequestByteLimit) {
      throw const ClientError('resource_exhausted');
    }
    return payload;
  }
}

typedef _Change<T> = (T, bool) Function(_Journal, int);

final class WriteQueue {
  WriteQueue(this._store, this._session);

  final WriteQueueStore _store;
  final DeviceState _session;

  Future<T> _change<T>(_Change<T> change, {bool accepting = false}) =>
      _store.updateWriteQueue(_session, (session, epoch, bytes, save) {
        final now = DateTime.now().millisecondsSinceEpoch;
        final journal = _Journal.load(bytes, session.userId, epoch);
        final (result, changed) = change(journal, now);
        if (changed) save(journal.encode(accepting: accepting));
        return result;
      });

  /// If durability is uncertain, recover the original key from the storage
  /// error's [WriteAcceptanceUncertain] cause before considering a new write.
  Future<String> accept(
    String operation,
    String revision,
    Map<String, Object?> input,
  ) async {
    if (!_validOperation(operation) || !_revision.hasMatch(revision)) {
      throw const ClientError('invalid_argument');
    }
    final String body;
    try {
      body = jsonEncode(input);
    } on JsonUnsupportedObjectError {
      throw const ClientError('invalid_argument');
    }
    final user = _session.session!.userId;
    // Preflight the complete wire size before entering the storage boundary.
    WriteRequest(operation, revision, '0' * 36, user, 0, body).payload();
    late final String key;
    try {
      return await _change((journal, now) {
        journal.observe(now);
        key = _createKey(now);
        final request = WriteRequest(
          operation,
          revision,
          key,
          journal.userId,
          now,
          body,
        );
        journal.entries.add(_Entry(request));
        return (key, true);
      }, accepting: true);
    } on ClientError catch (error, stack) {
      if (error.cause
          case ClientError(cause: final StorageRenameSyncFailure failure)
          when failure.destination == writeJournalFile(user)) {
        final WriteAcceptanceUncertain cause = (key: key, error: failure.error);
        Error.throwWithStackTrace(
          ClientError(error.code, reason: error.reason, cause: cause),
          stack,
        );
      }
      rethrow;
    }
  }

  Future<List<WriteReceipt>> results() => _change(
    (journal, _) => (
      List.unmodifiable(
        journal.entries.map(
          (entry) => (
            operation: entry.request.operation,
            revision: entry.request.revision,
            key: entry.request.key,
            userId: entry.request.userId,
            acceptedAt: entry.request.acceptedAt,
            outcome: entry.outcome,
          ),
        ),
      ),
      false,
    ),
  );

  Future<void> drain(
    Future<WriteReply> Function(WriteRequest, Uint8List) send,
  ) async {
    while (true) {
      final next = await _change((journal, now) {
        journal.observe(now);
        var expired = false;
        _Entry? first;
        for (final entry in journal.entries) {
          if (entry.outcome.kind == WriteOutcome.applied) continue;
          first ??= entry;
          if (entry.outcome.kind == WriteOutcome.pending &&
              !entry.request.validAt(now)) {
            entry.outcome = (
              kind: entry.attempts == 0
                  ? WriteOutcome.expired
                  : WriteOutcome.unknown,
              status: null,
              code: 'offline_write_expired',
            );
            expired = true;
          }
        }
        if (first == null || first.outcome.kind != WriteOutcome.pending) {
          return (null, expired);
        }
        if (first.attempts == 0x1fffffffffffff) {
          throw offlineStorageFailure(const ClientError('data_loss'));
        }
        first.attempts++;
        return (first, true);
      });
      if (next == null) return;
      final reply = await send(next.request, next.request.payload());
      if (reply.kind == WriteOutcome.retry) return;
      final more = await _change((journal, _) {
        final entry = journal.entries.firstWhere(
          (value) => value.request.key == next.request.key,
        );
        final canSettle = reply.kind == WriteOutcome.applied
            ? entry.outcome.kind == WriteOutcome.pending ||
                  entry.outcome.kind == WriteOutcome.unknown
            : entry.attempts == next.attempts &&
                  entry.outcome.kind == WriteOutcome.pending;
        if (!canSettle) {
          return (false, false);
        }
        entry.outcome =
            reply.kind == WriteOutcome.rejected && entry.attempts > 1
            ? (
                kind: WriteOutcome.unknown,
                status: reply.status,
                code: reply.code,
              )
            : reply;
        return (reply.kind == WriteOutcome.applied, true);
      });
      if (!more) return;
    }
  }
}

bool _validOperation(String value) =>
    _operation.hasMatch(value) && !value.startsWith('auth.');

String _createKey(int now) {
  if (now < 0 || now > 0xffffffffffff) {
    throw const ClientError('failed_precondition');
  }
  final bytes = Uint8List(16);
  for (var i = 0; i < 6; i++) {
    bytes[i] = (now ~/ (1 << (8 * (5 - i)))) & 0xff;
  }
  for (var i = 6; i < 16; i++) {
    bytes[i] = _random.nextInt(256);
  }
  bytes[6] = (bytes[6] & 0x0f) | 0x70;
  bytes[8] = (bytes[8] & 0x3f) | 0x80;
  final hex = bytes
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
  return '${hex.substring(0, 8)}-${hex.substring(8, 12)}-${hex.substring(12, 16)}-${hex.substring(16, 20)}-${hex.substring(20)}';
}

const _pending = (
  kind: WriteOutcome.pending,
  status: null as int?,
  code: null as String?,
);

final class _Entry {
  _Entry(this.request, {this.attempts = 0, this.outcome = _pending});

  final WriteRequest request;
  int attempts;
  WriteReply outcome;

  Map<String, Object?> toJson() => {
    'operation': request.operation,
    'revision': request.revision,
    'key': request.key,
    'acceptedAt': request.acceptedAt,
    if (outcome.kind != WriteOutcome.applied) 'body': request.body,
    'attempts': attempts,
    'outcome': outcome.kind.name,
    if (outcome.status != null) 'status': outcome.status,
    if (outcome.code != null) 'code': outcome.code,
  };

  factory _Entry.fromJson(Object? value, String userId) {
    if (value case {
      'operation': final String operation,
      'revision': final String revision,
      'key': final String key,
      'acceptedAt': final int acceptedAt,
      'attempts': final int attempts,
      'outcome': final String name,
    }) {
      final kind = WriteOutcome.values.byName(name);
      final body = value['body'];
      final status = value['status'] as int?;
      final code = value['code'] as String?;
      final validStatus =
          status != null &&
          status >= 400 &&
          status <= 599 &&
          code != null &&
          writeErrorCode(code);
      final invalidResponse =
          status != null &&
          status >= 100 &&
          status <= 999 &&
          code == 'invalid_response';
      final validOutcome = switch (kind) {
        WriteOutcome.pending => status == null && code == null,
        WriteOutcome.applied => attempts > 0 && status == null && code == null,
        WriteOutcome.rejected => attempts == 1 && validStatus,
        WriteOutcome.unknown =>
          attempts > 0 &&
              (validStatus ||
                  invalidResponse ||
                  (status == null && code == 'offline_write_expired')),
        WriteOutcome.expired =>
          attempts == 0 && status == null && code == 'offline_write_expired',
        WriteOutcome.retry => false,
      };
      if (_validOperation(operation) &&
          _revision.hasMatch(revision) &&
          _key.hasMatch(key) &&
          acceptedAt ==
              int.parse(key.substring(0, 13).replaceAll('-', ''), radix: 16) &&
          attempts >= 0 &&
          attempts <= 0x1fffffffffffff &&
          validOutcome &&
          (kind == WriteOutcome.applied
              ? body == null
              : body is String &&
                    utf8.encode(body).length <= writeRequestByteLimit &&
                    jsonDecode(body) is Map<String, Object?>)) {
        return _Entry(
          WriteRequest(
            operation,
            revision,
            key,
            userId,
            acceptedAt,
            body as String? ?? '',
          ),
          attempts: attempts,
          outcome: (kind: kind, status: status, code: code),
        );
      }
    }
    throw const FormatException('Invalid write entry.');
  }
}

final class _Journal {
  _Journal(this.userId, this.epoch, [this.observedAt = 0]);

  final String userId;
  final String epoch;
  int observedAt;
  final entries = <_Entry>[];

  factory _Journal.load(Uint8List? bytes, String userId, String epoch) {
    if (bytes == null) return _Journal(userId, epoch);
    try {
      final Object? value = jsonDecode(utf8.decode(bytes));
      if (value case {'version': final int version}) {
        if (version != 1) {
          throw offlineStorageFailure(const ClientError('unimplemented'));
        }
      }
      if (value
          case {
            'version': 1,
            'userId': final String owner,
            'epoch': final String storedEpoch,
            'observedAt': final int observedAt,
            'entries': final List<Object?> entries,
          }
          when owner == userId && storedEpoch == epoch && observedAt >= 0) {
        final result = _Journal(userId, epoch, observedAt);
        final keys = <String>{};
        var previous = 0;
        for (final value in entries) {
          final entry = _Entry.fromJson(value, userId);
          final request = entry.request;
          if (!keys.add(request.key) ||
              request.acceptedAt < previous ||
              request.acceptedAt > observedAt) {
            throw const FormatException('Invalid write order.');
          }
          previous = request.acceptedAt;
          result.entries.add(entry);
        }
        return result;
      }
    } on ClientError {
      rethrow;
    } on FormatException {
      // A damaged journal may still contain accepted writes.
    } on TypeError {
      // A malformed outcome cannot be used to infer execution.
    } on ArgumentError {
      // Unknown outcome names are invalid in the current journal version.
    }
    throw offlineStorageFailure(const ClientError('data_loss'));
  }

  void observe(int now) {
    if (now < observedAt) {
      throw const ClientError('failed_precondition', reason: 'clock');
    }
    observedAt = now;
  }

  Uint8List encode({required bool accepting}) {
    final bytes = utf8.encode(
      jsonEncode({
        'version': 1,
        'userId': userId,
        'epoch': epoch,
        'observedAt': observedAt,
        'entries': entries.map((entry) => entry.toJson()).toList(),
      }),
    );
    // Leave room for the journal clock to grow too.
    final reserved = accepting
        ? 16 +
              _settlementBytesPerPending *
                  entries
                      .where(
                        (entry) => entry.outcome.kind == WriteOutcome.pending,
                      )
                      .length
        : 0;
    if (bytes.length + reserved > writeJournalByteLimit) {
      throw offlineStorageFailure(const ClientError('resource_exhausted'));
    }
    return bytes;
  }
}
