import 'dart:convert';

import '../models/server.dart';
import '../utils/dns_validator.dart';

/// Reader/writer for the versioned, cross-platform .etuza profile envelope.
/// Password fields are intentionally never written to an exported profile.
class EtuzaProfileCodec {
  static const String format = 'etuza';
  static const int version = 1;
  static const int maxBytes = 64 * 1024;

  static String encode(Server server) {
    final isDnstt = server.type.toLowerCase() == 'dnstt';
    final isSlipstream = server.type.toLowerCase() == 'slipstream';
    if (!isDnstt && !isSlipstream) {
      throw const FormatException('Only DNSTT + SSH and Slipstream + SSH profiles are supported.');
    }
    if (server.sshAuthMode.toLowerCase() != 'password') {
      throw const FormatException('Only SSH password authentication can be exported in ETUZA profile version 1.');
    }

    final resolver = _splitResolver(server.nameserver);
    final method = isDnstt ? 'ssh' : server.slipstreamConnectionMethod.toLowerCase();
    if (method != 'ssh' && method != 'socks') {
      throw const FormatException('Slipstream connection method must be SSH or SOCKS.');
    }

    final profile = <String, dynamic>{
      'name': server.name,
      'protocol': isDnstt ? 'dnstt_ssh' : 'slipstream_ssh',
      'tunnel': <String, dynamic>{
        'domain': server.domain,
        'public_key': server.pubkey,
        'transport': server.transport.toLowerCase(),
        'dns_query_size': server.dnsQuerySize,
        'authoritative_mode': server.authoritativeMode,
        'auto_tune': server.autoTune,
      },
      'resolver': <String, dynamic>{
        'host': resolver.$1,
        'port': resolver.$2,
        'transport': 'udp',
      },
      'ssh': <String, dynamic>{
        'host': server.sshHost,
        'port': server.sshPort,
        'username': server.sshUser,
        'auth_mode': server.sshAuthMode.toLowerCase(),
      },
      'slipstream': <String, dynamic>{
        'keep_alive_interval_ms': server.slipstreamKeepAliveInterval,
        'congestion_control': server.slipstreamCongestionControl.toLowerCase(),
        'gso': server.slipstreamGso,
        'connection_method': method,
        'socks_username': server.slipstreamSocksUsername ?? '',
      },
      'network': <String, dynamic>{
        // The current Android engine's shared safe baseline. The platform
        // adapter may apply a more suitable MTU when it creates its TUN.
        'mtu': 1400,
      },
    };

    _validateProfile(profile);
    return const JsonEncoder.withIndent('  ').convert({
      'format': format,
      'version': version,
      'profile': profile,
    });
  }

  static Server decode(
    String source, {
    String sshPassword = '',
    String slipstreamSocksPassword = '',
  }) {
    if (utf8.encode(source).length > maxBytes) {
      throw const FormatException('ETUZA profile is larger than 64 KiB.');
    }

    final decoded = jsonDecode(source);
    if (decoded is! Map) {
      throw const FormatException('ETUZA profile must be a JSON object.');
    }
    final root = Map<String, dynamic>.from(decoded);
    if (root['format'] != format) {
      throw const FormatException('This is not an ETUZA profile file.');
    }
    if (root['version'] != version) {
      throw FormatException('Unsupported ETUZA profile version: ${root['version']}');
    }
    if (root['profile'] is! Map) {
      throw const FormatException('ETUZA profile is missing its profile object.');
    }

    final profile = Map<String, dynamic>.from(root['profile'] as Map);
    _validateProfile(profile);

    final tunnel = Map<String, dynamic>.from(profile['tunnel'] as Map);
    final resolver = Map<String, dynamic>.from(profile['resolver'] as Map);
    final ssh = Map<String, dynamic>.from(profile['ssh'] as Map);
    final slipstream = profile['slipstream'] is Map
        ? Map<String, dynamic>.from(profile['slipstream'] as Map)
        : <String, dynamic>{};

    final protocol = profile['protocol'] as String;
    final isSlipstream = protocol == 'slipstream_ssh';
    final method = isSlipstream
        ? (slipstream['connection_method'] as String? ?? 'ssh')
        : 'ssh';
    final socksUsername = slipstream['socks_username'] as String? ?? '';
    final needsSshPassword = !isSlipstream || method == 'ssh';
    if (needsSshPassword && sshPassword.isEmpty) {
      throw const FormatException('Enter the SSH password for this profile.');
    }
    if (isSlipstream && method == 'socks' && socksUsername.isNotEmpty &&
        slipstreamSocksPassword.isEmpty) {
      throw const FormatException('Enter the Slipstream SOCKS password for this profile.');
    }

    return Server(
      name: profile['name'] as String,
      type: isSlipstream ? 'slipstream' : 'dnstt',
      domain: tunnel['domain'] as String,
      pubkey: tunnel['public_key'] as String? ?? '',
      nameserver: '${resolver['host']}:${resolver['port']}',
      transport: tunnel['transport'] as String? ?? 'udp',
      dnsQuerySize: (tunnel['dns_query_size'] as num?)?.toInt() ?? 100,
      authoritativeMode: tunnel['authoritative_mode'] as bool? ?? !isSlipstream,
      autoTune: tunnel['auto_tune'] as bool? ?? true,
      slipstreamKeepAliveInterval:
          (slipstream['keep_alive_interval_ms'] as num?)?.toInt() ?? 5000,
      slipstreamCongestionControl:
          slipstream['congestion_control'] as String? ?? 'auto',
      slipstreamGso: slipstream['gso'] as bool? ?? false,
      slipstreamConnectionMethod: method,
      slipstreamSocksUsername: socksUsername.isEmpty ? null : socksUsername,
      slipstreamSocksPassword: socksUsername.isEmpty ? null : slipstreamSocksPassword,
      sshUser: ssh['username'] as String? ?? '',
      sshPass: sshPassword,
      sshAuthMode: ssh['auth_mode'] as String? ?? 'password',
      sshHost: ssh['host'] as String,
      sshPort: (ssh['port'] as num?)?.toInt() ?? 22,
      isCustom: true,
    );
  }

  static void _validateProfile(Map<String, dynamic> profile) {
    final name = profile['name'];
    final protocol = profile['protocol'];
    if (name is! String || name.trim().isEmpty || name.trim().length > 80) {
      throw const FormatException('Profile name must contain 1 to 80 characters.');
    }
    if (protocol != 'dnstt_ssh' && protocol != 'slipstream_ssh') {
      throw FormatException('Unsupported ETUZA protocol: $protocol');
    }
    if (profile['tunnel'] is! Map || profile['resolver'] is! Map || profile['ssh'] is! Map) {
      throw const FormatException('ETUZA profile is missing tunnel, resolver or SSH settings.');
    }

    final tunnel = Map<String, dynamic>.from(profile['tunnel'] as Map);
    final resolver = Map<String, dynamic>.from(profile['resolver'] as Map);
    final ssh = Map<String, dynamic>.from(profile['ssh'] as Map);
    final slipstream = profile['slipstream'] is Map
        ? Map<String, dynamic>.from(profile['slipstream'] as Map)
        : <String, dynamic>{};
    final network = profile['network'] is Map
        ? Map<String, dynamic>.from(profile['network'] as Map)
        : <String, dynamic>{};

    final domain = tunnel['domain'];
    final publicKey = tunnel['public_key'] as String? ?? '';
    if (domain is! String || !_validHost(domain)) {
      throw const FormatException('Tunnel domain is invalid.');
    }
    if (protocol == 'dnstt_ssh' && publicKey.trim().isEmpty) {
      throw const FormatException('DNSTT profiles require a public key.');
    }
    if ((tunnel['transport'] as String? ?? 'udp') != 'udp') {
      throw const FormatException('Only UDP tunnel transport is supported in ETUZA profile version 1.');
    }
    final querySize = (tunnel['dns_query_size'] as num?)?.toInt() ?? 100;
    if (querySize < 64 || querySize > 4096) {
      throw const FormatException('DNS query size must be between 64 and 4096.');
    }

    final resolverHost = resolver['host'];
    final resolverPort = (resolver['port'] as num?)?.toInt();
    if (resolverHost is! String || resolverPort != 53 ||
        (resolver['transport'] as String? ?? 'udp') != 'udp' ||
        DnsValidator.validate('$resolverHost:$resolverPort') != null) {
      throw const FormatException('Resolver must be a valid UDP DNS host on port 53.');
    }

    final sshHost = ssh['host'];
    final sshPort = (ssh['port'] as num?)?.toInt() ?? 22;
    if (sshHost is! String || !_validHost(sshHost) || sshPort < 1 || sshPort > 65535) {
      throw const FormatException('SSH server host or port is invalid.');
    }
    if ((ssh['auth_mode'] as String? ?? 'password') != 'password') {
      throw const FormatException('Only SSH password authentication is supported in ETUZA profile version 1.');
    }

    final method = protocol == 'slipstream_ssh'
        ? (slipstream['connection_method'] as String? ?? 'ssh')
        : 'ssh';
    if (method != 'ssh' && method != 'socks') {
      throw const FormatException('Slipstream connection method must be SSH or SOCKS.');
    }
    final sshUser = ssh['username'] as String? ?? '';
    if ((protocol == 'dnstt_ssh' || method == 'ssh') && sshUser.trim().isEmpty) {
      throw const FormatException('SSH username is required for this connection method.');
    }

    final keepAlive = (slipstream['keep_alive_interval_ms'] as num?)?.toInt() ?? 5000;
    if (keepAlive < 500 || keepAlive > 60000) {
      throw const FormatException('Slipstream keep-alive must be between 500 and 60000 ms.');
    }
    final congestion = slipstream['congestion_control'] as String? ?? 'auto';
    if (!const ['auto', 'bbr', 'cubic'].contains(congestion)) {
      throw const FormatException('Unsupported Slipstream congestion-control mode.');
    }
    final socksUser = slipstream['socks_username'] as String? ?? '';
    if (socksUser.length > 255) {
      throw const FormatException('Slipstream SOCKS username is too long.');
    }

    final mtu = (network['mtu'] as num?)?.toInt() ?? 1400;
    if (mtu < 576 || mtu > 1500) {
      throw const FormatException('MTU must be between 576 and 1500.');
    }
  }

  static (String, int) _splitResolver(String value) {
    var normalized = value.trim();
    if (normalized.toLowerCase().startsWith('udp://')) {
      normalized = normalized.substring(6);
    }
    final separator = normalized.lastIndexOf(':');
    if (separator <= 0) {
      throw const FormatException('Resolver must include a host and port.');
    }
    final host = normalized.substring(0, separator);
    final port = int.tryParse(normalized.substring(separator + 1));
    if (port == null || port < 1 || port > 65535) {
      throw const FormatException('Resolver port is invalid.');
    }
    return (host, port);
  }

  static bool _validHost(String value) {
    final host = value.trim();
    if (host.isEmpty || host.length > 253 ||
        host.contains('://') || host.contains('/') ||
        host.contains(' ') || host.contains('@')) {
      return false;
    }
    return RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9.-]*[A-Za-z0-9])?$').hasMatch(host);
  }
}
