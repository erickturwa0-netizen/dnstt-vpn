class DnsValidator {
  static String? validate(String value) {
    var v = value.trim();
    if (v.isEmpty) return 'DNS Resolver is required';
    if (v.toLowerCase() == 'auto') return null;

    if (v.toLowerCase().startsWith('udp://')) {
      v = v.substring(6);
    } else if (v.contains('://')) {
      return 'DNSTT SuperDNS currently supports UDP only. Use udp://IP or IP:53.';
    }

    final parts = v.split(':');
    if (parts.length > 2) {
      return 'Format sahihi: udp://IP au IP:53';
    }
    final host = parts[0].trim();
    final port = parts.length == 2 ? parts[1].trim() : '53';
    if (host.isEmpty) return 'DNS resolver address inahitajika';

    final ipParts = host.split('.');
    final isIpv4 = ipParts.length == 4 && ipParts.every((part) {
      final n = int.tryParse(part);
      return n != null && n >= 0 && n <= 255;
    });
    final isHostname = host.length <= 253 &&
        host.split('.').every((label) =>
            label.isNotEmpty &&
            label.length <= 63 &&
            RegExp(r'^[A-Za-z0-9](?:[A-Za-z0-9-]*[A-Za-z0-9])?$').hasMatch(label));
    if (!isIpv4 && !isHostname) {
      return 'Tumia IPv4 au hostname sahihi ya DNS resolver.';
    }
    if (port != '53') {
      return 'Port ya DNS kwa DNSTT lazima iwe 53.';
    }
    return null;
  }

  static bool isValid(String value) => validate(value) == null;

  static String normalize(String value) {
    var v = value.trim();
    if (v.toLowerCase().startsWith('udp://')) v = v.substring(6);
    if (v.isEmpty || v.toLowerCase() == 'auto') return v;
    if (!v.contains(':')) return '$v:53';
    return v;
  }
}
