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
  static const String releasesUrl =
      'https://github.com/erickturwa0-netizen/dnstt-vpn/releases';
  static const String _releaseApi =
      'https://api.github.com/repos/erickturwa0-netizen/dnstt-vpn/releases/latest';

  bool _checking = false;
  bool _dialogVisible = false;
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
    if (_checking) return;
    _checking = true;
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final current = packageInfo.version;
      final prefs = await SharedPreferences.getInstance();

      // The old process is replaced after installation. On the first launch of
      // the new version, compare it with the version queued before installation.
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
        await prefs.remove('pending_update_download_id');
        await prefs.remove('pending_update_state');
        try {
          await _native.invokeMethod<void>('clearUpdateState');
        } catch (_) {}
      }

      final response = await http.get(
        Uri.parse(_releaseApi),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 15));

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
              'You are using version v$current.');
        }
        return;
      }

      // Do not display another popup or enqueue duplicate downloads while the
      // same version is already downloading or waiting for Android's installer.
      final nativeState = await _readNativeUpdateState();
      final nativeVersion = nativeState?['version']?.toString();
      final state = nativeState?['state']?.toString() ?? '';
      const activeStates = {
        'downloading',
        'downloaded',
        'installing',
        'awaiting_install_permission',
        'awaiting_user_action',
        'installed',
      };
      if (nativeVersion == latest && state == 'install_failed') {
        if (!silent) {
          _showMessage(
            'Update downloaded',
            'Android could not finish installing v$latest automatically. Check the ETUZA update notification or allow app installs from this source in Android Settings.',
          );
        }
        return;
      }
      if (nativeVersion == latest && activeStates.contains(state)) return;

      final assets = release['assets'] as List<dynamic>? ?? const [];
      String? url;
      var apkSize = 0;
      for (final item in assets) {
        final asset = item as Map<String, dynamic>;
        final name = (asset['name'] ?? '').toString().toLowerCase();
        if (name.endsWith('.apk')) {
          url = asset['browser_download_url']?.toString();
          apkSize = (asset['size'] as num?)?.toInt() ?? 0;
          break;
        }
      }

      if (url == null || url.isEmpty || !url.startsWith('https://github.com/')) {
        if (!silent) {
          _showMessage('Update found',
              'Version v$latest is published, but its trusted GitHub APK asset is missing.');
        }
        return;
      }

      final notes = (release['body'] ?? '').toString().trim();
      if (prefs.getString('last_update_notice') != latest) {
        await NotificationService.showUpdateAvailable(latest);
        await prefs.setString('last_update_notice', latest);
      }

      if (_promptedVersion != latest && !_dialogVisible) {
        _promptedVersion = latest;
        _showUpdateDialog(
          latest,
          url,
          notes,
          apkSizeBytes: apkSize,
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
    String url,
    String notes, {
    required int apkSizeBytes,
  }) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null || _dialogVisible) return;
    _dialogVisible = true;

    final details = notes.isEmpty
        ? 'Bug fixes, stability improvements and performance updates.'
        : notes;
    final sizeLabel = apkSizeBytes > 0
        ? '${(apkSizeBytes / (1024 * 1024)).toStringAsFixed(1)} MB'
        : 'Size provided by GitHub';

    // Start the download as soon as the update notice is shown. LATER only
    // dismisses the notice; Android's DownloadManager continues in background.
    unawaited(_download(url, version));

    showDialog<void>(
      context: context,
      barrierDismissible: true,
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
              Text('APK size: $sizeLabel',
                  style: const TextStyle(color: Colors.white70)),
              const SizedBox(height: 12),
              const Text('WHAT IS NEW',
                  style: TextStyle(fontWeight: FontWeight.bold)),
              const SizedBox(height: 6),
              Text(details),
              const SizedBox(height: 12),
              const Text(
                'The update is downloading automatically in the background. '
                'You can press LATER or close this message; the download will continue. '
                'Android may still request confirmation if this device does not allow unattended app updates.',
              ),
            ],
          ),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('LATER'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogVisible = false);
  }

  Future<void> _download(String url, String version) async {
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_update_version', version);
    await prefs.setString('pending_update_state', 'starting');

    try {
      final id = await _native.invokeMethod<int>('downloadApk', {
        'url': url,
        'version': version,
      });
      if (id == null) throw Exception('Download was not queued');
      await prefs.setInt('pending_update_download_id', id);
      await prefs.setString('pending_update_state', 'downloading');
    } catch (_) {
      _promptedVersion = null;
      await prefs.setString('pending_update_state', 'download_failed');
      _showMessage(
        'Update download failed',
        'ETUZA could not start the automatic download. Open Profile and check for the update again.',
      );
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
