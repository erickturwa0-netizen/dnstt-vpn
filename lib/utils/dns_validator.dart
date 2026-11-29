class DnsValidator {
  static String? validate(String value) {
    final v = value.trim();
    if (v.isEmpty) return 'DNS Resolver is required';
    if (!v.contains(':')) {
      return 'DNS Resolver lazima iishie na :53 - Mfano: 8.8.8.8:53';
    }
    final parts = v.split(':');
    if (parts.length != 2) {
      return 'Format sahihi: IP:53  Mfano: 8.8.8.8:53';
    }
    final host = parts[0].trim();
    final port = parts[1].trim();
    if (host.isEmpty) return 'IP address inahitajika';
    final ipParts = host.split('.');
    if (ipParts.length == 4) {
      for (final p in ipParts) {
        final n = int.tryParse(p);
        if (n == null || n < 0 || n > 255) {
          return 'IP address si sahihi';
        }
      }
    }
    if (port != '53') {
      return 'Port lazima iwe 53';
    }
    return null;
  }

  static bool isValid(String value) => validate(value) == null;

  static String normalize(String value) {
    final v = value.trim();
    if (v.isEmpty) return v;
    if (!v.contains(':')) return '$v:53';
    return v;
  }
}
