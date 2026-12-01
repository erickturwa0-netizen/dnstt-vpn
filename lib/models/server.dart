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
  final bool isLocked;
  final DateTime? expiresAt;
  final String vlessHost;
  final int vlessPort;
  final String vlessUuid;
  final String vlessSni;
  final String vlessHostHeader;
  final String vlessPath;
  final String vlessNetwork;
  final String vlessSecurity;
  final String vlessFingerprint;
  final bool vlessAllowInsecure;
  final bool hardwareIdLock;
  final String hardwareId;

  bool get isVless => type.toLowerCase() == 'vless';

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
    this.isLocked = false,
    this.expiresAt,
    this.vlessHost = '',
    this.vlessPort = 443,
    this.vlessUuid = '',
    this.vlessSni = '',
    this.vlessHostHeader = '',
    this.vlessPath = '/vless',
    this.vlessNetwork = 'ws',
    this.vlessSecurity = 'tls',
    this.vlessFingerprint = 'chrome',
    this.vlessAllowInsecure = true,
    this.hardwareIdLock = false,
    this.hardwareId = '',
  });

  bool get isExpired =>
      expiresAt != null && !DateTime.now().isBefore(expiresAt!);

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
      isLocked: json['isLocked'] as bool? ?? false,
      expiresAt: json['expiresAt'] is String
          ? DateTime.tryParse(json['expiresAt'] as String)
          : null,
      vlessHost: json['vlessHost'] as String? ?? '',
      vlessPort: (json['vlessPort'] as num?)?.toInt() ?? 443,
      vlessUuid: json['vlessUuid'] as String? ?? '',
      vlessSni: json['vlessSni'] as String? ?? '',
      vlessHostHeader: json['vlessHostHeader'] as String? ?? '',
      vlessPath: json['vlessPath'] as String? ?? '/vless',
      vlessNetwork: json['vlessNetwork'] as String? ?? 'ws',
      vlessSecurity: json['vlessSecurity'] as String? ?? 'tls',
      vlessFingerprint: json['vlessFingerprint'] as String? ?? 'chrome',
      vlessAllowInsecure: json['vlessAllowInsecure'] as bool? ?? true,
      hardwareIdLock: json['hardwareIdLock'] as bool? ?? false,
      hardwareId: json['hardwareId'] as String? ?? '',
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
        'isLocked': isLocked,
        if (expiresAt != null) 'expiresAt': expiresAt!.toUtc().toIso8601String(),
        if (id != null) 'id': id,
        'vlessHost': vlessHost,
        'vlessPort': vlessPort,
        'vlessUuid': vlessUuid,
        'vlessSni': vlessSni,
        'vlessHostHeader': vlessHostHeader,
        'vlessPath': vlessPath,
        'vlessNetwork': vlessNetwork,
        'vlessSecurity': vlessSecurity,
        'vlessFingerprint': vlessFingerprint,
        'vlessAllowInsecure': vlessAllowInsecure,
        'hardwareIdLock': hardwareIdLock,
        'hardwareId': hardwareId,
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
    String? type,
    String? vlessHost,
    int? vlessPort,
    String? vlessUuid,
    String? vlessSni,
    String? vlessHostHeader,
    String? vlessPath,
    String? vlessNetwork,
    String? vlessSecurity,
    String? vlessFingerprint,
    bool? vlessAllowInsecure,
    bool? hardwareIdLock,
    String? hardwareId,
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
      country: country ?? this.country,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      isLocked: isLocked ?? this.isLocked,
      expiresAt: expiresAt ?? this.expiresAt,
      type: type ?? this.type,
      transport: transport,
      dnsTransport: dnsTransport ?? this.dnsTransport,
      authoritativeMode: authoritativeMode ?? this.authoritativeMode,
      autoTune: autoTune ?? this.autoTune,
      dnsQuerySize: dnsQuerySize ?? this.dnsQuerySize,
      isActive: isActive,
      vlessHost: vlessHost ?? this.vlessHost,
      vlessPort: vlessPort ?? this.vlessPort,
      vlessUuid: vlessUuid ?? this.vlessUuid,
      vlessSni: vlessSni ?? this.vlessSni,
      vlessHostHeader: vlessHostHeader ?? this.vlessHostHeader,
      vlessPath: vlessPath ?? this.vlessPath,
      vlessNetwork: vlessNetwork ?? this.vlessNetwork,
      vlessSecurity: vlessSecurity ?? this.vlessSecurity,
      vlessFingerprint: vlessFingerprint ?? this.vlessFingerprint,
      vlessAllowInsecure: vlessAllowInsecure ?? this.vlessAllowInsecure,
      hardwareIdLock: hardwareIdLock ?? this.hardwareIdLock,
      hardwareId: hardwareId ?? this.hardwareId,
    );
  }

  String get udpTarget => nameserver.contains(':') ? nameserver : '$nameserver:53';

  @override
  String toString() => name;
}
