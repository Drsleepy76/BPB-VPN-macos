import 'dart:io';

import 'channel_core_transport.dart';
import 'core_client.dart';
import 'core_transport.dart';
import 'process_core_transport.dart';

export 'channel_core_transport.dart';
export 'core_client.dart';
export 'core_transport.dart';
export 'process_core_transport.dart';

/// Creates the default [CoreTransport] for the current operating system.
///
/// Desktop platforms (Windows, Linux, macOS) use [ProcessCoreTransport] with
/// `bpb-core.exe` / `bpb-core` next to the app executable unless overridden.
/// Mobile platforms (Android, iOS) use [ChannelCoreTransport].
CoreTransport createPlatformCoreTransport({
  String? executablePath,
  String? workingDirectory,
  void Function(String chunk)? onStderr,
  void Function(int exitCode)? onExit,
}) {
  if (Platform.isWindows || Platform.isLinux || Platform.isMacOS) {
    final exeDir = File(Platform.resolvedExecutable).parent.path;
    final defaultName = Platform.isWindows ? 'bpb-core.exe' : 'bpb-core';
    return ProcessCoreTransport(
      executablePath:
          executablePath ?? '$exeDir${Platform.pathSeparator}$defaultName',
      workingDirectory: workingDirectory ?? exeDir,
      onStderr: onStderr,
      onExit: onExit,
    );
  }
  if (Platform.isAndroid || Platform.isIOS) {
    return ChannelCoreTransport();
  }
  throw UnsupportedError(
    'BPB core is not supported on ${Platform.operatingSystem}.',
  );
}

/// Convenience factory that creates a [CoreClient] backed by the default
/// platform [CoreTransport].
CoreClient createPlatformCoreClient({
  String? executablePath,
  String? workingDirectory,
  void Function(String chunk)? onStderr,
  void Function(int exitCode)? onExit,
}) {
  return CoreClient(
    createPlatformCoreTransport(
      executablePath: executablePath,
      workingDirectory: workingDirectory,
      onStderr: onStderr,
      onExit: onExit,
    ),
  );
}
