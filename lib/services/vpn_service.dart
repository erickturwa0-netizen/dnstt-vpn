import 'package:flutter/foundation.dart';
import 'package:flutter/services.dart';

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
    required String pubkey,
    required String domain,
    required String nameserver,
    required String sshUser,
    required String sshPass,
    required String dnsTransport,
    required bool authoritativeMode,
    required bool autoTune,
    required bool resolverFailover,
    required String dnsQuerySize,
  }) async {
    try {
      await _method.invokeMethod('start', {
        'pubkey': pubkey,
        'domain': domain,
        'nameserver': nameserver,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'dnstt_local': '127.0.0.1:2222',
        'socks_local': '127.0.0.1:1080',
        'transport': dnsTransport,
        'authoritative_mode': authoritativeMode,
        'auto_tune': autoTune,
        'resolver_failover': resolverFailover,
        'dns_query_size': dnsQuerySize,
        'mtu': autoTune ? 1280 : 1500,
      });
    } on PlatformException catch (e) {
      debugPrint('VPN start failed: ${e.message}');
      rethrow;
    }
  }

  Future<String> getPublicIp() async {
    try {
      return await _method.invokeMethod<String>('get_public_ip') ?? '';
    } on PlatformException catch (e) {
      debugPrint('Public IP lookup failed: ${e.message}');
      return '';
    }
  }

  Future<Map<String, int>?> getStats() async {
    try {
      final result = await _method.invokeMapMethod<String, dynamic>('get_stats');
      if (result == null) return null;
      int read(String key) => (result[key] as num?)?.toInt() ?? 0;
      return {
        'tx_packets': read('tx_packets'),
        'tx_bytes': read('tx_bytes'),
        'rx_packets': read('rx_packets'),
        'rx_bytes': read('rx_bytes'),
      };
    } on PlatformException catch (e) {
      debugPrint('VPN stats read failed: ${e.message}');
      return null;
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
