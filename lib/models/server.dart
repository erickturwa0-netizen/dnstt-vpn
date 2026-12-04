class Server {
  final String name;
  final String type;
  final String domain;
  final String pubkey;
  final String nameserver;
  // DNSTT's default transport is DNS over UDP.
  final String transport;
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
    this.country = 'XX',
    this.isActive = true,
    required this.sshUser,
    required this.sshPass,
    this.isCustom = false,
    this.id,
  });

  factory Server.fromJson(Map<String, dynamic> json, {bool custom = false}) {
    String ns = json['resolver'] as String? ??
        json['nameserver'] as String? ??
        '8.8.8.8';
    if (!ns.contains(':')) ns = '$ns:53';
    final rawTransport = (json['dnsTransport'] as String?) ??
        (json['transport'] as String?) ??
        'udp';
    final normalizedTransport = rawTransport.toLowerCase().trim();
    return Server(
      name: json['name'] as String? ?? 'Unknown',
      type: json['protocol'] as String? ?? json['type'] as String? ?? 'dnstt',
      domain: json['domain'] as String? ?? json['dnsQuery'] as String? ?? '',
      pubkey: json['publicKey'] as String? ?? json['pubkey'] as String? ?? '',
      nameserver: ns,
      transport: normalizedTransport.isEmpty ? 'udp' : normalizedTransport,
      country: json['countryCode'] as String? ?? json['country'] as String? ?? 'XX',
      isActive: json['isActive'] as bool? ?? true,
      sshUser: json['ssh_username'] as String? ??
          json['ssh_user'] as String? ??
          json['sshUser'] as String? ?? '',
      sshPass: json['ssh_password'] as String? ??
          json['ssh_pass'] as String? ??
          json['sshPass'] as String? ?? '',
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
        'dnsTransport': transport,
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
    String? transport,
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
      transport: transport ?? this.transport,
      isCustom: isCustom ?? this.isCustom,
      id: id ?? this.id,
      type: type,
      isActive: isActive,
    );
  }

  String get udpTarget => nameserver.contains(':') ? nameserver : '$nameserver:53';

  @override
  String toString() => name;
}
