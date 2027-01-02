import 'dart:convert';

import 'package:http/http.dart' as http;

import 'device_identity.dart';

class AccessCodeService {
  static const String _endpoint =
      'https://etuza-tunnel-plus-web.vercel.app/api/access-redeem';

  static Future<Map<String, dynamic>> checkPolicy(String serverProfileId, String sessionId) async {
    final deviceId = await DeviceIdentity.getAccessDeviceId();
    final uri = Uri.https(
      'etuza-tunnel-plus-web.vercel.app',
      '/api/access-policy',
      {'deviceId': deviceId, 'serverProfileId': serverProfileId, 'sessionId': sessionId},
    );
    final response = await http.get(uri, headers: const {'Cache-Control': 'no-cache'})
        .timeout(const Duration(seconds: 10));
    if (response.statusCode < 200 || response.statusCode >= 300) {
      throw Exception('Access policy check failed (HTTP ${response.statusCode}).');
    }
    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
      if (decoded is Map<String, dynamic> && decoded.containsKey('json')) {
        decoded = decoded['json'];
      }
    } catch (_) {
      throw Exception('The access server returned an unreadable policy response.');
    }
    if (decoded is! Map<String, dynamic> || !decoded.containsKey('enabled') || !decoded.containsKey('allowed')) {
      throw Exception('The access server returned an incomplete policy response.');
    }
    return decoded;
  }

  static Future<DateTime?> redeem(String code, String serverProfileId, String sessionId) async {
    final deviceId = await DeviceIdentity.getAccessDeviceId();
    final response = await http
        .post(
          Uri.parse(_endpoint),
          headers: const {'Content-Type': 'application/json'},
          body: jsonEncode({
            'deviceId': deviceId,
            'code': code.trim(),
            'serverProfileId': serverProfileId,
            'sessionId': sessionId,
          }),
        )
        .timeout(const Duration(seconds: 15));

    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
      // SuperJSON wraps plain response data under the "json" key.
      if (decoded is Map<String, dynamic> && decoded.containsKey('json')) {
        decoded = decoded['json'];
      }
    } catch (_) {
      throw Exception('The access server returned an unreadable response.');
    }

    final data = decoded is Map<String, dynamic>
        ? decoded
        : <String, dynamic>{};
    if (response.statusCode < 200 ||
        response.statusCode >= 300 ||
        data['ok'] != true) {
      throw Exception(
        data['error']?.toString() ??
            'Access code rejected. Check the code and try again.',
      );
    }
    if (data['sessionBound'] != true || data['sessionId'] != sessionId) {
      throw Exception('The code was not authorized for this VPN connection. Reconnect and request a new code.');
    }

    final expiry = data['expiresAt']?.toString();
    if (expiry == null || expiry.isEmpty) return null;
    return DateTime.tryParse(expiry);
  }
}
