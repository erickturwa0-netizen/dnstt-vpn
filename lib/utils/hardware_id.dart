import 'package:flutter/services.dart';

class HardwareId {
  static const MethodChannel _channel = MethodChannel('com.dnstt.vpn/engine');

  static Future<String> getCurrent() async {
    final value = await _channel.invokeMethod<String>('get_hardware_id');
    final id = (value ?? '').trim();
    if (id.isEmpty || id == 'unavailable') {
      throw StateError('This device could not provide its ETUZA Hardware ID.');
    }
    return id;
  }
}
