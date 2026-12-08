import 'package:flutter_test/flutter_test.dart';
import 'package:dnstt_vpn/utils/dns_validator.dart';

void main() {
  group('DNS resolver input', () {
    test('accepts an explicit UDP port 53', () {
      expect(DnsValidator.validate('8.8.8.8:53'), isNull);
    });

    test('requires the resolver port to be explicit', () {
      expect(DnsValidator.validate('8.8.8.8'), isNotNull);
    });

    test('rejects ports other than 53', () {
      expect(DnsValidator.validate('8.8.8.8:5353'), isNotNull);
    });
  });
}
