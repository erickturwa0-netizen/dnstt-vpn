import 'dart:async';
import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;
import 'package:shared_preferences/shared_preferences.dart';
import 'package:package_info_plus/package_info_plus.dart';

import 'notification_service.dart';

class AppUpdateService with WidgetsBindingObserver {
  AppUpdateService(this.navigatorKey) { instance = this; }

  static AppUpdateService? instance;
  final GlobalKey<NavigatorState> navigatorKey;
  static const MethodChannel _native = MethodChannel('com.dnstt.vpn/updater');
  static const String _releaseApi =
      'https://api.github.com/repos/erickturwa0-netizen/dnstt-vpn/releases/latest';

  bool _checking = false;
  bool _dialogVisible = false;
  bool _progressVisible = false;
  bool _updating = false;
  String? _promptedVersion;

  void start() {
    WidgetsBinding.instance.addObserver(this);
    unawaited(check(silent: true));
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (identical(instance, this)) instance = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(check(silent: true));
  }

  Future<void> check({bool silent = false}) async {
    if (_checking || _updating) return;
    _checking = true;
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final current = packageInfo.version;
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      final prefs = await SharedPreferences.getInstance();

      final pendingVersion = prefs.getString('pending_update_version');
      if (pendingVersion != null && _compare(current, pendingVersion) >= 0) {
        if (prefs.getString('last_update_completed_notice') != pendingVersion) {
          await prefs.setString('last_update_completed_notice', pendingVersion);
          _showMessage(
            'UPDATE COMPLETED SUCCESSFULLY',
            'ETUZA TUNNEL PLUS has been updated to version v$pendingVersion.',
          );
        }
        await prefs.remove('pending_update_version');
        await prefs.remove('pending_update_state');
        try {
          await _native.invokeMethod<void>('clearUpdateState');
        } catch (_) {}
      }

      final response = await http.get(
        Uri.parse(_releaseApi),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        if (!silent) {
          _showMessage('Update check failed',
              'GitHub could not be reached. Please try again later.');
        }
        return;
      }

      final release = jsonDecode(response.body) as Map<String, dynamic>;
      final tag = (release['tag_name'] ?? '').toString();
      final latest = tag.startsWith('v') ? tag.substring(1) : tag;
      if (latest.isEmpty) return;

      if (_compare(latest, current) <= 0) {
        if (!silent) {
          _showMessage('ETUZA TUNNEL PLUS is up to date',
              'You are using the latest version v$current.');
        }
        return;
      }

      final nativeState = await _readNativeUpdateState();
      final nativeVersion = nativeState?['version']?.toString();
      final state = nativeState?['state']?.toString() ?? '';
      const activeStates = {
        'downloading',
        'downloading_patch',
        'applying_patch',
        'downloaded',
        'installing',
        'awaiting_install_permission',
        'awaiting_user_action',
        'installed',
      };
      if (nativeVersion == latest && activeStates.contains(state)) return;

      final assets = (release['assets'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

      Map<String, dynamic>? apkAsset;
      for (final asset in assets) {
        final name = (asset['name'] ?? '').toString().toLowerCase();
        if (name == 'etuza-tunnel-plus-v$latest.apk') {
          apkAsset = asset;
          break;
        }
      }
      final apkUrl = apkAsset?['browser_download_url']?.toString();
      if (apkUrl == null || !apkUrl.startsWith('https://github.com/')) {
        if (!silent) {
          _showMessage('Update found',
              'Version v$latest is published, but its trusted GitHub APK asset is missing.');
        }
        return;
      }
      final apkSize = (apkAsset?['size'] as num?)?.toInt() ?? 0;

      Map<String, dynamic>? delta;
      var patchSize = 0;
      final manifestAsset = _findAsset(assets, 'etuza-update-manifest-v$latest.json');
      final manifestUrl = manifestAsset?['browser_download_url']?.toString();
      if (manifestUrl != null && manifestUrl.startsWith('https://github.com/')) {
        try {
          final manifestResponse = await http.get(Uri.parse(manifestUrl)).timeout(
                const Duration(seconds: 20),
              );
          if (manifestResponse.statusCode == 200) {
            final manifest = jsonDecode(manifestResponse.body) as Map<String, dynamic>;
            final baseCode = (manifest['baseVersionCode'] as num?)?.toInt();
            final targetCode = (manifest['versionCode'] as num?)?.toInt();
            final patchName = (manifest['patchAssetName'] ?? '').toString();
            final patchSha = (manifest['patchSha256'] ?? '').toString();
            final baseSha = (manifest['baseSha256'] ?? '').toString();
            final apkSha = (manifest['apkSha256'] ?? '').toString();
            final patchAsset = _findAsset(assets, patchName);
            final patchUrl = patchAsset?['browser_download_url']?.toString();

            if (baseCode != null &&
                targetCode != null &&
                baseCode == currentBuild &&
                targetCode > currentBuild &&
                patchUrl != null &&
                patchUrl.startsWith('https://github.com/') &&
                _isSha256(patchSha) &&
                _isSha256(baseSha) &&
                _isSha256(apkSha)) {
              delta = {
                'patchUrl': patchUrl,
                'patchSha256': patchSha,
                'baseSha256': baseSha,
                'apkSha256': apkSha,
                'baseVersionCode': baseCode,
                'targetVersionCode': targetCode,
              };
              patchSize = (patchAsset?['size'] as num?)?.toInt() ??
                  (manifest['patchSizeBytes'] as num?)?.toInt() ??
                  0;
            }
          }
        } catch (_) {
          delta = null;
        }
      }

      final notes = (release['body'] ?? '').toString().trim();
      if (prefs.getString('last_update_notice') != latest) {
        await NotificationService.showUpdateAvailable(latest);
        await prefs.setString('last_update_notice', latest);
      }

      if ((_promptedVersion != latest || !silent) && !_dialogVisible) {
        _promptedVersion = latest;
        _showUpdateDialog(
          latest,
          apkUrl,
          notes,
          apkSizeBytes: apkSize,
          delta: delta,
          patchSizeBytes: patchSize,
        );
      }
    } catch (_) {
      if (!silent) {
        _showMessage('Update check failed',
            'Please check your internet connection and try again.');
      }
    } finally {
      _checking = false;
    }
  }

  Map<String, dynamic>? _findAsset(
    List<Map<String, dynamic>> assets,
    String name,
  ) {
    for (final asset in assets) {
      if ((asset['name'] ?? '').toString().toLowerCase() == name.toLowerCase()) {
        return asset;
      }
    }
    return null;
  }

  bool _isSha256(String value) => RegExp(r'^[0-9a-fA-F]{64}

  Future<Map<String, dynamic>?> _readNativeUpdateState() async {
    try {
      return await _native.invokeMapMethod<String, dynamic>('getUpdateDownloadState');
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  void _showUpdateDialog(
    String version,
    String fullApkUrl,
    String notes, {
    required int apkSizeBytes,
    required Map<String, dynamic>? delta,
    required int patchSizeBytes,
  }) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null || _dialogVisible) return;
    _dialogVisible = true;

    final details = notes.isEmpty
        ? 'Bug fixes, stability improvements and performance updates.'
        : notes;
    final sizeLabel = delta != null && patchSizeBytes > 0
        ? 'Smart patch: \${(patchSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : 'Full APK: \${(apkSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ETUZA TUNNEL PLUS UPDATE'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('New version: v$version',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(sizeLabel,
                  style: const TextStyle(color: Colors.white70)),
              const SizedBox(height: 12),
              const Text('WHAT IS NEW',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              Text(details),
              const SizedBox(height: 12),
              Text(
                delta != null
                    ? 'Press UPDATE NOW to download the changed parts, rebuild and verify the signed APK, then open Android installation. If the patch does not match this phone, ETUZA will use the full APK instead.'
                    : 'Press UPDATE NOW to download and install the full APK for this version.',
              ),
              const SizedBox(height: 8),
              const Text(
                'Android may ask for permission or one confirmation to finish installing the update.',
                style: TextStyle(color: Colors.white60, fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () {
              _promptedVersion = null;
              Navigator.pop(dialogContext);
            },
            child: const Text('LATER'),
          ),
          ElevatedButton.icon(
            onPressed: () {
              Navigator.pop(dialogContext);
              unawaited(_performUpdate(version, fullApkUrl, delta: delta));
            },
            icon: const Icon(Icons.system_update_alt),
            label: const Text('UPDATE NOW'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogVisible = false);
  }

  Future<void> _performUpdate(
    String version,
    String fullApkUrl, {
    required Map<String, dynamic>? delta,
  }) async {
    if (_updating) return;
    _updating = true;
    final context = navigatorKey.currentState?.overlay?.context;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_update_version', version);
    await prefs.setString('pending_update_state', 'starting');

    if (context != null) {
      _progressVisible = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 18),
              Expanded(child: Text('Downloading and preparing the ETUZA update...')),
            ],
          ),
        ),
      ).whenComplete(() => _progressVisible = false);
    }

    var message = '';
    try {
      if (delta != null) {
        try {
          await prefs.setString('pending_update_state', 'applying_patch');
          final started = await _native.invokeMethod<bool>('applyDeltaUpdate', {
            'patchUrl': delta['patchUrl'],
            'version': version,
            'baseVersionCode': delta['baseVersionCode'],
            'targetVersionCode': delta['targetVersionCode'],
            'patchSha256': delta['patchSha256'],
            'baseSha256': delta['baseSha256'],
            'apkSha256': delta['apkSha256'],
          });
          if (started != true) {
            throw PlatformException(
              code: 'DELTA_FAILED',
              message: 'ETUZA could not prepare the update patch.',
            );
          }
          message = 'The smart patch has been applied and the complete APK has been handed to Android. Confirm installation if Android asks.';
        } catch (_) {
          await prefs.setString('pending_update_state', 'full_fallback');
          await _native.invokeMethod<int>('downloadApk', {
            'url': fullApkUrl,
            'version': version,
          });
          message = 'The patch could not be used on this phone. ETUZA has started downloading the full APK instead.';
        }
      } else {
        await _native.invokeMethod<int>('downloadApk', {
          'url': fullApkUrl,
          'version': version,
        });
        message = 'The full APK is downloading. Android will continue the installation process after the download finishes.';
      }
      await prefs.setString('pending_update_state', 'installing');
    } catch (_) {
      _promptedVersion = null;
      await prefs.setString('pending_update_state', 'download_failed');
      message = 'The update could not be started. Please check your internet connection and try again.';
    } finally {
      if (_progressVisible && navigatorKey.currentState?.canPop() == true) {
        navigatorKey.currentState?.pop();
      }
      _progressVisible = false;
      _updating = false;
    }

    if (message.isNotEmpty) {
      _showMessage('ETUZA update', message);
    }
  }

  void _showMessage(String title, String message) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null) return;
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  int _compare(String a, String b) {
    final x = a.split(RegExp(r'[.+-]'));
    final y = b.split(RegExp(r'[.+-]'));
    for (var i = 0; i < (x.length > y.length ? x.length : y.length); i++) {
      final p = i < x.length
          ? int.tryParse(x[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0
          : 0;
      final q = i < y.length
          ? int.tryParse(y[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0
          : 0;
      if (p != q) return p.compareTo(q);
    }
    return 0;
  }
}
).hasMatch(value);

  Future<Map<String, dynamic>?> _readNativeUpdateState() async {
    try {
      return await _native.invokeMapMethod<String, dynamic>('getUpdateDownloadState');
    } on PlatformException {
      return null;
    } catch (_) {
      return null;
    }
  }

  void _showUpdateDialog(
    String version,
    String fullApkUrl,
    String notes, {
    required int apkSizeBytes,
    required Map<String, dynamic>? delta,
    required int patchSizeBytes,
  }) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null || _dialogVisible) return;
    _dialogVisible = true;

    final details = notes.isEmpty
        ? 'Bug fixes, stability improvements and performance updates.'
        : notes;
    final sizeLabel = delta != null && patchSizeBytes > 0
        ? 'Smart patch: \${(patchSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : 'Full APK: \${(apkSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB';

    showDialog<void>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ETUZA TUNNEL PLUS UPDATE'),
        content: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('New version: v$version',
                  style: const TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 4),
              Text(sizeLabel,
                  style: const TextStyle(color: Colors.white70)),
              const SizedBox(height: 12),
              const Text('WHAT IS NEW',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              Text(details),
              const SizedBox(height: 12),
              Text(
                delta != null
                    ? 'Press UPDATE NOW to download the changed parts, rebuild and verify the signed APK, then open Android installation. If the patch does not match this phone, ETUZA will use the full APK instead.'
                    : 'Press UPDATE NOW to download and install the full APK for this version.',
              ),
              const SizedBox(height: 8),
              const Text(
                'Android may ask for permission or one confirmation to finish installing the update.',
                style: TextStyle(color: Colors.white60, fontSize: 12),
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('LATER'),
          ),
          ElevatedButton.icon(
            onPressed: () {
              Navigator.pop(dialogContext);
              unawaited(_performUpdate(version, fullApkUrl, delta: delta));
            },
            icon: const Icon(Icons.system_update_alt),
            label: const Text('UPDATE NOW'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogVisible = false);
  }

  Future<void> _performUpdate(
    String version,
    String fullApkUrl, {
    required Map<String, dynamic>? delta,
  }) async {
    if (_updating) return;
    _updating = true;
    final context = navigatorKey.currentState?.overlay?.context;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_update_version', version);
    await prefs.setString('pending_update_state', 'starting');

    if (context != null) {
      _progressVisible = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (_) => const AlertDialog(
          content: Row(
            children: [
              CircularProgressIndicator(),
              SizedBox(width: 18),
              Expanded(child: Text('Downloading and preparing the ETUZA update...')),
            ],
          ),
        ),
      ).whenComplete(() => _progressVisible = false);
    }

    var message = '';
    try {
      if (delta != null) {
        try {
          await prefs.setString('pending_update_state', 'applying_patch');
          final started = await _native.invokeMethod<bool>('applyDeltaUpdate', {
            'patchUrl': delta['patchUrl'],
            'version': version,
            'baseVersionCode': delta['baseVersionCode'],
            'targetVersionCode': delta['targetVersionCode'],
            'patchSha256': delta['patchSha256'],
            'baseSha256': delta['baseSha256'],
            'apkSha256': delta['apkSha256'],
          });
          if (started != true) {
            throw PlatformException(
              code: 'DELTA_FAILED',
              message: 'ETUZA could not prepare the update patch.',
            );
          }
          message = 'The smart patch has been applied and the complete APK has been handed to Android. Confirm installation if Android asks.';
        } catch (_) {
          await prefs.setString('pending_update_state', 'full_fallback');
          await _native.invokeMethod<int>('downloadApk', {
            'url': fullApkUrl,
            'version': version,
          });
          message = 'The patch could not be used on this phone. ETUZA has started downloading the full APK instead.';
        }
      } else {
        await _native.invokeMethod<int>('downloadApk', {
          'url': fullApkUrl,
          'version': version,
        });
        message = 'The full APK is downloading. Android will continue the installation process after the download finishes.';
      }
      await prefs.setString('pending_update_state', 'installing');
    } catch (_) {
      await prefs.setString('pending_update_state', 'download_failed');
      message = 'The update could not be started. Please check your internet connection and try again.';
    } finally {
      if (_progressVisible && navigatorKey.currentState?.canPop() == true) {
        navigatorKey.currentState?.pop();
      }
      _progressVisible = false;
      _updating = false;
    }

    if (message.isNotEmpty) {
      _showMessage('ETUZA update', message);
    }
  }

  void _showMessage(String title, String message) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null) return;
    showDialog<void>(
      context: context,
      builder: (c) => AlertDialog(
        title: Text(title),
        content: Text(message),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(c),
            child: const Text('OK'),
          ),
        ],
      ),
    );
  }

  int _compare(String a, String b) {
    final x = a.split(RegExp(r'[.+-]'));
    final y = b.split(RegExp(r'[.+-]'));
    for (var i = 0; i < (x.length > y.length ? x.length : y.length); i++) {
      final p = i < x.length
          ? int.tryParse(x[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0
          : 0;
      final q = i < y.length
          ? int.tryParse(y[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0
          : 0;
      if (p != q) return p.compareTo(q);
    }
    return 0;
  }
}
