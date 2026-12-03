import 'dart:convert';
import 'dart:math';

import 'package:flutter/foundation.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';

class UsageReportingService {
  static const String _endpoint = 'https://etuza.floot.app/_api/usage-event';
  static const String _deviceKey = 'etuza_usage_device_id';
  static const int _maxEventBytes = 256 * 1024 * 1024;
  static final http.Client _client = http.Client();

  Future<String> _getDeviceId() async {
    final prefs = await SharedPreferences.getInstance();
    final saved = prefs.getString(_deviceKey);
    if (saved != null && saved.length >= 16) return saved;

    final random = Random.secure();
    final id = List<String>.generate(
      32,
      (_) => random.nextInt(256).toRadixString(16).padLeft(2, '0'),
    ).join();
    await prefs.setString(_deviceKey, id);
    return id;
  }

  Future<bool> sendEvent({
    required String event,
    required int transferredBytes,
  }) async {
    try {
      final deviceId = await _getDeviceId();
      final safeBytes = transferredBytes.clamp(0, _maxEventBytes).toInt();
      final response = await _client
          .post(
            Uri.parse(_endpoint),
            headers: const {
              'Content-Type': 'application/json',
              'Accept': 'application/json',
            },
            body: jsonEncode({
              'json': {
                'deviceId': deviceId,
                'event': event,
                'transferredBytes': safeBytes,
              },
            }),
          )
          .timeout(const Duration(seconds: 8));
      if (response.statusCode >= 200 && response.statusCode < 300) {
        return true;
      }
      debugPrint('ETUZA usage report rejected: HTTP ${response.statusCode}');
      return false;
    } catch (error) {
      debugPrint('ETUZA usage report failed: $error');
      return false;
    }
  }
}
