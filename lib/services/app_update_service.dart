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
      final response = await http.get(
        Uri.parse(_releaseApi),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 15));
      if (response.statusCode != 200) {
        if (!silent) _showMessage('Update check failed',
            'GitHub could not be reached. Please try again later.');
        return;
      }
      final release = jsonDecode(response.body) as Map<String, dynamic>;
      final tag = (release['tag_name'] ?? '').toString();
      final latest = tag.startsWith('v') ? tag.substring(1) : tag;
      final packageInfo = await PackageInfo.fromPlatform();
      final current = packageInfo.version;
      if (_compare(latest, current) <= 0) {
        if (!silent) _showMessage('ETUZA TUNNEL PLUS is up to date',
            'You are using version v$current.');
        return;
      }
      final assets = (release['assets'] as List<dynamic>? ?? []);
      String? url;
      for (final item in assets) {
        final asset = item as Map<String, dynamic>;
        if ((asset['name'] ?? '').toString().toLowerCase().endsWith('.apk')) {
          url = asset['browser_download_url']?.toString();
          break;
        }
      }
      if (url == null || url.isEmpty) {
        if (!silent) _showMessage('Update found',
            'Version v$latest is published, but its APK is missing. Open GitHub Releases to check.');
        return;
      }
      final notes = (release['body'] ?? '').toString().trim();
      final prefs = await SharedPreferences.getInstance();
      if (prefs.getString('last_update_notice') != latest) {
        await NotificationService.showUpdateAvailable(latest);
        await prefs.setString('last_update_notice', latest);
      }
      if (_promptedVersion != latest && !_dialogVisible) {
        _promptedVersion = latest;
        _showUpdateDialog(latest, url, notes);
      }
    } catch (_) {
      if (!silent) _showMessage('Update check failed',
          'Please check your internet connection and try again.');
    } finally {
      _checking = false;
    }
  }

  void _showUpdateDialog(String version, String url, String notes) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null || _dialogVisible) return;
    _dialogVisible = true;
    final details = notes.isEmpty ? 'Bug fixes and performance improvements.' : notes;
    showDialog<void>(
      context: context,
      barrierDismissible: true,
      builder: (dialogContext) => AlertDialog(
        title: const Text('ETUZA TUNNEL PLUS UPDATE'),
        content: SingleChildScrollView(child: Column(
          mainAxisSize: MainAxisSize.min,
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Text('New version: v$version', style: const TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 12),
            const Text('WHAT IS NEW', style: TextStyle(fontWeight: FontWeight.bold)),
            const SizedBox(height: 6),
            Text(details),
            const SizedBox(height: 12),
            const Text('Download and install this update now?'),
          ],
        )),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('LATER')),
          FilledButton(
            onPressed: () async {
              Navigator.pop(dialogContext);
              await _download(url, version);
            },
            child: const Text('DOWNLOAD UPDATE'),
          ),
        ],
      ),
    ).whenComplete(() => _dialogVisible = false);
  }

  Future<void> _download(String url, String version) async {
    try {
      final id = await _native.invokeMethod<int>('downloadApk', {
        'url': url,
        'version': version,
      });
      if (id == null) throw Exception('Download was not queued');
      _showMessage('Downloading update',
          'Version $version is downloading in the background. You can close ETUZA.');
    } catch (_) {
      _showMessage('Download failed',
          'Could not start the background download. Please try again.');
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
        actions: [TextButton(onPressed: () => Navigator.pop(c), child: const Text('OK'))],
      ),
    );
  }

  int _compare(String a, String b) {
    final x = a.split(RegExp(r'[.+-]'));
    final y = b.split(RegExp(r'[.+-]'));
    for (var i = 0; i < (x.length > y.length ? x.length : y.length); i++) {
      final p = i < x.length ? int.tryParse(x[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0 : 0;
      final q = i < y.length ? int.tryParse(y[i].replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0 : 0;
      if (p != q) return p.compareTo(q);
    }
    return 0;
  }
}
