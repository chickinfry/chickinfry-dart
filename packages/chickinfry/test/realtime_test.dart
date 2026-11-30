import 'dart:async';
import 'dart:convert';
import 'dart:io';

import 'package:chickinfry/chickinfry.dart';
import 'package:chickinfry/src/realtime.dart';
import 'package:chickinfry/src/realtime_socket_io.dart';
import 'package:chickinfry/src/testing/conformance.dart';
import 'package:test/test.dart';

const ticket = '10000000-0000-4000-8000-000000000001';
const cursor = '20000000-0000-4000-8000-000000000001';

void main() {
  test('the production queue signals a gap after 256 pending events', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    server.listen((request) async {
      if (request.uri.path == '/realtime.ticket') {
        await request.drain<void>();
        request.response.write(
          jsonEncode({
            'ticket': ticket,
            'endpoint': 'ws://127.0.0.1:${server.port}/realtime',
          }),
        );
        await request.response.close();
        return;
      }
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((text) {
        final frame = jsonDecode(text as String) as Map<String, Object?>;
        if (frame['type'] != 'subscribe') return;
        var previous = '';
        for (var i = 1; i <= 257; i++) {
          final next =
              '20000000-0000-4000-8000-${i.toRadixString(16).padLeft(12, '0')}';
          socket.add(
            jsonEncode({
              'type': 'event',
              'channel': 'orders',
              'cursor': next,
              'previous': previous,
              'payload': i,
            }),
          );
          previous = next;
        }
      });
    });
    final transport = HttpTransport(origin);
    addTearDown(transport.close);
    var overflow = false;
    final probe = RealtimeProbe(
      endpoint: (value) => value as String,
      point: (point) => overflow |= point == 'overflow',
    );
    await expectLater(
      runZoned(
        () => createRealtimeClient(transport).subscribe('orders'),
        zoneValues: {realtimeProbeKey: probe},
      ),
      throwsA(
        isA<ClientError>().having((error) => error.code, 'code', 'data_loss'),
      ),
    );
    expect(overflow, isTrue);
  }, skip: !conformanceEnabled);

  test('WebSocket ticket never crosses an HTTP redirect', () async {
    final trusted = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    final redirected = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() async {
      await trusted.close(force: true);
      await redirected.close(force: true);
    });
    var redirectedRequests = 0;
    redirected.listen((request) async {
      redirectedRequests++;
      request.response.statusCode = 400;
      await request.response.close();
    });
    trusted.listen((request) async {
      expect(request.uri.queryParameters['ticket'], ticket);
      request.response
        ..statusCode = 307
        ..headers.set(
          'location',
          'http://127.0.0.1:${redirected.port}/elsewhere',
        );
      await request.response.close();
    });
    final (socket, abort) = openRealtimeSocket(
      Uri.parse('ws://127.0.0.1:${trusted.port}/realtime?ticket=$ticket'),
    );
    addTearDown(abort);
    socket.stream.listen((_) {}, onError: (Object _) {});
    await expectLater(socket.ready, throwsException);
    expect(redirectedRequests, 0);
  });

  test('replays only after a matching ready confirmation', () async {
    final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
    addTearDown(() => server.close(force: true));
    final origin = 'http://127.0.0.1:${server.port}';
    final frames = <String>[];
    server.listen((request) async {
      if (request.uri.path == '/realtime.ticket') {
        expect(request.method, 'POST');
        expect(await utf8.decoder.bind(request).join(), '{}');
        request.response.write(
          jsonEncode({
            'ticket': ticket,
            'endpoint': 'ws://127.0.0.1:${server.port}/realtime',
          }),
        );
        await request.response.close();
        return;
      }
      expect(request.uri.queryParameters, {'ticket': ticket});
      expect(request.headers.value('authorization'), isNull);
      final socket = await WebSocketTransformer.upgrade(request);
      socket.listen((text) {
        final frame = jsonDecode(text as String) as Map<String, Object?>;
        final type = frame['type'] as String;
        frames.add(type);
        if (type == 'subscribe') {
          expect(frame['cursor'], '');
          socket.add(
            jsonEncode({
              'type': 'event',
              'channel': 'orders',
              'cursor': cursor,
              'previous': '',
              'payload': 42,
            }),
          );
          socket.add(
            jsonEncode({
              'type': 'ready',
              'channel': 'orders',
              'cursor': cursor,
              'acknowledge': true,
            }),
          );
        } else if (type == 'confirm') {
          socket.add(
            jsonEncode({
              'type': 'ready',
              'channel': 'orders',
              'cursor': cursor,
              'acknowledge': true,
              'confirmation': frame['confirmation'],
            }),
          );
        }
      });
    });
    final transport = HttpTransport(origin).withBearer('a' * 43);
    final result = await runZoned(
      () => createRealtimeClient(transport).subscribe('orders'),
      zoneValues: {
        realtimeProbeKey: RealtimeProbe(
          endpoint: (value) {
            expect(value, 'ws://127.0.0.1:${server.port}/realtime');
            return value as String;
          },
        ),
      },
    );
    expect((await result.events.first).payload, 42);
    expect(
      () => result.events.listen((_) {}),
      throwsA(
        isA<ClientError>().having((e) => e.code, 'code', 'failed_precondition'),
      ),
    );
    await result.unsubscribe();
    expect(frames.take(2), ['subscribe', 'confirm']);
  }, skip: !conformanceEnabled);

  test(
    'reconnect backoff resets after a matching ready confirmation',
    () async {
      final server = await HttpServer.bind(InternetAddress.loopbackIPv4, 0);
      addTearDown(() => server.close(force: true));
      final reconnected = Completer<void>();
      var attempts = 0;
      server.listen((request) async {
        if (request.uri.path == '/realtime.ticket') {
          await request.drain<void>();
          request.response.write(
            jsonEncode({
              'ticket': ticket,
              'endpoint': 'ws://127.0.0.1:${server.port}/realtime',
            }),
          );
          await request.response.close();
          return;
        }
        final socket = await WebSocketTransformer.upgrade(request);
        final attempt = ++attempts;
        socket.listen((text) {
          final frame = jsonDecode(text as String) as Map<String, Object?>;
          final ready = {
            'type': 'ready',
            'channel': 'orders',
            'cursor': cursor,
            'acknowledge': true,
          };
          switch (frame['type']) {
            case 'subscribe':
              if (attempt == 1) {
                unawaited(socket.close());
              } else if (attempt == 4) {
                reconnected.complete();
              } else {
                socket.add(jsonEncode(ready));
              }
            case 'confirm':
              if (attempt == 2) {
                unawaited(socket.close());
              } else {
                socket.add(
                  jsonEncode({...ready, 'confirmation': frame['confirmation']}),
                );
              }
            case 'ack':
              unawaited(socket.close());
          }
        });
      });
      final transport = HttpTransport('http://127.0.0.1:${server.port}');
      addTearDown(transport.close);
      final retryDelays = <int>[];
      final subscription = await runZoned(
        () => createRealtimeClient(transport).subscribe('orders'),
        zoneValues: {
          realtimeProbeKey: RealtimeProbe(endpoint: (value) => value as String),
        },
        zoneSpecification: ZoneSpecification(
          createTimer: (self, parent, zone, duration, callback) {
            final milliseconds = duration.inMilliseconds;
            if (milliseconds >= 500 && milliseconds <= 5000) {
              retryDelays.add(milliseconds);
            }
            return parent.createTimer(zone, duration, callback);
          },
        ),
      );
      addTearDown(subscription.unsubscribe);
      await reconnected.future;
      expect(retryDelays, [500, 1000, 500]);
    },
    skip: !conformanceEnabled,
  );
}
