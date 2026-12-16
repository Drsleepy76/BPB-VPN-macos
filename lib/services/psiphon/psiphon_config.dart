import 'dart:convert';

import '../xray/builds/constants.dart';

/// Builds the complete Psiphon config from the bundled psiphon_config.json plus
/// app-selected fields. The core writes it verbatim and does not modify it.
Map<String, dynamic> buildPsiphonConfig({
  required Map<String, dynamic> base,
  required String dataDir,
  required String region,
  required bool direct,
  required String clientPlatform,
  Map<String, dynamic>? extra,
}) {
  final config = <String, dynamic>{
    ...base,
    ...?extra,
    'DataRootDirectory': dataDir,
    'EgressRegion': region,
    'BpbSocksListen': '127.0.0.1:$exitPort',
    'BpbDnsListen': '127.0.0.1:$exitDnsPort',
    'ClientPlatform': clientPlatform,
  };
  if (direct) {
    config.remove('UpstreamProxyURL');
  } else {
    config['UpstreamProxyURL'] = 'socks5://127.0.0.1:$exitUpstreamPort';
  }
  return config;
}

String encodePsiphonConfig(Map<String, dynamic> config) => jsonEncode(config);
