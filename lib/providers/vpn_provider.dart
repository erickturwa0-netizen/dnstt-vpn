import 'dart:async';
import 'package:flutter/foundation.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';

enum VpnStatus { disconnected, connecting, connected, disconnecting }

class VpnProvider extends ChangeNotifier {
  VpnStatus _status = VpnStatus.disconnected;
  Server? _connectedServer;
  String _currentIp = '—';
  double _downloadSpeed = 0;
  double _uploadSpeed = 0;
  int _ping = 0;
  Duration _connectionTime = Duration.zero;
  Timer? _statsTimer;
  DateTime? _connectedAt;
  String? _lastError;
  String _stage = '';
  StreamSubscription? _statusSub;
  int _lastTxBytes = 0;
  int _lastRxBytes = 0;
  bool _hasPreviousStats = false;
  bool _statsBusy = false;

  VpnStatus get status => _status;
  Server? get connectedServer => _connectedServer;
  String get currentIp => _currentIp;
  double get downloadSpeed => _downloadSpeed;
  double get uploadSpeed => _uploadSpeed;
  int get ping => _ping;
  Duration get connectionTime => _connectionTime;
  bool get isConnected => _status == VpnStatus.connected;
  bool get isConnecting => _status == VpnStatus.connecting;
  String? get lastError => _lastError;
  String get stage => _stage;

  final VpnService _vpnService = VpnService();

  VpnProvider() { _listenStatus(); }

  void _listenStatus() {
    _statusSub?.cancel();
    _statusSub = _vpnService.statusStream.listen((event) {
      switch (event) {
        case 'dnstt_started':
          _stage = 'Connecting DNSTT...';
          _status = VpnStatus.connecting;
          break;
        case 'ssh_connected':
          _stage = 'Connecting SSH...';
          _status = VpnStatus.connecting;
          break;
        case 'tunnel_started':
        case 'connected':
          _stage = 'Connected';
          _status = VpnStatus.connected;
          _connectedAt = DateTime.now();
          _lastError = null;
          _startStats();
          final name = _connectedServer?.name ?? 'VPN';
          NotificationService.showConnected(name);
          NotificationService.showConnectedSuccess(name);
          break;
        case 'ssh_failed':
          _lastError ??= 'SSH Failed: angalia log ya native';
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          NotificationService.showError('SSH Failed');
          break;
        case 'dnstt_failed':
          _lastError ??= 'DNSTT Failed: angalia log ya native';
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          break;
        case 'tunnel_failed':
          _lastError ??= 'Tunnel Failed: angalia log ya native';
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          break;
        case 'disconnected':
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          break;
      }
      notifyListeners();
    });
  }

  Future<void> connect(Server server) async {
    if (_status == VpnStatus.connecting || _status == VpnStatus.connected) return;
    _status = VpnStatus.connecting;
    _connectedServer = server;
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
        pubkey: server.pubkey,
        domain: server.domain,
        nameserver: server.udpTarget,
        sshUser: server.sshUser,
        sshPass: server.sshPass,
      );
    } catch (e) {
      _lastError = e is PlatformException
          ? '${e.code}: ${e.message ?? 'Connection failed'}'
          : 'Connection failed: $e';
      _status = VpnStatus.disconnected;
      _stage = '';
      notifyListeners();
    }
  }

  Future<void> disconnect() async {
    _status = VpnStatus.disconnecting;
    notifyListeners();
    try { await _vpnService.stop(); } catch (_) {}
    _statsTimer?.cancel();
    _status = VpnStatus.disconnected;
    _connectedServer = null;
    _stage = '';
    _stopStats();
    await NotificationService.showDisconnected();
    notifyListeners();
  }

  void _startStats() {
    _statsTimer?.cancel();
    _lastTxBytes = 0;
    _lastRxBytes = 0;
    _hasPreviousStats = false;
    _statsBusy = false;
    _uploadSpeed = 0;
    _downloadSpeed = 0;
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_connectedAt != null) {
        _connectionTime = DateTime.now().difference(_connectedAt!);
      }

      if (!_statsBusy) {
        _statsBusy = true;
        try {
          final stats = await _vpnService.getStats();
          if (stats != null) {
            final txBytes = stats['tx_bytes'] ?? 0;
            final rxBytes = stats['rx_bytes'] ?? 0;
            if (_hasPreviousStats) {
              final uploadDelta = txBytes >= _lastTxBytes ? txBytes - _lastTxBytes : 0;
              final downloadDelta = rxBytes >= _lastRxBytes ? rxBytes - _lastRxBytes : 0;
              // StatsBar expects MB/s and formats values below 1 MB/s as KB/s.
              _uploadSpeed = uploadDelta / (1024 * 1024);
              _downloadSpeed = downloadDelta / (1024 * 1024);
            } else {
              _hasPreviousStats = true;
              _uploadSpeed = 0;
              _downloadSpeed = 0;
            }
            _lastTxBytes = txBytes;
            _lastRxBytes = rxBytes;
          }
        } catch (e) {
          debugPrint('VPN traffic stats update failed: $e');
        } finally {
          _statsBusy = false;
        }
      }
      notifyListeners();
    });
  }

  void _stopStats() {
    _statsTimer?.cancel();
    _statsTimer = null;
    _hasPreviousStats = false;
    _statsBusy = false;
    _lastTxBytes = 0;
    _lastRxBytes = 0;
    _uploadSpeed = 0;
    _downloadSpeed = 0;
    _connectedAt = null;
    _connectionTime = Duration.zero;
  }

  @override
  void dispose() {
    _statusSub?.cancel();
    _statsTimer?.cancel();
    super.dispose();
  }
}
