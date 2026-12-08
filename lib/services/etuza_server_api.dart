import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

class EtuzaServerApi {
  static const String endpoint =
      'https://etuza-tunnel-plus-web.vercel.app/api/server-profiles';

  static Future<List<Map<String, dynamic>>> fetchProfiles() async {
    final auth = Supabase.instance.client.auth;
    var session = auth.currentSession;
    if (session == null) {
      final response = await auth.signInAnonymously();
      session = response.session;
    }
    if (session == null) {
      throw StateError('ETUZA app authentication did not return a session.');
    }

    final response = await http.get(
      Uri.parse(endpoint),
      headers: {
        'Accept': 'application/json',
        'Authorization': 'Bearer ${session.accessToken}',
      },
    ).timeout(const Duration(seconds: 20));

    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw FormatException('ETUZA server returned invalid JSON (HTTP ${response.statusCode}).');
    }
    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded is Map ? decoded['error']?.toString() : null;
      if (response.statusCode == 401) {
        throw StateError(message ?? 'ETUZA app session expired. Reopen the app to authenticate again.');
      }
      if (response.statusCode == 403) {
        throw StateError(message ?? 'Your app session is not allowed to read enabled server profiles.');
      }
      throw StateError(message ?? 'ETUZA server sync failed (HTTP ${response.statusCode}).');
    }

    final rows = decoded is Map<String, dynamic> ? decoded['profiles'] : null;
    if (rows is! List) {
      throw const FormatException('ETUZA server response is missing the profiles list.');
    }
    return rows.whereType<Map>().map((row) => Map<String, dynamic>.from(row)).toList();
  }
}
