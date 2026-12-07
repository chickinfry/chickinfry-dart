import 'dart:convert';
import 'dart:js_interop';

import 'package:web/web.dart' as web;

import '../errors.dart';
import '../session.dart';
import 'persist.dart';
import 'store.dart';

const _safeIntegerLimit = 9007199254740991;

bool _safeIntegers(DeviceState state) => [
  state.generation,
  state.authGeneration,
  for (final attempt in state.attempts.values) attempt.startedAt,
].every((value) => value <= _safeIntegerLimit);

DeviceStore openDevice(DeviceScope scope, Persist? persist) {
  if (persist?.directory != null) {
    throw const ClientError('failed_precondition');
  }
  return WebDeviceStore(scope);
}

final class WebDeviceStore extends DeviceStore {
  WebDeviceStore(super.scope);
  final _rawValues = Expando<String>();

  @override
  String get coordinationKey => 'chickinfry:device:${jsonEncode(scope.owner)}';

  DeviceState _loadPersistent() {
    final String? value;
    try {
      value = web.window.localStorage.getItem(coordinationKey);
    } catch (_) {
      throw const ClientError('failed_precondition');
    }
    if (value == null) {
      final state = DeviceState();
      // Empty stored strings are corrupt, so '' represents a missing key.
      _rawValues[state] = '';
      if (transientState == null) lastPersistentState = state;
      return state;
    }
    try {
      if (utf8.encode(value).length > devicePayloadLimit) {
        throw const ClientError('data_loss');
      }
      final envelope = jsonDecode(value);
      if (envelope is! Map<String, Object?> || envelope['version'] is! int) {
        throw const ClientError('data_loss');
      }
      if ((envelope['version']! as int) > 1) {
        throw const ClientError('unimplemented');
      }
      final auth = envelope['auth'];
      if (envelope['version'] != 1 ||
          jsonEncode(envelope['owner']) != jsonEncode(scope.owner) ||
          auth is! Map<String, Object?> ||
          auth['session'] != null ||
          auth['refresh_sent'] != false ||
          auth['refresh_id'] != null ||
          auth['auth_transition_id'] != null ||
          auth['auth_transition_unknown'] != false) {
        throw const ClientError('data_loss');
      }
      final state = DeviceState.fromJson(auth);
      if (state.attempts.length > deviceAttemptLimit || !_safeIntegers(state)) {
        throw const ClientError('data_loss');
      }
      _rawValues[state] = value;
      if (transientState == null) lastPersistentState = state;
      return state;
    } on ClientError {
      rethrow;
    } catch (_) {
      throw const ClientError('data_loss');
    }
  }

  DeviceState? _publishedOverflow;

  @override
  Future<DeviceState> load() async {
    requireAvailable();
    if (transientState == null) return _loadPersistent();
    try {
      for (var conflicts = 0; conflicts <= deviceLocalRetryLimit; conflicts++) {
        final current = _loadPersistent();
        final overflow = _publishedOverflow;
        if (overflow != null &&
            identical(transientState, overflow) &&
            _rawValues[current] == _rawValues[lastPersistentState!] &&
            !overflow.attempts.values.any(
              (attempt) =>
                  attempt.expiredAt(DateTime.now().millisecondsSinceEpoch),
            )) {
          return overflow;
        }
        final recovered = reconcileRecovery(current, transientState!);
        if (transientState == null) return lastPersistentState = current;
        if (_commitPersistent(current, recovered)) {
          return transientState ?? lastPersistentState!;
        }
        if (transientState == null) return lastPersistentState!;
      }
    } on ClientError catch (error) {
      if (blocked ||
          (error.code != 'failed_precondition' &&
              error.code != 'resource_exhausted')) {
        rethrow;
      }
    }
    return transientState!;
  }

  @override
  Future<SessionCredentials?> read({bool requireKnown = false}) async {
    requireAvailable();
    if (transientState != null) {
      try {
        final current = _loadPersistent();
        if (recoveryReadInvalidated(current)) {
          if (requireKnown) throw const ClientError('unauthenticated');
          return null;
        }
      } on ClientError catch (error) {
        if (error.code != 'failed_precondition') rethrow;
      }
    }
    return super.read(requireKnown: requireKnown);
  }

  @override
  Future<bool> commitClear(DeviceState expected, DeviceState next) async {
    if (await commit(expected, next)) return true;
    // Expiry recovery may write while logout waits for the server.
    for (var conflicts = 0; conflicts < deviceLocalRetryLimit; conflicts++) {
      final current = await load();
      if (current.authGeneration != expected.authGeneration) return false;
      if (await commit(
        current,
        DeviceState(
          generation: current.generation + 1,
          authGeneration: next.authGeneration,
        ),
      )) {
        return true;
      }
    }
    return false;
  }

  @override
  Future<bool> commit(DeviceState expected, DeviceState next) async {
    requireAvailable();
    if (next.session != null ||
        next.refreshId != null ||
        next.authTransitionId != null ||
        next.refreshSent ||
        next.authTransitionUnknown) {
      throw const ClientError('unimplemented');
    }
    final memory = transientState;
    if (memory == null) return _commitPersistent(expected, next);
    if (memory.generation != expected.generation ||
        memory.authGeneration != expected.authGeneration ||
        jsonEncode(memory.toJson()) != jsonEncode(expected.toJson())) {
      return false;
    }
    if (next.generation != expected.generation + 1 ||
        next.authGeneration < expected.authGeneration) {
      throw const ClientError('internal');
    }
    final current = _loadPersistent();
    final recovered = reconcileRecovery(current, next);
    if (transientState == null) return false;
    return _commitPersistent(current, recovered);
  }

  bool _commitPersistent(DeviceState expected, DeviceState next) {
    final current = _loadPersistent();
    if (current.generation != expected.generation ||
        current.authGeneration != expected.authGeneration ||
        _rawValues[current] != _rawValues[expected]) {
      if (transientState != null) {
        reconcileRecovery(current, transientState!);
      }
      return false;
    }
    if (next.generation != current.generation + 1 ||
        next.authGeneration < current.authGeneration) {
      throw const ClientError('internal');
    }
    DeviceState? overflow;
    if (next.authGeneration > current.authGeneration &&
        next.attempts.length > deviceAttemptLimit) {
      final live = next.attempts.entries.where(
        (entry) =>
            !entry.value.expiredAt(DateTime.now().millisecondsSinceEpoch),
      );
      final durable = live.where(
        (entry) => current.attempts.containsKey(entry.key),
      );
      final additional = live.where(
        (entry) => !current.attempts.containsKey(entry.key),
      );
      final keep = [...durable, ...additional].take(deviceAttemptLimit);
      overflow = next;
      next = DeviceState(
        generation: next.generation,
        authGeneration: next.authGeneration,
        attempts: Map.fromEntries(keep),
      );
    }
    next = prepareWrite(next);
    if (!_safeIntegers(next)) {
      throw const ClientError('resource_exhausted');
    }
    final encoded = jsonEncode(bundle(next));
    try {
      // One write replaces the bundle; the generation check does not lock other tabs.
      web.window.localStorage.setItem(coordinationKey, encoded);
    } catch (error) {
      uncertainWrite = next;
      if (consumedAttemptEmails.isNotEmpty) {
        final base = lastPersistentState;
        try {
          recoveryWasApplied(_loadPersistent());
        } on ClientError catch (error) {
          if (error.code != 'failed_precondition' &&
              error.code != 'resource_exhausted') {
            rethrow;
          }
        } finally {
          lastPersistentState = base;
        }
      }
      if (error.isA<web.DOMException>() &&
          (error as web.DOMException).name == 'QuotaExceededError') {
        throw const ClientError('resource_exhausted');
      }
      throw const ClientError('failed_precondition');
    }
    finishRecovery(current);
    lastPersistentState = next;
    _publishedOverflow = null;
    if (overflow != null && overflow.attempts.length > next.attempts.length) {
      _publishedOverflow = transientState = overflow;
      transientBaseAuthGeneration = next.authGeneration;
    }
    _rawValues[next] = encoded;
    return true;
  }
}
