import 'errors.dart';
import 'http.dart';

/// The origin and storage time of a generated read result.
final class ReadMetadata {
  const ReadMetadata({this.fromCache = false, this.storedAt});

  final bool fromCache;
  final String? storedAt;
  bool get pending => false;
}

final class OfflineReadDefinition {
  const OfflineReadDefinition(
    this.revision, {
    this.disabled = false,
    this.publicOperation = false,
    this.fields = const {},
  });

  final String revision;
  final bool disabled;
  final bool publicOperation;
  final Map<String, Object> fields;
}

abstract interface class OfflineReadTransport implements Transport {
  Future<T> readOffline<T>(
    String operation,
    Map<String, Object?> input,
    OfflineReadDefinition definition,
    T Function(Object?, ReadMetadata) decode,
  );
}

Future<T> invokeOffline<T>(
  Transport transport,
  String operation,
  Map<String, Object?> input,
  OfflineReadDefinition definition,
  T Function(Object?, ReadMetadata) decode,
) => transport is OfflineReadTransport
    ? transport.readOffline(operation, input, definition, decode)
    : invokeWithoutCache(transport, operation, input, definition, decode);

Future<T> invokeWithoutCache<T>(
  Transport transport,
  String operation,
  Map<String, Object?> input,
  OfflineReadDefinition definition,
  T Function(Object?, ReadMetadata) decode,
) async {
  if (definition.disabled &&
      (transport is HttpTransport || transport is OfflineReadTransport) &&
      httpKnownOffline()) {
    throw const ClientError('offline_unavailable');
  }
  final Object? value;
  try {
    value = await (definition.publicOperation
        ? transport.invokePublic(operation, input)
        : transport.invoke(operation, input));
  } on ClientError catch (error) {
    if (definition.disabled && httpConnectionLost(error)) {
      throw ClientError('offline_unavailable', cause: error);
    }
    rethrow;
  }
  return decode(value, const ReadMetadata());
}

ClientError offlineStorageFailure(ClientError error) {
  final reason = switch (error.code) {
    'resource_exhausted' => 'capacity',
    'data_loss' => 'corrupt',
    _ => error.reason ?? 'unavailable',
  };
  return ClientError('offline_storage_error', reason: reason, cause: error);
}
