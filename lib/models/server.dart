class Server {
  final String name;
  final String type;
  final String domain;
  final String pubkey;
  final String nameserver;
  // DNSTT's default transport is DNS over UDP.
  final String transport;
  // SuperDNS compatibility settings: UDP resolver preflight only; DNSTT remains the tunnel.
  final bool superDnsEnabled;
  final int superDnsFrequency;
  final int dnsQuerySize;
  final bool authoritativeMode;
  final bool autoTune;
  final String country;
  final bool isActive;
  final String sshUser;
  final String sshPass;
  final String sshAuthMode;
  final String sshHost;
  final int sshPort;
  final bool isCustom;
  final String? id;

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
    required this.nameserver,
    this.transport = 'udp',
    this.superDnsEnabled = false,
    this.superDnsFrequency = 3,
    this.dnsQuerySize = 100,
    this.authoritativeMode = true,
    this.autoTune = true,
    this.country = 'XX',
    this.isActive = true,
    required this.sshUser,
    required this.sshPass,
    this.sshAuthMode = 'password',
    this.sshHost = '',
    this.sshPort = 22,
    this.isCustom = false,
    this.id,
    this.configLocked = false,
    this.configHwid,
    this.configExpiresAt,
    this.configNote,
  });

  factory Server.fromJson(Map<String, dynamic> json, {bool custom = false}) {
    String ns = json['resolver'] as String? ??
        json['nameserver'] as String? ??
        '8.8.8.8';
    if (ns.startsWith('udp://')) ns = ns.substring(6);
    if (!ns.contains(':')) ns = '$ns:53';
    return Server(
      name: json['name'] as String? ?? 'Unknown',
      type: json['protocol'] as String? ?? json['type'] as String? ?? 'dnstt',
      domain: json['domain'] as String? ?? json['dnsQuery'] as String? ?? '',
      pubkey: json['publicKey'] as String? ?? json['pubkey'] as String? ?? '',
      nameserver: ns,
      transport: json['transport'] as String? ?? 'udp',
      superDnsEnabled: json['superDnsEnabled'] as bool? ?? false,
      superDnsFrequency: ((json['superDnsFrequency'] as num?)?.toInt() ?? 3).clamp(1, 10).toInt(),
      dnsQuerySize: (json['dnsQuerySize'] as num?)?.toInt() ?? 100,
      authoritativeMode: json['authoritativeMode'] as bool? ?? true,
      autoTune: json['autoTune'] as bool? ?? true,
      country: json['countryCode'] as String? ?? json['country'] as String? ?? 'XX',
      isActive: json['isActive'] as bool? ?? true,
      sshUser: json['ssh_username'] as String? ??
          json['ssh_user'] as String? ??
          json['sshUser'] as String? ?? '',
      sshPass: json['ssh_password'] as String? ??
          json['ssh_pass'] as String? ??
          json['sshPass'] as String? ?? '',
      sshAuthMode: (json['ssh_auth_mode'] as String? ?? json['sshAuthMode'] as String? ?? 'password').toLowerCase(),
      sshHost: json['ssh_host'] as String? ??
          json['sshHost'] as String? ??
          json['sshServer'] as String? ?? '',
      sshPort: (json['ssh_port'] as num?)?.toInt() ??
          (json['sshPort'] as num?)?.toInt() ?? 22,
      isCustom: custom || (json['isCustom'] as bool? ?? false),
      id: json['id'] as String?,
      configLocked: json['configLocked'] as bool? ?? false,
      configHwid: json['configHwid'] as String?,
      configExpiresAt: DateTime.tryParse(json['configExpiresAt'] as String? ?? ''),
      configNote: json['configNote'] as String?,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': type,
        'domain': domain,
        'pubkey': pubkey,
        'nameserver': nameserver,
        'transport': transport,
        'dnsTransport': transport,
        'superDnsEnabled': superDnsEnabled,
        'superDnsFrequency': superDnsFrequency,
        'dnsQuerySize': dnsQuerySize,
        'authoritativeMode': authoritativeMode,
        'autoTune': autoTune,
        'country': country,
        'isActive': isActive,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'ssh_auth_mode': sshAuthMode,
        'ssh_host': sshHost,
        'ssh_port': sshPort,
        'isCustom': isCustom,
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
    String? nameserver,
    String? sshUser,
    String? sshPass,
    String? sshAuthMode,
    String? sshHost,
    int? sshPort,
    String? country,
    String? transport,
    bool? superDnsEnabled,
    int? superDnsFrequency,
    int? dnsQuerySize,
    bool? authoritativeMode,
    bool? autoTune,
    bool? isCustom,
    String? id,
    bool? configLocked,
    String? configHwid,
    DateTime? configExpiresAt,
    String? configNote,
  }) {
    return Server(
      name: name ?? this.name,
      domain: domain ?? this.domain,
      pubkey: pubkey ?? this.pubkey,
      nameserver: nameserver ?? this.nameserver,
      sshUser: sshUser ?? this.sshUser,
      sshPass: sshPass ?? this.sshPass,
      sshAuthMode: sshAuthMode ?? this.sshAuthMode,
      sshHost: sshHost ?? this.sshHost,
      sshPort: sshPort ?? this.sshPort,
      country: country ?? this.country,
      transport: transport ?? this.transport,
      superDnsEnabled: superDnsEnabled ?? this.superDnsEnabled,
      superDnsFrequency: superDnsFrequency ?? this.superDnsFrequency,
      dnsQuerySize: dnsQuerySize ?? this.dnsQuerySize,
      authoritativeMode: authoritativeMode ?? this.authoritativeMode,
      autoTune: autoTune ?? this.autoTune,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      type: type,
      isActive: isActive,
      configLocked: configLocked ?? this.configLocked,
      configHwid: configHwid ?? this.configHwid,
      configExpiresAt: configExpiresAt ?? this.configExpiresAt,
      configNote: configNote ?? this.configNote,
    );
  }

  String get udpTarget {
    final value = nameserver.startsWith('udp://') ? nameserver.substring(6) : nameserver;
    return value.contains(':') ? value : '$value:53';
  }

  @override
  String toString() => name;
}
