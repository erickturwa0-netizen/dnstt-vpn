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

  List<Server> get servers => [
        ..._customServers,
        ..._remoteServers.where((s) =>
            s.isActive && !_customServers.any((custom) =>
                custom.id != null && custom.id == s.id)),
      ];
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

          // Accept the two DNS-tunnel transports implemented by ETUZA.
          // Other profiles (for example VLESS) remain excluded from this engine.
          final profileProtocol = (item['protocol'] as String? ??
                  item['type'] as String? ??
                  'DNSTT').toUpperCase();
          final suppliedTransport = (item['transport'] as String? ?? '').toLowerCase();
          final isSlipstream = profileProtocol.contains('SLIPSTREAM') ||
              suppliedTransport == 'slipstream';
          final isDnstt = profileProtocol.contains('DNSTT') && !isSlipstream;
          if (!isDnstt && !isSlipstream) continue;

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
                  '169.255.187.58:53').trim();
          if (ns.toLowerCase().startsWith('udp://')) ns = ns.substring(6);
          if (ns.isNotEmpty && !ns.contains(':')) ns = '${ns}:53';

          final rawTransport = isSlipstream
              ? 'slipstream'
              : (item['dnsTransport'] as String? ??
                  item['transport'] as String? ??
                  'UDP').toLowerCase();
          final active = item['isActive'] as bool? ??
              item['enabled'] as bool? ??
              item['active'] as bool? ??
              true;

          if (!active || (rawTransport != 'udp' && rawTransport != 'slipstream')) continue;
          if (name.isEmpty || domain.isEmpty || (!isSlipstream && pubkey.isEmpty) ||
              sshUser.isEmpty || sshPass.isEmpty || sshHost.isEmpty ||
              sshPort < 1 || sshPort > 65535 || !ns.endsWith(':53')) {
            debugPrint('ETUZA: skipped invalid DNS-tunnel profile "$name"');
            continue;
          }

          final normalized = <String, dynamic>{
            'id': item['id'],
            'name': name,
            'type': isSlipstream ? 'slipstream' : 'dnstt',
            'domain': domain,
            'pubkey': pubkey,
            'nameserver': ns,
            'transport': rawTransport,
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
          throw const FormatException('No compatible active DNSTT + SSH or Slipstream + SSH profiles were found in ETUZA Server Manager');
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
    if (idx >= 0 && _customServers[idx].configLocked) {
      throw StateError('This imported configuration is read-only.');
    }
    final updated = server.copyWith(isCustom: true);
    if (idx < 0) {
      // Editing a server-list entry creates a local custom copy instead of
      // mutating the remote server feed.
      _customServers = [..._customServers, updated];
    } else {
      _customServers = List.from(_customServers)..[idx] = updated;
    }
    if (_selected?.id == server.id) _selected = updated;
    await _saveCustom();
    notifyListeners();
  }

  Future<Server> importVpnConfig(
    String link, {
    String? password,
    required String currentHwid,
  }) async {
    final payload = await ConfigCrypto.decryptPayload(link, password: password);
    if (payload['format'] != 'etuza-vpn-config' || payload['schema'] != 1) {
      throw const FormatException('Unsupported ETUZA VPN config format.');
    }

    final profileValue = payload['profile'];
    final policyValue = payload['policy'];
    if (profileValue is! Map || policyValue is! Map) {
      throw const FormatException('The VPN config is incomplete.');
    }
    final profile = Map<String, dynamic>.from(profileValue);
    final policy = Map<String, dynamic>.from(policyValue);

    final hwidEnabled = policy['hwidEnabled'] == true;
    final expectedHwid = (policy['hwid'] as String? ?? '').trim();
    if (hwidEnabled) {
      if (expectedHwid.isEmpty || currentHwid.trim().isEmpty ||
          expectedHwid != currentHwid.trim()) {
        throw const FormatException(
          'HWID LOCK: this config is registered to another device.',
        );
      }
    }

    DateTime? expiresAt;
    if (policy['expiryEnabled'] == true) {
      final rawExpiry = policy['expiresAt'] as String? ?? '';
      expiresAt = DateTime.tryParse(rawExpiry);
      if (expiresAt == null) {
        throw const FormatException('The config expiry date is invalid.');
      }
      if (!DateTime.now().isBefore(expiresAt)) {
        throw const FormatException('This VPN config has expired.');
      }
    }

    final name = (profile['name'] as String? ?? '').trim();
    final domain = (profile['domain'] as String? ?? '').trim();
    final pubkey = (profile['pubkey'] as String? ?? '').trim();
    final profileTransport = (profile['transport'] as String? ??
            profile['dnsTransport'] as String? ?? 'udp').toLowerCase();
    final isSlipstream = profileTransport == 'slipstream';
    final sshUser = (profile['ssh_user'] as String? ??
            profile['sshUser'] as String? ?? '').trim();
    final sshPass = profile['ssh_pass'] as String? ??
        profile['sshPass'] as String? ?? '';
    final sshHost = (profile['ssh_host'] as String? ??
            profile['sshHost'] as String? ?? '').trim();
    final sshPort = (profile['ssh_port'] as num?)?.toInt() ??
        (profile['sshPort'] as num?)?.toInt() ?? 22;
    final nameserver = DnsValidator.normalize((profile['nameserver'] as String? ?? '169.255.187.58:53').trim());

    if (name.isEmpty || domain.isEmpty || (!isSlipstream && pubkey.isEmpty) ||
        sshUser.isEmpty || sshPass.isEmpty || sshHost.isEmpty ||
        sshPort < 1 || sshPort > 65535 ||
        DnsValidator.validate(nameserver) != null) {
      throw const FormatException('The imported DNSTT/SSH profile is invalid.');
    }

    final server = Server(
      name: name,
      type: isSlipstream ? 'slipstream' : 'dnstt',
      domain: domain,
      pubkey: pubkey,
      nameserver: nameserver,
      transport: isSlipstream ? 'slipstream' : 'udp',
      dnsQuerySize: (profile['dnsQuerySize'] as num?)?.toInt() ?? 100,
      authoritativeMode: profile['authoritativeMode'] as bool? ?? true,
      autoTune: profile['autoTune'] as bool? ?? true,
      country: profile['country'] as String? ?? 'XX',
      sshUser: sshUser,
      sshPass: sshPass,
      sshAuthMode: (profile['ssh_auth_mode'] as String? ??
          profile['sshAuthMode'] as String? ?? 'password').toLowerCase(),
      sshHost: sshHost,
      sshPort: sshPort,
      isCustom: true,
      id: 'import_${DateTime.now().microsecondsSinceEpoch}',
      configLocked: policy['lockConfig'] == true,
      configHwid: hwidEnabled ? expectedHwid : null,
      configExpiresAt: expiresAt,
      configNote: policy['noteEnabled'] == true
          ? (policy['note'] as String? ?? '').trim()
          : null,
    );

    _customServers = [..._customServers, server];
    _selected = server;
    await _saveCustom();
    notifyListeners();
    return server;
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


}
