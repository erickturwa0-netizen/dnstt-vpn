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
      try {
        final response = await auth.signInAnonymously();
        session = response.session;
      } catch (error) {
        final message = error.toString().toLowerCase();
        if (message.contains('anonymous') ||
            message.contains('anonymous_provider_disabled')) {
          throw StateError(
            'Server sync is not enabled yet. Supabase Admin must enable '
            'Authentication > Sign-in providers > Anonymous sign-ins.',
          );
        }
        throw StateError('Could not authenticate ETUZA VPN: $error');
      }
    }

    if (session == null) {
      throw StateError(
        'ETUZA authentication did not return a session. Please try again.',
      );
    }

    var response = await _requestProfiles(session.accessToken);

    // A cached anonymous session can expire while the app remains installed.
    // Refresh it once before reporting an authentication failure.
    if (response.statusCode == 401) {
      try {
        final refreshed = await auth.refreshSession();
        final refreshedSession = refreshed.session;
        if (refreshedSession != null) {
          response = await _requestProfiles(refreshedSession.accessToken);
        }
      } catch (_) {
        // The response below contains the useful API error for the user.
      }
    }

    dynamic decoded;
    try {
      decoded = jsonDecode(response.body);
    } catch (_) {
      throw FormatException(
        'ETUZA server returned invalid JSON (HTTP ${response.statusCode}).',
      );
    }

    if (response.statusCode < 200 || response.statusCode >= 300) {
      final message = decoded is Map ? decoded['error']?.toString() : null;
      if (response.statusCode == 401) {
        throw StateError(
          message ??
              'ETUZA session is invalid. Reopen the app and try Update Servers again.',
        );
      }
      if (response.statusCode == 403) {
        throw StateError(
          message ??
              'This app session is not allowed to read enabled server profiles.',
        );
      }
      throw StateError(
        message ?? 'ETUZA server sync failed (HTTP ${response.statusCode}).',
      );
    }

    final rows = decoded is Map<String, dynamic> ? decoded['profiles'] : null;
    if (rows is! List) {
      throw const FormatException(
        'ETUZA server response is missing the profiles list.',
      );
    }

    return rows
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  }

  static Future<http.Response> _requestProfiles(String accessToken) {
    return http
        .get(
          Uri.parse(endpoint),
          headers: {
            'Accept': 'application/json',
            'Authorization': 'Bearer $accessToken',
          },
        )
        .timeout(const Duration(seconds: 20));
  }
}
