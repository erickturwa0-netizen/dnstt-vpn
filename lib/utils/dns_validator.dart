class DnsValidator {
  static String? validate(String value, {String transport = 'udp'}) {
    final v = value.trim();
    if (v.isEmpty) return 'DNS Resolver is required';
    final mode = transport.toLowerCase();
    if (mode == 'doh' || mode == 'doh3') {
      final uri = Uri.tryParse(v);
      if (uri == null || uri.scheme != 'https' || uri.host.isEmpty) {
        return 'DoH/DoH3 hutumia URL ya HTTPS, mfano https://dns.google/dns-query';
      }
      return null;
    }
    final parts = v.split(':');
    if (parts.length != 2) return 'Tumia host:port';
    final host = parts[0].trim();
    final port = parts[1].trim();
    if (host.isEmpty) return 'DNS host inahitajika';
    final expectedPort = (mode == 'dot' || mode == 'doq' || mode == 'doq-v2' || mode == 'dtls') ? '853' : '53';
    if (port != expectedPort) return 'Port ya ${mode.toUpperCase()} lazima iwe $expectedPort';
    return null;
  }
  static bool isValid(String value, {String transport = 'udp'}) =>
      validate(value, transport: transport) == null;
  static String normalize(String value, {String transport = 'udp'}) {
    final v = value.trim();
    if (v.isEmpty || v.contains('://') || v.contains(':')) return v;
    return '$v:${(['dot', 'doq', 'doq-v2', 'dtls'].contains(transport.toLowerCase())) ? '853' : '53'}';
  }
}