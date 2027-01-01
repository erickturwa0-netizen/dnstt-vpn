import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/settings_provider.dart';
import '../services/vpn_service.dart';
import 'engine_manager_screen.dart';

class SettingsScreen extends StatelessWidget {
  const SettingsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    return Scaffold(
      appBar: AppBar(title: const Text('Settings')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            child: ListTile(
              leading: const Icon(Icons.extension_outlined),
              title: const Text('Engine Manager'),
              subtitle: const Text('Download and manage on-demand tunnel engine modules'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => Navigator.of(context).push(
                MaterialPageRoute<void>(builder: (_) => const EngineManagerScreen()),
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Text('Network · Changes apply on next connection',
              style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('VPN MTU',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 8),
                  DropdownButtonFormField<int>(
                    value: settings.vpnMtu,
                    decoration: const InputDecoration(
                      labelText: 'Packet size',
                      border: OutlineInputBorder(),
                    ),
                    items: const [
                      DropdownMenuItem(value: 1500, child: Text('1500 · Best throughput on clean networks')),
                      DropdownMenuItem(value: 1400, child: Text('1400 · Recommended for most mobile networks')),
                      DropdownMenuItem(value: 1350, child: Text('1350 · Conservative for double-NAT / PPPoE')),
                      DropdownMenuItem(value: 1280, child: Text('1280 · Maximum compatibility')),
                    ],
                    onChanged: (value) {
                      if (value != null) settings.setVpnMtu(value);
                    },
                  ),
                  const SizedBox(height: 8),
                  Text('Current default: 1280. Applied when the VPN reconnects.',
                      style: Theme.of(context).textTheme.bodySmall),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Text('Proxy Settings · Changes apply on next connection',
              style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Text('SOCKS5 Proxy',
                      style: TextStyle(fontSize: 18, fontWeight: FontWeight.w600)),
                  const SizedBox(height: 12),
                  DropdownButtonFormField<String>(
                    value: settings.socksListenAddress,
                    decoration: const InputDecoration(
                      labelText: 'Listen Address',
                      border: OutlineInputBorder(),
                    ),
                    items: const [
                      DropdownMenuItem(
                        value: '127.0.0.1',
                        child: Text('Localhost (127.0.0.1)'),
                      ),
                      DropdownMenuItem(
                        value: '0.0.0.0',
                        child: Text('All interfaces (0.0.0.0)'),
                      ),
                    ],
                    onChanged: (value) {
                      if (value != null) settings.setSocksListenAddress(value);
                    },
                  ),
                  const SizedBox(height: 16),
                  TextFormField(
                    key: ValueKey(settings.socksListenPort),
                    initialValue: settings.socksListenPort.toString(),
                    keyboardType: TextInputType.number,
                    decoration: const InputDecoration(
                      labelText: 'Listen Port',
                      helperText: 'Local SOCKS5 proxy port (default 10880)',
                      border: OutlineInputBorder(),
                    ),
                    onFieldSubmitted: (value) {
                      final port = int.tryParse(value);
                      if (port == null || port < 1024 || port > 65535) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Port must be between 1024 and 65535')),
                        );
                        return;
                      }
                      settings.setSocksListenPort(port);
                    },
                  ),
                  const SizedBox(height: 8),
                  Text('SOCKS5 endpoint: ${settings.socksListenAddress}:${settings.socksListenPort}',
                      style: Theme.of(context).textTheme.bodySmall),
                  const SizedBox(height: 8),
                  Text(
                    'The proxy endpoint is a configuration target. It will only accept connections after a SOCKS5 engine is running.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          const Text('Background performance',
              style: TextStyle(fontWeight: FontWeight.w600)),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(16),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Row(
                    children: [
                      const Icon(Icons.battery_saver_outlined),
                      const SizedBox(width: 10),
                      Expanded(
                        child: Text(
                          'Keep VPN active in the background',
                          style: Theme.of(context).textTheme.titleMedium,
                        ),
                      ),
                    ],
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'Android or the phone manufacturer may limit background activity. '
                    'You do not need to keep Floating Window open while the VPN is running.',
                    style: Theme.of(context).textTheme.bodyMedium,
                  ),
                  const SizedBox(height: 12),
                  SizedBox(
                    width: double.infinity,
                    child: FilledButton.icon(
                      onPressed: () async {
                        final opened = await VpnService().openBatterySettings();
                        if (!context.mounted) return;
                        if (!opened) {
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(
                              content: Text('Could not open battery settings. Open ETUZA App info from Android Settings.'),
                            ),
                          );
                        }
                      },
                      icon: const Icon(Icons.settings),
                      label: const Text('Open battery settings'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Text(
                    'On the page that opens, select Battery > Unrestricted or Allow background activity. '
                    'On Samsung, also add ETUZA to Never sleeping apps under Background usage limits, if available. '
                    'This can use more battery; it cannot increase the speed beyond your network and server capacity.',
                    style: Theme.of(context).textTheme.bodySmall,
                  ),
                ],
              ),
            ),
          ),
          const Divider(height: 32),
          SwitchListTile(
            title: const Text('Kill Switch'),
            value: settings.killSwitch,
            onChanged: settings.setKillSwitch,
          ),
          SwitchListTile(
            title: const Text('Auto-Connect'),
            value: settings.autoConnect,
            onChanged: settings.setAutoConnect,
          ),
          SwitchListTile(
            title: const Text('Notifications'),
            value: settings.notificationsEnabled,
            onChanged: settings.setNotifications,
          ),
        ],
      ),
    );
  }
}
