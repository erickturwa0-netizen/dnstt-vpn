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
  final String dnsQuerySize;
  final String country;
  final bool isActive;
  final String sshUser;
  final String sshPass;
  final bool isCustom;
  final String? id;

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
    this.dnsQuerySize = 'Full',
    this.country = 'XX',
    this.isActive = true,
    required this.sshUser,
    required this.sshPass,
    this.isCustom = false,
    this.id,
  });

  factory Server.fromJson(Map<String, dynamic> json, {bool custom = false}) {
    String ns = json['nameserver'] as String? ?? '8.8.8.8';
    if (!ns.contains(':')) ns = '$ns:53';
    return Server(
      name: json['name'] as String? ?? 'Unknown',
      type: json['type'] as String? ?? 'dnstt',
      domain: json['domain'] as String? ?? '',
      pubkey: json['pubkey'] as String? ?? '',
      nameserver: ns,
      transport: json['transport'] as String? ?? 'udp',
      dnsTransport: json['dnsTransport'] as String? ?? 'udp',
      authoritativeMode: json['authoritativeMode'] as bool? ?? true,
      autoTune: json['autoTune'] as bool? ?? true,
      dnsQuerySize: json['dnsQuerySize'] as String? ?? 'Full',
      country: json['country'] as String? ?? 'XX',
      isActive: json['isActive'] as bool? ?? true,
      sshUser: json['ssh_user'] as String? ?? json['sshUser'] as String? ?? '',
      sshPass: json['ssh_pass'] as String? ?? json['sshPass'] as String? ?? '',
      isCustom: custom || (json['isCustom'] as bool? ?? false),
      id: json['id'] as String?,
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
        'dnsQuerySize': dnsQuerySize,
        'country': country,
        'isActive': isActive,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'isCustom': isCustom,
        if (id != null) 'id': id,
      };

  Server copyWith({
    String? name,
    String? domain,
    String? pubkey,
    String? nameserver,
    String? sshUser,
    String? sshPass,
    String? country,
    String? dnsTransport,
    bool? authoritativeMode,
    bool? autoTune,
    String? dnsQuerySize,
    bool? isCustom,
    String? id,
  }) {
    return Server(
      name: name ?? this.name,
      domain: domain ?? this.domain,
      pubkey: pubkey ?? this.pubkey,
      nameserver: nameserver ?? this.nameserver,
      sshUser: sshUser ?? this.sshUser,
      sshPass: sshPass ?? this.sshPass,
      country: country ?? this.country,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      type: type,
      transport: transport,
      dnsTransport: dnsTransport ?? this.dnsTransport,
      authoritativeMode: authoritativeMode ?? this.authoritativeMode,
      autoTune: autoTune ?? this.autoTune,
      dnsQuerySize: dnsQuerySize ?? this.dnsQuerySize,
      isActive: isActive,
    );
  }

  String get udpTarget => nameserver.contains(':') ? nameserver : '$nameserver:53';

  @override
  String toString() => name;
}
