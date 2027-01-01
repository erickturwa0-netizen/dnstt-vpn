import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';
import 'package:shared_preferences/shared_preferences.dart';

class VpnService {
  static const MethodChannel _method = MethodChannel('com.dnstt.vpn/engine');
  static const EventChannel _events = EventChannel('vpn_status');

  Stream<String> get statusStream =>
      _events.receiveBroadcastStream().map((e) => e.toString());

  Future<bool> prepare() async {
    try {
      final result = await _method.invokeMethod<bool>('prepare');
      return result ?? false;
    } on PlatformException catch (e) {
      debugPrint('VPN prepare failed: ${e.message}');
      return false;
    }
  }

  Future<void> start({
    required String serverName,
    required String pubkey,
    required String domain,
    required String nameserver,
    required String sshUser,
    required String sshPass,
    required String sshHost,
    int sshPort = 22,
    String transport = 'udp',
    String tunnelType = 'dnstt',
    String xrayConfigJson = '',
    bool authoritativeMode = true,
    int slipstreamKeepAliveInterval = 5000,
    String slipstreamCongestionControl = 'auto',
    bool slipstreamGso = false,
    String slipstreamConnectionMethod = 'ssh',
    String? slipstreamSocksUsername,
    String? slipstreamSocksPassword,
    String sshAuthMode = 'password',
    DateTime? expiresAt,
    String? serverProfileId,
    bool accessCodeRequired = false,
  }) async {
    try {
      final prefs = await SharedPreferences.getInstance();
      final mtu = prefs.getInt('vpn_mtu') ?? 1280;
      final listenAddress = prefs.getString('socks_listen_address') ?? '127.0.0.1';
      final listenPort = prefs.getInt('socks_listen_port') ?? 10880;
      final selectedTransport = transport.trim().toLowerCase();

      await _method.invokeMethod('start', {
        'server_name': serverName,
        'pubkey': pubkey,
        'domain': domain,
        'nameserver': nameserver,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'ssh_auth_mode': sshAuthMode.trim().toLowerCase(),
        'ssh_host': sshHost,
        'ssh_port': sshPort,
        'dnstt_local': '127.0.0.1:2222',
        'socks_local': '$listenAddress:$listenPort',
        'socks_listen_address': listenAddress,
        'socks_listen_port': listenPort,
        'transport': selectedTransport.isEmpty ? 'udp' : selectedTransport,
        'tunnel_type': tunnelType.trim().toLowerCase(),
        'xray_config_json': xrayConfigJson,
        'authoritative_mode': authoritativeMode,
        'slipstream_keep_alive_interval': slipstreamKeepAliveInterval,
        'slipstream_congestion_control': slipstreamCongestionControl.toLowerCase(),
        'slipstream_gso': slipstreamGso,
        'slipstream_connection_method': slipstreamConnectionMethod.toLowerCase(),
        'slipstream_socks_username': slipstreamSocksUsername ?? '',
        'slipstream_socks_password': slipstreamSocksPassword ?? '',
        'mtu': [1280, 1350, 1400, 1500].contains(mtu) ? mtu : 1280,
        'config_expires_at': expiresAt?.millisecondsSinceEpoch ?? 0,
        'server_profile_id': serverProfileId,
        'access_code_required': accessCodeRequired,
      });
    } on PlatformException catch (e) {
      debugPrint('VPN start failed: ${e.message}');
      rethrow;
    }
  }

  Future<String?> getActiveServerProfileId() async {
    try {
      final value = await _method.invokeMethod<String>('getActiveServerProfileId');
      final id = value?.trim() ?? '';
      return id.isEmpty ? null : id;
    } on PlatformException catch (error) {
      debugPrint('Active VPN profile lookup failed: ' + (error.message ?? 'unknown error'));
      return null;
    }
  }

  Future<String?> getAccessSessionId() async {
    try {
      final value = await _method.invokeMethod<String>('getAccessSessionId');
      final id = value?.trim() ?? '';
      return id.isEmpty ? null : id;
    } on PlatformException catch (error) {
      debugPrint('Active VPN access session lookup failed: ${error.message}');
      return null;
    }
  }

  Future<bool> openBatterySettings() async {
    try {
      return await _method.invokeMethod<bool>('openBatterySettings') ?? false;
    } on PlatformException catch (e) {
      debugPrint('Could not open battery settings: ${e.message}');
      return false;
    }
  }

  Future<String> getState() async {
    try {
      return await _method.invokeMethod<String>('getVpnState') ?? 'disconnected';
    } on PlatformException catch (e) {
      debugPrint('VPN state query failed: ${e.message}');
      return 'unknown';
    }
  }

  Future<void> stop() async {
    try {
      await _method.invokeMethod('stop');
    } on PlatformException catch (e) {
      debugPrint('VPN stop failed: ${e.message}');
    }
  }
}
