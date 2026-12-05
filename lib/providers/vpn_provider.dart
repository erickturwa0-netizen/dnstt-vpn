import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';
import '../services/usage_reporting_service.dart';
import 'package:shared_preferences/shared_preferences.dart';

enum VpnStatus { disconnected, connecting, degraded, connected, disconnecting }

class VpnProvider extends ChangeNotifier {
  VpnStatus _status = VpnStatus.disconnected;
  Server? _connectedServer;
  String _currentIp = '—';
  double _downloadSpeed = 0;
  double _uploadSpeed = 0;
  int _totalDownloadBytes = 0;
  int _totalUploadBytes = 0;
  int _sessionTransferredBytes = 0;
  int _reportedSessionBytes = 0;
  bool _usageSessionActive = false;
  DateTime? _lastUsageReportAt;
  double get totalDownloadMb => _totalDownloadBytes / (1024 * 1024);
  double get totalUploadMb => _totalUploadBytes / (1024 * 1024);
  int _ping = 0;
  Duration _connectionTime = Duration.zero;
  Timer? _statsTimer;
  DateTime? _connectedAt;
  String? _lastError;
  String _stage = '';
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

  final VpnService _vpnService = VpnService();

  VpnProvider() { _loadTrafficTotals(); _listenStatus(); }

  Future<void> _loadTrafficTotals() async {
    final prefs = await SharedPreferences.getInstance();
    _totalDownloadBytes = prefs.getInt('vpn_total_download_bytes') ?? 0;
    _totalUploadBytes = prefs.getInt('vpn_total_upload_bytes') ?? 0;
    notifyListeners();
  }

  Future<void> _reportUsage(String event) async {
    final server = _connectedServer;
    if (server == null) return;
    final pendingBytes = (_sessionTransferredBytes - _reportedSessionBytes)
        .clamp(0, 268435456)
        .toInt();
    _reportedSessionBytes += pendingBytes;
    _lastUsageReportAt = DateTime.now();
    await UsageReportingService.report(
      event: event,
      serverProfileId: server.id,
      transferredBytes: pendingBytes,
    );
  }

  void _finishUsageSession() {
    if (!_usageSessionActive) return;
    _usageSessionActive = false;
    unawaited(_reportUsage('disconnected'));
  }

  void _handleTraffic(List<String> parts) {
    if (parts.length < 5) return;
    final up = int.tryParse(parts[1]) ?? 0;
    final down = int.tryParse(parts[2]) ?? 0;
    _uploadSpeed = up * 8 / 1000000;
    _downloadSpeed = down * 8 / 1000000;
    _totalUploadBytes += up;
    _totalDownloadBytes += down;
    if (_usageSessionActive) {
      _sessionTransferredBytes += up + down;
      final lastReport = _lastUsageReportAt;
      if (lastReport == null ||
          DateTime.now().difference(lastReport) >= const Duration(seconds: 60)) {
        unawaited(_reportUsage('heartbeat'));
      }
    }
    SharedPreferences.getInstance().then((prefs) {
      prefs.setInt('vpn_total_upload_bytes', _totalUploadBytes);
      prefs.setInt('vpn_total_download_bytes', _totalDownloadBytes);
    });
    notifyListeners();
  }

  void _markTunnelConnected({required bool tcpOnly, bool dnsBridgeMode = false}) {
    _stage = tcpOnly
        ? 'Connected (TCP Only - UDP Disabled)'
        : dnsBridgeMode ? 'Connected (DNS bridge mode; other UDP unsupported)' : 'TCP and UDP gateway verified';
    _status = VpnStatus.connected;
    _connectedAt = DateTime.now();
    _lastError = null;
    _sessionTransferredBytes = 0;
    _reportedSessionBytes = 0;
    _usageSessionActive = true;
    _lastUsageReportAt = null;
    unawaited(_reportUsage('connected'));
    _startStats();
    final name = _connectedServer?.name ?? 'VPN';
    NotificationService.showConnected(name);
    if (dnsBridgeMode) {
      _addLog('INFO: DNSTT, SSH, SOCKS5 and TUN started; DNS bridge mode is ready; wait for a DNS reply log to confirm resolution');
    } else if (!tcpOnly) {
      NotificationService.showConnectedSuccess(name);
    } else {
      _addLog('INFO: DNSTT, SSH, SOCKS5 and TUN started; UDP relay is unavailable for this SSH account');
    }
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
          // DNS queries are accepted as UDP by Android and bridged through SSH TCP.
          // Arbitrary UDP is not carried by this transport.
          _markTunnelConnected(tcpOnly: false, dnsBridgeMode: true);
          break;
        case 'tunnel_tcp_only':
          _markTunnelConnected(tcpOnly: true);
          break;
        case 'ssh_failed':
          _lastError = 'SSH connection through DNSTT failed. Check the DNSTT-to-SSH route and server access; see Logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          _finishUsageSession();
          NotificationService.showError('SSH Failed');
          break;
        case 'dnstt_failed':
          _lastError = 'DNSTT failed to start. Verify the domain, public key, resolver and DNSTT logs.';
          _status = VpnStatus.disconnected;
          _stage = '';
          _finishUsageSession();
          break;
        case 'tunnel_failed':
          _lastError = 'Tunnel failed. Review the VPN connection logs for the exact cause.';
          _status = VpnStatus.disconnected;
          _stage = '';
          _finishUsageSession();
          break;
        case 'disconnected':
          _finishUsageSession();
          _status = VpnStatus.disconnected;
          _stage = '';
          break;
      }
      notifyListeners();
    }, onError: (Object error) {
      _lastError = 'VPN status stream error: $error';
      _addLog('STREAM ERROR: $error');
      _finishUsageSession();
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    });
  }

  Future<void> connect(Server server) async {
    if (_status == VpnStatus.connecting || _status == VpnStatus.connected) return;
    _status = VpnStatus.connecting;
    _downloadSpeed = 0;
    _uploadSpeed = 0;
    _connectedServer = server;
    _sessionTransferredBytes = 0;
    _reportedSessionBytes = 0;
    _usageSessionActive = false;
    _logs.clear();
    _addLog('CONNECT REQUESTED: ${server.name}');
    _lastError = null;
    _stage = 'Connecting DNSTT...';
    notifyListeners();
    try {
      final prepared = await _vpnService.prepare();
      if (!prepared) {
        _lastError = 'VPN permission denied';
        _status = VpnStatus.disconnected;
        _stage = '';
        notifyListeners();
        return;
      }
      await NotificationService.showConnecting(server.name);
      await _vpnService.start(
        serverName: server.name,
        pubkey: server.pubkey,
        domain: server.domain,
        nameserver: server.udpTarget,
        sshUser: server.sshUser,
        sshPass: server.sshPass,
        sshHost: server.sshHost,
        sshPort: server.sshPort,
        transport: server.transport,
        sshAuthMode: server.sshAuthMode,
      );
    } catch (e) {
      _lastError = 'Connection failed: $e';
      _addLog('CONNECT FAILED: $e');
      _finishUsageSession();
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    _addLog('DISCONNECT REQUESTED');
    _status = VpnStatus.disconnecting;
    notifyListeners();
    _finishUsageSession();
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
