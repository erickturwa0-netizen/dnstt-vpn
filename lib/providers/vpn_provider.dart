import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';
import '../utils/hardware_id.dart';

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
  final List<String> _logs = <String>[];
  List<String> get logs => List.unmodifiable(_logs);

  String _redactPrivateDetails(String message) {
    final server = _connectedServer;
    if (server?.isLocked != true) return message;
    var safeMessage = message;
    final privateValues = <String>[
      server!.domain,
      server.nameserver,
      server.udpTarget,
      server.sshUser,
    ].where((value) => value.trim().length >= 3).toSet();
    for (final value in privateValues) {
      safeMessage = safeMessage.replaceAll(
        RegExp(RegExp.escape(value), caseSensitive: false),
        '[hidden]',
      );
    }
    return safeMessage;
  }

  void _addLog(String message) {
    final safeMessage = _redactPrivateDetails(message);
    final stamp = DateTime.now().toLocal().toString().substring(11, 19);
    _logs.add('[' + stamp + '] ' + safeMessage);
    if (_logs.length > 150) _logs.removeAt(0);
    notifyListeners();
  }

  StreamSubscription? _statusSub;
  int _lastTxBytes = 0;
  int _lastRxBytes = 0;
  int _downloadTotalBytes = 0;
  int _uploadTotalBytes = 0;
  bool _hasPreviousStats = false;
  bool _statsBusy = false;
  Timer? _retryTimer;
  int _retryAttempt = 0;
  bool _manualDisconnect = false;
  Server? _retryServer;

  VpnStatus get status => _status;
  Server? get connectedServer => _connectedServer;
  String get currentIp => _currentIp;
  double get downloadSpeed => _downloadSpeed;
  double get uploadSpeed => _uploadSpeed;
  int get downloadTotalBytes => _downloadTotalBytes;
  int get uploadTotalBytes => _uploadTotalBytes;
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
      if (event.startsWith('log:')) {
        _addLog(event.substring(4));
        return;
      }
      if (event.startsWith('tunnel_failed:')) {
        _lastError = _redactPrivateDetails(event.substring('tunnel_failed:'.length).trim());
        if (_lastError!.isEmpty) _lastError = 'Tunnel startup failed';
        _addLog('TUNNEL FAILED: ' + _lastError!);
        _status = VpnStatus.disconnected;
        _stage = '';
        _stopStats();
        notifyListeners();
        _scheduleAutoRetry();
        return;
      }
      switch (event) {
        case 'dnstt_started':
          _stage = 'Connecting DNSTT...';
          _status = VpnStatus.connecting;
          _addLog('DNSTT: inaanzisha muunganisho');
          break;
        case 'ssh_connected':
          _stage = 'Starting VPN tunnel...';
          _status = VpnStatus.connecting;
          _addLog('SSH imeungana; TUN inaanzishwa');
          break;
        case 'tunnel_started':
        case 'connected':
          _stage = 'Connected';
          _status = VpnStatus.connected;
          _addLog('VPN CONNECTED: tunnel imeunganishwa');
          _connectedAt = DateTime.now();
          _lastError = null;
          _retryAttempt = 0;
          _retryTimer?.cancel();
          _retryTimer = null;
          _startStats();
          _refreshPublicIp();
          final name = _connectedServer?.name ?? 'VPN';
          NotificationService.showConnected(name);
          NotificationService.showConnectedSuccess(name);
          break;
        case 'ssh_failed':
          _lastError ??= 'SSH Failed: angalia log ya native';
          _addLog('SSH FAILED: ' + _lastError!);
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          NotificationService.showError('SSH Failed');
          _scheduleAutoRetry();
          break;
        case 'dnstt_failed':
          _lastError ??= 'DNSTT Failed: angalia log ya native';
          _addLog('DNSTT FAILED: ' + _lastError!);
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          _scheduleAutoRetry();
          break;
        case 'tunnel_failed':
          _lastError ??= 'Tunnel Failed: angalia log ya native';
          _addLog('TUNNEL FAILED: ' + _lastError!);
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          _scheduleAutoRetry();
          break;
        case 'disconnected':
          final wasConnected = _status == VpnStatus.connected;
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          if (wasConnected) _scheduleAutoRetry();
          break;
      }
      notifyListeners();
    });
  }

  void _scheduleAutoRetry() {
    final server = _retryServer ?? _connectedServer;
    if (_manualDisconnect || server == null || server.isExpired || _retryTimer != null) return;
    _retryAttempt++;
    final attempt = _retryAttempt;
    _addLog('AUTO RETRY $attempt: kujaribu tena baada ya sekunde 3');
    _retryTimer = Timer(const Duration(seconds: 3), () {
      _retryTimer = null;
      if (!_manualDisconnect && _status == VpnStatus.disconnected) {
        connect(server, isAutoRetry: true);
      }
    });
  }

  Future<void> connect(Server server, {bool isAutoRetry = false}) async {
    if (_status == VpnStatus.connecting || _status == VpnStatus.connected) return;
    if (!isAutoRetry) {
      _retryTimer?.cancel();
      _retryTimer = null;
      _retryAttempt = 0;
      _retryServer = server;
      _manualDisconnect = false;
    }
    if (server.isExpired) {
      _lastError = 'Config expired';
      _addLog('CONNECT BLOCKED: profile ' + server.name + ' ime-expire');
      notifyListeners();
      return;
    }
    if (server.hardwareIdLock) {
      try {
        final targetDevice = HardwareId.parseShareText(server.hardwareId);
        final currentId = await HardwareId.getCurrent();
        if (currentId.toLowerCase() != targetDevice.hardwareId.toLowerCase()) {
          _lastError = 'This config is locked to another device Hardware ID.';
          _addLog('CONNECT BLOCKED: Hardware ID haijaidhinishwa kwa config hii');
          notifyListeners();
          return;
        }
      } catch (e) {
        _lastError = 'Could not verify this device Hardware ID.';
        _addLog('CONNECT BLOCKED: imeshindwa kuthibitisha Hardware ID');
        notifyListeners();
        return;
      }
    }
    _status = VpnStatus.connecting;
    _connectedServer = server;
    _retryServer = server;
    if (isAutoRetry) _addLog('AUTO RETRY: attempt $_retryAttempt');
    _lastError = null;
    _stage = server.isVless ? 'Starting Xray VLESS...' : 'Connecting DNSTT...';
    _logs.clear();
    _addLog('Profile: ' + server.name);
    if (server.isLocked) {
      _addLog('Locked config: server endpoint details are hidden');
    } else if (server.isVless) {
      _addLog('Tunnel: VLESS WS + TLS (Xray-core)');
      _addLog('VLESS endpoint: ' + server.vlessHost + ':' + server.vlessPort.toString());
      _addLog('VLESS SNI: ' + server.vlessSni);
      _addLog('VLESS WebSocket path: ' + server.vlessPath);
    } else {
      _addLog('DNSTT domain: ' + server.domain);
      _addLog('DNS resolver: ' + server.udpTarget);
      _addLog('SSH user: ' + server.sshUser);
    }
    if (!server.isVless) {
      _addLog('DNS transport: ' + server.dnsTransport.toUpperCase());
      _addLog('Authoritative mode: ' + (server.authoritativeMode ? 'ON' : 'OFF'));
      _addLog('Auto-tune: ' + (server.autoTune ? 'ON' : 'OFF'));
      _addLog('DNS query size: ' + server.dnsQuerySize);
      _addLog('DNSTT local endpoint: 127.0.0.1:2222 (DNS/UDP)');
      _addLog('Tunnel path: DNS/UDP -> DNSTT -> SSH -> SOCKS5 127.0.0.1:1080 -> TUN');
      _addLog('SSH password na public key vimefichwa kwa usalama');
    } else {
      _addLog('Tunnel path: Xray VLESS -> SOCKS5 127.0.0.1:1080 -> Android TUN');
    }
    notifyListeners();
    try {
      final prepared = await _vpnService.prepare();
      if (!prepared) {
        _lastError = 'VPN permission denied';
        _addLog('FAILED: Ruhusa ya Android VPN imekataliwa');
        _status = VpnStatus.disconnected;
        _stage = '';
        notifyListeners();
        return;
      }
      _addLog('Ruhusa ya VPN imekubaliwa');
      await NotificationService.showConnecting(server.name);
      if (server.isVless) {
        await _vpnService.startVless(
          host: server.vlessHost,
          port: server.vlessPort,
          uuid: server.vlessUuid,
          sni: server.vlessSni,
          hostHeader: server.vlessHostHeader,
          path: server.vlessPath,
          network: server.vlessNetwork,
          security: server.vlessSecurity,
          fingerprint: server.vlessFingerprint,
          allowInsecure: server.vlessAllowInsecure,
        );
      } else {
        await _vpnService.start(
          pubkey: server.pubkey,
          domain: server.domain,
          nameserver: server.udpTarget,
          sshUser: server.sshUser,
          sshPass: server.sshPass,
          dnsTransport: server.dnsTransport,
          authoritativeMode: server.authoritativeMode,
          autoTune: server.autoTune,
          dnsQuerySize: server.dnsQuerySize,
        );
      }
    } catch (e) {
      _lastError = _redactPrivateDetails(
        e is PlatformException
            ? e.code + ': ' + (e.message ?? 'Connection failed')
            : 'Connection failed: ' + e.toString(),
      );
      _status = VpnStatus.disconnected;
      _stage = '';
      _addLog('CONNECT FAILED: ' + _lastError!);
      notifyListeners();
      _scheduleAutoRetry();
    }
  }

  Future<void> disconnect() async {
    _manualDisconnect = true;
    _retryTimer?.cancel();
    _retryTimer = null;
    _retryAttempt = 0;
    _status = VpnStatus.disconnecting;
    _addLog('VPN: ina disconnect');
    notifyListeners();
    try { await _vpnService.stop(); } catch (_) {}
    _statsTimer?.cancel();
    _status = VpnStatus.disconnected;
    _connectedServer = null;
    _retryServer = null;
    _currentIp = '—';
    _stage = '';
    _stopStats();
    _addLog('VPN DISCONNECTED');
    await NotificationService.showDisconnected();
    notifyListeners();
  }

  Future<void> _refreshPublicIp() async {
    final ip = await _vpnService.getPublicIp();
    if (ip.isNotEmpty && _status == VpnStatus.connected) {
      _currentIp = ip;
      notifyListeners();
    }
  }

  void _startStats() {
    _statsTimer?.cancel();
    _lastTxBytes = 0;
    _lastRxBytes = 0;
    _downloadTotalBytes = 0;
    _uploadTotalBytes = 0;
    _hasPreviousStats = false;
    _statsBusy = false;
    _uploadSpeed = 0;
    _downloadSpeed = 0;
    _statsTimer = Timer.periodic(const Duration(seconds: 1), (_) async {
      if (_connectedAt != null) {
        _connectionTime = DateTime.now().difference(_connectedAt!);
      }
      if (_connectedServer?.isExpired == true && _status == VpnStatus.connected) {
        _addLog('Profile expired; VPN is disconnecting');
        await disconnect();
        return;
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
              _uploadSpeed = uploadDelta / (1024 * 1024);
              _downloadSpeed = downloadDelta / (1024 * 1024);
            } else {
              _hasPreviousStats = true;
              _uploadSpeed = 0;
              _downloadSpeed = 0;
            }
            _lastTxBytes = txBytes;
            _lastRxBytes = rxBytes;
            _uploadTotalBytes = txBytes;
            _downloadTotalBytes = rxBytes;
          }
        } catch (e) {
          debugPrint('VPN traffic stats update failed: ' + e.toString());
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
    _retryTimer?.cancel();
    super.dispose();
  }
}
