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

  String _readServerString(Map<String, dynamic> item, List<String> keys, {String fallback = ''}) {
    for (final key in keys) {
      final value = item[key];
      if (value == null) continue;
      final text = value.toString().trim();
      if (text.isNotEmpty) return text;
    }
    return fallback;
  }

  Future<bool> updateServers({bool silent = false}) async {
    if (!silent) { _loading = true; _error = null; notifyListeners(); }
    try {
      final res = await http.get(
        Uri.parse(serversUrl),
        headers: const {'Accept': 'application/json', 'Cache-Control': 'no-cache'},
      ).timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        throw Exception('ETUZA Server Manager HTTP ${res.statusCode}');
      }

      final dynamic decoded = jsonDecode(res.body);
      final List<dynamic> serverItems;
      int? remoteVersion;
      if (decoded is Map<String, dynamic>) {
        remoteVersion = (decoded['version'] as num?)?.toInt();
        final items = decoded['servers'];
        if (items is! List) throw const FormatException('Server Manager response has no servers list');
        serverItems = items;
      } else if (decoded is List) {
        // Accept the old array format during migration, but always fetch from ETUZA website.
        serverItems = decoded;
      } else {
        throw const FormatException('Invalid ETUZA server response');
      }

      final parsed = <Server>[];
      String? defaultServerId;
      for (final item in serverItems) {
        if (item is! Map) continue;
        final raw = Map<String, dynamic>.from(item);
        final protocol = _readServerString(raw, ['protocol', 'type'], fallback: 'DNSTT').toUpperCase();
        // This build currently has the DNSTT + SSH engine; do not feed VLESS records to it.
        if (!protocol.contains('DNSTT')) continue;

        final name = _readServerString(raw, ['name']);
        final domain = _readServerString(raw, ['host', 'domain']);
        final pubkey = _readServerString(raw, ['publicKey', 'pubkey']);
        final sshUser = _readServerString(raw, ['sshUsername', 'ssh_user', 'sshUser']);
        final sshPass = _readServerString(raw, ['sshPassword', 'ssh_pass', 'sshPass']);
        final dnsTransport = _readServerString(raw, ['dnsTransport', 'dns_transport'], fallback: 'udp')
            .toLowerCase().replaceAll('_', '-');
        var nameserver = _readServerString(raw, ['resolver', 'nameserver']);
        if (nameserver.isNotEmpty) {
          nameserver = DnsValidator.normalize(nameserver, transport: dnsTransport);
        }

        if (name.isEmpty || domain.isEmpty || pubkey.isEmpty || sshUser.isEmpty || sshPass.isEmpty ||
            DnsValidator.validate(nameserver, transport: dnsTransport) != null) {
          continue;
        }
        final enabled = (raw['enabled'] as bool?) ?? (raw['isActive'] as bool?) ?? true;
        if (!enabled) continue;

        final normalized = <String, dynamic>{
          'id': raw['id']?.toString(),
          'name': name,
          'type': 'dnstt',
          'domain': domain,
          'pubkey': pubkey,
          'nameserver': nameserver,
          // DNSTT's tunnel transport is UDP; dnsTransport is the selected DNS resolver mode.
          'transport': 'udp',
          'dnsTransport': dnsTransport,
          'authoritativeMode': raw['authoritativeMode'] is bool ? raw['authoritativeMode'] : true,
          'autoTune': raw['autoTune'] is bool ? raw['autoTune'] : true,
          'resolverFailover': raw['resolverFailover'] is bool ? raw['resolverFailover'] : true,
          'dnsQuerySize': raw['dnsQuerySize']?.toString() ?? 'Full',
          'country': raw['country']?.toString() ?? 'XX',
          'isActive': true,
          'isLocked': true,
          'ssh_user': sshUser,
          'ssh_pass': sshPass,
          'expiresAt': raw['expiresAt'],
        };
        final server = Server.fromJson(normalized);
        if (!server.isExpired) {
          parsed.add(server);
          if (defaultServerId == null && raw['isDefault'] == true) {
            defaultServerId = server.id;
          }
        }
      }

      if (parsed.isEmpty) {
        throw const FormatException('Hakuna DNSTT server profile halali iliyochapishwa kwenye ETUZA website');
      }

      final oldSelected = _selected;
      _remoteServers = parsed;
      _lastUpdatedCount = parsed.length;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('servers_json', jsonEncode(parsed.map((s) => s.toJson()).toList()));
      if (remoteVersion != null) {
        await prefs.setInt('remote_server_config_version', remoteVersion);
      }

      // Keep a selected custom profile; otherwise refresh the selected remote profile by ID/name.
      if (oldSelected == null || !oldSelected.isCustom) {
        Server? match;
        for (final candidate in parsed) {
          if ((oldSelected?.id != null && candidate.id == oldSelected!.id) ||
              (oldSelected != null && candidate.name == oldSelected.name)) {
            match = candidate;
            break;
          }
        }
        if (match == null && defaultServerId != null) {
          for (final candidate in parsed) {
            if (candidate.id == defaultServerId) { match = candidate; break; }
          }
        }
        _selected = match ?? parsed.first;
      }
      _error = null;
      _loading = false;
      notifyListeners();
      return true;
    } catch (e) {
      _error = e is FormatException ? e.message : e.toString().replaceFirst('Exception: ', '');
    }
    _loading = false;
    notifyListeners();
    return false;
  }
  void selectServer(Server server) {
    if (server.isExpired) return;
    _selected = server;
    notifyListeners();
  }

  List<Server> search(String query) {
    if (query.isEmpty) return servers;
    final q = query.toLowerCase();
    return servers.where((s) =>
        s.name.toLowerCase().contains(q) ||
        s.country.toLowerCase().contains(q) ||
        (!s.isLocked && s.domain.toLowerCase().contains(q))).toList();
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
    if (idx < 0 || _customServers[idx].isLocked) return;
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

  Future<int> importFromContent(String content, {String? password}) async {
    final trimmed = content.trim();
    List<dynamic> serverItems;
    bool locked = false;
    DateTime? expiresAt;

    if (ConfigCrypto.isBundle(trimmed)) {
      final payload = await ConfigCrypto.openBundle(trimmed, password: password);
      final server = payload['server'];
      if (server is! Map<String, dynamic>) {
        throw const FormatException('Invalid server configuration');
      }
      serverItems = [server];
      locked = payload['locked'] == true;
      expiresAt = DateTime.parse(payload['expiresAt'] as String).toLocal();
    } else {
      final decoded = jsonDecode(trimmed);
      if (decoded is! List) throw const FormatException('Invalid Config File');
      serverItems = decoded;
    }

    final added = <Server>[];
    for (final item in serverItems) {
      if (item is! Map<String, dynamic>) continue;
      final name = item['name'] as String? ?? '';
      final domain = item['domain'] as String? ?? '';
      final pubkey = item['pubkey'] as String? ?? '';
      final sshUser = item['ssh_user'] as String? ?? item['sshUser'] as String? ?? '';
      final sshPass = item['ssh_pass'] as String? ?? item['sshPass'] as String? ?? '';
      var ns = item['nameserver'] as String? ?? '';
      if (name.isEmpty || domain.isEmpty || pubkey.isEmpty || sshUser.isEmpty || sshPass.isEmpty) continue;
      final dnsTransport = (item['dnsTransport'] as String? ?? 'udp').toLowerCase();
      if (ns.isNotEmpty && !ns.contains(':') && dnsTransport != 'doh' && dnsTransport != 'doh3') {
        ns = ns + ((dnsTransport == 'dot' || dnsTransport == 'doq') ? ':853' : ':53');
      }
      if (DnsValidator.validate(ns, transport: dnsTransport) != null) continue;
      added.add(Server(
        name: name,
        type: item['type'] as String? ?? 'dnstt',
        domain: domain,
        pubkey: pubkey,
        nameserver: ns,
        transport: item['transport'] as String? ?? 'udp',
        dnsTransport: item['dnsTransport'] as String? ?? 'udp',
        authoritativeMode: item['authoritativeMode'] as bool? ?? true,
        autoTune: item['autoTune'] as bool? ?? true,
        dnsQuerySize: item['dnsQuerySize'] as String? ?? 'Full',
        country: item['country'] as String? ?? 'XX',
        sshUser: sshUser,
        sshPass: sshPass,
        deviceHwid: (item['deviceHwid'] as String? ?? item['hwid'] as String? ?? '').trim(),
        isCustom: true,
        isLocked: locked,
        expiresAt: expiresAt,
        id: DateTime.now().millisecondsSinceEpoch.toString() + '_' + added.length.toString(),
      ));
    }
    if (added.isEmpty) throw const FormatException('Invalid Config File');
    _customServers = [..._customServers, ...added];
    await _saveCustom();
    notifyListeners();
    return added.length;
  }
}
