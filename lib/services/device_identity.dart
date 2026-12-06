import 'package:flutter/services.dart';

class DeviceIdentity {
  static const MethodChannel _channel = MethodChannel('com.dnstt.vpn/engine');

  static Future<String> getHardwareId() async {
    final value = await _channel.invokeMethod<String>('getHardwareId');
    final id = value?.trim() ?? '';
    if (id.isEmpty) {
      throw StateError('Android did not return a device ID.');
    }
    return id;
  }
}
