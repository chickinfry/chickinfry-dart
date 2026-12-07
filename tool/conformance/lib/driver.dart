// The internal driver consumes opt-in hooks without adding a public testing API.
// ignore_for_file: implementation_imports

import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chickinfry/chickinfry.dart';
import 'package:chickinfry/src/device/bridge.dart';
import 'package:chickinfry/src/device/native.dart';
import 'package:chickinfry/src/device/store.dart';
import 'package:chickinfry/src/origin.dart';
import 'package:chickinfry/src/testing/conformance.dart';
import 'package:chickinfry/src/testing/session_store.dart';

import 'bridge.dart';
import 'credentials.dart';
import 'observations.dart';
import 'protocol.dart';
import 'realtime_trial.dart';

const driverVersion = '1.0.0';

final class Store {
  Store(this.record, this.store);
  final Record record;
  final RecordingSessionStore store;
}

final class Client {
  Client(
    this.withBearer,
    this.bridge,
    this.fixture,
    this.hasSession, {
    this.signupStore,
  });
  final HttpTransport Function(String) withBearer;
  final Bridge bridge;
  final String fixture;
  final bool hasSession;
  final NativeDeviceStore? signupStore;
}

final class SdkFailure implements Exception {
  SdkFailure(this.payload);
  final Map<String, Object?> payload;
}

final class Driver {
  Driver(this.credentials, this.request);
  final Credentials credentials;
  final Future<Map<String, Object?>> Function(
    String command,
    Map<String, Object?> args,
  )
  request;
  final stores = <String, Store>{};
  final deviceStores = <String, MemoryDeviceStore>{};
  final clients = <String, Client>{};
  final ownedTransports = <void Function()>[];
  final barriers = <Barrier>[];
  final flights = Map<Object, String>.identity();
  final calls = <String, (ConformanceCall, Observation)>{};
  final deadlines = <String, int>{};
  final elapsed = Stopwatch()..start();
  int _protocol = 1;
  final _realtimeClients = <String, (String, RealtimeClient Function())>{};
  RealtimeTrial? _realtime;
  String? runId;
  String? caseId;
  int? caseDeadline;
  Duration? remaining(String id) {
    final deadline = deadlines[id];
    return deadline == null
        ? null
        : Duration(milliseconds: deadline - elapsed.elapsedMilliseconds);
  }

  final capabilities = [
    'client.create',
    'client.copy',
    'client.call',
    'session.store',
    if (conformanceEnabled) ...['barrier', 'session.trace'],
    if (conformanceEnabled && provenSdk(Platform.version)) 'client.transport',
  ];

  T lookup<T>(Map<String, T> values, String ref) {
    final value = values[ref];
    if (value == null) throw const DriverError('invalid_reference');
    return value;
  }

  Future<Map<String, Object?>> handle(
    String id,
    String command,
    Map<String, Object?> args,
  ) async {
    if (command == 'handshake') return handshake(args);
    if (runId == null) violation();
    const common = {'caseId', 'timeoutMs'};
    switch (command) {
      case 'realtime.start':
        fields(args, {
          ...common,
          'clientRef',
          'channel',
          'onGap',
          'eventHandler',
          'transport',
        });
        break;
      case 'realtime.observe':
        fields(args, {...common, 'point', 'observation'});
        break;
      case 'realtime.release':
        fields(args, {...common, 'point'});
        break;
      case 'realtime.unsubscribe':
      case 'realtime.cancel':
      case 'realtime.second-consumer':
      case 'realtime.hold-dispatch':
      case 'realtime.release-dispatch':
        fields(args, common);
        break;
      case 'session.store.create':
        fields(
          args,
          {...common, 'storeRef', 'origin'},
          {'recordRef', 'accessRef', 'refreshRef'},
        );
        break;
      case 'session.store.write':
        fields(args, {
          ...common,
          'storeRef',
          'recordRef',
          'accessRef',
          'refreshRef',
        });
        break;
      case 'session.store.read':
        fields(args, {...common, 'storeRef', 'includeTrace'});
        break;
      case 'client.create':
        fields(
          args,
          {...common, 'clientRef', 'fixture', 'origin', 'requestTimeoutMs'},
          {
            'storeRef',
            'bearerRef',
            'deviceDir',
            if (_protocol == 2) 'transport',
          },
        );
        break;
      case 'signup.store.read':
      case 'signup.store.expire':
        fields(args, {...common, 'clientRef'});
        break;
      case 'client.copy':
        fields(args, {...common, 'sourceClientRef', 'clientRef', 'bearerRef'});
        break;
      case 'client.call':
        fields(
          args,
          {...common, 'clientRef', 'operation', 'input'},
          {'inputRefs', 'outputRefs'},
        );
        break;
      case 'barrier.arm':
        fields(args, {...common, 'barrierRef', 'point', 'participants'});
        break;
      case 'client.observe':
        fields(args, {...common, 'callId', 'afterSequence'});
        break;
    }
    final currentCase = identifier(args, 'caseId');
    if (caseId != null && caseId != currentCase) violation();
    caseId = currentCase;
    final requestedDeadline =
        elapsed.elapsedMilliseconds + positive(args, 'timeoutMs');
    caseDeadline ??= requestedDeadline;
    deadlines[id] = requestedDeadline < caseDeadline!
        ? requestedDeadline
        : caseDeadline!;
    if (remaining(id)!.inMilliseconds <= 0) {
      throw const DriverError('deadline_exceeded');
    }
    if (command.startsWith('realtime.')) {
      if (_protocol != 2) unimplemented();
      if (command == 'realtime.start') {
        if (_realtime != null) invalidArgs();
        final ref = identifier(args, 'clientRef');
        final (origin, client) = lookup(_realtimeClients, ref);
        final trial = RealtimeTrial();
        trial.start(args, client(), lookup(clients, ref).bridge, origin);
        _realtime = trial;
        return {'accepted': true};
      }
      return (await _realtime?.command(command, args)) ?? invalidArgs();
    }
    switch (command) {
      case 'session.store.create':
        final ref = identifier(args, 'storeRef');
        if (stores.containsKey(ref) || deviceStores.containsKey(ref))
          violation();
        final origin = string(args, 'origin');
        final present = [
          'recordRef',
          'accessRef',
          'refreshRef',
        ].where(args.containsKey).length;
        if (present != 0 && present != 3) invalidArgs();
        if (currentCase == 'C-12') {
          if (present != 0) invalidArgs();
          deviceStores[ref] = MemoryDeviceStore(
            DeviceScope(
              app: 'conformance',
              origin: origin,
              project: runId!,
              environment: 'test',
              screen: ref,
            ),
          );
          return {'storeRef': ref, 'revision': 0};
        }
        final initial = present == 0
            ? null
            : credentials.record(
                origin,
                identifier(args, 'recordRef'),
                identifier(args, 'accessRef'),
                identifier(args, 'refreshRef'),
              );
        final record = Record(initial);
        stores[ref] = Store(
          record,
          RecordingSessionStore(
            TestSessionStore(origin, '$runId:$caseId:$ref', record),
          ),
        );
        return {'storeRef': ref, 'revision': record.revision};
      case 'session.store.write':
        final store = lookup(stores, identifier(args, 'storeRef'));
        final accessRef = identifier(args, 'accessRef');
        final refreshRef = identifier(args, 'refreshRef');
        final value = credentials.record(
          store.store.origin,
          identifier(args, 'recordRef'),
          accessRef,
          refreshRef,
        );
        final write = store.store.write(value);
        final revision = store.record.revision;
        await write;
        return {
          'revision': revision,
          'accessRef': accessRef,
          'refreshRef': refreshRef,
        };
      case 'session.store.read':
        if (args['includeTrace'] is! bool) invalidArgs();
        if (args['includeTrace'] == true && !conformanceEnabled) {
          unimplemented();
        }
        final ref = identifier(args, 'storeRef');
        final device = deviceStores[ref];
        if (device != null) {
          if (args['includeTrace'] == true) unimplemented();
          final state = await device.load();
          final value = state.session;
          return {
            'present': value != null,
            'revision': state.generation,
            'accessRef': value == null
                ? null
                : credentials.reference(value.accessToken),
            'refreshRef': value == null
                ? null
                : credentials.reference(value.refreshToken),
          };
        }
        final store = lookup(stores, ref);
        final snapshot = store.record.snapshot;
        final value = snapshot.value;
        final trace = <Map<String, Object?>>[];
        if (args['includeTrace'] == true) {
          for (final attempt in store.store.clearAttempts) {
            final access = credentials.reference(attempt.expected.accessToken);
            final refresh = credentials.reference(
              attempt.expected.refreshToken,
            );
            if (attempt.callId == null ||
                attempt.removed == null ||
                access == null ||
                refresh == null) {
              unimplemented();
            }
            trace.add({
              'callId': attempt.callId,
              'expectedAccessRef': access,
              'expectedRefreshRef': refresh,
              'removed': attempt.removed,
            });
          }
        }
        return {
          'present': value != null,
          'revision': snapshot.revision,
          'accessRef': value == null
              ? null
              : credentials.reference(value.accessToken),
          'refreshRef': value == null
              ? null
              : credentials.reference(value.refreshToken),
          if (args['includeTrace'] == true) 'clearAttempts': trace,
        };
      case 'signup.store.read':
      case 'signup.store.expire':
        final client = lookup(clients, identifier(args, 'clientRef'));
        final store = client.signupStore ?? invalidArgs();
        if (currentCase != 'C-11') invalidArgs();
        final count = (await store.load()).attempts.length;
        if (command == 'signup.store.expire') {
          if (count != 1) invalidArgs();
          final fixture = File('${store.directory}/auth.json');
          final envelope = object(jsonDecode(await fixture.readAsString()));
          final auth = object(envelope['auth']);
          final attempts = object(auth['attempts']);
          final entry = object(attempts.values.single);
          entry['started_at'] =
              (entry['started_at']! as int) -
              const Duration(hours: 24).inMilliseconds;
          await fixture.writeAsString(jsonEncode(envelope));
        }
        return {'attempts': count};
      case 'client.create':
        if (args.containsKey('storeRef') && args.containsKey('bearerRef')) {
          invalidArgs();
        }
        final ref = identifier(args, 'clientRef');
        if (clients.containsKey(ref)) violation();
        final fixture = string(args, 'fixture');
        final origin = string(args, 'origin');
        if (_protocol == 2 &&
            (fixture != 'plain' || args['transport'] != 'plain')) {
          invalidArgs();
        }
        final timeout = positive(args, 'requestTimeoutMs');
        final storeRef = args.containsKey('storeRef')
            ? identifier(args, 'storeRef')
            : null;
        NativeDeviceStore? signupStore;
        if (args.containsKey('deviceDir')) {
          final directory = string(args, 'deviceDir');
          if (currentCase != 'C-11' ||
              fixture != 'requiredAuth' ||
              directory != '${Directory.current.path}/signup-device' ||
              storeRef != null ||
              args.containsKey('bearerRef')) {
            invalidArgs();
          }
          signupStore = NativeDeviceStore(
            DeviceScope(
              app: 'conformance',
              origin: origin,
              project: 'conformance',
              environment: 'default',
              screen: 'signup',
            ),
            directory: directory,
          );
        }
        final device =
            signupStore ??
            (fixture == 'emptySession'
                ? lookup<DeviceStore>(deviceStores, storeRef ?? invalidArgs())
                : null);
        final store = storeRef != null && device == null
            ? lookup(stores, storeRef).store
            : null;
        final bearer = args.containsKey('bearerRef')
            ? credentials.value(identifier(args, 'bearerRef'))
            : null;
        final (call, observation) = observationFor(id, 'constructor');
        try {
          final client = withConformanceCall(call, () {
            if (device != null) {
              if (normalizeOrigin(origin) != device.origin) {
                throw const ClientError('failed_precondition');
              }
              final (transport, bridge) = createBridge(
                () => DeviceTransport(
                  device,
                  timeout: Duration(milliseconds: timeout),
                ),
                fixture: fixture,
              );
              ownedTransports.add(transport.close);
              return Client(
                transport.withBearer,
                bridge,
                fixture,
                true,
                signupStore: signupStore,
              );
            }
            final (transport, bridge) = createBridge(
              () {
                final base = HttpTransport(
                  origin,
                  timeout: Duration(milliseconds: timeout),
                );
                ownedTransports.add(base.close);
                return store != null
                    ? base.withSession(store)
                    : bearer != null
                    ? base.withBearer(bearer)
                    : base;
              },
              fixture: fixture,
              realtime: _protocol == 2
                  ? (makeClient) => _realtimeClients[ref] = (origin, makeClient)
                  : null,
            );
            return Client(transport.withBearer, bridge, fixture, store != null);
          });
          if (call.instrumentationFailed) {
            throw const DriverError('driver_failed');
          }
          clients[ref] = client;
          return {
            'clientRef': ref,
            'constructorNetworkRequests': observation.constructorRequests,
          };
        } on DriverError {
          rethrow;
        } catch (error) {
          if (call.instrumentationFailed) {
            throw const DriverError('driver_failed');
          }
          throw SdkFailure(
            observation.sdkError(error, call, credentials, construction: true),
          );
        }
      case 'client.copy':
        final source = lookup(clients, identifier(args, 'sourceClientRef'));
        final ref = identifier(args, 'clientRef');
        if (clients.containsKey(ref)) violation();
        final token = credentials.value(identifier(args, 'bearerRef'));
        final (call, observation) = observationFor(id, 'copy');
        try {
          final (transport, bridge) = createBridge(
            () => source.withBearer(token),
            fixture: source.fixture,
          );
          clients[ref] = Client(
            transport.withBearer,
            bridge,
            source.fixture,
            false,
          );
          return {'clientRef': ref};
        } catch (error) {
          throw SdkFailure(observation.sdkError(error, call, credentials));
        }
      case 'client.call':
        final client = lookup(clients, identifier(args, 'clientRef'));
        final operation = string(args, 'operation');
        final input = Map<String, Object?>.of(object(args['input']));
        final inputs = args.containsKey('inputRefs')
            ? object(args['inputRefs'])
            : <String, Object?>{};
        final outputs = args.containsKey('outputRefs')
            ? object(args['outputRefs'])
            : <String, Object?>{};
        final newRefs = <String>{};
        for (final entry in inputs.entries) {
          if (input.containsKey(entry.key) || entry.value is! String) {
            invalidArgs();
          }
          input[entry.key] = credentials.value(identifier(inputs, entry.key));
        }
        for (final entry in outputs.entries) {
          final ref = identifier(outputs, entry.key);
          if (credentials.contains(ref) || !newRefs.add(ref)) violation();
        }
        final (call, observation) = observationFor(
          id,
          operation,
          deferTransport: client.hasSession && operation != 'auth.refresh',
        );
        calls[id] = (call, observation);
        try {
          final output = await withConformanceCall(
            call,
            () => client.bridge(operation, input),
          );
          if (call.instrumentationFailed) {
            throw const DriverError('driver_failed');
          }
          final registered = <String, String>{};
          final values = <String, String>{};
          for (final entry in outputs.entries) {
            values[entry.key] = string(output, entry.key);
          }
          for (final entry in outputs.entries) {
            final value = values[entry.key]!;
            final ref = entry.value as String;
            credentials.register(ref, value);
            registered[entry.key] = ref;
          }
          for (final key in ['access_token', 'refresh_token']) {
            final value = output.remove(key);
            if (value is String && !registered.containsKey(key)) {
              final ref = credentials.reference(value);
              if (ref == null) unimplemented();
              registered[key] = ref;
            }
          }
          for (final key in registered.keys) {
            output.remove(key);
          }
          if (credentials.exposes(output)) {
            throw const DriverError('driver_failed');
          }
          return {
            'output': output,
            'credentialRefs': registered,
            'httpStatus': call.httpObservation?.status,
          };
        } on DriverError {
          rethrow;
        } catch (error) {
          if (call.instrumentationFailed) {
            throw const DriverError('driver_failed');
          }
          throw SdkFailure(observation.sdkError(error, call, credentials));
        }
      case 'barrier.arm':
        if (!conformanceEnabled) unimplemented();
        final ref = identifier(args, 'barrierRef');
        if (barriers.any((barrier) => barrier.ref == ref)) violation();
        final point = switch (string(args, 'point')) {
          'sdk-entered' => ConformancePoint.sdkEntered,
          'both-originals-rejected' => ConformancePoint.originalsRejected,
          'refresh-joined' => ConformancePoint.refreshJoined,
          _ => null,
        };
        if (point == null) unimplemented();
        final participants = args['participants'];
        if (participants is! List<Object?> || participants.isEmpty) {
          invalidArgs();
        }
        final ids = <String>{};
        for (final participant in participants) {
          if (participant is! String ||
              !participant.startsWith('c:') ||
              !identifierPattern.hasMatch(participant) ||
              !ids.add(participant) ||
              calls.containsKey(participant)) {
            violation();
          }
        }
        if (barriers.any(
          (barrier) =>
              barrier.point == point && barrier.participants.any(ids.contains),
        )) {
          violation();
        }
        barriers.add(Barrier(ref, point, ids));
        return {'barrierRef': ref, 'state': 'armed'};
      case 'client.observe':
        final after = args['afterSequence'];
        if (after is! int || after < 0) invalidArgs();
        final (call, observation) = lookup(calls, identifier(args, 'callId'));
        return observation.snapshot(call, after);
      default:
        unimplemented();
    }
  }

  Map<String, Object?> handshake(Map<String, Object?> args) {
    if (runId != null) violation();
    fields(args, {
      'protocolVersions',
      'runId',
      'requiredCapabilities',
      'target',
    });
    final versions = args['protocolVersions'];
    if (versions is! List<Object?> || versions.any((v) => v is! int)) {
      invalidArgs();
    }
    final protocol = conformanceEnabled && versions.contains(2) ? 2 : 1;
    if (!versions.contains(protocol))
      throw const DriverError('protocol_mismatch');
    final target = object(args['target']);
    fields(target, {'language', 'role', 'environment'});
    if (target['language'] != 'dart' ||
        target['role'] != 'sdk' ||
        target['environment'] != 'native') {
      unimplemented();
    }
    final required = args['requiredCapabilities'];
    if (required is! List<Object?> || required.any((cap) => cap is! String)) {
      invalidArgs();
    }
    final available = [
      ...capabilities,
      if (protocol == 2) 'realtime-v1',
      if (required.contains('signup.device')) 'signup.device',
    ];
    if (required.any((cap) => !available.contains(cap))) unimplemented();
    _protocol = protocol;
    runId = identifier(args, 'runId');
    return {
      'protocolVersion': protocol,
      'driverVersion': driverVersion,
      'capabilities': available,
    };
  }

  (ConformanceCall, Observation) observationFor(
    String id,
    String operation, {
    bool deferTransport = false,
  }) {
    final observation = Observation(id, operation, barriers, flights, (
      barrier,
      callId,
      facts,
    ) async {
      final timeout = remaining(callId)!.inMilliseconds;
      if (timeout <= 0) throw const DriverError('deadline_exceeded');
      final result = await request('barrier.arrive', {
        'caseId': caseId,
        'timeoutMs': timeout,
        'barrierRef': barrier.ref,
        'callId': callId,
        'point': switch (barrier.point) {
          ConformancePoint.sdkEntered => 'sdk-entered',
          ConformancePoint.originalsRejected => 'both-originals-rejected',
          ConformancePoint.refreshJoined => 'refresh-joined',
        },
        'facts': facts,
      });
      fields(result, {'barrierRef', 'state', 'sequence'});
      if (result['barrierRef'] != barrier.ref ||
          result['state'] != 'released' ||
          positive(result, 'sequence') < 1) {
        violation();
      }
    }, deferTransport: deferTransport);
    return (
      ConformanceCall(
        runId: runId!,
        caseId: caseId!,
        callId: id,
        operation: operation,
        observer: observation,
      ),
      observation,
    );
  }

  void close() {
    for (final transport in ownedTransports) {
      transport();
    }
    ownedTransports.clear();
  }

  void dispose() {
    _realtime?.close();
    _realtimeClients.clear();
    close();
    clients.clear();
    stores.clear();
    deviceStores.clear();
    barriers.clear();
    flights.clear();
    calls.clear();
    deadlines.clear();
    credentials.clear();
  }
}
