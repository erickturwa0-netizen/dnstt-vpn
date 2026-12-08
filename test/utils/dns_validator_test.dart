import 'package:flutter_test/flutter_test.dart';
import 'package:dnstt_vpn/utils/dns_validator.dart';

void main() {
  group('SuperDNS UDP resolver input', () {
    test('normalizes udp:// IPv4 resolver to port 53', () {
      expect(DnsValidator.validate('udp://8.8.8.8'), isNull);
      expect(DnsValidator.normalize('udp://8.8.8.8'), '8.8.8.8:53');
    });

    test('accepts the ETUZA default resolver address', () {
      expect(DnsValidator.validate('169.255.187.58'), isNull);
      expect(DnsValidator.normalize('169.255.187.58'), '169.255.187.58:53');
    });

    test('accepts explicit UDP port 53', () {
      expect(DnsValidator.validate('8.8.8.8:53'), isNull);
      expect(DnsValidator.normalize('8.8.8.8:53'), '8.8.8.8:53');
    });

    test('accepts DNS hostname', () {
      expect(DnsValidator.validate('dns.google'), isNull);
      expect(DnsValidator.normalize('dns.google'), 'dns.google:53');
    });

    test('rejects DoH and DoT until the tunnel engine has adapters', () {
      expect(DnsValidator.validate('https://dns.google/dns-query'), isNotNull);
      expect(DnsValidator.validate('tls://dns.google'), isNotNull);
      expect(DnsValidator.validate('dot://dns.google'), isNotNull);
    });

    test('rejects ports other than 53', () {
      expect(DnsValidator.validate('8.8.8.8:5353'), isNotNull);
    });
  });
}
