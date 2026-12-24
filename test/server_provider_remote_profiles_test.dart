import 'package:flutter_test/flutter_test.dart';
import '../lib/providers/server_provider.dart';

void main() {
  group('parseRemoteServerProfiles', () {
    final slowDnsVlessProfile = <String, dynamic>{
      'id': 'slowdns-public-01',
      'name': 'Slow DNS - Public',
      'tunnel_type': 'slowdns_vless',
      'domain': 'x.foridul.pp.ua',
      'public_key': 'test-only-dnstt-public-key',
      'dns_transport': 'udp',
      'dns_resolver': 'auto',
      'server_address': '127.0.0.1',
      'server_port': 10086,
      'uuid': '11111111-2222-4333-8444-555555555555',
      'network': 'ws',
      'ws_path': '/vless',
      'security': 'none',
      'tls': false,
      'sni': '',
      'enabled': true,
      'access_code_required': false,
    };

    test('includes website Slow DNS + VLESS profiles without SSH credentials', () {
      final servers = parseRemoteServerProfiles([slowDnsVlessProfile]);

      expect(servers, hasLength(1));
      final server = servers.single;
      expect(server.type, 'slowdns_vless');
      expect(server.name, 'Slow DNS - Public');
      expect(server.domain, 'x.foridul.pp.ua');
      expect(server.pubkey, isNotEmpty);
      expect(server.vlessServerAddress, '127.0.0.1');
      expect(server.vlessServerPort, 10086);
      expect(server.vlessUuid, '11111111-2222-4333-8444-555555555555');
      expect(server.vlessNetwork, 'ws');
      expect(server.vlessWsPath, '/vless');
      expect(server.vlessSecurity, 'none');
      expect(server.vlessTls, isFalse);
      expect(server.nameserver, 'auto');
      expect(server.sshHost, isEmpty);
      expect(server.sshUser, isEmpty);
      expect(server.sshPass, isEmpty);
    });

    test('normalizes the legacy default resolver to AUTO for VLESS profiles', () {
      final profile = Map<String, dynamic>.from(slowDnsVlessProfile)
        ..['dns_resolver'] = '169.255.187.58:53';

      final server = parseRemoteServerProfiles([profile]).single;
      expect(server.nameserver, 'auto');
    });

    test('preserves the existing DNSTT + SSH server mapping', () {
      final profile = <String, dynamic>{
        'id': 'dnstt-01',
        'name': 'DNSTT Legacy',
        'tunnel_type': 'dnstt_ssh',
        'domain': 'dns.example.com',
        'public_key': 'public-key',
        'host': 'ssh.example.com',
        'ssh_username': 'user',
        'ssh_password': 'pass',
        'ssh_port': 22,
        'dns_transport': 'udp',
        'dns_resolver': '8.8.8.8',
        'enabled': true,
      };

      final servers = parseRemoteServerProfiles([profile]);
      expect(servers, hasLength(1));
      expect(servers.single.type, 'dnstt');
      expect(servers.single.nameserver, '8.8.8.8:53');
      expect(servers.single.sshHost, 'ssh.example.com');
      expect(servers.single.sshUser, 'user');
      expect(servers.single.sshPass, 'pass');
    });
  });
}
