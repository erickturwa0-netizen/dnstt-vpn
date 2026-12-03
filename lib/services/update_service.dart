import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:http/http.dart' as http;

class EtuzaUpdateService {
  static const _channel = MethodChannel('com.dnstt.vpn/engine');
  static const _releaseApi = 'https://api.github.com/repos/erickturwa0-netizen/dnstt-vpn/releases/latest';
  static Future<Map<String, dynamic>?> latestRelease() async {
    final response = await http.get(Uri.parse(_releaseApi), headers: const {'Accept': 'application/vnd.github+json'});
    if (response.statusCode != 200) throw Exception('Could not check updates (' + response.statusCode.toString() + ')');
    final release = jsonDecode(response.body) as Map<String, dynamic>;
    final assets = (release['assets'] as List? ?? const []).cast<Map<String, dynamic>>();
    Map<String, dynamic>? apk;
    for (final asset in assets) { if ((asset['name'] as String? ?? '').toLowerCase().endsWith('.apk')) { apk = asset; break; } }
    if (apk == null) return null;
    final version = (release['tag_name'] as String? ?? '').replaceFirst(RegExp(r'^v'), '');
    final current = await _channel.invokeMapMethod<String, dynamic>('get_app_version') ?? {};
    final installed = current['versionName']?.toString() ?? '0.0.0';
    if (_compareVersions(version, installed) <= 0) return null;
    return {'version': version, 'name': release['name']?.toString() ?? 'ETUZA TUNNEL PLUS ' + version, 'notes': (release['body']?.toString().trim().isNotEmpty == true) ? release['body'].toString().trim() : 'Performance and stability improvements.', 'url': apk['browser_download_url']?.toString() ?? '', 'size': apk['size'] as int? ?? 0, 'htmlUrl': release['html_url']?.toString() ?? ''};
  }
  static int _compareVersions(String a, String b) {
    final aa = a.split('.').map((x) => int.tryParse(x.replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0).toList();
    final bb = b.split('.').map((x) => int.tryParse(x.replaceAll(RegExp(r'[^0-9].*'), '')) ?? 0).toList();
    for (var i = 0; i < 3; i++) { final av = i < aa.length ? aa[i] : 0; final bv = i < bb.length ? bb[i] : 0; if (av != bv) return av.compareTo(bv); }
    return 0;
  }
  static Future<void> checkAndPrompt(BuildContext context, {bool force = false}) async {
    try {
      final release = await latestRelease();
      if (!context.mounted) return;
      if (release == null) { if (force) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('You are using the latest version.'))); return; }
      await showDialog<void>(context: context, barrierDismissible: true, builder: (dialogContext) => AlertDialog(
        title: Text('New update available · v' + release['version'].toString()),
        content: SingleChildScrollView(child: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
          const Text('What’s new', style: TextStyle(fontWeight: FontWeight.bold)), const SizedBox(height: 8), Text(release['notes'].toString()),
          const SizedBox(height: 12), Text('APK size: ' + ((release['size'] as int) / (1024 * 1024)).toStringAsFixed(1) + ' MB'), const SizedBox(height: 8),
          const Text('The download continues in Android’s background download service, even if you close ETUZA. If internet drops, Android can resume it when the connection returns.'),
        ])),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('Later')),
          FilledButton.icon(icon: const Icon(Icons.download), label: const Text('Install Update'), onPressed: () async {
            try { await _channel.invokeMethod<int>('download_update', {'url': release['url']}); if (dialogContext.mounted) Navigator.pop(dialogContext); if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Update download started. Check Android notifications when it finishes.'))); }
            on PlatformException catch (e) { if (dialogContext.mounted) Navigator.pop(dialogContext); if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not start update: ' + (e.message ?? e.code)))); }
          }),
        ],
      ));
    } catch (e) { if (force && context.mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Update check failed: ' + e.toString()))); }
  }
}
class EtuzaUpdateGate extends StatefulWidget { final Widget child; const EtuzaUpdateGate({super.key, required this.child}); @override State<EtuzaUpdateGate> createState() => _EtuzaUpdateGateState(); }
class _EtuzaUpdateGateState extends State<EtuzaUpdateGate> {
  @override void initState() { super.initState(); WidgetsBinding.instance.addPostFrameCallback((_) { Future<void>.delayed(const Duration(seconds: 2), () { if (mounted) EtuzaUpdateService.checkAndPrompt(context); }); }); }
  @override Widget build(BuildContext context) => widget.child;
}