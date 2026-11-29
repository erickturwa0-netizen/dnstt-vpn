import 'dart:convert';
import 'dart:typed_data';
import 'package:encrypt/encrypt.dart' as enc;
import 'package:crypto/crypto.dart';

class ConfigCrypto {
  static const String _salt = 'DNSTT_VPN_CONFIG_v1_SECURE';

  static enc.Key _deriveKey() {
    final hash = sha256.convert(utf8.encode(_salt));
    return enc.Key(Uint8List.fromList(hash.bytes));
  }

  static String encrypt(String plainJson) {
    final key = _deriveKey();
    final iv = enc.IV.fromSecureRandom(16);
    final encryptor = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
    final encrypted = encryptor.encrypt(plainJson, iv: iv);
    final combined = Uint8List.fromList([...iv.bytes, ...encrypted.bytes]);
    return base64Encode(combined);
  }

  static String decrypt(String base64Payload) {
    final combined = base64Decode(base64Payload);
    if (combined.length < 17) throw FormatException('Invalid encrypted payload');
    final iv = enc.IV(Uint8List.fromList(combined.sublist(0, 16)));
    final cipherBytes = combined.sublist(16);
    final key = _deriveKey();
    final encryptor = enc.Encrypter(enc.AES(key, mode: enc.AESMode.cbc));
    return encryptor.decrypt(enc.Encrypted(cipherBytes), iv: iv);
  }

  static bool looksEncrypted(String content) {
    final t = content.trim();
    if (t.startsWith('[') || t.startsWith('{')) return false;
    try {
      base64Decode(t);
      return t.length > 40;
    } catch (_) {
      return false;
    }
  }
}
