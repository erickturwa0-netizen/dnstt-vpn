import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class UsageReportingService {
  static const String endpoint =
      'https://etuza.floot.app/_api/usage-event';
  static const int _maxEventBytes = 1073741824;
  static const String _deviceIdKey = 'etuza_usage_device_id';

  static Future<String> _getDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final existing = prefs.getString(_deviceIdKey);
    if (existing != null && existing.length >= 16) return existing;

    final random = Random.secure();
    final bytes = List<int>.generate(24, (_) => random.nextInt(256));
    final id = bytes.map((b) => b.toRadixString(16).padLeft(2, '0')).join();
    await prefs.setString(_deviceIdKey, id);
    return id;
  }

  static Future<void> report({
    required String event,
    String? serverProfileId,
    int transferredBytes = 0,
  }) async {
    try {
      final deviceId = await _getDeviceId();
      final payload = <String, dynamic>{
        'deviceId': deviceId,
        'event': event,
        'transferredBytes': transferredBytes.clamp(0, _maxEventBytes).toInt(),
      };
      final uuidPattern = RegExp(
        r'^[0-9a-fA-F]{8}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{4}-[0-9a-fA-F]{12}$',
      );
      if (serverProfileId != null && uuidPattern.hasMatch(serverProfileId)) {
        payload['serverProfileId'] = serverProfileId;
      }

      final response = await http.post(
        Uri.parse(endpoint),
        headers: const {'Content-Type': 'application/json'},
        body: jsonEncode(payload),
      ).timeout(const Duration(seconds: 8));

      if (response.statusCode < 200 || response.statusCode >= 300) {
        debugPrint('ETUZA usage report rejected: HTTP ${response.statusCode}');
      }
    } catch (error) {
      // Usage telemetry is best-effort and must never interrupt the VPN tunnel.
      debugPrint('ETUZA usage report failed: $error');
    }
  }
}
