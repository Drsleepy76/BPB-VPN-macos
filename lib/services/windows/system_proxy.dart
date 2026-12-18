/// Coalesces system-proxy restores and drains an in-flight restore before a set.
class SystemProxyController {
  SystemProxyController({
    required this.setSettings,
    required this.restoreSettings,
  });

  final Future<void> Function(int port) setSettings;
  final Future<void> Function() restoreSettings;

  Future<void>? _inFlightRestore;

  /// Restores once; concurrent callers share the same future.
  Future<void> restore() {
    final inFlight = _inFlightRestore;
    if (inFlight != null) return inFlight;
    final future = restoreSettings();
    _inFlightRestore = future;
    // Clear the slot when done (success or error) so a later restore can run.
    future.then(
      (_) {
        if (identical(_inFlightRestore, future)) _inFlightRestore = null;
      },
      onError: (Object _) {
        if (identical(_inFlightRestore, future)) _inFlightRestore = null;
      },
    );
    return future;
  }

  /// Waits out any in-flight restore (ignoring its error) before applying [port].
  Future<void> set(int port) async {
    final inFlight = _inFlightRestore;
    if (inFlight != null) await inFlight.catchError((_) {});
    await setSettings(port);
  }
}
