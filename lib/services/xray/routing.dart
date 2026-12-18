// Routing (https://xtls.github.io/en/config/routing.html).

class Routing {
  const Routing({
    required this.domainStrategy,
    required this.rules,
    this.balancers,
  });

  final String domainStrategy;
  final List<Rule> rules;
  final List<Balancer>? balancers;

  Map<String, dynamic> toJson() => {
    'domainStrategy': domainStrategy,
    'rules': [for (final r in rules) r.toJson()],
    if (balancers != null)
      'balancers': [for (final b in balancers!) b.toJson()],
  };
}

/// A routing rule (RuleObject): connections matching every given field go to the outbound
/// [outboundTag] or the balancer [balancerTag].
class Rule {
  const Rule({
    this.ruleTag,
    this.inboundTag,
    this.domain,
    this.ip,
    this.port,
    this.network,
    this.protocol,
    this.process,
    this.outboundTag,
    this.balancerTag,
  });

  final String? ruleTag;
  final List<String>? inboundTag;
  final List<String>? domain;
  final List<String>? ip;

  /// A port (`53`) or a range (`0-65535`).
  final Object? port;
  final String? network;
  final List<String>? protocol;

  /// Windows process paths (prefix match); Xray only supports `process` on Windows.
  final List<String>? process;
  final String? outboundTag;
  final String? balancerTag;

  Map<String, dynamic> toJson() => {
    'ruleTag': ?ruleTag,
    'inboundTag': ?inboundTag,
    'domain': ?domain,
    'ip': ?ip,
    'port': ?port,
    'network': ?network,
    'protocol': ?protocol,
    'process': ?process,
    'outboundTag': ?outboundTag,
    'balancerTag': ?balancerTag,
  };
}

/// A balancer (BalancerObject) over the outbounds tagged [selector]; [fallbackTag] takes the
/// connections until the strategy has picked one.
class Balancer {
  const Balancer({
    required this.tag,
    required this.selector,
    this.strategy = 'leastPing',
    this.fallbackTag,
  });

  final String tag;
  final String selector;
  final String strategy;
  final String? fallbackTag;

  Map<String, dynamic> toJson() => {
    'tag': tag,
    'selector': [selector],
    'strategy': {'type': strategy},
    'fallbackTag': ?fallbackTag,
  };
}
