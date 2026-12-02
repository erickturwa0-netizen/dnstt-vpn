import 'dart:convert';
import 'package:flutter/services.dart';

class DeviceKeyInfo {
  final String hardwareId;
  final String publicKey;

  const DeviceKeyInfo({required this.hardwareId, required this.publicKey});

  String toShareText() => jsonEncode({
    'format': 'ETUZA_DEVICE_KEY_V1',
    'hardwareId': hardwareId,
    'publicKey': publicKey,
  });

  factory DeviceKeyInfo.fromShareText(String input) {
    final decoded = jsonDecode(input.trim());
    if (decoded is! Map<String, dynamic> ||
        decoded['format'] != 'ETUZA_DEVICE_KEY_V1') {
      throw const FormatException('Paste the complete ETUZA Hardware ID copied from the target phone.');
    }
    final id = (decoded['hardwareId'] ?? '').toString().trim().toLowerCase();
    final key = (decoded['publicKey'] ?? '').toString().trim();
    if (!RegExp(r'^[a-f0-9]{64}$').hasMatch(id) || key.isEmpty) {
      throw const FormatException('Invalid ETUZA Hardware ID / device key.');
    }
    return DeviceKeyInfo(hardwareId: id, publicKey: key);
  }
}

class HardwareId {
  static const MethodChannel _channel = MethodChannel('com.dnstt.vpn/engine');

  static Future<DeviceKeyInfo> getCurrentInfo() async {
    final value = await _channel.invokeMapMethod<String, dynamic>('get_device_key_info');
    if (value == null) {
      throw StateError('This device could not create its ETUZA device key.');
    }
    final id = (value['hardwareId'] ?? '').toString().trim();
    final key = (value['publicKey'] ?? '').toString().trim();
    if (!RegExp(r'^[a-fA-F0-9]{64}$').hasMatch(id) || key.isEmpty) {
      throw StateError('This device returned an invalid ETUZA device key.');
    }
    return DeviceKeyInfo(hardwareId: id.toLowerCase(), publicKey: key);
  }

  static Future<String> getCurrent() async => (await getCurrentInfo()).hardwareId;

  static DeviceKeyInfo parseShareText(String value) =>
      DeviceKeyInfo.fromShareText(value);

  static bool isValidShareText(String value) {
    try {
      DeviceKeyInfo.fromShareText(value);
      return true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> wrapConfigKey({
    required String publicKey,
    required String key,
  }) async {
    final wrapped = await _channel.invokeMethod<String>('wrap_config_key', {
      'publicKey': publicKey,
      'key': key,
    });
    if (wrapped == null || wrapped.isEmpty) {
      throw StateError('Could not encrypt the config key for the target device.');
    }
    return wrapped;
  }

  static Future<String> unwrapConfigKey(String wrappedKey) async {
    final key = await _channel.invokeMethod<String>('unwrap_config_key', {
      'wrappedKey': wrappedKey,
    });
    if (key == null || key.isEmpty) {
      throw StateError('This config cannot be unlocked on this device.');
    }
    return key;
  }
}
