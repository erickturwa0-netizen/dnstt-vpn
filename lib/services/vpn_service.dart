import 'dart:convert';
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
        'dns_query_size': dnsQuerySize,
        'mtu': 1500,
      });
    } on PlatformException catch (e) {
      debugPrint('VPN start failed: ${e.message}');
      rethrow;
    }
  }


  Future<void> startVless({
    required String host,
    required int port,
    required String uuid,
    required String sni,
    required String hostHeader,
    required String path,
    required String network,
    required String security,
    required String fingerprint,
    required bool allowInsecure,
  }) async {
    final config = {
      'log': {'loglevel': 'warning'},
      'inbounds': [{
        'listen': '127.0.0.1',
        'port': 1080,
        'protocol': 'socks',
        'settings': {'auth': 'noauth', 'udp': true, 'ip': '127.0.0.1'}
      }],
      'outbounds': [{
        'tag': 'proxy',
        'protocol': 'vless',
        'settings': {
          'vnext': [{
            'address': host,
            'port': port,
            'users': [{'id': uuid, 'encryption': 'none'}]
          }]
        },
        'streamSettings': {
          'network': network,
          'security': security,
          'tlsSettings': {
            'serverName': sni,
            'fingerprint': fingerprint,
            'allowInsecure': allowInsecure
          },
          'wsSettings': {
            'path': path,
            'headers': {'Host': hostHeader}
          }
        }
      }],
      'routing': {'domainStrategy': 'AsIs', 'rules': []}
    };
    try {
      await _method.invokeMethod('start', {
        'tunnel_type': 'vless',
        'vless_config': jsonEncode(config),
        'mtu': 1500,
      });
    } on PlatformException catch (e) {
      debugPrint('VLESS start failed: ${e.message}');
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
