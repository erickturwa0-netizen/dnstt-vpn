import 'dart:async';
import 'dart:convert';
import 'package:flutter/foundation.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:http/http.dart' as http;
import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import '../models/server.dart';
import '../utils/dns_validator.dart';
import '../utils/config_crypto.dart';
import '../services/etuza_server_api.dart';


/// Converts enabled profiles from the ETUZA website API into app server models.
/// Slow DNS + VLESS profiles intentionally do not require SSH credentials.
List<Server> parseRemoteServerProfiles(List<Map<String, dynamic>> serverRows) {
  final parsed = <Server>[];
  for (final item in serverRows) {
    final tunnelType = (item['tunnel_type'] as String? ?? '').toLowerCase();
    final isSlipstream = tunnelType.contains('slipstream');
    final isSlowDnsVless = tunnelType == 'slowdns_vless' || tunnelType == 'vless';
    final isDnstt = tunnelType == 'dnstt_ssh' || tunnelType.contains('dnstt');
    if (!isSlipstream && !isDnstt && !isSlowDnsVless) continue;

    final name = (item['name'] as String? ?? '').trim();
    final domain = (item['domain'] as String? ?? '').trim();
    final pubkey = (item['public_key'] as String? ?? '').trim();
    final sshHost = (item['host'] as String? ?? '').trim();
    final sshUser = (item['ssh_username'] as String? ?? '').trim();
    final sshPass = (item['ssh_password'] as String? ?? '').trim();
    final connectionMethod = (item['slipstream_connection_method'] as String? ?? 'ssh')
        .trim().toLowerCase() == 'socks' && isSlipstream ? 'socks' : 'ssh';
    final isSlipstreamSocks = isSlipstream && connectionMethod == 'socks';
    final socksUser = (item['slipstream_socks_username'] as String? ?? '').trim();
    final socksPass = item['slipstream_socks_password'] as String? ?? '';
    final sshPort = (item['ssh_port'] as num?)?.toInt() ?? 22;

    final vlessUuid = (item['uuid'] as String? ?? '').trim();
    final vlessAddress = (item['server_address'] as String? ?? '127.0.0.1').trim();
    final vlessPort = (item['server_port'] as num?)?.toInt() ?? 10086;
    final vlessNetwork = (item['network'] as String? ?? 'ws').trim().toLowerCase();
    final vlessWsPath = (item['ws_path'] as String? ?? '/vless').trim();

    var resolver = (item['dns_resolver'] as String? ??
        (isSlowDnsVless ? 'auto' : '169.255.187.58:53')).trim();
    if (resolver.toLowerCase().startsWith('udp://')) resolver = resolver.substring(6);
    if (isSlowDnsVless &&
        (resolver.isEmpty ||
         resolver == '169.255.187.58' ||
         resolver == '169.255.187.58:53')) {
      resolver = 'auto';
    } else if (resolver.isNotEmpty &&
        resolver.toLowerCase() != 'auto' &&
        !resolver.contains(':')) {
      resolver = '$resolver:53';
    }

    final dnsTransport = (item['dns_transport'] as String? ?? 'udp').toLowerCase();
    final enabled = item['enabled'] as bool? ?? true;
    if (!enabled || dnsTransport != 'udp') continue;

    final validSocksCredentials = (socksUser.isEmpty && socksPass.isEmpty) ||
        (socksUser.isNotEmpty && socksPass.isNotEmpty &&
         socksUser.length <= 255 && utf8.encode(socksPass).length <= 255 &&
         utf8.encode(socksUser).length <= 255);
    final invalidTransportCredentials = isSlowDnsVless
        ? false
        : isSlipstreamSocks
            ? !validSocksCredentials
            : (sshUser.isEmpty || sshPass.isEmpty || sshPort < 1 || sshPort > 65535);
    final invalidVless = isSlowDnsVless &&
        (vlessUuid.isEmpty ||
         vlessAddress != '127.0.0.1' ||
         vlessPort < 1024 || vlessPort > 65535 ||
         vlessNetwork != 'ws' || !vlessWsPath.startsWith('/'));
    final invalidResolver = resolver.toLowerCase() != 'auto' && !resolver.endsWith(':53');

    if (name.isEmpty || domain.isEmpty ||
        ((isDnstt || isSlowDnsVless) && pubkey.isEmpty) ||
        (!isSlowDnsVless && sshHost.isEmpty) ||
        invalidTransportCredentials || invalidVless || invalidResolver) {
      debugPrint('ETUZA: skipped incomplete or invalid server profile "$name"');
      continue;
    }

    parsed.add(Server.fromJson({
      'id': item['id']?.toString(),
      'name': name,
      'type': isSlowDnsVless ? 'slowdns_vless' : isSlipstream ? 'slipstream' : 'dnstt',
      'domain': domain,
      'pubkey': pubkey,
      'server_address': vlessAddress,
      'server_port': vlessPort,
      'uuid': vlessUuid,
      'network': vlessNetwork,
      'ws_path': vlessWsPath,
      'security': (item['security'] as String? ?? 'none'),
      'tls': item['tls'] as bool? ?? false,
      'sni': item['sni'] as String? ?? '',
      'nameserver': resolver,
      'transport': 'udp',
      'dnsQuerySize': 100,
      'authoritativeMode': item['authoritative_mode'] as bool? ?? !isSlipstream,
      'autoTune': item['auto_tune'] as bool? ?? true,
      'isActive': true,
      'access_code_required': item['access_code_required'] as bool? ?? false,
      'logo_url': item['logo_url'] as String?,
      'ssh_user': isSlowDnsVless ? '' : sshUser,
      'ssh_pass': isSlowDnsVless ? '' : sshPass,
      'ssh_host': isSlowDnsVless ? '' : sshHost,
      'ssh_port': sshPort,
      'slipstream_connection_method': connectionMethod,
      'slipstream_socks_username': socksUser,
      'slipstream_socks_password': socksPass,
    }));
  }
  return parsed;
}

class ServerProvider extends ChangeNotifier {
  static const String _remoteServerCacheKey = 'etuza_remote_servers_secure_v1';
  static const String _customServerCacheKey = 'etuza_custom_servers_secure_v1';
  final FlutterSecureStorage _secureStorage = FlutterSecureStorage();
  List<Server> _remoteServers = [];
  List<Server> _customServers = [];
  Server? _selected;
  bool _loading = false;
  String? _error;
  int _lastUpdatedCount = 0;
  int get lastUpdatedCount => _lastUpdatedCount;
  Timer? _serverSyncTimer;
  bool _syncInProgress = false;
  final List<String> _logs = <String>[];
  List<String> get logs => List.unmodifiable(_logs);

  void _addLog(String message) {
    final stamp = DateTime.now().toIso8601String().substring(11, 19);
    _logs.add('[$stamp] $message');
    if (_logs.length > 150) _logs.removeAt(0);
  }

  Future<void> Function(String serverId)? onRemoteServerRemoved;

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
    await _loadRemoteCache();
    if (_selected == null && servers.isNotEmpty) {
      _selected = servers.first;
    }
    await updateServers(silent: true);
    _serverSyncTimer ??= Timer.periodic(const Duration(seconds: 90), (_) {
      updateServers(silent: true);
    });
  }

  // Website profiles contain SSH credentials. Cache them in encrypted,
  // Android Keystore-backed storage rather than plain SharedPreferences.
  Future<void> _loadRemoteCache() async {
    try {
      final raw = await _secureStorage.read(key: _remoteServerCacheKey);
      if (raw == null || raw.isEmpty) return;
      final decoded = jsonDecode(raw);
      if (decoded is! List) return;
      _remoteServers = decoded
          .whereType<Map>()
          .map((item) {
            final json = Map<String, dynamic>.from(item);
            // Legacy cache entries predate the gate flag: fail closed until a
            // successful website sync supplies the real per-server setting.
            json.putIfAbsent('access_code_required', () => true);
            return Server.fromJson(json);
          })
          .where((server) => !server.isCustom && server.isActive)
          .toList();
      if (_selected == null && servers.isNotEmpty) {
        _selected = servers.first;
      }
      notifyListeners();
    } catch (e) {
      debugPrint('ETUZA: secure server cache could not be loaded: $e');
    }
  }

  Future<void> _saveRemoteCache() async {
    try {
      await _secureStorage.write(
        key: _remoteServerCacheKey,
        value: jsonEncode(
          _remoteServers.map((server) => server.toJson()).toList(),
        ),
      );
    } catch (e) {
      debugPrint('ETUZA: secure server cache could not be saved: $e');
    }
  }

  // Custom profiles can contain SSH/SOCKS5 passwords. Keep them in the same
  // Android Keystore-backed storage as website profiles, never in plain preferences.
  // The legacy SharedPreferences copy is migrated once and removed only after the
  // secure write succeeds, preserving existing local profiles during upgrades.
  Future<void> _loadCustom() async {
    try {
      final secureRaw = await _secureStorage.read(key: _customServerCacheKey);
      final prefs = await SharedPreferences.getInstance();
      final legacyRaw = prefs.getString('custom_servers_json');
      final raw = (secureRaw != null && secureRaw.isNotEmpty) ? secureRaw : legacyRaw;
      if (raw == null || raw.isEmpty) return;

      final decoded = jsonDecode(raw);
      if (decoded is! List) {
        debugPrint('ETUZA: custom server cache has an invalid format');
        return;
      }
      final loaded = decoded
          .whereType<Map>()
          .map((item) => Server.fromJson(Map<String, dynamic>.from(item), custom: true))
          .toList();

      _customServers = loaded;
      if (secureRaw == null || secureRaw.isEmpty) {
        await _secureStorage.write(
          key: _customServerCacheKey,
          value: jsonEncode(loaded.map((server) => server.toJson()).toList()),
        );
      }
      // Only remove the old plaintext cache after a secure copy is confirmed.
      if (legacyRaw != null) {
        await prefs.remove('custom_servers_json');
      }
    } catch (error) {
      debugPrint('ETUZA: custom profiles could not be loaded or migrated to secure storage: $error');
    }
  }

  Future<void> _saveCustom() async {
    await _secureStorage.write(
      key: _customServerCacheKey,
      value: jsonEncode(_customServers.map((server) => server.toJson()).toList()),
    );
  }

  Future<bool> updateServers({bool silent = false}) async {
    if (_syncInProgress) return false;
    _syncInProgress = true;
    final previousError = _error;
    if (!silent) { _loading = true; _error = null; notifyListeners(); }
    try {
      final serverRows = await EtuzaServerApi.fetchProfiles(
        useEtag: _remoteServers.isNotEmpty,
      );
      if (serverRows == null) {
        // HTTP 304: the website confirms that the secure cached list is current.
        _loading = false;
        _error = null;
        if (previousError != null) _addLog('SERVER SYNC RECOVERED: cached server list is current');
        _syncInProgress = false;
        notifyListeners();
        return true;
      }
      final parsed = parseRemoteServerProfiles(serverRows);
      final parsedIds = parsed.map((server) => server.id).whereType<String>().toSet();
      final removedIds = _remoteServers
          .where((server) => server.id != null && !parsedIds.contains(server.id))
          .map((server) => server.id!)
          .toSet();
      _remoteServers = parsed;
      _lastUpdatedCount = parsed.length;
      for (final removedId in removedIds) {
        await onRemoteServerRemoved?.call(removedId);
      }
      // Save the latest successful website response securely on this device.
      await _saveRemoteCache();
      if (_selected == null || (_selected!.isCustom == false &&
          !parsed.any((s) => s.id == _selected!.id))) {
        _selected = servers.isNotEmpty ? servers.first : null;
      }
      final hasIncompleteSlowDnsVless = serverRows.any((item) {
        final tunnelType = (item['tunnel_type'] as String? ?? '').toLowerCase();
        return tunnelType.contains('slowdns') || tunnelType == 'vless';
      });
      if (parsed.isNotEmpty) {
        _error = null;
      } else if (serverRows.isEmpty) {
        _error = 'No enabled server profiles were found on the ETUZA website. Enable a DNSTT + SSH, Slipstream + SSH, or Slow DNS + VLESS profile in the admin website, then try again.';
      } else if (hasIncompleteSlowDnsVless) {
        _error = 'Slow DNS + VLESS profile was received but is incomplete. Check the DNSTT domain, public key, VLESS UUID, local port, WebSocket path, and UDP resolver.';
      } else if (serverRows.any((item) =>
          (item['tunnel_type'] as String? ?? '').toLowerCase().contains('slipstream'))) {
        _error = 'Slipstream profile was received but is incomplete or disabled. Check the tunnel domain, UDP resolver, and selected SSH or SOCKS5 credentials.';
      } else {
        _error = 'Server profiles were received, but none are compatible. Check that DNSTT profiles have a domain, public key, SSH host, username, password and UDP DNS resolver.';
      }
      if (_error != null && _error != previousError) {
        _addLog('SERVER SYNC ERROR: $_error');
      } else if (_error == null && previousError != null) {
        _addLog('SERVER SYNC RECOVERED: ${parsed.length} server profile(s) are available');
      }
      _loading = false;
      _syncInProgress = false;
      notifyListeners();
      return true;
    } catch (e) {
      _error = e.toString().replaceFirst('Bad state: ', '');
      if (_error != previousError) _addLog('SERVER SYNC ERROR: $_error');
    }
    _loading = false;
    _syncInProgress = false;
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
    final sshUser = (profile['ssh_user'] as String? ??
            profile['sshUser'] as String? ?? '').trim();
    final sshPass = profile['ssh_pass'] as String? ??
        profile['sshPass'] as String? ?? '';
    final sshHost = (profile['ssh_host'] as String? ??
            profile['sshHost'] as String? ?? '').trim();
    final sshPort = (profile['ssh_port'] as num?)?.toInt() ??
        (profile['sshPort'] as num?)?.toInt() ?? 22;
    final nameserver = DnsValidator.normalize((profile['nameserver'] as String? ?? '169.255.187.58:53').trim());

    if (name.isEmpty || domain.isEmpty || pubkey.isEmpty ||
        sshUser.isEmpty || sshPass.isEmpty || sshHost.isEmpty ||
        sshPort < 1 || sshPort > 65535 ||
        DnsValidator.validate(nameserver) != null) {
      throw const FormatException('The imported DNSTT/SSH profile is invalid.');
    }

    final server = Server(
      name: name,
      type: 'dnstt',
      domain: domain,
      pubkey: pubkey,
      nameserver: nameserver,
      transport: 'udp',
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


  @override
  void dispose() {
    _serverSyncTimer?.cancel();
    super.dispose();
  }
}
