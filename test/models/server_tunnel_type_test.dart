import 'package:flutter_test/flutter_test.dart';
import 'package:dnstt_vpn/models/server.dart';

void main() {
  group('Website server profile tunnel type mapping', () {
    test('maps Slipstream website enum to the native Slipstream type', () {
      final server = Server.fromJson({
        'id': 'profile-slipstream',
        'name': 'Slipstream server',
        'tunnel_type': 'slipstream_ssh',
        'domain': 'tunnel.example.com',
        'dns_resolver': '1.1.1.1:53',
        'ssh_username': 'vpn-user',
        'ssh_password': 'secret',
        'host': 'ssh.example.com',
        'ssh_port': 22,
      });

      expect(server.type, 'slipstream');
      expect(server.sshHost, 'ssh.example.com');
      expect(server.sshUser, 'vpn-user');
      expect(server.sshPass, 'secret');
      expect(server.slipstreamKeepAliveInterval, 5000);
      expect(server.slipstreamCongestionControl, 'auto');
      expect(server.slipstreamGso, false);
      expect(server.slipstreamConnectionMethod, 'ssh');
    });

    test('migrates the old 5-second BBR defaults to native Slipstream tuning', () {
      final server = Server.fromJson({
        'name': 'Legacy Slipstream',
        'tunnel_type': 'slipstream_ssh',
        'domain': 'tunnel.example.com',
        'dns_resolver': '8.8.8.8:53',
        'slipstream_keep_alive_interval': 5000,
        'slipstream_congestion_control': 'bbr',
      });

      expect(server.slipstreamKeepAliveInterval, 5000);
      expect(server.slipstreamCongestionControl, 'auto');
    });

    test('uses the adaptive Slipstream baseline even for older custom profiles', () {
      final server = Server.fromJson({
        'name': 'Custom Slipstream',
        'tunnel_type': 'slipstream_ssh',
        'domain': 'tunnel.example.com',
        'dns_resolver': '8.8.8.8:53',
        'slipstream_keep_alive_interval': 1200,
        'slipstream_congestion_control': 'dcubic',
      });

      expect(server.slipstreamKeepAliveInterval, 5000);
      expect(server.slipstreamCongestionControl, 'auto');
    });

    test('maps Slipstream SOCKS profile options and optional credentials', () {
      final server = Server.fromJson({
        'name': 'Slipstream SOCKS',
        'tunnel_type': 'slipstream_ssh',
        'domain': 'tunnel.example.com',
        'dns_resolver': '8.8.8.8:53',
        'slipstream_connection_method': 'socks',
        'slipstream_socks_username': 'proxy-user',
        'slipstream_socks_password': 'proxy-secret',
      });

      expect(server.type, 'slipstream');
      expect(server.slipstreamConnectionMethod, 'socks');
      expect(server.slipstreamSocksUsername, 'proxy-user');
      expect(server.slipstreamSocksPassword, 'proxy-secret');
      expect(server.toJson()['slipstream_connection_method'], 'socks');
      expect(server.toJson()['slipstream_socks_username'], 'proxy-user');
      expect(server.toJson()['slipstream_socks_password'], 'proxy-secret');
    });

    test('maps DNSTT website enum to the native DNSTT type', () {
      final server = Server.fromJson({
        'name': 'DNSTT server',
        'tunnel_type': 'dnstt_ssh',
        'domain': 'dns.example.com',
        'public_key': 'public-key',
        'dns_resolver': '169.255.187.58:53',
        'ssh_username': 'vpn-user',
        'ssh_password': 'secret',
        'host': 'ssh.example.com',
        'ssh_port': 22,
      });

      expect(server.type, 'dnstt');
    });

    test('persists normalized type under the website field name', () {
      final server = Server.fromJson({
        'name': 'Slipstream server',
        'tunnel_type': 'slipstream_ssh',
        'domain': 'tunnel.example.com',
        'dns_resolver': '1.1.1.1:53',
        'ssh_username': 'vpn-user',
        'ssh_password': 'secret',
      });

      // The app normalizes this to "slipstream" internally, then serializes
      // the website/API enum so the website can round-trip the profile.
      expect(server.toJson()['tunnel_type'], 'slipstream_ssh');
      expect(server.toJson()['slipstream_keep_alive_interval'], 5000);
      expect(server.toJson()['slipstream_congestion_control'], 'auto');
      expect(server.toJson()['slipstream_gso'], false);
      expect(server.toJson()['slipstream_connection_method'], 'ssh');
    });
  });
}
