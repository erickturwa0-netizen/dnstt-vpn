class Server {
  final String name;
  final String type;
  final String domain;
  final String pubkey;
  // Slow DNS + VLESS runs Xray over the local TCP stream exposed by DNSTT.
  final String vlessServerAddress;
  final int vlessServerPort;
  final String vlessUuid;
  final String vlessNetwork;
  final String vlessWsPath;
  final String vlessSecurity;
  final bool vlessTls;
  final String vlessSni;
  final String nameserver;
  // DNSTT's default transport is DNS over UDP.
  final String transport;
  final int dnsQuerySize;
  final bool authoritativeMode;
  final bool autoTune;
  final int slipstreamKeepAliveInterval;
  final String slipstreamCongestionControl;
  final bool slipstreamGso;
  final String slipstreamConnectionMethod;
  final String? slipstreamSocksUsername;
  final String? slipstreamSocksPassword;
  final String country;
  final bool isActive;
  // Website per-server Access Code Gate (separate from profile enabled state).
  final bool accessCodeRequired;
  final String sshUser;
  final String sshPass;
  final String sshAuthMode;
  final String sshHost;
  final int sshPort;
  final bool isCustom;
  final String? id;
  // Optional network/operator logo supplied by the ETUZA website.
  final String? logoUrl;

  // Import/export policy metadata. These do not alter the DNSTT/SSH engine.
  final bool configLocked;
  final String? configHwid;
  final DateTime? configExpiresAt;
  final String? configNote;

  Server({
    required this.name,
    this.type = 'dnstt',
    required this.domain,
    required this.pubkey,
    this.vlessServerAddress = '127.0.0.1',
    this.vlessServerPort = 10086,
    this.vlessUuid = '',
    this.vlessNetwork = 'ws',
    this.vlessWsPath = '/vless',
    this.vlessSecurity = 'none',
    this.vlessTls = false,
    this.vlessSni = '',
    required this.nameserver,
    this.transport = 'udp',
    this.dnsQuerySize = 100,
    this.authoritativeMode = true,
    this.autoTune = true,
    this.slipstreamKeepAliveInterval = 5000,
    this.slipstreamCongestionControl = 'auto',
    this.slipstreamGso = false,
    this.slipstreamConnectionMethod = 'ssh',
    this.slipstreamSocksUsername,
    this.slipstreamSocksPassword,
    this.country = 'XX',
    this.isActive = true,
    this.accessCodeRequired = false,
    required this.sshUser,
    required this.sshPass,
    this.sshAuthMode = 'password',
    this.sshHost = '',
    this.sshPort = 22,
    this.isCustom = false,
    this.id,
    this.logoUrl,
    this.configLocked = false,
    this.configHwid,
    this.configExpiresAt,
    this.configNote,
  });

  static String _normalizeTunnelType(Object? value) {
    final raw = (value?.toString() ?? '').trim().toLowerCase();
    if (raw.contains('slowdns') || raw.contains('vless')) return 'slowdns_vless';
    if (raw.contains('slipstream')) return 'slipstream';
    if (raw.contains('dnstt')) return 'dnstt';
    return raw.isEmpty ? 'dnstt' : raw;
  }

  factory Server.fromJson(Map<String, dynamic> json, {bool custom = false}) {
    final tunnelType = _normalizeTunnelType(
      json['tunnel_type'] ?? json['tunnelType'] ?? json['protocol'] ?? json['type'],
    );
    final resolverList = json['dnsResolvers'];
    final resolverFromList = resolverList is List && resolverList.isNotEmpty
        ? resolverList.first.toString()
        : null;
    final configuredResolver = json['resolver'] as String? ??
        json['dns_resolver'] as String? ??
        json['nameserver'] as String?;
    // V2Ray DNS profiles may contain a stale legacy "resolver" value while
    // dnsResolvers explicitly says "auto". For Slow DNS + VLESS, the profile
    // resolver list is authoritative; otherwise use AUTO as the safe default.
    final selectedResolver = tunnelType == 'slowdns_vless' && resolverFromList != null
        ? resolverFromList
        : configuredResolver ??
            resolverFromList ??
            (tunnelType == 'slowdns_vless' ? 'auto' : '169.255.187.58');
    String ns = selectedResolver.trim();
    ns = ns.toLowerCase().startsWith('udp://') ? ns.substring(6) : ns;
    if (ns.toLowerCase() != 'auto' && !ns.contains(':')) ns = '$ns:53';
    final authoritativeMode = json['authoritativeMode'] as bool? ??
        json['authoritative_mode'] as bool? ??
        (tunnelType == 'slipstream' ? false : true);
    final storedKeepAliveInterval =
        (json['slipstream_keep_alive_interval'] as num?)?.toInt() ??
        (json['slipstreamKeepAliveInterval'] as num?)?.toInt() ?? 5000;
    final storedCongestionControl =
        (json['slipstream_congestion_control'] as String? ??
            json['slipstreamCongestionControl'] as String? ?? 'auto')
            .trim()
            .toLowerCase();
    // Older saved profiles are normalized to the fixed baseline and Auto mode.
    return Server(
      name: json['name'] as String? ?? 'Unknown',
      type: tunnelType,
      domain: json['nsDomain'] as String? ??
          json['ns_domain'] as String? ??
          json['domain'] as String? ??
          json['dnsQuery'] as String? ??
          '',
      pubkey: json['publicKey'] as String? ?? json['public_key'] as String? ?? json['pubkey'] as String? ?? '',
      vlessServerAddress: json['serverAddress'] as String? ??
          json['server_address'] as String? ??
          json['vlessServerAddress'] as String? ??
          '127.0.0.1',
      vlessServerPort: (json['serverPort'] as num?)?.toInt() ??
          (json['server_port'] as num?)?.toInt() ??
          (json['vlessServerPort'] as num?)?.toInt() ??
          10086,
      vlessUuid: json['uuid'] as String? ??
          json['vless_uuid'] as String? ??
          json['vlessUuid'] as String? ??
          '',
      vlessNetwork: (json['network'] as String? ??
          json['vless_network'] as String? ??
          json['vlessNetwork'] as String? ??
          'ws').toLowerCase(),
      vlessWsPath: json['wsPath'] as String? ??
          json['ws_path'] as String? ??
          json['vlessWsPath'] as String? ??
          '/vless',
      vlessSecurity: (json['security'] as String? ??
          json['vless_security'] as String? ??
          json['vlessSecurity'] as String? ??
          'none').toLowerCase(),
      vlessTls: json['tls'] as bool? ?? json['vless_tls'] as bool? ?? false,
      vlessSni: json['sni'] as String? ?? json['vless_sni'] as String? ?? '',
      nameserver: ns,
      transport: json['transport'] as String? ?? 'udp',
      dnsQuerySize: (json['dnsQuerySize'] as num?)?.toInt() ?? 100,
      authoritativeMode: authoritativeMode,
      autoTune: json['autoTune'] as bool? ?? true,
      // Profiles store a stable 5000 ms baseline; Android applies 400 ms
      // while the screen is interactive and restores 5000 ms when it turns off.
      slipstreamKeepAliveInterval:
          tunnelType == 'slipstream' ? 5000 : storedKeepAliveInterval,
      slipstreamCongestionControl:
          tunnelType == 'slipstream' ? 'auto' : storedCongestionControl,
      slipstreamGso: json['slipstream_gso'] as bool? ?? json['slipstreamGso'] as bool? ?? false,
      slipstreamConnectionMethod: (json['slipstream_connection_method'] as String? ?? json['slipstreamConnectionMethod'] as String? ?? 'ssh').toLowerCase() == 'socks' ? 'socks' : 'ssh',
      slipstreamSocksUsername: json['slipstream_socks_username'] as String? ?? json['slipstreamSocksUsername'] as String?,
      slipstreamSocksPassword: json['slipstream_socks_password'] as String? ?? json['slipstreamSocksPassword'] as String?,
      country: json['countryCode'] as String? ?? json['country'] as String? ?? 'XX',
      isActive: json['isActive'] as bool? ?? true,
      accessCodeRequired: json['access_code_required'] as bool? ??
          json['accessCodeRequired'] as bool? ?? false,
      sshUser: json['ssh_username'] as String? ??
          json['ssh_user'] as String? ??
          json['sshUser'] as String? ?? '',
      sshPass: json['ssh_password'] as String? ??
          json['ssh_pass'] as String? ??
          json['sshPass'] as String? ?? '',
      sshAuthMode: (json['ssh_auth_mode'] as String? ?? json['sshAuthMode'] as String? ?? 'password').toLowerCase(),
      sshHost: json['ssh_host'] as String? ??
          json['host'] as String? ??
          json['sshHost'] as String? ??
          json['sshServer'] as String? ?? '',
      sshPort: (json['ssh_port'] as num?)?.toInt() ??
          (json['sshPort'] as num?)?.toInt() ?? 22,
      isCustom: custom || (json['isCustom'] as bool? ?? false),
      id: json['id'] as String?,
      logoUrl: json['logo_url'] as String? ?? json['logoUrl'] as String?,
      configLocked: json['configLocked'] as bool? ?? false,
      configHwid: json['configHwid'] as String?,
      configExpiresAt: DateTime.tryParse(json['configExpiresAt'] as String? ?? ''),
      configNote: json['configNote'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'tunnel_type': type,
        'type': type,
        'domain': domain,
        'pubkey': pubkey,
        'serverAddress': vlessServerAddress,
        'serverPort': vlessServerPort,
        'uuid': vlessUuid,
        'network': vlessNetwork,
        'wsPath': vlessWsPath,
        'security': vlessSecurity,
        'tls': vlessTls,
        'sni': vlessSni,
        'nameserver': nameserver,
        'transport': transport,
        'dnsTransport': transport,
        'dnsQuerySize': dnsQuerySize,
        'authoritativeMode': authoritativeMode,
        'autoTune': autoTune,
        'slipstream_keep_alive_interval': slipstreamKeepAliveInterval,
        'slipstream_congestion_control': slipstreamCongestionControl,
        'slipstream_gso': slipstreamGso,
        'slipstream_connection_method': slipstreamConnectionMethod,
        'slipstream_socks_username': slipstreamSocksUsername,
        'slipstream_socks_password': slipstreamSocksPassword,
        'country': country,
        'isActive': isActive,
        'access_code_required': accessCodeRequired,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'ssh_auth_mode': sshAuthMode,
        'ssh_host': sshHost,
        'ssh_port': sshPort,
        'isCustom': isCustom,
        if (logoUrl != null && logoUrl!.isNotEmpty) 'logo_url': logoUrl,
        'configLocked': configLocked,
        if (configHwid != null) 'configHwid': configHwid,
        if (configExpiresAt != null) 'configExpiresAt': configExpiresAt!.toIso8601String(),
        if (configNote != null && configNote!.isNotEmpty) 'configNote': configNote,
        if (id != null) 'id': id,
      };

  Server copyWith({
    String? name,
    String? domain,
    String? pubkey,
    String? vlessServerAddress,
    int? vlessServerPort,
    String? vlessUuid,
    String? vlessNetwork,
    String? vlessWsPath,
    String? vlessSecurity,
    bool? vlessTls,
    String? vlessSni,
    String? nameserver,
    String? sshUser,
    String? sshPass,
    String? sshAuthMode,
    String? sshHost,
    int? sshPort,
    String? country,
    String? transport,
    int? dnsQuerySize,
    bool? authoritativeMode,
    bool? autoTune,
    int? slipstreamKeepAliveInterval,
    String? slipstreamCongestionControl,
    bool? slipstreamGso,
    String? slipstreamConnectionMethod,
    String? slipstreamSocksUsername,
    String? slipstreamSocksPassword,
    bool? isCustom,
    String? id,
    String? logoUrl,
    bool? configLocked,
    bool? accessCodeRequired,
    String? configHwid,
    DateTime? configExpiresAt,
    String? configNote,
  }) {
    return Server(
      name: name ?? this.name,
      domain: domain ?? this.domain,
      pubkey: pubkey ?? this.pubkey,
      vlessServerAddress: vlessServerAddress ?? this.vlessServerAddress,
      vlessServerPort: vlessServerPort ?? this.vlessServerPort,
      vlessUuid: vlessUuid ?? this.vlessUuid,
      vlessNetwork: vlessNetwork ?? this.vlessNetwork,
      vlessWsPath: vlessWsPath ?? this.vlessWsPath,
      vlessSecurity: vlessSecurity ?? this.vlessSecurity,
      vlessTls: vlessTls ?? this.vlessTls,
      vlessSni: vlessSni ?? this.vlessSni,
      nameserver: nameserver ?? this.nameserver,
      sshUser: sshUser ?? this.sshUser,
      sshPass: sshPass ?? this.sshPass,
      sshAuthMode: sshAuthMode ?? this.sshAuthMode,
      sshHost: sshHost ?? this.sshHost,
      sshPort: sshPort ?? this.sshPort,
      country: country ?? this.country,
      transport: transport ?? this.transport,
      dnsQuerySize: dnsQuerySize ?? this.dnsQuerySize,
      authoritativeMode: authoritativeMode ?? this.authoritativeMode,
      autoTune: autoTune ?? this.autoTune,
      slipstreamKeepAliveInterval: slipstreamKeepAliveInterval ?? this.slipstreamKeepAliveInterval,
      slipstreamCongestionControl: slipstreamCongestionControl ?? this.slipstreamCongestionControl,
      slipstreamGso: slipstreamGso ?? this.slipstreamGso,
      slipstreamConnectionMethod: slipstreamConnectionMethod ?? this.slipstreamConnectionMethod,
      slipstreamSocksUsername: slipstreamSocksUsername ?? this.slipstreamSocksUsername,
      slipstreamSocksPassword: slipstreamSocksPassword ?? this.slipstreamSocksPassword,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      logoUrl: logoUrl ?? this.logoUrl,
      type: type,
      isActive: isActive,
      accessCodeRequired: accessCodeRequired ?? this.accessCodeRequired,
      configLocked: configLocked ?? this.configLocked,
      configHwid: configHwid ?? this.configHwid,
      configExpiresAt: configExpiresAt ?? this.configExpiresAt,
      configNote: configNote ?? this.configNote,
    );
  }

  String get udpTarget {
    final value = nameserver.toLowerCase().startsWith('udp://')
        ? nameserver.substring(6)
        : nameserver;
    if (value.toLowerCase() == 'auto') return 'auto';
    return value.contains(':') ? value : '$value:53';
  }

  @override
  String toString() => name;
}
