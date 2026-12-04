import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/server.dart';
import '../utils/dns_validator.dart';
import '../utils/config_crypto.dart';

class ServerProvider extends ChangeNotifier {
  static const String serversUrl =
      'https://etuza.floot.app/_api/public-servers';

  List<Server> _remoteServers = [];
  List<Server> _customServers = [];
  Server? _selected;
  bool _loading = false;
  String? _error;
  int _lastUpdatedCount = 0;
  int get lastUpdatedCount => _lastUpdatedCount;

  List<Server> get servers => [..._customServers, ..._remoteServers.where((s) => s.isActive)];
  List<Server> get customServers => List.unmodifiable(_customServers);
  Server? get selected => _selected;
  bool get loading => _loading;
  String? get error => _error;

  Future<void> loadServers() async {
    await _loadCustom();
    final prefs = await SharedPreferences.getInstance();
    final cached = prefs.getString('servers_json');
    if (cached != null) {
      try {
        _remoteServers = (jsonDecode(cached) as List)
            .map((e) => Server.fromJson(e as Map<String, dynamic>))
            .toList();
        if (_selected == null && servers.isNotEmpty) _selected = servers.first;
        notifyListeners();
      } catch (_) {}
    }
    await updateServers(silent: true);
  }

  Future<void> _loadCustom() async {
    final prefs = await SharedPreferences.getInstance();
    final raw = prefs.getString('custom_servers_json');
    if (raw == null) return;
    try {
      _customServers = (jsonDecode(raw) as List)
          .map((e) => Server.fromJson(e as Map<String, dynamic>, custom: true))
          .toList();
    } catch (_) {}
  }

  Future<void> _saveCustom() async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('custom_servers_json', jsonEncode(_customServers.map((s) => s.toJson()).toList()));
  }

  Future<bool> updateServers({bool silent = false}) async {
    if (!silent) { _loading = true; _error = null; notifyListeners(); }
    try {
      final res = await http.get(Uri.parse(serversUrl)).timeout(const Duration(seconds: 15));
      if (res.statusCode == 200) {
        final decoded = jsonDecode(res.body);
        // ETUZA website returns { version, updatedAt, servers: [...] }.
        // Keep accepting the legacy plain JSON array for backwards compatibility.
        final dynamic serverRows = decoded is List
            ? decoded
            : decoded is Map<String, dynamic>
                ? decoded['servers']
                : null;
        if (serverRows is! List) {
          throw const FormatException('Expected a server list from ETUZA website');
        }

        final parsed = <Server>[];
        for (final item in serverRows) {
          if (item is! Map<String, dynamic>) continue;

          // This Android engine currently supports DNSTT + SSH only.
          // Ignore VLESS profiles rather than letting one unsupported profile
          // invalidate every usable DNSTT server in the feed.
          final profileProtocol = (item['protocol'] as String? ??
                  item['type'] as String? ??
                  'DNSTT').toUpperCase();
          if (profileProtocol != 'DNSTT') continue;

          final name = (item['name'] as String? ?? '').trim();
          final domain = (item['dnsQuery'] as String? ??
                  item['domain'] as String? ??
                  item['host'] as String? ??
                  '').trim();
          final pubkey = (item['publicKey'] as String? ??
                  item['pubkey'] as String? ??
                  '').trim();
          final sshUser = (item['sshUsername'] as String? ??
                  item['ssh_user'] as String? ??
                  item['sshUser'] as String? ??
                  '').trim();
          final sshPass = (item['sshPassword'] as String? ??
                  item['ssh_pass'] as String? ??
                  item['sshPass'] as String? ??
                  '').trim();
          final sshAuthMode = (item['sshAuthMode'] as String? ??
                  item['ssh_auth_mode'] as String? ??
                  'password').toLowerCase();
          final sshHost = (item['sshHost'] as String? ??
                  item['ssh_host'] as String? ??
                  item['sshServer'] as String? ??
                  item['ssh_server'] as String? ??
                  item['host'] as String? ??
                  '').trim();
          final sshPort = (item['sshPort'] as num?)?.toInt() ??
              (item['ssh_port'] as num?)?.toInt() ?? 22;
          var ns = (item['resolver'] as String? ??
                  item['nameserver'] as String? ??
                  '8.8.8.8:53').trim();
          if (ns.isNotEmpty && !ns.contains(':')) ns = '${ns}:53';

          final rawTransport = (item['dnsTransport'] as String? ??
                  item['transport'] as String? ??
                  'UDP').toLowerCase();
          final active = item['isActive'] as bool? ??
              item['enabled'] as bool? ??
              item['active'] as bool? ??
              true;

          if (!active || rawTransport != 'udp') continue;
          if (name.isEmpty || domain.isEmpty || pubkey.isEmpty ||
              sshUser.isEmpty || sshPass.isEmpty || sshHost.isEmpty ||
              sshPort < 1 || sshPort > 65535 || !ns.endsWith(':53')) {
            debugPrint('ETUZA: skipped invalid DNSTT profile "$name"');
            continue;
          }

          final normalized = <String, dynamic>{
            'id': item['id'],
            'name': name,
            'type': 'dnstt',
            'domain': domain,
            'pubkey': pubkey,
            'nameserver': ns,
            'transport': 'udp',
            'dnsQuerySize': item['dnsQuerySize'] as num? ?? 100,
            'authoritativeMode': item['authoritativeMode'] as bool? ?? true,
            'autoTune': item['autoTune'] as bool? ?? true,
            'country': item['countryCode'] as String? ??
                item['country'] as String? ?? 'XX',
            'isActive': true,
            'ssh_user': sshUser,
            'ssh_pass': sshPass,
            'ssh_auth_mode': sshAuthMode,
            'ssh_host': sshHost,
            'ssh_port': sshPort,
          };
          parsed.add(Server.fromJson(normalized));
        }
        if (parsed.isEmpty && serverRows.isNotEmpty) {
          throw const FormatException('No compatible active DNSTT + SSH profiles were found in ETUZA Server Manager');
        }
        _remoteServers = parsed;
        _lastUpdatedCount = parsed.length;
        final prefs = await SharedPreferences.getInstance();
        await prefs.setString('servers_json', jsonEncode(parsed.map((s) => s.toJson()).toList()));
        if (_selected == null || (_selected!.isCustom == false &&
            !parsed.any((s) => s.id == _selected!.id))) {
          _selected = servers.isNotEmpty ? servers.first : null;
        }
        _error = null;
        _loading = false;
        notifyListeners();
        return true;
      }
      _error = 'Failed (${res.statusCode})';
    } catch (e) {
      _error = e.toString();
    }
    _loading = false;
    notifyListeners();
    return false;
  }

  void selectServer(Server server) { _selected = server; notifyListeners(); }

  List<Server> search(String query) {
    if (query.isEmpty) return servers;
    final q = query.toLowerCase();
    return servers.where((s) =>
        s.name.toLowerCase().contains(q) ||
        s.country.toLowerCase().contains(q) ||
        s.domain.toLowerCase().contains(q)).toList();
  }

  Future<void> addCustom(Server server) async {
    final withId = server.copyWith(isCustom: true, id: server.id ?? DateTime.now().millisecondsSinceEpoch.toString());
    _customServers = [..._customServers, withId];
    _selected = withId;
    await _saveCustom();
    notifyListeners();
  }

  Future<void> updateCustom(Server server) async {
    final idx = _customServers.indexWhere((s) => s.id == server.id);
    if (idx < 0) return;
    _customServers = List.from(_customServers)..[idx] = server.copyWith(isCustom: true);
    if (_selected?.id == server.id) _selected = _customServers[idx];
    await _saveCustom();
    notifyListeners();
  }

  Future<void> deleteCustom(String id) async {
    _customServers = _customServers.where((s) => s.id != id).toList();
    if (_selected?.id == id) _selected = servers.isNotEmpty ? servers.first : null;
    await _saveCustom();
    notifyListeners();
  }

  Future<void> clearAllCustom() async {
    _customServers = [];
    if (_selected?.isCustom == true) _selected = _remoteServers.isNotEmpty ? _remoteServers.first : null;
    await _saveCustom();
    notifyListeners();
  }

  String exportEncryptedJson() {
    return ConfigCrypto.encrypt(jsonEncode(servers.map((s) => s.toJson()).toList()));
  }

  Future<int> importFromContent(String content) async {
    String plain = content.trim();
    if (ConfigCrypto.looksEncrypted(plain)) {
      plain = ConfigCrypto.decrypt(plain);
    }
    final decoded = jsonDecode(plain);
    if (decoded is! List) throw FormatException('Invalid Config File');
    final added = <Server>[];
    for (final item in decoded) {
      if (item is! Map<String, dynamic>) continue;
      final name = item['name'] as String? ?? '';
      final domain = item['domain'] as String? ?? '';
      final pubkey = item['pubkey'] as String? ?? '';
      final sshUser = item['ssh_user'] as String? ?? item['sshUser'] as String? ?? '';
      final sshPass = item['ssh_pass'] as String? ?? item['sshPass'] as String? ?? '';
      final sshAuthMode = (item['ssh_auth_mode'] as String? ?? item['sshAuthMode'] as String? ?? 'password').toLowerCase();
      final sshHost = item['ssh_host'] as String? ?? item['sshHost'] as String? ?? '';
      final sshPort = (item['ssh_port'] as num?)?.toInt() ?? (item['sshPort'] as num?)?.toInt() ?? 22;
      var ns = item['nameserver'] as String? ?? '';
      if (name.isEmpty || domain.isEmpty || pubkey.isEmpty || sshUser.isEmpty || sshPass.isEmpty || sshHost.isEmpty) continue;
      if (ns.isNotEmpty && !ns.contains(':')) ns = '${ns}:53';
      if (DnsValidator.validate(ns) != null) continue;
      added.add(Server(
        name: name, domain: domain, pubkey: pubkey, nameserver: ns,
        transport: item['transport'] as String? ?? 'udp',
        country: item['country'] as String? ?? 'XX',
        sshUser: sshUser, sshPass: sshPass, sshAuthMode: sshAuthMode,
        sshHost: sshHost, sshPort: sshPort, isCustom: true,
        id: '${DateTime.now().millisecondsSinceEpoch}_${added.length}',
      ));
    }
    if (added.isEmpty) throw FormatException('Invalid Config File');
    _customServers = [..._customServers, ...added];
    await _saveCustom();
    notifyListeners();
    return added.length;
  }
}
