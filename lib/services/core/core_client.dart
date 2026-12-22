import 'core_transport.dart';

/// Result of `xray.myip`.
class CoreMyIp {
  final String ip;
  final String countryCode;
  final String? organizationName;

  const CoreMyIp({
    required this.ip,
    required this.countryCode,
    this.organizationName,
  });

  factory CoreMyIp.fromJson(Map<String, dynamic> json) => CoreMyIp(
    ip: json['ip'] as String? ?? '',
    countryCode: json['country_code'] as String? ?? '',
    organizationName: json['organization_name'] as String?,
  );

  Map<String, dynamic> toJson() => {
    'ip': ip,
    'country_code': countryCode,
    if (organizationName != null) 'organization_name': organizationName,
  };
}

/// Result of `xray.traffic` (bytes since the previous call).
class CoreTraffic {
  final int proxyUp;
  final int proxyDown;
  final int directUp;
  final int directDown;

  const CoreTraffic({
    required this.proxyUp,
    required this.proxyDown,
    this.directUp = 0,
    this.directDown = 0,
  });

  factory CoreTraffic.fromJson(Map<String, dynamic> json) => CoreTraffic(
    proxyUp: (json['proxyUp'] as num?)?.toInt() ?? 0,
    proxyDown: (json['proxyDown'] as num?)?.toInt() ?? 0,
    directUp: (json['directUp'] as num?)?.toInt() ?? 0,
    directDown: (json['directDown'] as num?)?.toInt() ?? 0,
  );
}

/// OS-independent Dart client for the BPB Go core (`core/api`).
///
/// Wraps every method exposed by `core/api` behind typed Dart methods and
/// delegates transport to an injected [CoreTransport].
class CoreClient {
  final CoreTransport _transport;

  CoreClient(this._transport);

  /// Initializes the core with its asset directory and optional log directory.
  Future<void> init(String assetDir, {String? logDir}) async {
    await _transport.send('core.init', {
      'assetDir': assetDir,
      if (logDir != null && logDir.isNotEmpty) 'logDir': logDir,
    });
  }

  /// Returns the bundled Xray version string.
  Future<String> version() async {
    final data = await _transport.send('core.version');
    final xray = data['xray'];
    if (xray is! String) {
      throw const CoreException(
        'Invalid version response.',
        method: 'core.version',
      );
    }
    return xray;
  }

  /// Starts Xray with the given JSON [config] map.
  ///
  /// On Android, pass [tunFd] for the platform-opened TUN device. Set [verify]
  /// to probe the proxy while starting. Returns whether Xray is running.
  Future<bool> startXray(
    Map<String, dynamic> config, {
    int? tunFd,
    bool verify = false,
  }) async {
    final data = await _transport.send('xray.start', {
      'config': config,
      'tunFd': ?tunFd,
      if (verify) 'verify': true,
    });
    return _readRunning(data, 'xray.start');
  }

  /// Stops Xray. Returns whether Xray is still running (normally `false`).
  Future<bool> stopXray() async {
    final data = await _transport.send('xray.stop');
    return _readRunning(data, 'xray.stop');
  }

  /// Returns whether Xray is currently running.
  Future<bool> xrayState() async {
    final data = await _transport.send('xray.state');
    return _readRunning(data, 'xray.state');
  }

  /// Measures round-trip delay in milliseconds through the running Xray instance.
  Future<int> measureDelay({String? url}) async {
    final data = await _transport.send('xray.delay', {
      if (url != null && url.isNotEmpty) 'url': url,
    });
    final delay = data['delay'];
    if (delay is! num) {
      throw const CoreException(
        'Invalid delay response.',
        method: 'xray.delay',
      );
    }
    return delay.toInt();
  }

  /// Queries IP and geolocation through the running Xray instance.
  Future<CoreMyIp> myIp(String url) async {
    final data = await _transport.send('xray.myip', {'url': url});
    return CoreMyIp.fromJson(data);
  }

  /// Reads and resets proxied outbound traffic counters since the last call.
  Future<CoreTraffic> traffic() async {
    final data = await _transport.send('xray.traffic');
    return CoreTraffic.fromJson(data);
  }

  /// Configures the browser dialer listen address (`""` disables it).
  Future<void> setBrowserDialer(String address) async {
    await _transport.send('xray.browserDialer', {'address': address});
  }

  /// Starts a VPN connection using the supplied Xray config and optional exits.
  Future<void> startVpn({
    required Map<String, dynamic> config,
    int tunFd = 0,
    bool verify = false,
    Map<String, dynamic>? ssh,
    Map<String, dynamic>? sniSpoof,
    Map<String, dynamic>? psiphon,
    Map<String, dynamic>? tor,
  }) async {
    await _transport.send('vpn.start', {
      'config': config,
      'tunFd': tunFd,
      'verify': verify,
      'ssh': ?ssh,
      'sniSpoof': ?sniSpoof,
      'psiphon': ?psiphon,
      'tor': ?tor,
    });
  }

  /// Stops the active VPN connection.
  Future<void> stopVpn() async {
    await _transport.send('vpn.stop');
  }

  /// Returns the latest VPN state event.
  Future<Map<String, dynamic>> vpnState() async {
    return _transport.send('vpn.state');
  }

  /// Polls VPN events, waiting up to 5000 ms and optionally limiting the batch.
  Future<List<Map<String, dynamic>>> pollVpn({
    int timeoutMs = 1000,
    int? max,
  }) async {
    final data = await _transport.send('vpn.poll', {
      'timeoutMs': timeoutMs.clamp(0, 5000).toInt(),
      'max': ?max,
    });
    if (!data.containsKey('events')) return [];
    final events = data['events'];
    if (events is! List) {
      throw const CoreException('Invalid VPN events.', method: 'vpn.poll');
    }
    final result = <Map<String, dynamic>>[];
    for (final event in events) {
      if (event is Map<String, dynamic>) {
        result.add(event);
      } else if (event is Map) {
        result.add(Map<String, dynamic>.from(event));
      } else {
        throw const CoreException('Invalid VPN events.', method: 'vpn.poll');
      }
    }
    return result;
  }

  /// Starts the SSH SOCKS proxy exit (`127.0.0.1:1080`) from the profile's SSH
  /// settings (`SshSettings.toJson()`: host, port, user, password, privateKey,
  /// passphrase, keepAliveInterval, tcpKeepAliveInterval, hostKey). Start it
  /// before Xray.
  Future<bool> startSsh(Map<String, dynamic> settings) async {
    final data = await _transport.send('ssh.start', settings);
    return _readRunning(data, 'ssh.start');
  }

  /// Stops the SSH SOCKS proxy exit. Stop after Xray.
  Future<bool> stopSsh() async {
    final data = await _transport.send('ssh.stop');
    return _readRunning(data, 'ssh.stop');
  }

  /// Returns whether the SSH exit is currently running.
  Future<bool> sshState() async {
    final data = await _transport.send('ssh.state');
    return _readRunning(data, 'ssh.state');
  }

  /// Starts the SNI spoofing forwarder (listen, connect, sni, method). Start it
  /// before Xray.
  Future<bool> startSniSpoof(Map<String, dynamic> settings) async {
    final data = await _transport.send('snispoof.start', settings);
    return _readRunning(data, 'snispoof.start');
  }

  /// Stops the SNI spoofing forwarder. Stop after Xray.
  Future<bool> stopSniSpoof() async {
    final data = await _transport.send('snispoof.stop');
    return _readRunning(data, 'snispoof.stop');
  }

  /// Returns whether the SNI spoofing forwarder is running.
  Future<bool> sniSpoofState() async {
    final data = await _transport.send('snispoof.state');
    return _readRunning(data, 'snispoof.state');
  }

  /// Returns the SSH server's host key (`SHA256:...`), or `""` if none yet.
  Future<String> sshHostKey() async {
    final data = await _transport.send('ssh.hostKey');
    final key = data['hostKey'];
    if (key == null) return '';
    if (key is! String) {
      throw const CoreException('Invalid SSH host key.', method: 'ssh.hostKey');
    }
    return key;
  }

  /// Returns newline-separated CIDRs for a `geoip.dat` category (e.g. `cloudflare`).
  Future<String> geoCidrs(String code) async {
    final data = await _transport.send('geo.cidrs', {'code': code});
    final cidrs = data['cidrs'];
    if (cidrs is! String) {
      throw const CoreException(
        'Invalid geo CIDRs response.',
        method: 'geo.cidrs',
      );
    }
    return cidrs;
  }

  /// Runs a DNS server check with the given core DNS check request payload.
  Future<Map<String, dynamic>> checkDns(Map<String, dynamic> request) async {
    return _transport.send('dns.check', request);
  }

  /// Starts the local ECH gateway.
  Future<void> startEchGateway() async {
    await _transport.send('ech.gateway');
  }

  /// Starts a Cloudflare IP scan (must not be called while Xray is running).
  Future<void> startScanner(Map<String, dynamic> options) async {
    await _transport.send('scanner.start', options);
  }

  /// Pauses the active scan.
  Future<void> pauseScanner() async {
    await _transport.send('scanner.pause');
  }

  /// Resumes a paused scan.
  Future<void> resumeScanner() async {
    await _transport.send('scanner.resume');
  }

  /// Stops the active scan.
  Future<void> stopScanner() async {
    await _transport.send('scanner.stop');
  }

  /// Whether a scan is running.
  Future<bool> scannerState() async {
    final data = await _transport.send('scanner.state');
    return _readRunning(data, 'scanner.state');
  }

  /// Waits up to [timeoutMs] (at most 5000 ms) for the next scanner event,
  /// returning `null` if the timeout elapsed with no event. Event `type`s are
  /// `progress`, then one of `done`, `stopped` or `error`, which ends the scan.
  Future<Map<String, dynamic>?> pollEvent({int timeoutMs = 1000}) async {
    final clamped = timeoutMs.clamp(0, 5000);
    final data = await _transport.send('events.poll', {'timeoutMs': clamped});
    final event = data['event'];
    if (event == null) return null;
    if (event is Map<String, dynamic>) return event;
    if (event is Map) return Map<String, dynamic>.from(event);
    throw const CoreException('Invalid scanner event.', method: 'events.poll');
  }

  Future<({int session, bool running})> startPsiphon({
    required String binary,
    required String dataDir,
    required Map<String, dynamic> config,
  }) async {
    final data = await _transport.send('psiphon.start', {
      'binary': binary,
      'dataDir': dataDir,
      'config': config,
    });
    return _readStarted(data, 'psiphon.start');
  }

  Future<bool> stopPsiphon() async =>
      _readRunning(await _transport.send('psiphon.stop'), 'psiphon.stop');
  Future<({bool running, int session})> psiphonState() async =>
      _readSessionState(
        await _transport.send('psiphon.state'),
        'psiphon.state',
      );
  Future<Map<String, dynamic>> pollPsiphon({
    required int session,
    int timeoutMs = 1000,
    int? max,
  }) async {
    return _transport.send('psiphon.poll', {
      'session': session,
      'timeoutMs': timeoutMs.clamp(0, 5000),
      'max': ?max,
    });
  }

  Future<({int session, bool running})> startTor({
    required String binary,
    required String dataDir,
    required String torrc,
    required int controlPort,
    required String cookiePath,
    String? workingDir,
  }) async {
    final data = await _transport.send('tor.start', {
      'binary': binary,
      'dataDir': dataDir,
      'torrc': torrc,
      'controlPort': controlPort,
      'cookiePath': cookiePath,
      if (workingDir != null && workingDir.isNotEmpty) 'workingDir': workingDir,
    });
    return _readStarted(data, 'tor.start');
  }

  Future<bool> stopTor() async =>
      _readRunning(await _transport.send('tor.stop'), 'tor.stop');
  Future<({bool running, int session})> torState() async =>
      _readSessionState(await _transport.send('tor.state'), 'tor.state');
  Future<Map<String, dynamic>> pollTor({
    required int session,
    int timeoutMs = 1000,
    int? max,
  }) async {
    return _transport.send('tor.poll', {
      'session': session,
      'timeoutMs': timeoutMs.clamp(0, 5000),
      'max': ?max,
    });
  }

  /// Closes the underlying transport.
  Future<void> close() => _transport.close();

  static bool _readRunning(Map<String, dynamic> data, String method) {
    final running = data['running'];
    if (running is! bool) {
      throw CoreException('Invalid running state.', method: method);
    }
    return running;
  }

  static ({int session, bool running}) _readStarted(
    Map<String, dynamic> data,
    String method,
  ) {
    final session = data['session'];
    final running = data['running'];
    if (session is! num || running is! bool) {
      throw CoreException('Invalid start response.', method: method);
    }
    return (session: session.toInt(), running: running);
  }

  static ({bool running, int session}) _readSessionState(
    Map<String, dynamic> data,
    String method,
  ) {
    final running = data['running'];
    final session = data['session'];
    if (running is! bool || (session != null && session is! num)) {
      throw CoreException('Invalid state response.', method: method);
    }
    return (running: running, session: (session as num?)?.toInt() ?? 0);
  }
}
