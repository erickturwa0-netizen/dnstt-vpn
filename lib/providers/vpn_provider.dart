import 'dart:async';
import 'dart:io';
import 'package:flutter/foundation.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';
import '../services/device_identity.dart';
import '../services/access_code_service.dart';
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

  VpnStatus get status => _status;
  Server? get connectedServer => _connectedServer;
  String get currentIp => _currentIp;
  double get downloadSpeed => _downloadSpeed;
  double get uploadSpeed => _uploadSpeed;
  int get ping => _ping;
  Duration get connectionTime => _connectionTime;
  bool get isConnected => _status == VpnStatus.connected;
  bool get isConnecting => _status == VpnStatus.connecting || _status == VpnStatus.degraded;
  String? get lastError => _lastError;
  String get stage => _stage;
  bool get accessCodeRequired => _accessCodeRequired;

  final VpnService _vpnService = VpnService();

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
    _stage = _connectedServer?.type == 'slipstream' ? 'Slipstream QUIC + SSH + SOCKS5 tunnel established' : 'DNSTT UDP + SSH + SOCKS5 tunnel established';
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
          // Keep the established VPN session alive while the user enters a code.
          _stage = 'ACCESS CODE REQUIRED • 01:30 remaining';
          _lastError = 'Enter a valid ETUZA access code within 90 seconds.';
          break;
        case 'access_code_timeout':
          _accessCodeRequired = false;
          _status = VpnStatus.disconnected;
          _statsTimer?.cancel();
          _downloadSpeed = 0;
          _uploadSpeed = 0;
          _stage = '';
          _lastError = 'Access code time expired. VPN disconnected.';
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
          NotificationService.showError('Access Check Failed');
          break;
        case 'ssh_failed':
          _lastError = 'SSH connection through DNSTT failed. Check the DNSTT-to-SSH route and server access; see Logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          NotificationService.showError('SSH Failed');
          break;
        case 'dnstt_failed':
                _lastError = 'DNSTT failed to start. Verify the domain, public key, resolver and DNSTT logs.';
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'tunnel_failed':
          _lastError = 'Tunnel failed. Review the VPN connection logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'disconnected':
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
      }
      notifyListeners();
    }, onError: (Object error) {
      _lastError = 'VPN status stream error: $error';
      _addLog('STREAM ERROR: $error');
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    });
  }

  Future<bool> _refreshAccessGateState() async {
    if (!_accessCodeRequired) return true;
    try {
      final serverProfileId = _connectedServer?.id;
      if (serverProfileId == null || serverProfileId.isEmpty) {
        _lastError = 'Server profile ID is missing; cannot verify server-specific access.';
        notifyListeners();
        return false;
      }
      final policy = await AccessCodeService.checkPolicy(serverProfileId);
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

  Future<void> connect(Server server) async {
    if (_status == VpnStatus.connecting ||
        _status == VpnStatus.connected ||
        _status == VpnStatus.disconnecting) return;
    final attemptId = ++_connectAttemptId;
    _disconnectRequested = false;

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
    _stage = 'Connecting DNSTT...';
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
      notifyListeners();
      return false;
    }
    _addLog('ACCESS CODE: submitting one-time code for this device');
    try {
      final serverProfileId = _connectedServer?.id;
      if (serverProfileId == null || serverProfileId.isEmpty) {
        throw Exception('Server profile ID is missing. Reconnect to the selected server and try again.');
      }
      final expiresAt = await AccessCodeService.redeem(code, serverProfileId);
      _accessCodeRequired = false;
      _lastError = null;
      _stage = expiresAt == null
          ? 'Access code accepted; reconnecting'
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
    try { await _vpnService.stop(); } catch (_) {}
    _statsTimer?.cancel();
    _downloadSpeed = 0;
    _uploadSpeed = 0;
    _status = VpnStatus.disconnected;
    _connectedServer = null;
    _stage = '';
    await NotificationService.showDisconnected();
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
), '');
    String? ip = InternetAddress.tryParse(host)?.address;
    if (ip == null && host.isNotEmpty) {
      try {
        final addresses = await InternetAddress.lookup(host);
        if (addresses.isNotEmpty) {
          ip = addresses.firstWhere(
            (address) => address.type == InternetAddressType.IPv4,
            orElse: () => addresses.first,
          ).address;
        }
      } catch (_) {
        // Keep the last successfully resolved server IP; never display a hostname.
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
    _stage = _connectedServer?.type == 'slipstream' ? 'Slipstream QUIC + SSH + SOCKS5 tunnel established' : 'DNSTT UDP + SSH + SOCKS5 tunnel established';
    _status = VpnStatus.connected;
    _connectedAt = DateTime.now();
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
          // Keep the established VPN session alive while the user enters a code.
          _stage = 'ACCESS CODE REQUIRED • 01:30 remaining';
          _lastError = 'Enter a valid ETUZA access code within 90 seconds.';
          break;
        case 'access_code_timeout':
          _accessCodeRequired = false;
          _status = VpnStatus.disconnected;
          _statsTimer?.cancel();
          _downloadSpeed = 0;
          _uploadSpeed = 0;
          _stage = '';
          _lastError = 'Access code time expired. VPN disconnected.';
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
          NotificationService.showError('Access Check Failed');
          break;
        case 'ssh_failed':
          _lastError = 'SSH connection through DNSTT failed. Check the DNSTT-to-SSH route and server access; see Logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          NotificationService.showError('SSH Failed');
          break;
        case 'dnstt_failed':
                _lastError = 'DNSTT failed to start. Verify the domain, public key, resolver and DNSTT logs.';
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'tunnel_failed':
          _lastError = 'Tunnel failed. Review the VPN connection logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
        case 'disconnected':
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
      }
      notifyListeners();
    }, onError: (Object error) {
      _lastError = 'VPN status stream error: $error';
      _addLog('STREAM ERROR: $error');
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    });
  }

  Future<bool> _refreshAccessGateState() async {
    if (!_accessCodeRequired) return true;
    try {
      final serverProfileId = _connectedServer?.id;
      if (serverProfileId == null || serverProfileId.isEmpty) {
        _lastError = 'Server profile ID is missing; cannot verify server-specific access.';
        notifyListeners();
        return false;
      }
      final policy = await AccessCodeService.checkPolicy(serverProfileId);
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

  Future<void> connect(Server server) async {
    if (_status == VpnStatus.connecting ||
        _status == VpnStatus.connected ||
        _status == VpnStatus.disconnecting) return;
    final attemptId = ++_connectAttemptId;
    _disconnectRequested = false;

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
    _logs.clear();
    _addLog('CONNECT REQUESTED: ${server.name}');
    _lastError = null;
    _stage = 'Connecting DNSTT...';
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
      notifyListeners();
      return false;
    }
    _addLog('ACCESS CODE: submitting one-time code for this device');
    try {
      final serverProfileId = _connectedServer?.id;
      if (serverProfileId == null || serverProfileId.isEmpty) {
        throw Exception('Server profile ID is missing. Reconnect to the selected server and try again.');
      }
      final expiresAt = await AccessCodeService.redeem(code, serverProfileId);
      _accessCodeRequired = false;
      _lastError = null;
      _stage = expiresAt == null
          ? 'Access code accepted; reconnecting'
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
    try { await _vpnService.stop(); } catch (_) {}
    _statsTimer?.cancel();
    _downloadSpeed = 0;
    _uploadSpeed = 0;
    _status = VpnStatus.disconnected;
    _connectedServer = null;
    _stage = '';
    await NotificationService.showDisconnected();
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
