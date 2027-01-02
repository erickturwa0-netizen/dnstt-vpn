import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

import 'package:supabase_flutter/supabase_flutter.dart';

import '../models/server.dart';
import '../providers/server_provider.dart';
import '../utils/config_crypto.dart';
import 'engine_module_service.dart';

class CloudConfigLink {
  final String url;
  final DateTime expiresAt;
  final int? importLimit;

  const CloudConfigLink({
    required this.url,
    required this.expiresAt,
    required this.importLimit,
  });
}

/// Cloud links are encrypted on-device. The encryption key is only placed in
/// the URL fragment, which is not sent to the cloud API.
class CloudConfigService {
  static const String _functionName = 'cloud-config';
  static const String _linkBase = 'https://etuza-tunnel-plus-web.vercel.app/c/';

  static List<int> _secureRandomBytes(int length) {
    final random = Random.secure();
    return List<int>.generate(length, (_) => random.nextInt(256));
  }

  static Future<void> _ensureSession() async {
    final auth = Supabase.instance.client.auth;
    if (auth.currentSession != null) return;
    final result = await auth.signInAnonymously();
    if (result.session == null) {
      throw StateError('ETUZA cloud session could not be started. Please try again.');
    }
  }

  static Future<CloudConfigLink> createLink({
    required Map<String, dynamic> profile,
    required int? importLimit,
    required int expiresInSeconds,
  }) async {
    if (importLimit != null && (importLimit < 1 || importLimit > 1000)) {
      throw const FormatException('Import count must be between 1 and 1000.');
    }
    if (expiresInSeconds < 60 || expiresInSeconds > 2592000) {
      throw const FormatException('Import expiry must be between 1 minute and 30 days.');
    }

    await _ensureSession();
    final key = base64Url.encode(_secureRandomBytes(32)).replaceAll('=', '');
    final keyVerifier = base64Url
        .encode((await Sha256().hash(utf8.encode(key))).bytes)
        .replaceAll('=', '');
    final encryptedPayload = await ConfigCrypto.encryptPayload(
      <String, dynamic>{
        'format': 'etuza-cloud-config',
        'version': 1,
        'profile': profile,
      },
      password: key,
    );

    final response = await Supabase.instance.client.functions.invoke(
      _functionName,
      body: <String, dynamic>{
        'action': 'create',
        'encryptedPayload': encryptedPayload,
        'keyVerifier': keyVerifier,
        'importLimit': importLimit,
        'expiresInSeconds': expiresInSeconds,
      },
    );

    final data = response.data;
    if (data is! Map || data['id'] is! String || data['expiresAt'] is! String) {
      final message = data is Map ? data['error']?.toString() : null;
      throw StateError(message ?? 'Cloud link could not be created.');
    }

    final id = data['id'] as String;
    final expiresAt = DateTime.tryParse(data['expiresAt'] as String);
    if (expiresAt == null) {
      throw StateError('Cloud API returned an invalid expiry date.');
    }

    return CloudConfigLink(
      url: '$_linkBase$id#$key',
      expiresAt: expiresAt,
      importLimit: importLimit,
    );
  }

  static Future<Server> importLink(
    String rawLink, {
    required ServerProvider provider,
  }) async {
    final uri = Uri.tryParse(rawLink.trim());
    if (uri == null || uri.fragment.length < 32) {
      throw const FormatException('Invalid Cloud Configure link or missing secure key.');
    }

    String? id;
    final path = uri.pathSegments;
    final cIndex = path.indexOf('c');
    if (cIndex >= 0 && cIndex + 1 < path.length) {
      id = path[cIndex + 1];
    }
    id ??= uri.queryParameters['link'];
    if (id == null || !RegExp(
      r'^[0-9a-f]{8}-[0-9a-f]{4}-[1-8][0-9a-f]{3}-[89ab][0-9a-f]{3}-[0-9a-f]{12}$',
      caseSensitive: false,
    ).hasMatch(id)) {
      throw const FormatException('Cloud Configure link ID is invalid.');
    }

    await _ensureSession();
    final keyVerifier = base64Url
        .encode((await Sha256().hash(utf8.encode(uri.fragment))).bytes)
        .replaceAll('=', '');

    final fetchResponse = await Supabase.instance.client.functions.invoke(
      _functionName,
      body: <String, dynamic>{
        'action': 'fetch',
        'id': id,
        'keyVerifier': keyVerifier,
      },
    );
    final fetched = fetchResponse.data;
    if (fetched is! Map || fetched['encryptedPayload'] is! String) {
      final error = fetched is Map ? fetched['error']?.toString() : null;
      if (error == 'LINK_EXPIRED_USED_OR_REVOKED') {
        throw const FormatException('This Cloud Configure link has expired, been used, or was revoked.');
      }
      throw StateError(error ?? 'Cloud configuration could not be downloaded.');
    }

    // Decrypt and validate before consuming an import slot. The final claim is
    // atomic on the server, so concurrent imports cannot exceed the limit.
    final payload = await ConfigCrypto.decryptPayload(
      fetched['encryptedPayload'] as String,
      password: uri.fragment,
    );
    if (payload['format'] != 'etuza-cloud-config' || payload['version'] != 1 ||
        payload['profile'] is! Map) {
      throw const FormatException('Unsupported Cloud Configure format.');
    }

    final profile = Map<String, dynamic>.from(payload['profile'] as Map)
      ..remove('id')
      ..remove('configLocked')
      ..remove('configHwid')
      ..remove('configExpiresAt')
      ..remove('configNote');

    final server = Server.fromJson(profile, custom: true);
    final kind = server.type.toLowerCase();
    if (server.name.trim().isEmpty ||
        (kind == 'xray' && server.xrayConfigJson.trim().isEmpty) ||
        (kind != 'xray' && server.domain.trim().isEmpty) ||
        (kind == 'dnstt' && server.pubkey.trim().isEmpty) ||
        (kind != 'xray' && server.sshHost.trim().isEmpty) ||
        ((kind == 'dnstt' || (kind == 'slipstream' &&
            server.slipstreamConnectionMethod == 'ssh')) &&
            (server.sshUser.trim().isEmpty || server.sshPass.isEmpty))) {
      throw const FormatException('The Cloud Configure profile is incomplete or invalid.');
    }

    // Do not consume an import slot if the receiving phone still needs
    // to download the matching engine module.
    final installedEngines = await EngineModuleService().listInstalledForCustomConfigure();
    final engineInstalled = installedEngines.any(
      (engine) => (engine['id'] as String? ?? '').toLowerCase() == kind,
    );
    if (!engineInstalled) {
      throw FormatException(
        'This configuration needs the $kind engine. Download it in Engine Manager, then import this link again. The link has not been used.',
      );
    }

    final claimResponse = await Supabase.instance.client.functions.invoke(
      _functionName,
      body: <String, dynamic>{
        'action': 'claim',
        'id': id,
        'keyVerifier': keyVerifier,
      },
    );
    final claim = claimResponse.data;
    if (claim is! Map || claim['error'] != null) {
      final error = claim is Map ? claim['error']?.toString() : null;
      if (error == 'LINK_EXPIRED_USED_OR_REVOKED') {
        throw const FormatException('This Cloud Configure link has expired, been used, or was revoked by another import.');
      }
      throw StateError(error ?? 'Could not reserve this Cloud Configure import.');
    }

    await provider.addCustom(server);
    return server;
  }
}
