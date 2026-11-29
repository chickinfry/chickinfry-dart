import 'dart:convert';
import 'dart:typed_data';

import 'package:pointycastle/digests/sha256.dart';

import '../errors.dart';
import '../offline_read.dart';
import 'store.dart';

const readCacheFile = 'read-cache.json';
const readCacheByteLimit = 2 * 1024 * 1024;

abstract interface class ReadCacheStore {
  Future<T> updateReadCache<T>(
    DeviceState expected,
    T Function(DeviceState, Uint8List? Function(), void Function(Uint8List))
    update, {
    required T Function() withoutCache,
  });
}

Object? _normalize(Object? value) => switch (value) {
  Map<String, Object?>() => {
    for (final key in value.keys.toList()..sort()) key: _normalize(value[key]),
  },
  List<Object?>() => value.map(_normalize).toList(),
  _ => value,
};

String readCacheKey(
  String user,
  String operation,
  String revision,
  Map<String, Object?> input,
) {
  final encoded = utf8.encode(
    jsonEncode([user, operation, revision, _normalize(input)]),
  );
  return SHA256Digest()
      .process(encoded)
      .map((byte) => byte.toRadixString(16).padLeft(2, '0'))
      .join();
}

Object? _project(Object? value, Map<String, Object> fields) {
  if (value == null) return null;
  if (value is List<Object?>) {
    return [for (final item in value) _project(item, fields)];
  }
  if (value is! Map<String, Object?>) throw const ClientError('internal');
  return {
    for (final entry in fields.entries)
      if (value.containsKey(entry.key))
        entry.key: entry.value == true
            ? value[entry.key]
            : _project(value[entry.key], entry.value as Map<String, Object>),
  };
}

final class ReadCache {
  ReadCache(this.generation, this.sessionId);

  final int generation;
  final String sessionId;
  int observedAt = 0;
  Map<String, Object?> entries = {};

  factory ReadCache.load(Uint8List? bytes, DeviceState state) {
    final cache = ReadCache(state.authGeneration, state.session!.sessionId);
    if (bytes == null) return cache;
    final Object? value;
    try {
      value = jsonDecode(utf8.decode(bytes));
    } on FormatException {
      throw offlineStorageFailure(const ClientError('data_loss'));
    }
    if (value is Map<String, Object?> &&
        value['version'] is int &&
        (value['version']! as int) > 1) {
      throw offlineStorageFailure(const ClientError('unimplemented'));
    }
    if (value is! Map<String, Object?> ||
        value['version'] != 1 ||
        value['generation'] is! int ||
        value['sessionId'] is! String ||
        value['observedAt'] is! int ||
        (value['observedAt']! as int) < 0 ||
        value['entries'] is! Map<String, Object?>) {
      throw offlineStorageFailure(const ClientError('data_loss'));
    }
    if (value['generation'] == cache.generation &&
        value['sessionId'] == cache.sessionId) {
      cache.observedAt = value['observedAt']! as int;
      cache.entries = value['entries']! as Map<String, Object?>;
    }
    return cache;
  }

  T read<T>(String key, T Function(Object?, ReadMetadata) decode) {
    if (!entries.containsKey(key)) {
      throw const ClientError('offline_cache_miss');
    }
    final entry = entries[key];
    if (entry is! Map<String, Object?> ||
        entry['storedAt'] is! String ||
        DateTime.tryParse(entry['storedAt']! as String) == null ||
        !entry.containsKey('wire')) {
      throw offlineStorageFailure(const ClientError('data_loss'));
    }
    try {
      return decode(
        entry['wire'],
        ReadMetadata(fromCache: true, storedAt: entry['storedAt']! as String),
      );
    } on ClientError catch (error) {
      throw offlineStorageFailure(ClientError('data_loss', cause: error));
    }
  }

  void put(
    String key,
    String storedAt,
    Object? wire,
    Map<String, Object> fields,
  ) {
    entries.remove(key);
    entries[key] = {'storedAt': storedAt, 'wire': _project(wire, fields)};
  }

  Uint8List encode({String? newest}) {
    final envelope = {
      'version': 1,
      'generation': generation,
      'sessionId': sessionId,
      'observedAt': observedAt,
      'entries': entries,
    };
    var bytes = utf8.encode(jsonEncode(envelope));
    if (bytes.length <= readCacheByteLimit) return bytes;
    // Older entries precede the newest, with one comma after each eviction.
    var size = bytes.length;
    for (final key in entries.keys.toList()) {
      if (size <= readCacheByteLimit || key == newest) break;
      final entry = entries.remove(key);
      size -= utf8.encode(jsonEncode(entry)).length + key.length + 4;
    }
    bytes = utf8.encode(jsonEncode(envelope));
    if (bytes.length > readCacheByteLimit) {
      throw offlineStorageFailure(const ClientError('resource_exhausted'));
    }
    return bytes;
  }
}
