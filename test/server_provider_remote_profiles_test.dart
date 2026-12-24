import 'package:flutter_test/flutter_test.dart';
import '../lib/providers/server_provider.dart';

void main() {
  group('parseRemoteServerProfiles', () {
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

    test('does not expose disabled website profiles', () {
      final profile = <String, dynamic>{
        'id': 'dnstt-off',
        'name': 'Disabled DNSTT',
        'tunnel_type': 'dnstt_ssh',
        'domain': 'dns.example.com',
        'public_key': 'public-key',
        'host': 'ssh.example.com',
        'ssh_username': 'user',
        'ssh_password': 'pass',
        'ssh_port': 22,
        'dns_transport': 'udp',
        'dns_resolver': '8.8.8.8',
        'enabled': false,
      };

      expect(parseRemoteServerProfiles([profile]), isEmpty);
    });

    test('does not expose legacy Slow DNS VLESS profiles', () {
      final profile = <String, dynamic>{
        'id': 'legacy-vless',
        'name': 'Legacy VLESS',
        'tunnel_type': 'slowdns_vless',
        'domain': 'dns.example.com',
        'enabled': true,
      };

      expect(parseRemoteServerProfiles([profile]), isEmpty);
    });
  });
}
