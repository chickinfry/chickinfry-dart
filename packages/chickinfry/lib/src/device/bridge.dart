import 'dart:math';

import '../browser_session.dart';
import '../errors.dart';
import '../http.dart';
import '../offline_read.dart';
import '../session.dart';
import 'open_stub.dart'
    if (dart.library.io) 'native.dart'
    if (dart.library.js_interop) 'web.dart'
    as platform;
import 'persist.dart';
import 'read_cache.dart';
import 'store.dart';
import 'write_queue.dart';

const _browser = bool.fromEnvironment('dart.library.js_interop');

final _authTransitions = <String, _AuthTransitions>{};

final class _AuthTransitions {
  _AuthTransitions(this.authGeneration);
  final int authGeneration;
  final live = <DeviceState>{};
  final emailGenerations = <String, int>{};
  String? markId;
  // A sibling rejection cannot undo an earlier uncertain account change.
  bool unresolved = false;

  void recordEmailClear(String email) {
    emailGenerations[email] = (emailGenerations[email] ?? 0) + 1;
  }
}

/// Creates a transport for one app, project, environment, and user at a time.
///
/// Give the transport to the generated `createClient` function. Omit [persist]
/// to use the platform's device storage or supply [Persist.disabled] to keep
/// authentication only in this transport. Close the transport when finished.
DeviceTransport createDeviceTransport({
  required String app,
  required String origin,
  required String project,
  required String environment,
  required String screen,
  Persist? persist,
  Duration timeout = const Duration(seconds: 30),
}) {
  final scope = DeviceScope(
    app: app,
    origin: origin,
    project: project,
    environment: environment,
    screen: screen,
  );
  final store = persist == Persist.disabled
      ? MemoryDeviceStore(scope)
      : platform.openDevice(scope, persist);
  return DeviceTransport(store, timeout: timeout);
}

HttpTransport deviceRealtimeTransport(DeviceTransport transport) =>
    transport._transport;

Future<(WriteQueueStore, DeviceState)> _writeScope(
  DeviceTransport transport,
) async {
  final target = transport._store;
  if (target is! WriteQueueStore) throw const ClientError('unimplemented');
  if (target.blocked) throw const ClientError('unauthenticated');
  final DeviceState current;
  try {
    current = await target.load();
  } on ClientError catch (error) {
    throw offlineStorageFailure(error);
  }
  if (current.session == null || target.transientState != null) {
    throw const ClientError('unauthenticated');
  }
  return (target as WriteQueueStore, current);
}

Future<WriteQueue> writeQueue(DeviceTransport transport) async {
  final (store, scope) = await _writeScope(transport);
  return WriteQueue(store, scope);
}

Future<void> replayWrites(
  DeviceTransport transport,
  void Function(WriteRequest, Object?) validate,
) async {
  final (store, scope) = await _writeScope(transport);
  await WriteQueue(store, scope).drain((request, payload) async {
    final OfflineWriteResponse reply;
    try {
      reply = await sendOfflineWrite(transport._transport, request, payload, (
        session,
      ) async {
        await store.checkWriteSession(scope, session);
        if (!request.validAt(DateTime.now().millisecondsSinceEpoch)) {
          throw const ClientError('offline_write_expired');
        }
      });
    } on ClientError catch (error) {
      if (const {
        'unavailable',
        'deadline_exceeded',
        'offline_write_expired',
      }.contains(error.code)) {
        return (kind: WriteOutcome.retry, status: null, code: null);
      }
      if (error.status != null) {
        return (
          kind: WriteOutcome.unknown,
          status: error.status,
          code: 'invalid_response',
        );
      }
      rethrow;
    }
    final (status: status, marked: marked, body: body) = reply;
    if (marked && body is Map<String, Object?> && body['key'] == request.key) {
      if (status == 200 &&
          body['outcome'] == 'committed' &&
          body['output'] is Map<String, Object?>) {
        await store.checkWriteSession(scope);
        try {
          validate(request, body['output']);
          return (kind: WriteOutcome.applied, status: null, code: null);
        } on ClientError {
          return (
            kind: WriteOutcome.unknown,
            status: status,
            code: 'invalid_response',
          );
        }
      }
      final code = body['error'];
      if (status >= 400 &&
          status <= 599 &&
          code is String &&
          writeErrorCode(code)) {
        final rejected = const {
          'not_started',
          'rolled_back',
        }.contains(body['outcome']);
        return (
          kind: rejected ? WriteOutcome.rejected : WriteOutcome.unknown,
          status: status,
          code: code,
        );
      }
    }
    if (!marked && status >= 500 && status <= 599) {
      return (kind: WriteOutcome.retry, status: null, code: null);
    }
    final code = body is Map<String, Object?> ? body['error'] : null;
    return (
      kind: WriteOutcome.unknown,
      status: status,
      code:
          status >= 400 &&
              status <= 599 &&
              code is String &&
              writeErrorCode(code)
          ? code
          : 'invalid_response',
    );
  });
}

/// An operation transport with a scoped device session.
final class DeviceTransport implements PublicTransport, OfflineReadTransport {
  DeviceTransport(this._store, {Duration timeout = const Duration(seconds: 30)})
    : _connection = HttpTransport(_store.origin, timeout: timeout) {
    _transport = _browser ? _connection : _connection.withSession(_store);
  }
  final DeviceStore _store;
  final HttpTransport _connection;
  late final HttpTransport _transport;
  void close() => _connection.close();
  HttpTransport withBearer(String token) => _connection.withBearer(token);

  @override
  Future<Object?> invoke(String operation, Map<String, Object?> input) =>
      _invoke(operation, input, publicOperation: false);

  @override
  Future<Object?> invokePublic(String operation, Map<String, Object?> input) =>
      _invoke(operation, input, publicOperation: true);

  @override
  Future<T> readOffline<T>(
    String operation,
    Map<String, Object?> input,
    OfflineReadDefinition definition,
    T Function(Object?, ReadMetadata) decode,
  ) async {
    if (definition.disabled) {
      return invokeWithoutCache(this, operation, input, definition, decode);
    }
    Future<Object?> send() =>
        _invoke(operation, input, publicOperation: definition.publicOperation);
    Future<T> online() async => decode(await send(), const ReadMetadata());

    final target = _store;
    if (target is! ReadCacheStore) return online();
    final DeviceState before;
    try {
      before = await target.load();
    } on ClientError catch (error) {
      if (target.blocked) rethrow;
      throw offlineStorageFailure(error);
    }
    final session = before.session;
    if (session == null ||
        target.transientState != null ||
        before.authTransitionUnknown ||
        before.refreshSent) {
      return online();
    }

    var fromCache = false;
    Object? wire;
    try {
      wire = await send();
    } on ClientError catch (error) {
      if (!httpConnectionLost(error)) rethrow;
      fromCache = true;
    }

    final key = readCacheKey(
      session.userId,
      operation,
      definition.revision,
      input,
    );
    return (target as ReadCacheStore).updateReadCache(
      before,
      (current, read, write) {
        ReadCache cache;
        ClientError? corruption;
        try {
          cache = ReadCache.load(read(), current);
        } on ClientError catch (error) {
          final failure = error.code == 'data_loss'
              ? offlineStorageFailure(error)
              : error;
          if (fromCache ||
              failure.code != 'offline_storage_error' ||
              failure.reason != 'corrupt') {
            rethrow;
          }
          corruption = failure;
          cache = ReadCache.load(null, current);
        }
        final now = DateTime.now().toUtc();
        final previous = cache.observedAt;
        cache.observedAt = max(previous, now.millisecondsSinceEpoch);
        final session = current.session!;
        final expiresAt = min(
          DateTime.parse(session.expiresAt).millisecondsSinceEpoch,
          DateTime.parse(session.refreshExpiresAt).millisecondsSinceEpoch,
        );
        final usable =
            now.millisecondsSinceEpoch >= previous &&
            expiresAt > cache.observedAt;
        if (fromCache) {
          if (cache.observedAt != previous) write(cache.encode());
          if (!usable) throw const ClientError('unauthenticated');
          return cache.read(key, decode);
        }
        final storedAt = usable ? now.toIso8601String() : null;
        final output = decode(wire, ReadMetadata(storedAt: storedAt));
        if (storedAt == null) {
          if (corruption != null) throw corruption;
          if (cache.observedAt != previous) write(cache.encode());
          return output;
        }
        cache.put(key, storedAt, wire, definition.fields);
        write(cache.encode(newest: key));
        if (corruption != null) throw corruption;
        return output;
      },
      withoutCache: () {
        if (fromCache) throw const ClientError('unauthenticated');
        return decode(wire, const ReadMetadata());
      },
    );
  }

  Future<void> _removeExpiredAfterRejection(DeviceState before, int now) async {
    var current = before;
    try {
      for (var conflicts = 0; conflicts <= deviceLocalRetryLimit; conflicts++) {
        if (!current.attempts.values.any((attempt) => attempt.expiredAt(now))) {
          return;
        }
        final saved = await _store.commit(
          current,
          DeviceState(
            generation: current.generation + 1,
            authGeneration: current.authGeneration,
            session: current.session,
            refreshSent: current.refreshSent,
            refreshId: current.refreshId,
            authTransitionUnknown: current.authTransitionUnknown,
            authTransitionId: current.authTransitionId,
            attempts: current.attempts,
          ),
        );
        if (saved) return;
        current = await _store.load();
      }
    } on ClientError {
      // The omitted target was already rejected without a request.
    }
  }

  Future<Object?> _invoke(
    String operation,
    Map<String, Object?> input, {
    required bool publicOperation,
  }) async {
    final store = _store;
    store.requireAvailable();
    final auth = const {
      'auth.signup',
      'auth.signin',
      'auth.signin_with_code',
      'auth.identity',
      'auth.verify_email',
      'auth.send_verification_email',
      'auth.logout',
    };
    if (!auth.contains(operation)) {
      return publicOperation
          ? _transport.invokePublic(operation, input)
          : _transport.invoke(operation, input);
    }
    final explicitAuthentication = const {
      'auth.signup',
      'auth.signin',
      'auth.signin_with_code',
      'auth.identity',
    }.contains(operation);
    DeviceState before;
    var baseKnown = true;
    try {
      before = await store.load();
    } on ClientError catch (error) {
      if (!_browser || store.blocked || error.code != 'failed_precondition') {
        rethrow;
      }
      // Browser credentials remain in cookies when local storage is blocked.
      before =
          store.transientState ?? store.lastPersistentState ?? DeviceState();
      baseKnown = store.lastPersistentState != null;
    }
    if (identical(before, store.transientState)) {
      baseKnown = store.transientBaseAuthGeneration != null;
    }
    if (!store.hasObservedPeerAuth(before)) {
      store.forgetObservedPeerAuth();
    }
    final started = DateTime.now().millisecondsSinceEpoch;
    final attempts = Map<String, DeviceAttempt>.from(before.attempts)
      ..removeWhere((_, value) => value.expiredAt(started));
    final screen = store.scope.screen;
    final saved = attempts.values
        .where((attempt) => attempt.validAt(started))
        .singleOrNull;
    var request = input;
    if (const {
      'auth.verify_email',
      'auth.send_verification_email',
    }.contains(operation)) {
      if (!input.containsKey('email') &&
          !input.containsKey('attempt') &&
          saved != null) {
        request = {...input, 'attempt': saved.id};
      }
      if (!request.containsKey('email') && !request.containsKey('attempt')) {
        if (baseKnown && attempts.length < before.attempts.length) {
          await _removeExpiredAfterRejection(before, started);
        }
        throw const ClientError('invalid_argument');
      }
      if ((request.containsKey('email') && request.containsKey('attempt')) ||
          (request['email'] ?? request['attempt']) is! String) {
        throw const ClientError('invalid_argument');
      }
    }
    if (operation == 'auth.logout') {
      final clearsCache = store is ReadCacheStore;
      ClientError? localFailure;
      if (clearsCache) {
        // Invalidate pending reads before waiting for the remote logout.
        try {
          await store.clear(before);
        } on ClientError catch (error) {
          localFailure = error;
        }
      }
      Object? result;
      try {
        if (_browser) {
          result = await _connection.invoke(operation, input);
        } else if (before.session != null) {
          result = await _connection
              .withBearer(before.session!.accessToken)
              .invoke(operation, input);
        }
      } finally {
        if (!clearsCache) await store.clear(before);
        if (localFailure != null) throw localFailure;
      }
      if (!_browser && before.session == null) {
        throw const ClientError('unauthenticated');
      }
      return result;
    }
    DeviceAttempt? consumed;
    String? consumedSlot;
    if (operation == 'auth.verify_email' && request['attempt'] is String) {
      for (final entry in before.attempts.entries) {
        if (entry.value.id == request['attempt']) {
          consumed = entry.value;
          consumedSlot = entry.key;
          break;
        }
      }
    }
    final email = request['email'] is String
        ? (request['email']! as String).trim().toLowerCase()
        : (consumed?.email ??
              (saved != null && request['attempt'] == saved.id
                  ? saved.email
                  : null));
    DeviceState? transition;
    _AuthTransitions? owned;
    final coordinationKey = store.coordinationKey;
    final mayIssueSession = const {
      'auth.signup',
      'auth.signin',
      'auth.signin_with_code',
      'auth.identity',
      'auth.verify_email',
    }.contains(operation);
    if (mayIssueSession &&
        (before.session != null || before.authTransitionUnknown)) {
      for (var conflicts = 0; ; conflicts++) {
        final active = _authTransitions[coordinationKey];
        final clearObserved =
            explicitAuthentication && store.hasObservedPeerAuth(before);
        final unowned =
            clearObserved ||
            (before.authTransitionUnknown &&
                (active == null ||
                    active.live.isEmpty ||
                    active.authGeneration != before.authGeneration ||
                    active.markId != before.authTransitionId));
        final marked = DeviceState(
          generation: before.generation + 1,
          authGeneration: before.authGeneration + (unowned ? 1 : 0),
          session: unowned ? null : before.session,
          refreshSent: !unowned && before.refreshSent,
          refreshId: !unowned ? before.refreshId : null,
          authTransitionUnknown: true,
          authTransitionId: newDeviceRequestId(),
          attempts: before.attempts,
        );
        try {
          if (await store.commit(before, marked)) {
            if (clearObserved) {
              store.authInvalidations++;
              store.finishRecovery(marked);
              store.forgetObservedPeerAuth();
            }
            owned =
                active != null && active.authGeneration == marked.authGeneration
                ? active
                : _AuthTransitions(marked.authGeneration);
            _authTransitions[coordinationKey] = owned;
            owned.markId = marked.authTransitionId;
            owned.live.add(marked);
            store.activeAuthTransitions.add(marked);
            transition = marked;
            before = marked;
            break;
          }
        } on ClientError {
          throw const ClientError('failed_precondition');
        }
        if (conflicts == deviceLocalRetryLimit) {
          throw const ClientError('failed_precondition');
        }
        before = await store.load();
        if (before.session == null && !before.authTransitionUnknown) break;
      }
    }
    final invalidations = store.authInvalidations;
    final emailGeneration = owned?.emailGenerations[email] ?? 0;
    var uncertain = true;
    try {
      Object? result;
      OperationError? rejection;
      try {
        // Device authentication can proceed independently of prior credentials.
        result = await _connection.invoke(operation, request);
      } on OperationError catch (error) {
        if (transition == null) rethrow;
        rejection = error;
        uncertain = false;
      }
      if (rejection == null && result is! Map<String, Object?>) {
        throw const ClientError('internal');
      }
      SessionCredentials? issued;
      BrowserSession? browserIssued;
      DeviceAttempt? pending;
      if (_browser &&
          mayIssueSession &&
          result is Map<String, Object?> &&
          result['accepted'] != true) {
        browserIssued = BrowserSession.fromJson(result);
        final confirmed = await BrowserAuth(_connection).session();
        if (browserIssued.id != confirmed.id ||
            browserIssued.sessionId != confirmed.sessionId) {
          throw const ClientError('failed_precondition');
        }
      } else if (!_browser &&
          result is Map<String, Object?> &&
          result.containsKey('access_token')) {
        try {
          issued = SessionCredentials.fromJson(result);
          DeviceState.fromJson(DeviceState(session: issued).toJson());
        } on ClientError {
          throw const ClientError('internal');
        }
      } else if (result is Map<String, Object?> &&
          operation == 'auth.signup' &&
          result['accepted'] == true &&
          result['attempt'] is String &&
          email != null) {
        try {
          pending = DeviceAttempt.fromJson({
            'id': result['attempt'],
            'email': email,
            'started_at': started,
            'screen': screen,
          });
        } on ClientError {
          throw const ClientError('internal');
        }
      }
      if (rejection == null &&
          mayIssueSession &&
          issued == null &&
          browserIssued == null &&
          pending == null) {
        throw const ClientError('internal');
      }
      final issuedSession = issued != null || browserIssued != null;
      if (!issuedSession) uncertain = false;
      var current =
          rejection != null && owned?.markId != before.authTransitionId
          ? await store.load()
          : before;
      for (
        var conflicts = 0;
        conflicts <= deviceLocalRetryLimit + 1;
        conflicts++
      ) {
        final attempts = {...current.attempts}
          ..removeWhere(
            (_, value) =>
                value.expiredAt(DateTime.now().millisecondsSinceEpoch),
          );
        final referenced = consumed;
        final stillPresent =
            referenced == null ||
            current.attempts.values.any((value) => value.id == referenced.id);
        final originalScreen = referenced?.screen ?? consumedSlot;
        final replacement = current.attempts[originalScreen];
        final sameEmailReplacement =
            referenced != null && replacement?.email == email;
        final differentEmailReplacement =
            replacement != null &&
            replacement.id != before.attempts[originalScreen]?.id &&
            replacement.email != email;
        final late =
            store.authInvalidations != invalidations ||
            current.authGeneration != before.authGeneration ||
            differentEmailReplacement ||
            (!stillPresent && !sameEmailReplacement);
        final peerMark =
            transition != null &&
            current.authTransitionUnknown &&
            current.authTransitionId != owned!.markId;
        final keepMark = transition == null || peerMark
            ? current.authTransitionUnknown
            : owned!.unresolved || owned.live.length > 1;
        DeviceState? next;
        if (late) {
          if (issuedSession && referenced != null) {
            final knownAttempts = before.attempts.values
                .where((attempt) => attempt.email == referenced.email)
                .map((attempt) => attempt.id)
                .toSet();
            attempts.removeWhere(
              (_, value) => knownAttempts.contains(value.id),
            );
          }
          if (attempts.length == current.attempts.length &&
              current.authTransitionUnknown == keepMark) {
            break;
          }
          next = DeviceState(
            generation: current.generation + 1,
            authGeneration: current.authGeneration,
            session: current.session,
            refreshSent: current.refreshSent,
            refreshId: current.refreshId,
            authTransitionUnknown: keepMark,
            authTransitionId: keepMark ? current.authTransitionId : null,
            attempts: attempts,
          );
        } else if (issuedSession) {
          attempts.removeWhere(
            (_, value) =>
                value.email == email || value.id == request['attempt'],
          );
          next = DeviceState(
            generation: current.generation + 1,
            authGeneration:
                current.authGeneration +
                (browserIssued != null ||
                        current.session?.sessionId != issued!.sessionId ||
                        current.session?.userId != issued.userId
                    ? 1
                    : 0),
            session: issued,
            authTransitionUnknown: peerMark,
            authTransitionId: peerMark ? current.authTransitionId : null,
            attempts: attempts,
          );
        } else if (pending != null &&
            (owned?.emailGenerations[email] ?? 0) == emailGeneration) {
          final previous = attempts[screen];
          if (previous != null && previous.id != pending.id) {
            attempts.remove(screen);
            addDeviceAttempt(
              attempts,
              previous.id,
              DeviceAttempt(
                previous.id,
                previous.email,
                previous.startedAt,
                screen: previous.screen ?? screen,
              ),
            );
          }
          addDeviceAttempt(attempts, screen, pending);
          next = DeviceState(
            generation: current.generation + 1,
            authGeneration: current.authGeneration,
            session: current.session,
            refreshSent: current.refreshSent,
            refreshId: current.refreshId,
            authTransitionUnknown: keepMark,
            authTransitionId: keepMark ? current.authTransitionId : null,
            attempts: attempts,
          );
        } else if (attempts.length != current.attempts.length ||
            (transition != null && current.authTransitionUnknown != keepMark)) {
          next = DeviceState(
            generation: current.generation + 1,
            authGeneration: current.authGeneration,
            session: current.session,
            refreshSent: current.refreshSent,
            refreshId: current.refreshId,
            authTransitionUnknown: keepMark,
            authTransitionId: keepMark ? current.authTransitionId : null,
            attempts: attempts,
          );
        }
        if (next == null) break;
        if (conflicts == deviceLocalRetryLimit + 1) {
          if (rejection != null) {
            throw ClientError('failed_precondition', operationError: rejection);
          }
          if (baseKnown && store.transientState == null) {
            store.lastPersistentState = current;
            store.transientBaseAuthGeneration = current.authGeneration;
          }
          store.transientState = next;
          if (issuedSession && !late && email != null) {
            store.recordAttemptConsumption(email, next);
            owned?.recordEmailClear(email);
          }
          break;
        }
        final saved = rejection == null
            ? await store.commitAfterSuccess(
                current,
                next,
                baseKnown: baseKnown,
                consumedEmail: issuedSession && !late ? email : null,
              )
            : await store.commit(current, next);
        if (saved) {
          if (issuedSession && !late && email != null) {
            owned?.recordEmailClear(email);
          }
          if (issuedSession && store.transientState == null) uncertain = false;
          break;
        }
        current = await store.load();
        if (!baseKnown && !identical(current, store.transientState)) break;
      }
      if (rejection != null) throw rejection;
      return result;
    } finally {
      if (transition != null && owned != null) {
        store.activeAuthTransitions.remove(transition);
        owned.live.remove(transition);
        if (uncertain) owned.unresolved = true;
        if (owned.live.isEmpty &&
            identical(_authTransitions[coordinationKey], owned)) {
          _authTransitions.remove(coordinationKey);
        }
      }
    }
  }
}

extension DeviceTransportTesting on DeviceTransport {
  DeviceStore get store => _store;
}
