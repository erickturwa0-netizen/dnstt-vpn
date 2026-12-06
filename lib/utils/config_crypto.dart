import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';

class ConfigPasswordRequiredException implements Exception {
  const ConfigPasswordRequiredException();
  @override
  String toString() => 'This VPN config requires an import password.';
}

class ConfigCrypto {
  static const String scheme = 'vpn://';
  static const int _version = 1;
  static const int _iterations = 120000;

  // This fallback only provides obfuscation/integrity against casual inspection.
  // It is embedded in the APK and is not a secret from a determined reverse engineer.
  static const String _noPasswordKeyMaterial =
      'ETUZA_TUNNEL_PLUS_CONFIG_FALLBACK_KEY_v1_CHANGE_WITH_APP_RELEASE';

  static final AesGcm _cipher = AesGcm.with256bits();
  static final Pbkdf2 _kdf = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: _iterations,
    bits: 256,
  );

  static List<int> _randomBytes(int length) {
    final random = Random.secure();
    return List<int>.generate(length, (_) => random.nextInt(256));
  }

  static Future<SecretKey> _deriveKey({
    required List<int> salt,
    required String? password,
  }) {
    final material = password == null || password.isEmpty
        ? _noPasswordKeyMaterial
        : password;
    return _kdf.deriveKey(
      secretKey: SecretKey(utf8.encode(material)),
      nonce: salt,
    );
  }

  static Future<String> encryptPayload(
    Map<String, dynamic> payload, {
    String? password,
  }) async {
    final passwordRequired = password != null && password.isNotEmpty;
    final salt = _randomBytes(16);
    final key = await _deriveKey(
      salt: salt,
      password: passwordRequired ? password : null,
    );
    final box = await _cipher.encrypt(
      utf8.encode(jsonEncode(payload)),
      secretKey: key,
    );

    final envelope = <String, dynamic>{
      'v': _version,
      'alg': 'AES-256-GCM',
      'kdf': 'PBKDF2-HMAC-SHA256',
      'iterations': _iterations,
      'passwordRequired': passwordRequired,
      'salt': base64Encode(salt),
      'nonce': base64Encode(box.nonce),
      'ciphertext': base64Encode(box.cipherText),
      'mac': base64Encode(box.mac.bytes),
    };
    final encoded = base64Url.encode(utf8.encode(jsonEncode(envelope)))
        .replaceAll('=', '');
    return '$scheme$encoded';
  }

  static Map<String, dynamic> _readEnvelope(String link) {
    final trimmed = link.trim();
    if (!trimmed.startsWith(scheme)) {
      throw const FormatException('Config link must start with vpn://');
    }
    var encoded = trimmed.substring(scheme.length)
        .replaceAll('-', '+')
        .replaceAll('_', '/');
    while (encoded.length % 4 != 0) {
      encoded += '=';
    }

    try {
      final decoded = jsonDecode(utf8.decode(base64Decode(encoded)));
      if (decoded is! Map<String, dynamic> ||
          decoded['v'] != _version ||
          decoded['alg'] != 'AES-256-GCM' ||
          decoded['kdf'] != 'PBKDF2-HMAC-SHA256') {
        throw const FormatException('Unsupported or invalid VPN config link');
      }
      return decoded;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid VPN config link');
    }
  }

  static bool requiresPassword(String link) {
    return _readEnvelope(link)['passwordRequired'] == true;
  }

  static Future<Map<String, dynamic>> decryptPayload(
    String link, {
    String? password,
  }) async {
    final envelope = _readEnvelope(link);
    final passwordRequired = envelope['passwordRequired'] == true;
    if (passwordRequired && (password == null || password.isEmpty)) {
      throw const ConfigPasswordRequiredException();
    }

    try {
      final salt = base64Decode(envelope['salt'] as String);
      final nonce = base64Decode(envelope['nonce'] as String);
      final cipherText = base64Decode(envelope['ciphertext'] as String);
      final mac = base64Decode(envelope['mac'] as String);
      final iterations = (envelope['iterations'] as num?)?.toInt();
      if (iterations != _iterations || salt.length != 16 ||
          nonce.length != 12 || mac.length != 16 || cipherText.isEmpty) {
        throw const FormatException('Invalid encrypted VPN config data');
      }

      final key = await _deriveKey(
        salt: salt,
        password: passwordRequired ? password : null,
      );
      final secretBox = SecretBox(
        cipherText,
        nonce: nonce,
        mac: Mac(mac),
      );
      final clearBytes = await _cipher.decrypt(secretBox, secretKey: key);
      final decoded = jsonDecode(utf8.decode(clearBytes));
      if (decoded is! Map<String, dynamic>) {
        throw const FormatException('VPN config payload is invalid');
      }
      return decoded;
    } on SecretBoxAuthenticationError {
      throw const FormatException(
        'Wrong password or the VPN config link has been changed.',
      );
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException(
        'Could not decrypt this VPN config. Check the password and link.',
      );
    }
  }
}
