import 'dart:async';
import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import '../models/server.dart';
import '../services/notification_service.dart';
import '../services/vpn_service.dart';
import '../services/usage_reporting_service.dart';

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
  final UsageReportingService _usageReporter = UsageReportingService();
  bool _usageSessionActive = false;
  bool _usageSending = false;
  int _usagePendingBytes = 0;
  DateTime? _lastUsageReportAt;
  static const int _maxUsageEventBytes = 256 * 1024 * 1024;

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
          _startStats();
          _startUsageSession();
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
          break;
        case 'dnstt_failed':
          _lastError ??= 'DNSTT Failed: angalia log ya native';
          _addLog('DNSTT FAILED: ' + _lastError!);
          _status = VpnStatus.disconnected;
          _stage = '';
          _stopStats();
          break;
        case 'tunnel_failed':
          _lastError ??= 'Tunnel Failed: angalia log ya native';
          _addLog('TUNNEL FAILED: ' + _lastError!);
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
    if (server.isExpired) {
      _lastError = 'Config expired';
      _addLog('CONNECT BLOCKED: profile ' + server.name + ' ime-expire');
      notifyListeners();
      return;
    }
    final requiredHwid = server.deviceHwid.trim();
    if (requiredHwid.isNotEmpty) {
      try {
        final currentHwid = await const MethodChannel('com.dnstt.vpn/engine')
            .invokeMethod<String>('get_hardware_id');
        if (currentHwid == null || currentHwid.trim().toLowerCase() != requiredHwid.toLowerCase()) {
          _lastError = 'HWID mismatch: this profile is locked to another device';
          _addLog('CONNECT BLOCKED: HWID ya simu hii hailingani na HWID ya profile');
          notifyListeners();
          return;
        }
      } catch (e) {
        _lastError = 'Unable to verify device HWID';
        _addLog('CONNECT BLOCKED: verification ya HWID imeshindwa');
        notifyListeners();
        return;
      }
    }
    _status = VpnStatus.connecting;
    _connectedServer = server;
    _lastError = null;
    _stage = 'Connecting DNSTT...';
    _logs.clear();
    _addLog('Profile: ' + server.name);
    if (server.isLocked) {
      _addLog('Locked config: server endpoint details are hidden');
    } else {
      _addLog('DNSTT domain: ' + server.domain);
      _addLog('DNS resolver: ' + server.udpTarget);
      _addLog('SSH user: ' + server.sshUser);
    }
    _addLog('DNS transport: ' + server.dnsTransport.toUpperCase());
    _addLog('Authoritative mode: ' + (server.authoritativeMode ? 'ON' : 'OFF'));
    _addLog('Auto-tune: ' + (server.autoTune ? 'ON' : 'OFF'));
    _addLog('DNS query size: ' + server.dnsQuerySize);
    _addLog('DNSTT local endpoint: 127.0.0.1:2222 (DNS/UDP)');
    _addLog('Tunnel path: DNS/UDP -> DNSTT -> SSH -> SOCKS5 127.0.0.1:1080 -> TUN');
    _addLog('SSH password na public key vimefichwa kwa usalama');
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
      await _vpnService.start(
        pubkey: server.pubkey,
        domain: server.domain,
        nameserver: server.udpTarget,
        sshUser: server.sshUser,
        sshPass: server.sshPass,
        dnsTransport: server.dnsTransport,
        authoritativeMode: server.authoritativeMode,
        autoTune: server.autoTune,
        resolverFailover: server.resolverFailover,
        dnsQuerySize: server.dnsQuerySize,
      );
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
    }
  }

  Future<void> disconnect() async {
    _status = VpnStatus.disconnecting;
    _addLog('VPN: ina disconnect');
    notifyListeners();
    try { await _vpnService.stop(); } catch (_) {}
    _statsTimer?.cancel();
    _status = VpnStatus.disconnected;
    _connectedServer = null;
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

  void _startUsageSession() {
    if (_usageSessionActive) return;
    _usageSessionActive = true;
    _usagePendingBytes = 0;
    _lastUsageReportAt = DateTime.now();
    unawaited(_usageReporter.sendEvent(event: 'connected', transferredBytes: 0));
  }

  Future<void> _sendUsageHeartbeat() async {
    if (!_usageSessionActive || _usageSending) return;
    final bytes = _usagePendingBytes > _maxUsageEventBytes
        ? _maxUsageEventBytes
        : _usagePendingBytes;
    _usageSending = true;
    _lastUsageReportAt = DateTime.now();
    try {
      final accepted = await _usageReporter.sendEvent(
        event: 'heartbeat',
        transferredBytes: bytes,
      );
      if (accepted) {
        _usagePendingBytes = (_usagePendingBytes - bytes).clamp(0, 0x7fffffffffffffff).toInt();
      }
    } finally {
      _usageSending = false;
    }
  }

  Future<void> _finishUsageSession() async {
    if (!_usageSessionActive) return;
    _usageSessionActive = false;
    final bytes = _usagePendingBytes > _maxUsageEventBytes
        ? _maxUsageEventBytes
        : _usagePendingBytes;
    _usagePendingBytes = 0;
    await _usageReporter.sendEvent(
      event: 'disconnected',
      transferredBytes: bytes,
    );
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
              final transferred = uploadDelta + downloadDelta;
              if (_usageSessionActive && transferred > 0) {
                _usagePendingBytes = (_usagePendingBytes + transferred)
                    .clamp(0, 0x7fffffffffffffff).toInt();
              }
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
      final lastReport = _lastUsageReportAt;
      if (_usageSessionActive &&
          !_usageSending &&
          lastReport != null &&
          DateTime.now().difference(lastReport).inSeconds >= 60) {
        await _sendUsageHeartbeat();
      }
      notifyListeners();
    });
  }

  void _stopStats() {
    if (_usageSessionActive) unawaited(_finishUsageSession());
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
    if (_usageSessionActive) unawaited(_finishUsageSession());
    _statusSub?.cancel();
    _statsTimer?.cancel();
    super.dispose();
  }
}
