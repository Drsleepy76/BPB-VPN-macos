/// What the core needs to run Psiphon or Tor, built by the app (the core writes the config it is
/// given unchanged). Every path is absolute.
abstract class ControlledLaunch {
  final String name;
  final String binary;
  final String dataDir;

  /// The core connects by itself rather than through Xray's inbound. The app's own rule: not part
  /// of [toJson], which is what the core receives.
  final bool direct;

  const ControlledLaunch({
    required this.name,
    required this.binary,
    required this.dataDir,
    this.direct = false,
  });

  /// The launch as JSON: [name] picks the method (psiphon.start / tor.start), the rest are its
  /// parameters.
  Map<String, dynamic> toJson();
}

class TorLaunch extends ControlledLaunch {
  final String torrc;
  final int controlPort;
  final String cookiePath;
  final String? workingDir;
  const TorLaunch({
    required super.binary,
    required super.dataDir,
    super.direct,
    required this.torrc,
    required this.controlPort,
    required this.cookiePath,
    this.workingDir,
  }) : super(name: 'tor');

  @override
  Map<String, dynamic> toJson() => {
        'name': name,
        'binary': binary,
        'dataDir': dataDir,
        'torrc': torrc,
        'controlPort': controlPort,
        'cookiePath': cookiePath,
        if (workingDir != null) 'workingDir': workingDir,
      };
}

class PsiphonLaunch extends ControlledLaunch {
  final Map<String, dynamic> config;
  const PsiphonLaunch({
    required super.binary,
    required super.dataDir,
    super.direct,
    required this.config,
  }) : super(name: 'psiphon');

  @override
  Map<String, dynamic> toJson() => {
        'name': name,
        'binary': binary,
        'dataDir': dataDir,
        'config': config,
      };
}
