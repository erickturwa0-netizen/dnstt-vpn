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
    String transport = 'udp',
  }) async {
    try {
      final selectedTransport = transport.trim().toLowerCase();
      await _method.invokeMethod('start', {
        'pubkey': pubkey,
        'domain': domain,
        'nameserver': nameserver,
        'ssh_user': sshUser,
        'ssh_pass': sshPass,
        'dnstt_local': '127.0.0.1:2222',
        'socks_local': '127.0.0.1:1080',
        // Keep DNS-over-UDP as the default and pass the profile value
        // through to Android instead of silently hard-coding it here.
        'transport': selectedTransport.isEmpty ? 'udp' : selectedTransport,
        'mtu': 1200,
      });
    } on PlatformException catch (e) {
      debugPrint('VPN start failed: ${e.message}');
      rethrow;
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
