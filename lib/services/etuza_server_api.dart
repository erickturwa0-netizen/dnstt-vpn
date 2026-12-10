import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';

import 'package:flutter_secure_storage/flutter_secure_storage.dart';
import 'package:http/http.dart' as http;
import 'package:supabase_flutter/supabase_flutter.dart';

class EtuzaServerApi {
  static const String endpoint =
      'https://etuza-tunnel-plus-web.vercel.app/api/server-profiles';
  static const String _etagKey = 'etuza_server_profiles_etag_v1';
  static const FlutterSecureStorage _secureStorage = FlutterSecureStorage();

  // Returns null only when the website confirms that the secure cached profile
  // list is still current (HTTP 304). Existing profiles are left untouched.
  static Future<List<Map<String, dynamic>>?> fetchProfiles({
    bool useEtag = true,
  }) async {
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

    final etag = useEtag
        ? await _secureStorage.read(key: _etagKey)
        : null;
    var response = await _requestProfiles(session.accessToken, etag);

    // Refresh an expired anonymous session once.
    if (response.statusCode == 401) {
      try {
        final refreshed = await auth.refreshSession();
        final refreshedSession = refreshed.session;
        if (refreshedSession != null) {
          response = await _requestProfiles(refreshedSession.accessToken, etag);
        }
      } catch (_) {
        // Preserve the useful API error below.
      }
    }

    if (response.statusCode == 304) return null;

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

    final nextEtag = response.headers['etag'];
    if (nextEtag != null && nextEtag.isNotEmpty) {
      await _secureStorage.write(key: _etagKey, value: nextEtag);
    }

    return rows
        .whereType<Map>()
        .map((row) => Map<String, dynamic>.from(row))
        .toList();
  }

  static Future<http.Response> _requestProfiles(
    String accessToken,
    String? etag,
  ) async {
    Object? lastError;
    final random = Random();
    for (var attempt = 0; attempt < 3; attempt++) {
      try {
        final headers = <String, String>{
          'Accept': 'application/json',
          'Authorization': 'Bearer $accessToken',
        };
        if (etag != null && etag.isNotEmpty) {
          headers['If-None-Match'] = etag;
        }
        final response = await http
            .get(Uri.parse(endpoint), headers: headers)
            .timeout(const Duration(seconds: 15));

        if (response.statusCode < 500 && response.statusCode != 429) {
          return response;
        }
        lastError = StateError('HTTP ${response.statusCode}');
      } on TimeoutException catch (error) {
        lastError = error;
      } on SocketException catch (error) {
        lastError = error;
      } on http.ClientException catch (error) {
        lastError = error;
      }

      if (attempt < 2) {
        final baseDelay = 600 * (1 << attempt);
        final jitter = random.nextInt(350);
        await Future<void>.delayed(
          Duration(milliseconds: baseDelay + jitter),
        );
      }
    }
    throw StateError('ETUZA sync network unavailable after retries: $lastError');
  }
}
