/// Request-scoped frame exchange the host passes to [Application.handle]
/// for generated counter bindings.
typedef CounterPort = Future<String> Function(String frame);
