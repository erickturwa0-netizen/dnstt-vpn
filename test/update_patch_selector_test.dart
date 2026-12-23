import 'package:flutter_test/flutter_test.dart';
import 'package:dnstt_vpn/services/update_patch_selector.dart';

void main() {
  const validHash = 'aaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaaa';
  const apkHash = 'bbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbbb';

  test('selects a direct patch matching the installed build', () {
    final selected = UpdatePatchSelector.select(
      currentBuild: 660,
      assets: [
        {
          'name': 'ETUZA-v662-from-v660.bsdiff',
          'browser_download_url': 'https://github.com/example/release/patch',
          'size': 1200,
        },
      ],
      manifest: {
        'versionCode': 662,
        'apkSha256': apkHash,
        'patches': [
          {
            'baseVersionCode': 661,
            'baseSha256': validHash,
            'patchAssetName': 'ETUZA-v662-from-v661.bsdiff',
            'patchSha256': validHash,
          },
          {
            'baseVersionCode': 660,
            'baseSha256': validHash,
            'patchAssetName': 'ETUZA-v662-from-v660.bsdiff',
            'patchSha256': validHash,
          },
        ],
      },
    );

    expect(selected?['baseVersionCode'], 660);
    expect(selected?['patchSizeBytes'], 1200);
  });

  test('does not select a patch when the installed base hash is invalid', () {
    final selected = UpdatePatchSelector.select(
      currentBuild: 660,
      assets: [
        {
          'name': 'patch.bsdiff',
          'browser_download_url': 'https://github.com/example/patch',
        },
      ],
      manifest: {
        'versionCode': 662,
        'apkSha256': apkHash,
        'patches': [
          {
            'baseVersionCode': 660,
            'baseSha256': 'not-a-sha',
            'patchAssetName': 'patch.bsdiff',
            'patchSha256': validHash,
          },
        ],
      },
    );
    expect(selected, isNull);
  });

  test('does not select a patch if its release asset is missing', () {
    final selected = UpdatePatchSelector.select(
      currentBuild: 660,
      assets: const [],
      manifest: {
        'versionCode': 662,
        'apkSha256': apkHash,
        'patches': [
          {
            'baseVersionCode': 660,
            'baseSha256': validHash,
            'patchAssetName': 'missing.bsdiff',
            'patchSha256': validHash,
          },
        ],
      },
    );
    expect(selected, isNull);
  });

  test('supports the legacy single-patch manifest', () {
    final selected = UpdatePatchSelector.select(
      currentBuild: 661,
      assets: [
        {
          'name': 'old-patch.bsdiff',
          'browser_download_url': 'https://github.com/example/old-patch',
        },
      ],
      manifest: {
        'versionCode': 662,
        'apkSha256': apkHash,
        'baseVersionCode': 661,
        'baseSha256': validHash,
        'patchAssetName': 'old-patch.bsdiff',
        'patchSha256': validHash,
      },
    );
    expect(selected?['baseVersionCode'], 661);
  });
}
