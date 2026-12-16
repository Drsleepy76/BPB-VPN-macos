import 'package:flutter/services.dart';

import 'core_transport.dart';

/// Mobile [CoreTransport] that forwards `core/api` JSON requests over a
/// Flutter [MethodChannel] (Android today, iOS in the future).
///
/// The native side implements a single handler (`coreMethod`, defaulting to
/// `'core.invoke'`) that passes the JSON request string to the core's `Invoke`
/// (gomobile's `api.Core`) on a background thread and returns the JSON response
/// string.
class ChannelCoreTransport implements CoreTransport {
  final MethodChannel _channel;
  final String channelMethod;
  int _nextId = 1;
  bool _closed = false;

  ChannelCoreTransport({
    MethodChannel? channel,
    this.channelMethod = 'core.invoke',
  }) : _channel = channel ?? const MethodChannel('bpb/core');

  @override
  Future<Map<String, dynamic>> send(
    String method, [
    Map<String, dynamic>? params,
  ]) async {
    if (_closed) {
      throw CoreException('Core transport closed.', method: method);
    }
    final id = _nextId++;
    final payload = encodeCoreRequest(id, method, params);

    final String? rawResponse;
    try {
      rawResponse = await _channel.invokeMethod<String>(channelMethod, payload);
    } on PlatformException catch (error) {
      throw CoreException(
        error.message ?? error.code,
        method: method,
      );
    } on MissingPluginException catch (error) {
      throw CoreException(
        error.message ?? 'Core channel is not registered on this platform.',
        method: method,
      );
    }

    if (rawResponse == null || rawResponse.isEmpty) {
      throw CoreException('Empty response from core channel.', method: method);
    }
    return decodeCoreResponse(rawResponse, method: method);
  }

  @override
  Future<void> close() async {
    _closed = true;
  }
}
