import 'dart:convert';

import 'package:flutter_test/flutter_test.dart';

import '../lib/models/server.dart';
import '../lib/utils/dns_validator.dart';

void main() {
  group('Slow DNS + VLESS profile', () {
    const profileJson = '''
    [
      {
        "name": "Slow DNS - Test",
        "protocol": "VLESS",
        "serverAddress": "127.0.0.1",
        "serverPort": 10086,
        "uuid": "00000000-0000-4000-8000-000000000000",
        "security": "none",
        "network": "WS",
        "wsPath": "/vless",
        "tls": false,
        "sni": "",
        "nsDomain": "slowdns.example.test",
        "publicKey": "aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa",
        "dnsResolvers": ["auto"],
        "dnsTransport": "UDP"
      }
    ]
    ''';

    test('imports VLESS, DNSTT domain, key and automatic resolver', () {
      final decoded = jsonDecode(profileJson) as List<dynamic>;
      final server = Server.fromJson(
        Map<String, dynamic>.from(decoded.single as Map),
        custom: true,
      );

      expect(server.type, 'slowdns_vless');
      expect(server.domain, 'slowdns.example.test');
      expect(server.pubkey, hasLength(64));
      expect(server.vlessServerAddress, '127.0.0.1');
      expect(server.vlessServerPort, 10086);
      expect(server.vlessNetwork, 'ws');
      expect(server.vlessWsPath, '/vless');
      expect(server.vlessTls, isFalse);
      expect(server.nameserver, 'auto');
      expect(server.udpTarget, 'auto');
      expect(server.isCustom, isTrue);
    });

    test('serializes and restores the selected VLESS transport', () {
      final decoded = jsonDecode(profileJson) as List<dynamic>;
      final original = Server.fromJson(
        Map<String, dynamic>.from(decoded.single as Map),
        custom: true,
      );
      final restored = Server.fromJson(original.toJson(), custom: true);

      expect(restored.type, 'slowdns_vless');
      expect(restored.vlessUuid, original.vlessUuid);
      expect(restored.vlessServerPort, original.vlessServerPort);
      expect(restored.vlessWsPath, original.vlessWsPath);
      expect(restored.nameserver, 'auto');
    });
  });

  test('auto is a valid DNS resolver and stays unmodified', () {
    expect(DnsValidator.isValid('auto'), isTrue);
    expect(DnsValidator.normalize('auto'), 'auto');
    expect(DnsValidator.normalize('AUTO'), 'AUTO');
  });
}
