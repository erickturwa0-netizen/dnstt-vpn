import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/settings_provider.dart';
import '../providers/server_provider.dart';
import '../providers/stats_provider.dart';
import '../providers/vpn_provider.dart';
import '../utils/hardware_id.dart';

class ProfileScreen extends StatefulWidget {
  const ProfileScreen({super.key});

  @override
  State<ProfileScreen> createState() => _ProfileScreenState();
}

class _ProfileScreenState extends State<ProfileScreen> {
  static const MethodChannel _shareChannel = MethodChannel('com.dnstt.vpn/share');
  final TextEditingController _proxyPortController = TextEditingController(text: '8080');
  Map<String, dynamic> _shareInfo = <String, dynamic>{};
  bool _shareEnabled = false;
  bool _shareBusy = false;
  VpnProvider? _vpnProvider;

  @override
  void initState() {
    super.initState();
    _loadShareInfo();
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    final provider = context.read<VpnProvider>();
    if (_vpnProvider != provider) {
      _vpnProvider?.removeListener(_onVpnStatusChanged);
      _vpnProvider = provider;
      _vpnProvider?.addListener(_onVpnStatusChanged);
    }
  }

  void _onVpnStatusChanged() {
    if (!mounted || context.read<VpnProvider>().isConnected || !_shareEnabled) return;
    _refreshShareInfo();
  }

  Future<void> _loadShareInfo() async {
    try {
      final prefs = await SharedPreferences.getInstance();
      _proxyPortController.text = (prefs.getInt('lan_share_proxy_port') ?? 8080).toString();
      await _refreshShareInfo();
    } catch (_) {}
  }

  Future<void> _refreshShareInfo() async {
    try {
      final info = await _shareChannel.invokeMapMethod<String, dynamic>('info');
      if (!mounted || info == null) return;
      setState(() {
        _shareInfo = info;
        _shareEnabled = info['running'] == true;
      });
    } on PlatformException catch (_) {
      if (mounted) setState(() => _shareEnabled = false);
    }
  }

  Future<void> _setShareEnabled(bool enabled) async {
    if (_shareBusy) return;
    final vpn = context.read<VpnProvider>();
    if (enabled && !vpn.isConnected) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Connect ETUZA VPN first, then enable Share Internet.')),
      );
      return;
    }
    final port = int.tryParse(_proxyPortController.text.trim());
    if (enabled && (port == null || port < 1024 || port > 65535)) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Proxy port must be between 1024 and 65535.')),
      );
      return;
    }
    setState(() => _shareBusy = true);
    try {
      final Map<String, dynamic>? info;
      if (enabled) {
        info = await _shareChannel.invokeMapMethod<String, dynamic>(
          'start',
          <String, dynamic>{'port': port},
        );
        final prefs = await SharedPreferences.getInstance();
        await prefs.setInt('lan_share_proxy_port', port!);
      } else {
        info = await _shareChannel.invokeMapMethod<String, dynamic>('stop');
      }
      if (!mounted) return;
      setState(() {
        _shareInfo = info ?? <String, dynamic>{};
        _shareEnabled = info?['running'] == true;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(_shareEnabled
            ? 'VPN sharing is ON · HTTP proxy port $port'
            : 'VPN sharing is OFF')),
      );
    } on PlatformException catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(e.message ?? 'Could not change proxy sharing state')),
      );
      await _refreshShareInfo();
    } finally {
      if (mounted) setState(() => _shareBusy = false);
    }
  }

  List<Map<String, String>> get _addresses {
    final raw = _shareInfo['addresses'];
    if (raw is! List) return const <Map<String, String>>[];
    return raw.whereType<Map>().map((item) => <String, String>{
      'interface': (item['interface'] ?? 'network').toString(),
      'ip': (item['ip'] ?? '').toString(),
    }).where((item) => item['ip']!.isNotEmpty).toList();
  }

  @override
  void dispose() {
    _vpnProvider?.removeListener(_onVpnStatusChanged);
    _proxyPortController.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final stats = context.watch<StatsProvider>();
    final vpn = context.watch<VpnProvider>();
    final proxyPort = int.tryParse(_proxyPortController.text.trim()) ?? 8080;

    return Scaffold(
      appBar: AppBar(title: const Text('Profile')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const CircleAvatar(radius: 40, child: Icon(Icons.person, size: 48)),
          const SizedBox(height: 8),
          const Text('ETUZA TUNNEL PLUS', textAlign: TextAlign.center, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
          const SizedBox(height: 16),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('Connection Stats', style: TextStyle(fontWeight: FontWeight.w700)),
                  Text('Total Data: ${(stats.totalDownloadMb + stats.totalUploadMb).toStringAsFixed(1)} MB'),
                  Text('Time: ${stats.totalTimeFormatted}'),
                  Text('Last Server: ${stats.lastServerName ?? "—"}'),
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          Card(
            clipBehavior: Clip.antiAlias,
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.wifi_tethering, color: Color(0xFF00C853), size: 26),
                      const SizedBox(width: 10),
                      const Expanded(
                        child: Column(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            Text('SHARE VPN INTERNET', style: TextStyle(fontWeight: FontWeight.w800, fontSize: 15)),
                            SizedBox(height: 3),
                            Text('Share your active VPN tunnel with a PC or another phone', style: TextStyle(fontSize: 11)),
                          ],
                        ),
                      ),
                      IconButton(
                        tooltip: 'Refresh network IP addresses',
                        onPressed: _shareBusy ? null : _refreshShareInfo,
                        icon: const Icon(Icons.refresh),
                      ),
                    ],
                  ),
                  const Divider(height: 24),
                  SwitchListTile(
                    contentPadding: EdgeInsets.zero,
                    title: const Text('Enable HTTP Proxy'),
                    subtitle: Text(!vpn.isConnected
                        ? 'Connect VPN first'
                        : _shareEnabled ? 'Proxy is running through the VPN tunnel' : 'Proxy is stopped'),
                    value: _shareEnabled && vpn.isConnected,
                    onChanged: _shareBusy || !vpn.isConnected ? null : _setShareEnabled,
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: _proxyPortController,
                    enabled: !_shareEnabled && !_shareBusy,
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Proxy Port',
                      hintText: '8080',
                      prefixIcon: Icon(Icons.settings_ethernet),
                      border: OutlineInputBorder(),
                      helperText: 'HTTP proxy · default port 8080 · range 1024–65535',
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 12),
                  if (_shareEnabled) ...[
                    const Text('PROXY ADDRESS', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1)),
                    const SizedBox(height: 7),
                    if (_addresses.isEmpty)
                      const Text('No hotspot/USB network IP found. Turn on Hotspot or USB tethering, then tap refresh.', style: TextStyle(fontSize: 12))
                    else
                      ..._addresses.map((entry) {
                        final address = '${entry['ip']}:$proxyPort';
                        return ListTile(
                          dense: true,
                          contentPadding: EdgeInsets.zero,
                          leading: const Icon(Icons.lan_outlined),
                          title: SelectableText(address, style: const TextStyle(fontWeight: FontWeight.w700)),
                          subtitle: Text('Interface: ${entry['interface']}'),
                          trailing: IconButton(
                            tooltip: 'Copy proxy address',
                            icon: const Icon(Icons.copy),
                            onPressed: () {
                              Clipboard.setData(ClipboardData(text: address));
                              ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Proxy address copied')));
                            },
                          ),
                        );
                      }),
                  ],
                  const SizedBox(height: 8),
                  const Text('HOW TO CONNECT A DEVICE', style: TextStyle(fontSize: 11, fontWeight: FontWeight.bold, letterSpacing: 1)),
                  const SizedBox(height: 8),
                  const Text('1. Connect this phone to the VPN and turn ON the proxy above.\n2. Turn on this phone’s Hotspot, or connect the PC using USB tethering.\n3. On the other device, open its network proxy settings and choose Manual / HTTP proxy.\n4. Enter the IP address shown above and the proxy port.', style: TextStyle(fontSize: 12, height: 1.55)),
                  const SizedBox(height: 8),
                  const Text('Windows PC: Settings → Network & Internet → Proxy → Manual proxy setup. Android: Wi‑Fi network → Edit → Advanced options → Proxy → Manual.', style: TextStyle(fontSize: 11, height: 1.45, color: Colors.grey)),
                  const SizedBox(height: 8),
                  const Text('This shares HTTP and HTTPS (CONNECT) traffic through the VPN. Apps that ignore the device proxy, UDP traffic, and some games may not use this proxy. The proxy accepts private/local-network devices only.', style: TextStyle(fontSize: 11, height: 1.45, color: Colors.grey)),
                ],
              ),
            ),
          ),
          const SizedBox(height: 8),
          const Text('DEVICE', style: TextStyle(fontWeight: FontWeight.bold)),
          FutureBuilder<DeviceKeyInfo>(
            future: HardwareId.getCurrentInfo(),
            builder: (context, snapshot) {
              final info = snapshot.data;
              final shortId = info == null
                  ? (snapshot.hasError ? 'Unavailable' : 'Loading…')
                  : info.hardwareId.substring(0, 12).toUpperCase();
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.phonelink_lock),
                title: const Text('HARDWARE ID', style: TextStyle(fontWeight: FontWeight.w700, fontSize: 13)),
                subtitle: Text(shortId, style: const TextStyle(fontSize: 12, letterSpacing: 1.1)),
                trailing: SizedBox(
                  height: 34,
                  child: OutlinedButton.icon(
                    onPressed: info == null ? null : () async {
                      await Clipboard.setData(ClipboardData(text: info.toShareText()));
                      if (!context.mounted) return;
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('Hardware ID copied')),
                      );
                    },
                    icon: const Icon(Icons.copy, size: 14),
                    label: const Text('COPY', style: TextStyle(fontSize: 11)),
                    style: OutlinedButton.styleFrom(
                      padding: const EdgeInsets.symmetric(horizontal: 10),
                      visualDensity: VisualDensity.compact,
                    ),
                  ),
                ),
              );
            },
          ),
          const Divider(),
          SwitchListTile(
            secondary: Icon(settings.darkMode ? Icons.dark_mode : Icons.light_mode),
            title: const Text('Dark Mode'),
            subtitle: Text(settings.darkMode ? 'Dark appearance enabled' : 'Light appearance enabled'),
            value: settings.darkMode,
            onChanged: settings.setDarkMode,
          ),
          const Divider(),
          SwitchListTile(title: const Text('Kill Switch'), value: settings.killSwitch, onChanged: settings.setKillSwitch),
          SwitchListTile(title: const Text('Auto-Connect'), value: settings.autoConnect, onChanged: settings.setAutoConnect),
          SwitchListTile(title: const Text('Notifications'), value: settings.notificationsEnabled, onChanged: settings.setNotifications),
          const SizedBox(height: 24),
          const Text('Made with ETUZA TUNNEL PLUS', textAlign: TextAlign.center, style: TextStyle(color: Colors.white38)),
        ],
      ),
    );
  }
}
