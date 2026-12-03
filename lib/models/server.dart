class Server {
  final String name;
  final String type;
  final String domain;
  final String pubkey;
  final String nameserver;
  final String transport;
  final String dnsTransport;
  final bool authoritativeMode;
  final bool autoTune;
  final bool resolverFailover;
  final String dnsQuerySize;
  final String country;
  final bool isActive;
  final String sshUser;
  final String sshPass;
  final String deviceHwid;
  final bool isCustom;
  final String? id;
  final bool isLocked;
  final DateTime? expiresAt;

  Server({
    required this.name,
    this.type = 'dnstt',
    required this.domain,
    required this.pubkey,
    required this.nameserver,
    this.transport = 'udp',
    this.dnsTransport = 'udp',
    this.authoritativeMode = true,
    this.autoTune = true,
    this.resolverFailover = true,
    this.dnsQuerySize = 'Full',
    this.country = 'XX',
    this.isActive = true,
    required this.sshUser,
    required this.sshPass,
    this.deviceHwid = '',
    this.isCustom = false,
    this.id,
    this.isLocked = false,
    this.expiresAt,
  });

  bool get isExpired =>
      expiresAt != null && !DateTime.now().isBefore(expiresAt!);

  factory Server.fromJson(Map<String, dynamic> json, {bool custom = false}) {
    final dnsTransport = (json['dnsTransport'] as String? ?? 'udp').toLowerCase();
    String ns = json['nameserver'] as String? ?? ((dnsTransport == 'doq' || dnsTransport == 'doq-v2') ? 'dns.adguard-dns.com:853' : ((dnsTransport == 'dtls' || dnsTransport == 'dot') ? 'dns.google:853' : (dnsTransport == 'doh3' ? 'https://cloudflare-dns.com/dns-query' : (dnsTransport == 'doh' ? 'https://dns.google/dns-query' : '8.8.8.8'))));
    if (!ns.contains(':') && dnsTransport != 'doh' && dnsTransport != 'doh3') {
      ns = '$ns:${(['dot', 'doq', 'doq-v2', 'dtls'].contains(dnsTransport)) ? '853' : '53'}';
    }
    return Server(
      name: json['name'] as String? ?? 'Unknown',
      type: json['type'] as String? ?? 'dnstt',
      domain: json['domain'] as String? ?? '',
      pubkey: json['pubkey'] as String? ?? '',
      nameserver: ns,
      transport: json['transport'] as String? ?? 'udp',
      dnsTransport: dnsTransport,
      authoritativeMode: json['authoritativeMode'] as bool? ?? true,
      autoTune: json['autoTune'] as bool? ?? true,
      resolverFailover: json['resolverFailover'] as bool? ?? true,
      dnsQuerySize: json['dnsQuerySize'] as String? ?? 'Full',
      country: json['country'] as String? ?? 'XX',
      isActive: json['isActive'] as bool? ?? true,
      sshUser: json['ssh_user'] as String? ?? json['sshUser'] as String? ?? '',
      sshPass: json['ssh_pass'] as String? ?? json['sshPass'] as String? ?? '',
      deviceHwid: (json['deviceHwid'] as String? ?? json['hwid'] as String? ?? '').trim(),
      isCustom: custom || (json['isCustom'] as bool? ?? false),
      id: json['id'] as String?,
      isLocked: json['isLocked'] as bool? ?? false,
      expiresAt: json['expiresAt'] is String
          ? DateTime.tryParse(json['expiresAt'] as String)
          : null,
    );
  }

  Map<String, dynamic> toJson() => {
        'name': name,
        'type': type,
        'domain': domain,
        'pubkey': pubkey,
        'nameserver': nameserver,
        'transport': transport,
        'dnsTransport': dnsTransport,
        'authoritativeMode': authoritativeMode,
        'autoTune': autoTune,
        'resolverFailover': resolverFailover,
        'dnsQuerySize': dnsQuerySize,
        'country': country,
        'isActive': isActive,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        if (deviceHwid.trim().isNotEmpty) 'deviceHwid': deviceHwid.trim(),
        'isCustom': isCustom,
        'isLocked': isLocked,
        if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
        if (id != null) 'id': id,
      };

  Server copyWith({
    String? name,
    String? domain,
    String? pubkey,
    String? nameserver,
    String? sshUser,
    String? sshPass,
    String? deviceHwid,
    String? country,
    String? dnsTransport,
    bool? authoritativeMode,
    bool? autoTune,
    bool? resolverFailover,
    String? dnsQuerySize,
    bool? isCustom,
    String? id,
    bool? isLocked,
    DateTime? expiresAt,
  }) {
    return Server(
      name: name ?? this.name,
      domain: domain ?? this.domain,
      pubkey: pubkey ?? this.pubkey,
      nameserver: nameserver ?? this.nameserver,
      sshUser: sshUser ?? this.sshUser,
      sshPass: sshPass ?? this.sshPass,
      deviceHwid: deviceHwid ?? this.deviceHwid,
      country: country ?? this.country,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      isLocked: isLocked ?? this.isLocked,
      expiresAt: expiresAt ?? this.expiresAt,
      type: type,
      transport: transport,
      dnsTransport: dnsTransport ?? this.dnsTransport,
      authoritativeMode: authoritativeMode ?? this.authoritativeMode,
      autoTune: autoTune ?? this.autoTune,
      resolverFailover: resolverFailover ?? this.resolverFailover,
      dnsQuerySize: dnsQuerySize ?? this.dnsQuerySize,
      isActive: isActive,
    );
  }

  String get udpTarget => nameserver.contains(':') ? nameserver : '$nameserver:53';

  @override
  String toString() => name;
}
