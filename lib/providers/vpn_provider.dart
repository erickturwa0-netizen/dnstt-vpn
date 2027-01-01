import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';
import '../services/device_identity.dart';
import '../services/access_code_service.dart';
import '../services/engine_module_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum VpnStatus { disconnected, connecting, degraded, connected, disconnecting }

class VpnProvider extends ChangeNotifier {
  VpnStatus _status = VpnStatus.disconnected;
  Server? _connectedServer;
  String _currentIp = '—';
  String? _lastServerIp;
  String? get lastServerIp => _lastServerIp;
  double _downloadSpeed = 0;
  double _uploadSpeed = 0;
  int _totalDownloadBytes = 0;
  int _totalUploadBytes = 0;
  double get totalDownloadMb => _totalDownloadBytes / (1024 * 1024);
  double get totalUploadMb => _totalUploadBytes / (1024 * 1024);
  int _ping = 0;
  Duration _connectionTime = Duration.zero;
  Timer? _statsTimer;
  DateTime? _connectedAt;
  String? _lastError;
  String _stage = '';
  String? _missingEngineId;
  String? _missingEngineName;
  String? _engineAvailabilityMessage;
  bool _engineDownloadAvailable = false;
  bool _accessCodeRequired = false;
  int _connectAttemptId = 0;
  bool _disconnectRequested = false;
  final List<String> _logs = <String>[];
  List<String> get logs => List.unmodifiable(_logs);

  void _addLog(String message) {
    final stamp = DateTime.now().toIso8601String().substring(11, 19);
    _logs.add('[$stamp] $message');
    if (_logs.length > 150) _logs.removeAt(0);
  }
  StreamSubscription? _statusSub;
  Completer<void>? _disconnectCompleter;

  VpnStatus get status => _status;
  Server? get connectedServer => _connectedServer;
  String get currentIp => _currentIp;
  double get downloadSpeed => _downloadSpeed;
  double get uploadSpeed => _uploadSpeed;
  int get ping => _ping;
  Duration get connectionTime => _connectionTime;
  bool get isConnected => _status == VpnStatus.connected;
  bool get isConnecting => _status == VpnStatus.connecting || _status == VpnStatus.degraded || _status == VpnStatus.disconnecting;
  String? get lastError => _lastError;
  String get stage => _stage;
  String? get missingEngineId => _missingEngineId;
  String? get missingEngineName => _missingEngineName;
  String? get engineAvailabilityMessage => _engineAvailabilityMessage;
  bool get canDownloadMissingEngine => _engineDownloadAvailable;

  void clearEngineAvailabilityPrompt() {
    _missingEngineId = null;
    _missingEngineName = null;
    _engineAvailabilityMessage = null;
    _engineDownloadAvailable = false;
  }

  bool get accessCodeRequired => _accessCodeRequired;

  final VpnService _vpnService = VpnService();
  final EngineModuleService _engineModuleService = EngineModuleService();

  VpnProvider() { _loadTrafficTotals(); _listenStatus(); }

  Future<void> _loadTrafficTotals() async {
    final prefs = await SharedPreferences.getInstance();
    _totalDownloadBytes = prefs.getInt('vpn_total_download_bytes') ?? 0;
    _totalUploadBytes = prefs.getInt('vpn_total_upload_bytes') ?? 0;
    _lastServerIp = prefs.getString('vpn_last_server_ip');
    notifyListeners();
  }

  Future<void> _rememberServerIp(Server server) async {
    var host = server.sshHost.trim();
    if (host.startsWith('[') && host.endsWith(']')) {
      host = host.substring(1, host.length - 1);
    }
    String? ip = InternetAddress.tryParse(host)?.address;
    if (ip == null && host.isNotEmpty) {
      try {
        final addresses = await InternetAddress.lookup(host);
        if (addresses.isNotEmpty) {
          final ipv4 = addresses.where((address) => address.type == InternetAddressType.IPv4);
          ip = ipv4.isNotEmpty ? ipv4.first.address : addresses.first.address;
        }
      } catch (_) {
        // Keep the last successfully resolved IP; never show a hostname here.
      }
    }
    if (ip == null || ip.isEmpty) return;
    _lastServerIp = ip;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('vpn_last_server_ip', ip);
    notifyListeners();
  }

  void _handleTraffic(List<String> parts) {
    if (parts.length < 5) return;
    final up = int.tryParse(parts[1]) ?? 0;
    final down = int.tryParse(parts[2]) ?? 0;
    _uploadSpeed = up * 8 / 1000000;
    _downloadSpeed = down * 8 / 1000000;
    _totalUploadBytes += up;
    _totalDownloadBytes += down;
    SharedPreferences.getInstance().then((prefs) {
      prefs.setInt('vpn_total_upload_bytes', _totalUploadBytes);
      prefs.setInt('vpn_total_download_bytes', _totalDownloadBytes);
    });
    notifyListeners();
  }

  void _markTunnelConnected() {
    _accessCodeRequired = false;
    _stage = _connectedServer?.type == 'xray' ? 'Xray core tunnel established' : _connectedServer?.type == 'slipstream' ? 'Slipstream QUIC + SSH + SOCKS5 tunnel established' : 'DNSTT UDP + SSH + SOCKS5 tunnel established';
    _status = VpnStatus.connected;
    _connectedAt = DateTime.now();
    final activeServer = _connectedServer;
    if (activeServer != null) _rememberServerIp(activeServer);
    _lastError = null;
    _startStats();
    final name = _connectedServer?.name ?? 'VPN';
    NotificationService.showConnected(name);
  }

  void _listenStatus() {
    _statusSub?.cancel();
    _statusSub = _vpnService.statusStream.listen((event) {
      if (event.startsWith('traffic|')) {
        _handleTraffic(event.split('|'));
        return;
      }
      if (event.startsWith('log|')) {
        final parts = event.split('|');
        final level = parts.length > 1 ? parts[1] : 'INFO';
        final message = parts.length > 2 ? parts.sublist(2).join('|') : event;
        _addLog('$level: $message');
        notifyListeners();
        return;
      }

      // Ignore delayed state/traffic events from a handshake after the user
      // has requested Disconnect. The final disconnected event is still applied.
      if (_disconnectRequested && event != 'disconnected') return;

      _addLog('EVENT: $event');
      switch (event) {
        case 'connecting':
          _stage = 'Connecting VPN...';
          _status = VpnStatus.connecting;
          break;
        case 'dnstt_started':
          _stage = 'Connecting DNSTT...';
          _status = VpnStatus.connecting;
          break;
        case 'ssh_connected':
          _stage = 'SSH authenticated';
          _status = VpnStatus.connecting;
          break;
        case 'tunnel_degraded':
          _stage = 'TUN active; verifying internet reachability';
          _status = VpnStatus.degraded;
          break;
        case 'tunnel_started':
          // The outer DNSTT transport remains DNS over UDP.
          _markTunnelConnected();
          break;
        case 'access_code_required':
          _accessCodeRequired = true;
          // The Android VPN foreground service can outlive the Flutter activity.
          // Rehydrate the visible state when the app is opened again.
          _status = VpnStatus.connected;
          _connectedAt ??= DateTime.now();
          _startStats();
          // Keep the established VPN session alive while the user enters a code.
          _stage = 'ACCESS CODE REQUIRED • 01:30 remaining';
          _lastError = 'Enter a valid ETUZA access code for this connection within 90 seconds.';
          _addLog('ACCESS CODE REQUIRED: $_lastError');
          break;
        case 'access_code_accepted':
          _accessCodeRequired = false;
          _status = VpnStatus.connected;
          _connectedAt ??= DateTime.now();
          _startStats();
          _lastError = null;
          _stage = 'ACCESS CODE ACCEPTED';
          _addLog('ACCESS CODE ACCEPTED: VPN remains connected.');
          break;
        case 'access_code_timeout':
          _accessCodeRequired = false;
          _connectedServer = null;
          _status = VpnStatus.disconnected;
          _statsTimer?.cancel();
          _downloadSpeed = 0;
          _uploadSpeed = 0;
          _stage = '';
          _lastError = 'Access code time expired. VPN disconnected.';
          _addLog('ACCESS CODE ERROR: $_lastError');
          NotificationService.showDisconnected();
          break;
        case 'access_policy_unavailable':
          _accessCodeRequired = false;
          _status = VpnStatus.disconnected;
          _statsTimer?.cancel();
          _downloadSpeed = 0;
          _uploadSpeed = 0;
          _stage = 'ACCESS POLICY CHECK FAILED';
          _lastError = 'Website access policy could not be verified. No access code was requested. Check your internet connection and reconnect.';
          _addLog('ACCESS POLICY ERROR: $_lastError');
          NotificationService.showError('Access Check Failed');
          break;
        case 'ssh_failed':
          _lastError = 'SSH connection through DNSTT failed. Check the DNSTT-to-SSH route and server access; see Logs for the exact cause.';
          _addLog('SSH ERROR: $_lastError');
          _status = VpnStatus.disconnected;
          _stage = '';
          NotificationService.showError('SSH Failed');
          break;
        case 'dnstt_failed':
                _lastError = 'DNSTT failed to start. Verify the domain, public key, resolver and DNSTT logs.';
          _addLog('DNSTT ERROR: $_lastError');
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'tunnel_failed':
          _lastError = 'Tunnel failed. Review the VPN connection logs for the exact cause.';
          _addLog('TUNNEL ERROR: $_lastError');
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'disconnected':
          if (!(_disconnectCompleter?.isCompleted ?? true)) _disconnectCompleter?.complete();
          _disconnectCompleter = null;
          _accessCodeRequired = false;
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
      }
      notifyListeners();
    }, onError: (Object error) {
      _lastError = 'VPN status stream error: $error';
      _addLog('STREAM ERROR: $error');
      _vpnService.getState().then((nativeState) {
        if (nativeState == 'tunnel_started') {
          _status = VpnStatus.connected;
          _connectedAt ??= DateTime.now();
          _startStats();
        } else if (nativeState == 'connecting' || nativeState == 'dnstt_started' || nativeState == 'ssh_connected') {
          _status = VpnStatus.connecting;
        } else if (nativeState == 'disconnected') {
          _status = VpnStatus.disconnected;
          _stage = '';
        }
        notifyListeners();
      });
      notifyListeners();
    });
  }

  Future<String?> _activeAccessServerProfileId() async {
    final connectedId = _connectedServer?.id;
    if (connectedId != null && connectedId.isNotEmpty) return connectedId;
    return _vpnService.getActiveServerProfileId();
  }

  Future<bool> _refreshAccessGateState() async {
    if (!_accessCodeRequired) return true;
    try {
      final serverProfileId = await _activeAccessServerProfileId();
      if (serverProfileId == null || serverProfileId.isEmpty) {
        _lastError = 'Server profile ID is missing; cannot verify server-specific access.';
        _addLog('ACCESS POLICY ERROR: $_lastError');
        notifyListeners();
        return false;
      }
      final sessionId = await _vpnService.getAccessSessionId();
      if (sessionId == null || sessionId.isEmpty) {
        _lastError = 'The current VPN connection session could not be verified. Reconnect and request a new code.';
        _addLog('ACCESS SESSION ERROR: $_lastError');
        notifyListeners();
        return false;
      }
      final policy = await AccessCodeService.checkPolicy(serverProfileId, sessionId);
      if (policy['sessionValid'] != true) {
        _lastError = 'This VPN connection has expired. Disconnect and reconnect to request a fresh code.';
        _addLog('ACCESS SESSION REJECTED: $_lastError');
        notifyListeners();
        return false;
      }
      final enabled = policy['enabled'] == true;
      final allowed = policy['allowed'] == true;
      if (!enabled || allowed) {
        _accessCodeRequired = false;
        _lastError = null;
        _addLog(!enabled
            ? 'ACCESS GATE: administrator switched the gate OFF; reconnect is allowed'
            : 'ACCESS GATE: this device has a valid active authorization');
        notifyListeners();
        return true;
      }
      _lastError = 'Access Code Gate is ON. Enter a valid one-time code to reconnect.';
      _addLog('ACCESS GATE: server still requires a valid code');
      notifyListeners();
      return false;
    } catch (error) {
      _lastError = 'Cannot verify the access policy. Connection remains blocked for safety: $error';
      _addLog('ACCESS GATE CHECK FAILED: $error');
      notifyListeners();
      return false;
    }
  }

  Future<bool> refreshAccessGate() async {
    final server = _connectedServer;
    final allowed = await _refreshAccessGateState();
    if (!allowed) return false;
    if (server != null && _status == VpnStatus.disconnected) {
      await connect(server);
    }
    return true;
  }

  Future<bool> _ensureEngineModuleInstalled(Server server, int attemptId) async {
    final engineId = server.type.trim().toLowerCase();
    List<Map<String, dynamic>> modules;
    try {
      modules = await _engineModuleService.list();
    } catch (error) {
      if (attemptId != _connectAttemptId || _disconnectRequested) return false;
      _missingEngineId = engineId;
      _missingEngineName = engineId.toUpperCase();
      _engineDownloadAvailable = false;
      _engineAvailabilityMessage =
          'Imeshindikana kuthibitisha engine ya ' + server.name + '. Fungua Engine Manager na ujaribu tena.';
      _lastError = _engineAvailabilityMessage;
      _addLog('CONNECT BLOCKED: engine status check failed: ' + error.toString());
      notifyListeners();
      return false;
    }
    if (attemptId != _connectAttemptId || _disconnectRequested) return false;

    Map<String, dynamic>? module;
    for (final item in modules) {
      if ((item['id'] as String? ?? '').toLowerCase() == engineId) {
        module = item;
        break;
      }
    }
    final name = module?['name'] as String? ?? engineId.toUpperCase();
    final configurable = module?['customConfigureSupported'] == true;
    final supported = module?['supported'] == true;
    final installed = module?['installed'] == true;
    if (configurable && supported && installed) {
      clearEngineAvailabilityPrompt();
      return true;
    }

    _missingEngineId = engineId;
    _missingEngineName = name;
    _engineDownloadAvailable = configurable && supported && !installed;
    if (_engineDownloadAvailable) {
      _engineAvailabilityMessage =
          'Engine ya ' + name + ' haijapakuliwa kwenye kifaa hiki. Pakua engine hiyo kupitia Engine Manager kisha ujaribu Connect tena.';
    } else if (module == null) {
      _engineAvailabilityMessage =
          'Engine ' + engineId + ' haipo kwenye orodha ya engines zinazotambuliwa na app hii.';
    } else if (!configurable) {
      _engineAvailabilityMessage =
          name + ' bado haijaunganishwa kikamilifu na Custom Configure na mfumo wa VPN. Chagua engine inayoungwa mkono kwa sasa.';
    } else {
      _engineAvailabilityMessage =
          name + ' haiwezi kutumika kwenye ABI ya kifaa hiki au module yake haipo kwenye release hii.';
    }
    _lastError = _engineAvailabilityMessage;
    _addLog('CONNECT BLOCKED: ' + (_engineAvailabilityMessage ?? 'Engine unavailable'));
    notifyListeners();
    return false;
  }
  Future<void> connect(Server server) async {
    if (_status == VpnStatus.connecting ||
        _status == VpnStatus.connected ||
        _status == VpnStatus.disconnecting) return;
    final attemptId = ++_connectAttemptId;
    _disconnectRequested = false;
    clearEngineAvailabilityPrompt();
    if (!await _ensureEngineModuleInstalled(server, attemptId)) return;
    if (attemptId != _connectAttemptId || _disconnectRequested) return;

    if (_accessCodeRequired) {
      final allowed = await _refreshAccessGateState();
      if (attemptId != _connectAttemptId || _disconnectRequested || !allowed) return;
    }

    final expiry = server.configExpiresAt;
    if (expiry != null && !DateTime.now().isBefore(expiry)) {
      _lastError = 'This imported configuration has expired.';
      _addLog('CONNECT BLOCKED: configuration expired at ${expiry.toLocal()}');
      _stage = '';
      _status = VpnStatus.disconnected;
      notifyListeners();
      return;
    }

    if (server.configHwid?.isNotEmpty == true) {
      try {
        final currentHwid = await DeviceIdentity.getHardwareId();
        if (attemptId != _connectAttemptId || _disconnectRequested) return;
        if (currentHwid != server.configHwid) {
          _lastError = 'HWID LOCK: this configuration belongs to another device.';
          _addLog('CONNECT BLOCKED: HWID does not match');
          _stage = '';
          _status = VpnStatus.disconnected;
          notifyListeners();
          return;
        }
      } catch (e) {
        if (attemptId != _connectAttemptId || _disconnectRequested) return;
        _lastError = 'Could not verify the device HWID: $e';
        _addLog('CONNECT BLOCKED: HWID verification failed');
        _stage = '';
        _status = VpnStatus.disconnected;
        notifyListeners();
        return;
      }
    }

    _status = VpnStatus.connecting;
    _downloadSpeed = 0;
    _uploadSpeed = 0;
    _connectedServer = server;
    _connectionTime = Duration.zero;
    _connectedAt = null;
    _logs.clear();
    _addLog('CONNECT REQUESTED: ${server.name}');
    _lastError = null;
    _stage = server.type == 'xray' ? 'Starting Xray core...' : server.type == 'slipstream' ? 'Connecting Slipstream...' : 'Connecting DNSTT...';
    notifyListeners();
    try {
      final prepared = await _vpnService.prepare();
      if (attemptId != _connectAttemptId || _disconnectRequested) {
        // A permission dialog may finish after the user has already pressed Disconnect.
        // This attempt has not started the Android service, so it must simply exit.
        return;
      }
      if (!prepared) {
        _lastError = 'VPN permission denied';
        _addLog('VPN PERMISSION ERROR: $_lastError');
        _status = VpnStatus.disconnected;
        _stage = '';
        notifyListeners();
        return;
      }
      await NotificationService.showConnecting(server.name);
      if (attemptId != _connectAttemptId || _disconnectRequested) return;
      await _vpnService.start(
        serverName: server.name,
        pubkey: server.pubkey,
        domain: server.domain,
        nameserver: server.udpTarget,
        sshUser: server.sshUser,
        sshPass: server.sshPass,
        sshHost: server.sshHost,
        sshPort: server.sshPort,
        transport: 'udp',
        tunnelType: server.type,
        xrayConfigJson: server.xrayConfigJson,
        authoritativeMode: server.authoritativeMode,
        slipstreamKeepAliveInterval: server.slipstreamKeepAliveInterval,
        slipstreamCongestionControl: server.slipstreamCongestionControl,
        slipstreamGso: server.slipstreamGso,
        slipstreamConnectionMethod: server.slipstreamConnectionMethod,
        slipstreamSocksUsername: server.slipstreamSocksUsername,
        slipstreamSocksPassword: server.slipstreamSocksPassword,
        sshAuthMode: server.sshAuthMode,
        expiresAt: server.configExpiresAt,
        // Website access-code gates apply only to website-managed profiles.
        // Local Custom Configurations must never be sent to the website gate.
        serverProfileId: server.isCustom ? null : server.id,
        accessCodeRequired: server.isCustom ? false : server.accessCodeRequired,
      );
      if (attemptId != _connectAttemptId || _disconnectRequested) {
        // The Disconnect request was already sent to Android after this start call.
        // Do not send a late second STOP that could terminate a newer connection.
        return;
      }
    } catch (e) {
      if (attemptId != _connectAttemptId || _disconnectRequested) return;
      _lastError = 'Connection failed: $e';
      _addLog('CONNECT FAILED: $e');
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    }
  }

  Future<bool> redeemAccessCode(String code) async {
    if (code.trim().isEmpty) {
      _lastError = 'Enter the access code first.';
      _addLog('ACCESS CODE ERROR: $_lastError');
      notifyListeners();
      return false;
    }
    _addLog('ACCESS CODE: submitting one-time code for this device');
    try {
      final serverProfileId = await _activeAccessServerProfileId();
      if (serverProfileId == null || serverProfileId.isEmpty) {
        throw Exception('The active VPN server profile could not be recovered. Keep the VPN running and try again.');
      }
      final sessionId = await _vpnService.getAccessSessionId();
      if (sessionId == null || sessionId.isEmpty) {
        throw Exception('The active VPN connection session could not be recovered. Reconnect and request a new code.');
      }
      final expiresAt = await AccessCodeService.redeem(code, serverProfileId, sessionId);
      _accessCodeRequired = false;
      _lastError = null;
      _stage = expiresAt == null
          ? 'Access code accepted; connection active'
          : 'Access accepted until ${expiresAt.toLocal()}';
      notifyListeners();
      _addLog('ACCESS CODE ACCEPTED: current VPN session continues without disconnecting');
      return true;
    } catch (error) {
      _lastError = error.toString().replaceFirst('Exception: ', '');
      _addLog('ACCESS CODE REJECTED: $_lastError');
      notifyListeners();
      return false;
    }
  }

  Future<void> disconnectIfServerRemoved(String serverId) async {
    final active = _connectedServer;
    if (active == null || active.isCustom || active.id != serverId) return;
    _addLog('SERVER REMOVED: ${active.name} was deleted or disabled on the ETUZA website; disconnecting stale profile');
    _lastError = 'This server was removed or disabled by the administrator. Choose another server.';
    await disconnect();
    notifyListeners();
  }

  Future<void> disconnect() async {
    // Invalidate every pending async connect step before asking Android to stop.
    _connectAttemptId++;
    _disconnectRequested = true;
    _addLog('DISCONNECT REQUESTED');
    _status = VpnStatus.disconnecting;
    notifyListeners();
    final stopped = Completer<void>();
    _disconnectCompleter = stopped;
    try {
      await _vpnService.stop();
      // The method-channel acknowledgement only means STOP was queued. Wait for
      // Android to confirm that the foreground VPN service has closed the TUN.
      await stopped.future.timeout(const Duration(seconds: 12));
    } catch (error) {
      final nativeState = await _vpnService.getState();
      _addLog('DISCONNECT WAIT: Android state after timeout = $nativeState');
      if (nativeState == 'disconnected') {
        if (!stopped.isCompleted) stopped.complete();
        _disconnectCompleter = null;
      } else {
        _lastError = 'Android is still stopping the VPN. Please wait; the app will update when teardown is confirmed.';
        _addLog('DISCONNECT ERROR: $_lastError');
      }
    }
    _statsTimer?.cancel();
    _downloadSpeed = 0;
    _uploadSpeed = 0;
    if (_disconnectCompleter == null || stopped.isCompleted) {
      _status = VpnStatus.disconnected;
      _connectedServer = null;
      _accessCodeRequired = false;
      _stage = '';
      await NotificationService.showDisconnected();
    }
    notifyListeners();
  }

  void _startStats() {
    _statsTimer?.cancel();
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) {
      final expiry = _connectedServer?.configExpiresAt;
      if (expiry != null && !DateTime.now().isBefore(expiry) &&
          _status == VpnStatus.connected) {
        _addLog('CONFIG EXPIRED: disconnecting VPN automatically');
        disconnect();
        return;
      }
      if (_connectedAt != null) {
        _connectionTime = DateTime.now().difference(_connectedAt!);
      }
      notifyListeners();
    });
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _statsTimer?.cancel();
    super.dispose();
  }
}
