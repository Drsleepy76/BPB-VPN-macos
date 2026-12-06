import 'dart:convert';

/// Error returned by the BPB core or its transport layer.
class CoreException implements Exception {
  final String message;
  final String? method;

  const CoreException(this.message, {this.method});

  @override
  String toString() =>
      method == null ? 'CoreException: $message' : 'CoreException($method): $message';
}

/// Pluggable transport for sending requests to the BPB core (`core/api`).
///
/// Implementations exist for desktop executables over stdin/stdout
/// (`ProcessCoreTransport`) and mobile platforms over a Flutter `MethodChannel`
/// (`ChannelCoreTransport`).
abstract interface class CoreTransport {
  /// Sends one JSON-API request and resolves with the `data` object from the
  /// response, or throws a [CoreException] if `success` is false or the
  /// transport fails.
  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
  ]);

  /// Closes the underlying transport and fails any in-flight requests.
  Future<void> close();
}

/// Encodes a single `core/api` JSON request payload.
String encodeCoreRequest(
  int id,
  String method, [
  Map<String, dynamic>? params,
]) {
  return jsonEncode({
    'id': id,
    'method': method,
    'params': ?params,
  });
}

/// Decodes a `core/api` JSON response and extracts its `data` map or throws
/// [CoreException].
Map<String, dynamic> decodeCoreResponse(
  String raw, {
  String? method,
}) {
  final decoded = jsonDecode(raw);
  if (decoded is! Map) {
    throw CoreException('Invalid response from core.', method: method);
  }
  final map = Map<String, dynamic>.from(decoded);
  if (map['success'] != true) {
    final error = map['error'];
    throw CoreException(
      error is String && error.isNotEmpty ? error : 'Core request failed.',
      method: method,
    );
  }
  final data = map['data'];
  if (data == null) return const <String, dynamic>{};
  if (data is Map<String, dynamic>) return data;
  if (data is Map) return Map<String, dynamic>.from(data);
  throw CoreException('Unexpected data type from core.', method: method);
}
