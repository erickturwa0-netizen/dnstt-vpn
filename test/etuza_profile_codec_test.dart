import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import '../lib/models/server.dart';
import '../lib/services/etuza_profile_codec.dart';

void main() {
  group('EtuzaProfileCodec', () {
    test('exports a portable profile without SSH secrets', () {
      final server = Server(
        name: 'Kahama DNSTT',
        type: 'dnstt',
        domain: 'dns.example.com',
        pubkey: 'public-key-value',
        nameserver: '8.8.8.8:53',
        sshHost: 'ssh.example.com',
        sshPort: 22,
        sshUser: 'etuza-user',
        sshPass: 'private-password',
        isCustom: true,
      );

      final encoded = EtuzaProfileCodec.encode(server);
      final json = jsonDecode(encoded) as Map<String, dynamic>;
      final profile = json['profile'] as Map<String, dynamic>;
      final ssh = profile['ssh'] as Map<String, dynamic>;

      expect(json['format'], 'etuza');
      expect(json['version'], 1);
      expect(profile['protocol'], 'dnstt_ssh');
      expect(ssh.containsKey('password'), isFalse);
      expect(encoded.contains('private-password'), isFalse);
    });

    test('imports DNSTT profile and applies a device-local password', () {
      final encoded = EtuzaProfileCodec.encode(Server(
        name: 'Kahama DNSTT',
        type: 'dnstt',
        domain: 'dns.example.com',
        pubkey: 'public-key-value',
        nameserver: '8.8.8.8:53',
        sshHost: 'ssh.example.com',
        sshPort: 22,
        sshUser: 'etuza-user',
        sshPass: 'old-password',
        isCustom: true,
      ));

      final imported = EtuzaProfileCodec.decode(
        encoded,
        sshPassword: 'new-device-password',
      );

      expect(imported.isCustom, isTrue);
      expect(imported.type, 'dnstt');
      expect(imported.domain, 'dns.example.com');
      expect(imported.sshPass, 'new-device-password');
    });

    test('imports Slipstream and keeps SOCKS password out of the file', () {
      final server = Server(
        name: 'Slipstream',
        type: 'slipstream',
        domain: 'slip.example.com',
        pubkey: '',
        nameserver: '8.8.8.8:53',
        sshHost: 'ssh.example.com',
        sshPort: 22,
        sshUser: 'ssh-user',
        sshPass: 'ssh-secret',
        slipstreamConnectionMethod: 'socks',
        slipstreamSocksUsername: 'proxy-user',
        slipstreamSocksPassword: 'proxy-secret',
        isCustom: true,
      );

      final encoded = EtuzaProfileCodec.encode(server);
      expect(encoded.contains('ssh-secret'), isFalse);
      expect(encoded.contains('proxy-secret'), isFalse);

      final imported = EtuzaProfileCodec.decode(
        encoded,
        slipstreamSocksPassword: 'local-proxy-secret',
      );
      expect(imported.type, 'slipstream');
      expect(imported.slipstreamConnectionMethod, 'socks');
      expect(imported.slipstreamSocksPassword, 'local-proxy-secret');
    });

    test('rejects unsupported protocols and bad DNS resolver ports', () {
      final encoded = EtuzaProfileCodec.encode(Server(
        name: 'Kahama DNSTT',
        type: 'dnstt',
        domain: 'dns.example.com',
        pubkey: 'public-key-value',
        nameserver: '8.8.8.8:53',
        sshHost: 'ssh.example.com',
        sshPort: 22,
        sshUser: 'etuza-user',
        sshPass: 'private-password',
        isCustom: true,
      ));
      final invalidProtocol = encoded.replaceFirst('dnstt_ssh', 'slowdns_vless');
      expect(
        () => EtuzaProfileCodec.decode(invalidProtocol, sshPassword: 'x'),
        throwsFormatException,
      );

      final invalidResolver = encoded.replaceFirst('"port": 53', '"port": 5353');
      expect(
        () => EtuzaProfileCodec.decode(invalidResolver, sshPassword: 'x'),
        throwsFormatException,
      );
    });
  });
}
