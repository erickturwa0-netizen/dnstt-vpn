import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import '../models/server.dart';
import '../utils/dns_validator.dart';
import '../utils/config_crypto.dart';
import '../utils/hardware_id.dart';

class ServerProvider extends ChangeNotifier {
  static const String serversUrl = 'https://etuza.floot.app/_api/public-servers';

  List<Server> _remoteServers = [];
  List<Server> _customServers = [];
  Server? _selected;
  bool _loading = false;
  String? _error;
  int _lastUpdatedCount = 0;
  int get lastUpdatedCount => _lastUpdatedCount;

  List<Server> get servers => [
    ..._remoteServers.where((s) => s.isActive),
    ..._customServers.where((s) => s.isActive),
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
      final res = await http.get(
        Uri.parse(serversUrl),
        headers: const {'Accept': 'application/json', 'Cache-Control': 'no-cache'},
      ).timeout(const Duration(seconds: 20));
      if (res.statusCode != 200) {
        var detail = '';
        try {
          final body = jsonDecode(res.body);
          if (body is Map && body['error'] != null) detail = body['error'].toString();
        } catch (_) {}
        throw FormatException(detail.isNotEmpty
            ? detail
            : 'Server Manager HTTP ${res.statusCode}');
      }
      final decoded = jsonDecode(res.body);
      if (decoded is! Map<String, dynamic> || decoded['servers'] is! List) {
        throw const FormatException('Invalid ETUZA Server Manager response');
      }
      final parsed = <Server>[];
      var skippedWithoutCredentials = 0;
      for (final raw in decoded['servers'] as List) {
        if (raw is! Map) continue;
        final item = Map<String, dynamic>.from(raw);
        final protocol = (item['protocol'] ?? item['type'] ?? 'DNSTT').toString().toUpperCase();
        final expiry = item['expiresAt']?.toString();
        final common = <String, dynamic>{
          'name': (item['name'] ?? 'ETUZA Server').toString(),
          'country': (item['country'] ?? 'XX').toString(),
          'isActive': true,
          'isLocked': true,
          'id': (item['id'] ?? '').toString(),
          if (expiry != null && expiry.isNotEmpty) 'expiresAt': expiry,
        };
        if (protocol.contains('VLESS')) {
          final host = (item['host'] ?? '').toString().trim();
          final uuid = (item['vlessUuid'] ?? '').toString().trim();
          final port = int.tryParse((item['port'] ?? 443).toString()) ?? 443;
          if (host.isEmpty || uuid.isEmpty || port < 1 || port > 65535) continue;
          parsed.add(Server.fromJson({
            ...common,
            'type': 'vless',
            'domain': host,
            'pubkey': '',
            'nameserver': '8.8.8.8:53',
            'ssh_user': '',
            'ssh_pass': '',
            'vlessHost': host,
            'vlessPort': port,
            'vlessUuid': uuid,
            'vlessSni': (item['vlessTlsSni'] ?? host).toString(),
            'vlessHostHeader': (item['vlessWsHost'] ?? item['vlessTlsSni'] ?? host).toString(),
            'vlessPath': (item['vlessWsPath'] ?? '/').toString(),
            'vlessNetwork': 'ws',
            'vlessSecurity': 'tls',
            'vlessFingerprint': 'chrome',
            'vlessAllowInsecure': false,
          }));
        } else {
          // Server credentials are delivered by the ETUZA Server Manager endpoint for runtime connection.
          // The app UI must never render these private fields.
          final sshPass = (item['sshPassword'] ?? item['sshPass'] ?? item['ssh_pass'] ?? item['ssh_password'] ?? '').toString();
          final sshUser = (item['sshUsername'] ?? item['ssh_user'] ?? item['sshUser'] ?? '').toString();
          final host = (item['host'] ?? '').toString().trim();
          final publicKey = (item['publicKey'] ?? item['pubkey'] ?? '').toString();
          if (sshPass.trim().isEmpty) {
            final serverName = common['name'].toString();
            throw FormatException('Password haipo kwa server "$serverName". Weka SSH password kwenye Website Server Manager kisha ujaribu tena.');
          }
          if (host.isEmpty || publicKey.isEmpty || sshUser.isEmpty) {
            skippedWithoutCredentials++;
            continue;
          }
          var resolver = (item['resolver'] ?? '8.8.8.8:53').toString();
          if (!resolver.contains(':')) resolver = '$resolver:53';
          parsed.add(Server.fromJson({
            ...common,
            'type': 'dnstt',
            'domain': host,
            'pubkey': publicKey,
            'nameserver': resolver,
            'transport': 'udp',
            'dnsTransport': (item['dnsTransport'] ?? 'UDP').toString().toLowerCase(),
            'ssh_user': sshUser,
            'ssh_pass': sshPass,
          }));
        }
      }
      if (parsed.isEmpty) {
        if (skippedWithoutCredentials > 0) {
          throw const FormatException('Server profile haijakamilika: host, public key au SSH username haipo.');
        }
        throw const FormatException('Hakuna server profile inayoweza kutumika kwenye website.');
      }
      _remoteServers = parsed;
      _lastUpdatedCount = parsed.length;
      final prefs = await SharedPreferences.getInstance();
      await prefs.setString('servers_json', jsonEncode(parsed.map((s) => s.toJson()).toList()));
      if (_selected?.isCustom != true || !_customServers.any((item) => item.id == _selected?.id)) {
        _selected = parsed.isNotEmpty ? parsed.first : null;
      }
      _error = null;
      _loading = false;
      notifyListeners();
      return true;
    } catch (e) {
      _error = e.toString().replaceFirst('FormatException: ', '');
      _loading = false;
      notifyListeners();
      return false;
    }
  }

  void selectServer(Server server) {
    if (server.isExpired || !servers.any((item) => item.id == server.id && item.name == server.name)) return;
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

  Future<int> importCloudConfig(String url) async {
    final uri = Uri.tryParse(url.trim());
    if (uri == null || !uri.hasScheme || (uri.scheme != 'https' && uri.scheme != 'http') || uri.host.isEmpty) {
      throw const FormatException('Enter a valid Cloud Config URL');
    }
    final response = await http.get(uri, headers: const {'Accept': 'application/json'})
        .timeout(const Duration(seconds: 20));
    if (response.statusCode != 200) {
      throw FormatException('Cloud Config server returned HTTP ${response.statusCode}');
    }
    final decoded = jsonDecode(response.body);
    dynamic payload = decoded;
    if (decoded is Map<String, dynamic>) {
      if (decoded.containsKey('configs')) {
        payload = decoded['configs'];
      } else if (decoded.containsKey('servers')) {
        payload = decoded['servers'];
      }
    }
    if (payload is! List && payload is! Map<String, dynamic>) {
      throw const FormatException('Cloud Config must return a JSON object or list');
    }
    // Cloud Config accepts ETUZA server profiles only, not Tunnel Tweak exports.
    final items = payload is List ? payload : [payload];
    for (final item in items) {
      if (item is Map && (item.containsKey('v2rProtocol') || item.containsKey('v2rHost') || item['tunnelType'] == 'direct_v2r')) {
        throw const FormatException('Tunnel Tweak format is not supported. Publish ETUZA Cloud Config JSON instead.');
      }
    }
    return importFromContent(jsonEncode(payload));
  }

  Future<void> _validateHardwareBinding(Map<String, dynamic> config) async {
    if (config['hardwareIdLock'] != true) return;
    final allowedId = (config['hardwareId'] ?? '').toString().trim();
    if (allowedId.isEmpty) {
      throw const FormatException('This config has an invalid Hardware ID lock.');
    }
    final targetDevice = HardwareId.parseShareText(allowedId);
    final currentId = await HardwareId.getCurrent();
    if (currentId.toLowerCase() != targetDevice.hardwareId.toLowerCase()) {
      throw const FormatException('HARDWARE_ID_MISMATCH: This config is locked to another device.');
    }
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
      await _validateHardwareBinding(server);
      serverItems = [server];
      locked = payload['locked'] == true;
      expiresAt = DateTime.parse(payload['expiresAt'] as String).toLocal();
    } else {
      final decoded = jsonDecode(trimmed);
      if (decoded is Map<String, dynamic> && decoded['configs'] is List) {
        serverItems = decoded['configs'] as List;
      } else if (decoded is Map<String, dynamic> && decoded['servers'] is List) {
        serverItems = decoded['servers'] as List;
      } else if (decoded is Map<String, dynamic>) {
        serverItems = [decoded];
      } else if (decoded is List) {
        serverItems = decoded;
      } else {
        throw const FormatException('Invalid Cloud Config File');
      }
    }

    final added = <Server>[];
    for (final item in serverItems) {
      if (item is! Map<String, dynamic>) continue;
      await _validateHardwareBinding(item);
      final isVless = (item['v2rProtocol'] as String? ?? '').toLowerCase() == 'vless' ||
          (item['type'] as String? ?? '').toLowerCase() == 'vless' ||
          (item['tunnelType'] as String? ?? '').toLowerCase() == 'direct_v2r';
      if (isVless) {
        final host = (item['v2rHost'] as String? ?? item['vlessHost'] as String? ?? '').trim();
        final uuid = (item['v2rUserId'] as String? ?? item['vlessUuid'] as String? ?? '').trim();
        final port = int.tryParse((item['v2rPort'] ?? item['vlessPort'] ?? '443').toString()) ?? 443;
        final sni = (item['v2rTlsSni'] as String? ?? item['vlessSni'] as String? ?? host).trim();
        final hostHeader = (item['v2rHttpHost'] as String? ?? item['vlessHostHeader'] as String? ?? sni).trim();
        final path = (item['v2rHttpPath'] as String? ?? item['vlessPath'] as String? ?? '/').trim();
        if (host.isEmpty || uuid.isEmpty || port < 1 || port > 65535) continue;
        added.add(Server(
          name: (item['name'] as String?)?.trim().isNotEmpty == true
              ? item['name'] as String
              : 'VLESS - $host',
          type: 'vless',
          domain: host,
          pubkey: '',
          nameserver: '8.8.8.8:53',
          sshUser: '',
          sshPass: '',
          isCustom: true,
          isLocked: locked || item['isConfigLock'] == true,
          expiresAt: expiresAt,
          id: DateTime.now().millisecondsSinceEpoch.toString() + '_' + added.length.toString(),
          vlessHost: host,
          vlessPort: port,
          vlessUuid: uuid,
          vlessSni: sni,
          vlessHostHeader: hostHeader,
          vlessPath: path.startsWith('/') ? path : '/$path',
          vlessNetwork: (item['v2rNetwork'] as String? ?? item['vlessNetwork'] as String? ?? 'ws').toLowerCase(),
          vlessSecurity: (item['v2rTleSecurityType'] as String? ?? item['vlessSecurity'] as String? ?? 'tls').toLowerCase(),
          vlessFingerprint: (item['v2rTleFingerprintType'] as String? ?? item['vlessFingerprint'] as String? ?? 'chrome').toLowerCase(),
          vlessAllowInsecure: item['v2rTlsAllowInsecure'] as bool? ?? item['vlessAllowInsecure'] as bool? ?? false,
        ));
        continue;
      }
      final name = item['name'] as String? ?? '';
      final domain = item['domain'] as String? ?? '';
      final pubkey = item['pubkey'] as String? ?? '';
      final sshUser = item['ssh_user'] as String? ?? item['sshUser'] as String? ?? '';
      final sshPass = item['ssh_pass'] as String? ?? item['sshPass'] as String? ?? '';
      var ns = item['nameserver'] as String? ?? '';
      if (name.isEmpty || domain.isEmpty || pubkey.isEmpty || sshUser.isEmpty || sshPass.isEmpty) continue;
      if (ns.isNotEmpty && !ns.contains(':')) ns = ns + ':53';
      if (DnsValidator.validate(ns) != null) continue;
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
