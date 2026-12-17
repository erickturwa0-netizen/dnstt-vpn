import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import '../providers/settings_provider.dart';
import '../providers/server_provider.dart';
import '../providers/vpn_provider.dart';
import '../services/app_update_service.dart';

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  static const int _sharePort = 8080;
  static const MethodChannel _shareChannel = MethodChannel('com.dnstt.vpn/share');

  bool _proxyRunning = false;
  bool _proxyBusy = false;
  List<Map<String, String>> _proxyAddresses = const [];

  @override
  void initState() {
    super.initState();
    _refreshProxyInfo();
  }

  String _connectionStatusLabel(VpnStatus status) {
    switch (status) {
      case VpnStatus.connected: return 'Connected';
      case VpnStatus.connecting: return 'Connecting';
      case VpnStatus.degraded: return 'Verifying connection';
      case VpnStatus.disconnecting: return 'Disconnecting';
      case VpnStatus.disconnected: return 'Disconnected';
    }
  }

  String _formatDuration(Duration duration) {
    final hours = duration.inHours.toString().padLeft(2, '0');
    final minutes = (duration.inMinutes % 60).toString().padLeft(2, '0');
    final seconds = (duration.inSeconds % 60).toString().padLeft(2, '0');
    return '$hours:$minutes:$seconds';
  }

  Future<void> _refreshProxyInfo() async {
    try {
      final result = await _shareChannel.invokeMapMethod<String, dynamic>('getProxySharingInfo');
      if (!mounted || result == null) return;
      final raw = result['addresses'] as List<dynamic>? ?? const [];
      setState(() {
        _proxyRunning = result['running'] == true;
        _proxyAddresses = raw.map((entry) {
          final item = Map<String, dynamic>.from(entry as Map);
          return {
            'interface': (item['interface'] ?? 'network').toString(),
            'address': (item['address'] ?? '').toString(),
          };
        }).where((item) => item['address']!.isNotEmpty).toList();
      });
    } catch (_) {
      if (mounted) {
        setState(() {
          _proxyRunning = false;
          _proxyAddresses = const [];
        });
      }
    }
  }

  Future<void> _setProxySharing(bool enabled) async {
    if (_proxyBusy) return;
    setState(() => _proxyBusy = true);
    try {
      final result = enabled
          ? await _shareChannel.invokeMapMethod<String, dynamic>(
              'startProxySharing',
              {'port': _sharePort},
            )
          : await _shareChannel.invokeMapMethod<String, dynamic>('stopProxySharing');
      if (!mounted) return;
      final raw = result?['addresses'] as List<dynamic>? ?? const [];
      setState(() {
        _proxyRunning = result?['running'] == true;
        _proxyAddresses = raw.map((entry) {
          final item = Map<String, dynamic>.from(entry as Map);
          return {
            'interface': (item['interface'] ?? 'network').toString(),
            'address': (item['address'] ?? '').toString(),
          };
        }).where((item) => item['address']!.isNotEmpty).toList();
      });
      if (enabled && !_proxyRunning) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Proxy could not start. Connect VPN first.')),
        );
      } else {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(enabled ? 'VPN proxy sharing is active on port $_sharePort' : 'VPN proxy sharing stopped')),
        );
      }
    } on PlatformException catch (error) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          SnackBar(content: Text(error.message ?? 'Could not change proxy sharing state')),
        );
        await _refreshProxyInfo();
      }
    } catch (_) {
      if (mounted) {
        ScaffoldMessenger.of(context).showSnackBar(
          const SnackBar(content: Text('Could not control the sharing proxy')),
        );
      }
    } finally {
      if (mounted) setState(() => _proxyBusy = false);
    }
  }

  Future<void> _openUrl(String value) async {
    final uri = Uri.parse(value);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw Exception('Could not open $value');
    }
  }

  Future<void> _copyProxyAddresses() async {
    final values = _proxyAddresses
        .map((item) => '${item['address']}:$_sharePort')
        .join('\n');
    if (values.isEmpty) return;
    await Clipboard.setData(ClipboardData(text: values));
    if (mounted) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Proxy addresses copied')),
      );
    }
  }

  Widget _buildProxySharingCard() {
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            const Row(
              children: [
                Icon(Icons.share, color: Color(0xFF35E6A0)),
                SizedBox(width: 9),
                Expanded(
                  child: Text('SHARE VPN INTERNET', style: TextStyle(fontWeight: FontWeight.w800)),
                ),
                Text('HTTP PROXY', style: TextStyle(color: Colors.white54, fontSize: 10)),
              ],
            ),
            const SizedBox(height: 4),
            const Text(
              'Share the connected ETUZA VPN with devices connected through Wi-Fi hotspot or USB tethering.',
              style: TextStyle(color: Colors.white60, fontSize: 12, height: 1.35),
            ),
            const SizedBox(height: 8),
            SwitchListTile.adaptive(
              contentPadding: EdgeInsets.zero,
              value: _proxyRunning,
              onChanged: _proxyBusy ? null : _setProxySharing,
              title: const Text('Enable Proxy Sharing', style: TextStyle(fontWeight: FontWeight.w700)),
              subtitle: Text(_proxyBusy
                  ? 'Starting or stopping proxy...'
                  : _proxyRunning
                      ? 'ACTIVE • Port $_sharePort'
                      : 'OFF • Connect VPN before enabling'),
            ),
            Container(
              width: double.infinity,
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(
                color: const Color(0xFF0D1D17),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: const Color(0xFF1E4532)),
              ),
              child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('PROXY PORT', style: TextStyle(color: Colors.white54, fontSize: 10, letterSpacing: .7)),
                const SizedBox(height: 3),
                const SelectableText(
                  '$_sharePort',
                  style: TextStyle(color: Color(0xFF35E6A0), fontSize: 23, fontWeight: FontWeight.w800),
                ),
                const SizedBox(height: 8),
                const Text('PHONE IP ADDRESSES', style: TextStyle(color: Colors.white54, fontSize: 10, letterSpacing: .7)),
                const SizedBox(height: 5),
                if (_proxyAddresses.isEmpty)
                  const Text('No private network IP found yet. Turn on hotspot or USB tethering, then refresh.',
                    style: TextStyle(color: Colors.white60, fontSize: 11))
                else
                  ..._proxyAddresses.map((item) => Padding(
                    padding: const EdgeInsets.symmetric(vertical: 3),
                    child: SelectableText(
                      '${item['interface']!.toUpperCase()}  ${item['address']}:$_sharePort',
                      style: const TextStyle(color: Colors.white, fontSize: 12, fontFamily: 'monospace'),
                    ),
                  )),
                Align(
                  alignment: Alignment.centerRight,
                  child: Wrap(spacing: 4, children: [
                    TextButton.icon(
                      onPressed: _refreshProxyInfo,
                      icon: const Icon(Icons.refresh, size: 16),
                      label: const Text('Refresh IPs'),
                    ),
                    TextButton.icon(
                      onPressed: _proxyAddresses.isEmpty ? null : _copyProxyAddresses,
                      icon: const Icon(Icons.copy, size: 16),
                      label: const Text('Copy'),
                    ),
                  ]),
                ),
              ]),
            ),
            const SizedBox(height: 10),
            const Text(
              'Wi-Fi / Hotspot: on the connected device, open that Wi-Fi network settings, choose Manual Proxy, then enter the phone IP above and port 8080.',
              style: TextStyle(fontSize: 11, height: 1.4),
            ),
            const SizedBox(height: 6),
            const Text(
              'USB tethering: on the connected computer, set its system HTTP proxy to the phone IP shown above and port 8080. USB tethering does not configure the proxy automatically.',
              style: TextStyle(fontSize: 11, color: Colors.white70, height: 1.4),
            ),
            const SizedBox(height: 6),
            const Text(
              'Note: HTTP proxy carries TCP/HTTPS only; UDP/QUIC apps may not work. It has no extra password, so use a trusted, password-protected hotspot or LAN.',
              style: TextStyle(fontSize: 10, color: Colors.white54, height: 1.35),
            ),
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final vpn = context.watch<VpnProvider>();
    return Scaffold(
      appBar: AppBar(title: const Text('Profile')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Center(
            child: ClipRRect(
              borderRadius: BorderRadius.circular(22),
              child: Image.asset('assets/etuza_tunnel_plus_logo.png', width: 112, height: 112, fit: BoxFit.cover),
            ),
          ),
          const SizedBox(height: 8),
          const Text('ETUZA TUNNEL PLUS', textAlign: TextAlign.center, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 5),
          FutureBuilder<PackageInfo>(
            future: PackageInfo.fromPlatform(),
            builder: (context, snapshot) => Text(
              snapshot.hasData ? 'App Version: v${snapshot.data!.version}' : 'App Version: ...',
              textAlign: TextAlign.center,
              style: const TextStyle(color: Colors.white60, fontSize: 12, fontWeight: FontWeight.w600),
            ),
          ),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Connection Stats', style: TextStyle(fontWeight: FontWeight.w700)),
                  Text('Connection Status: ${_connectionStatusLabel(vpn.status)}'),
                  Text('Total Data: ${(vpn.totalDownloadMb + vpn.totalUploadMb).toStringAsFixed(2)} MB'),
                  Text('Time: ${_formatDuration(vpn.connectionTime)}'),
                  Text('Last Server: ${vpn.lastServerIp ?? "—"}'),
                ],
              ),
            ),
          ),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: [
                const Text('APP UPDATES', style: TextStyle(fontWeight: FontWeight.w800)),
                const SizedBox(height: 8),
                FilledButton.icon(
                  onPressed: () => AppUpdateService.instance?.check(silent: false),
                  icon: const Icon(Icons.system_update_alt),
                  label: const Text('Check New Version'),
                ),
                OutlinedButton.icon(
                  onPressed: () async {
                    try {
                      await _openUrl('https://github.com/erickturwa0-netizen/dnstt-vpn/releases');
                    } catch (_) {
                      if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Could not open GitHub Releases')),
                      );
                    }
                  },
                  icon: const Icon(Icons.open_in_new),
                  label: const Text('Check Our Releases'),
                ),
              ]),
            ),
          ),
          _buildProxySharingCard(),
          SwitchListTile(title: const Text('Kill Switch'), value: settings.killSwitch, onChanged: settings.setKillSwitch),
          SwitchListTile(title: const Text('Auto-Connect'), value: settings.autoConnect, onChanged: settings.setAutoConnect),
          SwitchListTile(title: const Text('Notifications'), value: settings.notificationsEnabled, onChanged: settings.setNotifications),
          OutlinedButton(
            onPressed: () async {
              await context.read<ServerProvider>().clearAllCustom();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Custom configs cleared')));
              }
            },
            child: const Text('Clear All Custom Configs'),
          ),
          const SizedBox(height: 24),
          const Text('Made for ETUZA TUNNEL PLUS', textAlign: TextAlign.center, style: TextStyle(color: Colors.white38)),
        ],
      ),
    );
  }
}
