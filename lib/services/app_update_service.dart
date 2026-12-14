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

  Future<bool>? _checkFuture;
  bool _dialogVisible = false;
  bool _progressVisible = false;
  bool _updating = false;
  bool _updateRequired = false;
  String? _requiredVersion;

  bool get isUpdateRequired => _updateRequired;


  void start() {
    WidgetsBinding.instance.addObserver(this);
    unawaited(check(silent: true).then<void>((_) {}));
  }

  void dispose() {
    WidgetsBinding.instance.removeObserver(this);
    if (identical(instance, this)) instance = null;
  }

  @override
  void didChangeAppLifecycleState(AppLifecycleState state) {
    if (state == AppLifecycleState.resumed) unawaited(check(silent: true).then<void>((_) {}));
  }

  Future<bool> check({bool silent = false}) {
    final active = _checkFuture;
    if (active != null) return active;

    final next = _checkInternal(silent: silent);
    _checkFuture = next;
    return next.whenComplete(() {
      if (identical(_checkFuture, next)) _checkFuture = null;
    });
  }

  /// VPN connection must pass this check before the native VPN service starts.
  Future<bool> ensureLatestBeforeVpn() => check(silent: false);

  Future<bool> _checkInternal({required bool silent}) async {
    if (_updating) return false;
    try {
      final packageInfo = await PackageInfo.fromPlatform();
      final current = packageInfo.version;
      final currentBuild = int.tryParse(packageInfo.buildNumber) ?? 0;
      final prefs = await SharedPreferences.getInstance();

      final cachedRequired = prefs.getString('required_update_version');
      if (cachedRequired != null && _compare(current, cachedRequired) < 0) {
        _updateRequired = true;
        _requiredVersion = cachedRequired;
      } else {
        _updateRequired = false;
        _requiredVersion = null;
        await prefs.remove('required_update_version');
      }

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
        await prefs.remove('required_update_version');
        _updateRequired = false;
        _requiredVersion = null;
        try {
          await _native.invokeMethod<void>('clearUpdateState');
        } catch (_) {}
      } else if (pendingVersion != null) {
        _updateRequired = true;
        _requiredVersion = pendingVersion;
        await prefs.setString('required_update_version', pendingVersion);
      }

      final response = await http.get(
        Uri.parse(_releaseApi),
        headers: const {'Accept': 'application/vnd.github+json'},
      ).timeout(const Duration(seconds: 20));

      if (response.statusCode != 200) {
        if (_updateRequired) {
          if (!silent) {
            _showMessage(
              'MANDATORY UPDATE REQUIRED',
              'Version v${_requiredVersion ?? pendingVersion ?? "new"} must be installed before using VPN. Connect to the internet and retry the update check.',
            );
          }
          return false;
        }
        if (!silent) {
          _showMessage('Update check failed',
              'GitHub could not be reached. Please try again later.');
        }
        return true;
      }

      final release = jsonDecode(response.body) as Map<String, dynamic>;
      final tag = (release['tag_name'] ?? '').toString();
      final latest = tag.startsWith('v') ? tag.substring(1) : tag;
      if (latest.isEmpty) return !_updateRequired;

      if (_compare(latest, current) <= 0) {
        _updateRequired = false;
        _requiredVersion = null;
        await prefs.remove('required_update_version');
        if (!silent) {
          _showMessage('ETUZA TUNNEL PLUS is up to date',
              'You are using the latest version v$current.');
        }
        return true;
      }

      _updateRequired = true;
      _requiredVersion = latest;
      await prefs.setString('required_update_version', latest);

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
      if (nativeVersion == latest && activeStates.contains(state)) {
        if (!silent) {
          final stage = nativeState?['stage']?.toString();
          _showMessage(
            'MANDATORY UPDATE IN PROGRESS',
            stage == null || stage.isEmpty
                ? 'Finish installing version v$latest before connecting the VPN.'
                : '$stage. Finish installing version v$latest before connecting the VPN.',
          );
        }
        return false;
      }

      final assets = (release['assets'] as List<dynamic>? ?? const [])
          .whereType<Map<String, dynamic>>()
          .toList();

      final apkAsset = _findAsset(assets, 'ETUZA-TUNNEL-PLUS-v$latest.apk');
      final apkUrl = apkAsset?['browser_download_url']?.toString();
      if (apkUrl == null || !apkUrl.startsWith('https://github.com/')) {
        _showMessage(
          'MANDATORY UPDATE BLOCKED',
          'Version v$latest is published, but its trusted GitHub APK asset is missing. VPN remains locked until the update can be installed.',
        );
        return false;
      }
      final apkSize = (apkAsset?['size'] as num?)?.toInt() ?? 0;

      Map<String, dynamic>? delta;
      var patchSize = 0;
      final manifestAsset =
          _findAsset(assets, 'ETUZA-UPDATE-MANIFEST-v$latest.json');
      final manifestUrl = manifestAsset?['browser_download_url']?.toString();
      if (manifestUrl != null && manifestUrl.startsWith('https://github.com/')) {
        try {
          final manifestResponse =
              await http.get(Uri.parse(manifestUrl)).timeout(
                    const Duration(seconds: 20),
                  );
          if (manifestResponse.statusCode == 200) {
            final manifest =
                jsonDecode(manifestResponse.body) as Map<String, dynamic>;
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

      if (!_dialogVisible) {
        _showUpdateDialog(
          latest,
          apkUrl,
          notes,
          apkSizeBytes: apkSize,
          delta: delta,
          patchSizeBytes: patchSize,
          mandatory: true,
        );
      }
      return false;
    } catch (error) {
      if (_updateRequired) {
        if (!silent) {
          _showMessage(
            'MANDATORY UPDATE REQUIRED',
            'Version v${_requiredVersion ?? "new"} must be installed before using VPN. Update check failed: $error',
          );
        }
        return false;
      }
      if (!silent) {
        _showMessage('Update check failed',
            'Please check your internet connection and try again.');
      }
      // Do not block a device when no update has been confirmed available.
      return true;
    }
  }

  Map<String, dynamic>? _findAsset(
    List<Map<String, dynamic>> assets,
    String name,
  ) {
    for (final asset in assets) {
      if ((asset['name'] ?? '').toString().toLowerCase() ==
          name.toLowerCase()) {
        return asset;
      }
    }
    return null;
  }

  bool _isSha256(String value) =>
      RegExp(r'^[0-9a-fA-F]{64}$').hasMatch(value);

  Future<Map<String, dynamic>?> _readNativeUpdateState() async {
    try {
      return await _native.invokeMapMethod<String, dynamic>(
          'getUpdateDownloadState');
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
    required bool mandatory,
  }) {
    final context = navigatorKey.currentState?.overlay?.context;
    if (context == null || _dialogVisible) return;
    _dialogVisible = true;

    final details = notes.isEmpty
        ? 'Bug fixes, stability improvements and performance updates.'
        : notes;
    final sizeLabel = delta != null && patchSizeBytes > 0
        ? 'Smart patch: ' +
            (patchSizeBytes / (1024 * 1024)).toStringAsFixed(1) +
            ' MB'
        : 'Full APK: ' +
            (apkSizeBytes / (1024 * 1024)).toStringAsFixed(1) +
            ' MB';

    showDialog<void>(
      context: context,
      barrierDismissible: !mandatory,
      builder: (dialogContext) => PopScope(
        canPop: !mandatory,
        child: AlertDialog(
          title: Text(mandatory
              ? 'MANDATORY ETUZA UPDATE'
              : 'ETUZA TUNNEL PLUS UPDATE'),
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
                      ? 'Update is required. Press UPDATE NOW to download the changed parts, rebuild and verify the signed APK, then open Android installation. If the patch does not match this phone, ETUZA will use the full APK instead.'
                      : 'Update is required. Press UPDATE NOW to download and install the full APK for this version.',
                ),
                const SizedBox(height: 8),
                const Text(
                  'VPN will remain locked until this update is installed. Android may ask for permission or one confirmation to finish installing.',
                  style: TextStyle(color: Colors.white60, fontSize: 12),
                ),
              ],
            ),
          ),
          actions: [
            if (!mandatory)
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
    _updateRequired = true;
    _requiredVersion = version;
    final context = navigatorKey.currentState?.overlay?.context;
    final prefs = await SharedPreferences.getInstance();
    await prefs.setString('pending_update_version', version);
    await prefs.setString('pending_update_state', 'starting');
    await prefs.setString('required_update_version', version);

    var progress = 0;
    var stage = delta != null ? 'Starting patch update...' : 'Downloading full APK...';
    var showingPatchProgress = delta != null;
    StateSetter? updateDialogState;
    Timer? progressPoller;
    var pollingBusy = false;

    if (context != null) {
      _progressVisible = true;
      showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: StatefulBuilder(
            builder: (dialogContext, setState) {
              updateDialogState = setState;
              return AlertDialog(
                title: Text('ETUZA UPDATE v$version'),
                content: Column(
                  mainAxisSize: MainAxisSize.min,
                  crossAxisAlignment: CrossAxisAlignment.stretch,
                  children: [
                    Text(stage, textAlign: TextAlign.center),
                    const SizedBox(height: 14),
                    LinearProgressIndicator(
                      value: showingPatchProgress ? progress / 100 : null,
                    ),
                    const SizedBox(height: 8),
                    if (showingPatchProgress)
                      Text('$progress%',
                          textAlign: TextAlign.center,
                          style: const TextStyle(fontWeight: FontWeight.bold)),
                    const SizedBox(height: 6),
                    const Text(
                      'Do not close ETUZA while the patch is being prepared. Android may request a final install confirmation.',
                      textAlign: TextAlign.center,
                      style: TextStyle(fontSize: 12, color: Colors.white60),
                    ),
                  ],
                ),
              );
            },
          ),
        ),
      ).whenComplete(() {
        _progressVisible = false;
        progressPoller?.cancel();
      });

      if (delta != null) {
        progressPoller = Timer.periodic(const Duration(milliseconds: 250), (_) async {
          if (pollingBusy) return;
          pollingBusy = true;
          try {
            final nativeState = await _readNativeUpdateState();
            if (nativeState == null) return;
            final nextProgress = (nativeState['progress'] as num?)?.toInt();
            final nextStage = nativeState['stage']?.toString() ?? '';
            if (nextProgress != null || nextStage.isNotEmpty) {
              updateDialogState?.call(() {
                if (nextProgress != null) {
                  progress = nextProgress.clamp(0, 100).toInt();
                }
                if (nextStage.isNotEmpty) stage = nextStage;
              });
            }
          } finally {
            pollingBusy = false;
          }
        });
      }
    }

    var message = '';
    try {
      if (delta != null) {
        try {
          await prefs.setString('pending_update_state', 'applying_patch');
          final started =
              await _native.invokeMethod<bool>('applyDeltaUpdate', {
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
          message =
              'The smart patch has been applied and the complete APK has been handed to Android. Confirm installation if Android asks.';
        } catch (_) {
          showingPatchProgress = false;
          updateDialogState?.call(() {
            progress = 0;
            stage = 'Patch unavailable. Downloading the full APK...';
          });
          await prefs.setString('pending_update_state', 'full_fallback');
          await _native.invokeMethod<int>('downloadApk', {
            'url': fullApkUrl,
            'version': version,
          });
          message =
              'The patch could not be used on this phone. ETUZA has started downloading the full APK instead.';
        }
      } else {
        await _native.invokeMethod<int>('downloadApk', {
          'url': fullApkUrl,
          'version': version,
        });
        message =
            'The full APK is downloading. Android will continue the installation process after the download finishes.';
      }
      await prefs.setString('pending_update_state', 'installing');
    } catch (error) {
      await prefs.setString('pending_update_state', 'download_failed');
      message =
          'The mandatory update could not be started. Please check your internet connection and retry. $error';
    } finally {
      progressPoller?.cancel();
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
