/// Selects a direct BSDIFF patch for the installed version.
/// The native updater independently verifies the installed APK SHA-256 before
/// applying the patch and verifies the reconstructed APK before installation.
class UpdatePatchSelector {
  static bool _isSha256(String value) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value);

  static Map<String, dynamic>? select({
    required Map<String, dynamic> manifest,
    required List<Map<String, dynamic>> assets,
    required int currentBuild,
  }) {
    final targetCode = (manifest['versionCode'] as num?)?.toInt();
    final apkSha = (manifest['apkSha256'] ?? '').toString();
    if (targetCode == null ||
        targetCode <= currentBuild ||
        !_isSha256(apkSha)) {
      return null;
    }

    final candidates = <Map<String, dynamic>>[];
    final rawPatches = manifest['patches'];
    if (rawPatches is List) {
      for (final value in rawPatches) {
        if (value is Map<String, dynamic>) candidates.add(value);
      }
    } else {
      // Backward compatibility with releases that published one patch.
      candidates.add(manifest);
    }

    for (final patch in candidates) {
      final baseCode = (patch['baseVersionCode'] as num?)?.toInt();
      final patchName = (patch['patchAssetName'] ?? '').toString();
      final patchSha = (patch['patchSha256'] ?? '').toString();
      final baseSha = (patch['baseSha256'] ?? '').toString();
      if (baseCode == null ||
          baseCode != currentBuild ||
          baseCode >= targetCode ||
          patchName.isEmpty ||
          !_isSha256(patchSha) ||
          !_isSha256(baseSha)) {
        continue;
      }

      Map<String, dynamic>? asset;
      for (final candidate in assets) {
        if ((candidate['name'] ?? '').toString().toLowerCase() ==
            patchName.toLowerCase()) {
          asset = candidate;
          break;
        }
      }
      final patchUrl = asset?['browser_download_url']?.toString();
      if (patchUrl == null || !patchUrl.startsWith('https://github.com/')) {
        continue;
      }

      return {
        'patchUrl': patchUrl,
        'patchSha256': patchSha,
        'baseSha256': baseSha,
        'apkSha256': apkSha,
        'baseVersionCode': baseCode,
        'targetVersionCode': targetCode,
        'patchSizeBytes': (asset?['size'] as num?)?.toInt() ??
            (patch['patchSizeBytes'] as num?)?.toInt() ??
            0,
      };
    }
    return null;
  }
}
