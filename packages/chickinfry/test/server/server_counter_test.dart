import 'dart:async';
import 'dart:convert';

import 'package:chickinfry/server.dart';
import 'package:test/test.dart';

ServerRequest request(String path) => ServerRequest(
  method: 'POST',
  uri: Uri.parse('https://example.test$path'),
  headers: {'content-type': 'application/json'},
);

final class CounterContext extends Context {
  CounterContext(super.request, this.counter);

  final CounterPort? counter;
}

void main() {
  test('concurrent requests keep their own counter port', () async {
    final release = Completer<void>();
    var arrived = 0;
    final app = Application(
      {
        'rate.consume': (context, _) async {
          final port = (context as CounterContext).counter!;
          final ping = await port('ping');
          if (++arrived == 2) release.complete();
          await release.future;
          return {'ping': ping, 'commit': await port('commit')};
        },
      },
      requestContextFactory: (request, bindings) =>
          CounterContext(request, bindings.counter),
    );
    Future<Object?> send(String label) async {
      final response = await app.handle(
        request('/rate.consume'),
        Stream.value(utf8.encode('{}')),
        counter: (frame) async => '$label/$frame',
      );
      return jsonDecode(response.body);
    }

    expect(await Future.wait([send('first'), send('second')]), [
      {'ping': 'first/ping', 'commit': 'first/commit'},
      {'ping': 'second/ping', 'commit': 'second/commit'},
    ]);
  });
}
