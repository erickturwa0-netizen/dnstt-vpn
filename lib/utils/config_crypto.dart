import 'dart:convert';
import 'dart:math';

import 'package:cryptography/cryptography.dart';
import 'hardware_id.dart';

class ConfigCrypto {
  static const String format = 'DNSTT_CONFIG_V2';
  static const int _iterations = 210000;
  static final AesGcm _cipher = AesGcm.with256bits();
  static final Pbkdf2 _kdf = Pbkdf2(
    macAlgorithm: Hmac.sha256(),
    iterations: _iterations,
    bits: 256,
  );

  static const String linkPrefix = 'etv://';

  /// Wrap an encrypted ETUZA config bundle in the app's shareable URI format.
  static String toEtvLink(String bundle) {
    final encoded = base64Url.encode(utf8.encode(bundle)).replaceAll('=', '');
    return '$linkPrefix$encoded';
  }

  /// Accept both an ETUZA URI and the legacy JSON bundle format.
  static String decodeEtvLink(String input) {
    final value = input.trim();
    if (!value.toLowerCase().startsWith(linkPrefix)) return value;
    final encoded = value.substring(linkPrefix.length).trim();
    if (encoded.isEmpty || encoded.length > 2 * 1024 * 1024) {
      throw const FormatException('Invalid ETUZA config link');
    }
    final normalized = encoded.replaceAll('-', '+').replaceAll('_', '/');
    final padded = normalized.padRight((normalized.length + 3) ~/ 4 * 4, '=');
    try {
      final decoded = utf8.decode(base64Decode(padded));
      if (!decoded.trimLeft().startsWith('{')) {
        throw const FormatException('Invalid ETUZA config payload');
      }
      return decoded;
    } on FormatException {
      rethrow;
    } catch (_) {
      throw const FormatException('Invalid ETUZA config link');
    }
  }

  static bool isEtvLink(String content) =>
      content.trimLeft().toLowerCase().startsWith(linkPrefix);

  static bool isBundle(String content) {
    try {
      final decoded = jsonDecode(decodeEtvLink(content));
      return decoded is Map && decoded['format'] == format;
    } catch (_) {
      return false;
    }
  }

  static bool requiresPassword(String content) {
    try {
      final decoded = jsonDecode(decodeEtvLink(content));
      return decoded is Map &&
          decoded['format'] == format &&
          decoded['passwordProtected'] == true;
    } catch (_) {
      return false;
    }
  }

  static Future<String> exportBundle({
    required Map<String, dynamic> config,
    required DateTime expiresAt,
    required bool locked,
    String? password,
    bool hardwareIdLock = false,
    String? hardwareId,
  }) async {
    final expiry = expiresAt.toUtc().toIso8601String();
    final payload = jsonEncode({'server': config, 'expiresAt': expiry, 'locked': locked});
    String innerBundle;
    if (!locked) {
      innerBundle = jsonEncode({
        'format': format, 'version': 2, 'locked': false,
        'passwordProtected': false, 'expiresAt': expiry,
        'payload': jsonDecode(payload),
      });
    } else {
      final secret = password?.trim() ?? '';
      if (secret.length < 8) throw const FormatException('Password must contain at least 8 characters');
      final random = Random.secure();
      final salt = List<int>.generate(16, (_) => random.nextInt(256));
      final key = await _kdf.deriveKey(secretKey: SecretKey(utf8.encode(secret)), nonce: salt);
      final secretBox = await _cipher.encrypt(utf8.encode(payload), secretKey: key);
      innerBundle = jsonEncode({
        'format': format, 'version': 2, 'locked': true,
        'passwordProtected': true, 'expiresAt': expiry,
        'kdf': 'PBKDF2-HMAC-SHA256', 'iterations': _iterations,
        'salt': base64Encode(salt), 'nonce': base64Encode(secretBox.nonce),
        'cipherText': base64Encode(secretBox.cipherText), 'mac': base64Encode(secretBox.mac.bytes),
      });
    }
    if (!hardwareIdLock) return innerBundle;
    final targetText = (hardwareId ?? '').trim();
    if (!HardwareId.isValidShareText(targetText)) {
      throw const FormatException('Paste the complete Hardware ID copied from the target phone.');
    }
    final target = HardwareId.parseShareText(targetText);
    final rawKey = List<int>.generate(32, (_) => Random.secure().nextInt(256));
    final deviceBox = await _cipher.encrypt(utf8.encode(innerBundle), secretKey: SecretKey(rawKey));
    final wrappedKey = await HardwareId.wrapConfigKey(publicKey: target.publicKey, key: base64Encode(rawKey));
    return jsonEncode({
      'format': format, 'version': 3, 'locked': true, 'deviceLocked': true,
      'passwordProtected': locked, 'recipientId': target.hardwareId,
      'wrappedKey': wrappedKey, 'nonce': base64Encode(deviceBox.nonce),
      'cipherText': base64Encode(deviceBox.cipherText), 'mac': base64Encode(deviceBox.mac.bytes),
    });
  }

  static Future<Map<String, dynamic>> openBundle(
    String content, {
    String? password,
  }) async {
    final decoded = jsonDecode(decodeEtvLink(content));
    if (decoded is! Map<String, dynamic> || decoded['format'] != format) {
      throw const FormatException('Unsupported config file');
    }

    if (decoded['deviceLocked'] == true) {
      try {
        final expectedId = (decoded['recipientId'] ?? '').toString().toLowerCase();
        final currentId = await HardwareId.getCurrent();
        if (expectedId.isEmpty || currentId.toLowerCase() != expectedId) {
          throw const FormatException('HARDWARE_ID_MISMATCH: This config is locked to another device.');
        }
        final rawKey = await HardwareId.unwrapConfigKey(decoded['wrappedKey'] as String);
        final clear = await _cipher.decrypt(
          SecretBox(
            base64Decode(decoded['cipherText'] as String),
            nonce: base64Decode(decoded['nonce'] as String),
            mac: Mac(base64Decode(decoded['mac'] as String)),
          ),
          secretKey: SecretKey(base64Decode(rawKey)),
        );
        return openBundle(utf8.decode(clear), password: password);
      } on FormatException {
        rethrow;
      } catch (_) {
        throw const FormatException('This config is locked to another device or its device key is unavailable.');
      }
    }

    Map<String, dynamic> payload;
    if (decoded['passwordProtected'] == true) {
      final secret = password ?? '';
      if (secret.isEmpty) {
        throw const FormatException('PASSWORD_REQUIRED');
      }
      try {
        final salt = base64Decode(decoded['salt'] as String);
        final nonce = base64Decode(decoded['nonce'] as String);
        final cipherText = base64Decode(decoded['cipherText'] as String);
        final mac = base64Decode(decoded['mac'] as String);
        final iterations = decoded['iterations'] as int? ?? _iterations;
        if (iterations < 100000 || iterations > 1000000) {
          throw const FormatException('Invalid encryption settings');
        }
        final kdf = Pbkdf2(
          macAlgorithm: Hmac.sha256(),
          iterations: iterations,
          bits: 256,
        );
        final key = await kdf.deriveKey(
          secretKey: SecretKey(utf8.encode(secret)),
          nonce: salt,
        );
        final clear = await _cipher.decrypt(
          SecretBox(cipherText, nonce: nonce, mac: Mac(mac)),
          secretKey: key,
        );
        final value = jsonDecode(utf8.decode(clear));
        if (value is! Map<String, dynamic>) {
          throw const FormatException('Invalid config payload');
        }
        payload = value;
      } catch (error) {
        if (error is FormatException && error.message == 'PASSWORD_REQUIRED') {
          rethrow;
        }
        throw const FormatException('Wrong password or damaged config file');
      }
    } else {
      final value = decoded['payload'];
      if (value is! Map<String, dynamic>) {
        throw const FormatException('Invalid config payload');
      }
      payload = value;
    }

    final innerExpiry = payload['expiresAt'] as String?;
    final outerExpiry = decoded['expiresAt'] as String?;
    if (innerExpiry == null || outerExpiry == null || innerExpiry != outerExpiry) {
      throw const FormatException('Config expiry metadata is invalid');
    }
    final expiry = DateTime.tryParse(innerExpiry);
    if (expiry == null || !DateTime.now().toUtc().isBefore(expiry.toUtc())) {
      throw const FormatException('CONFIG_EXPIRED');
    }
    if (payload['server'] is! Map<String, dynamic>) {
      throw const FormatException('Invalid server config');
    }
    return payload;
  }
}
