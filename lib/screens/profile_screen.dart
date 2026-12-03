import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/settings_provider.dart';
import '../providers/server_provider.dart';
import '../providers/stats_provider.dart';
import '../services/update_service.dart';

class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final settings = context.watch<SettingsProvider>();
    final stats = context.watch<StatsProvider>();
    return Scaffold(
      appBar: AppBar(title: const Text('Profile')),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const CircleAvatar(radius: 40, child: Icon(Icons.person, size: 48)),
          const SizedBox(height: 8),
          const Text('DNSTT User', textAlign: TextAlign.center, style: TextStyle(fontSize: 18, fontWeight: FontWeight.w700)),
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
          const SizedBox(height: 8),
          const Text('DEVICE', style: TextStyle(fontWeight: FontWeight.bold)),
          FutureBuilder<String?>(
            future: const MethodChannel('com.dnstt.vpn/engine').invokeMethod<String>('get_hardware_id'),
            builder: (context, snapshot) {
              final hwid = snapshot.data ?? '';
              return ListTile(
                contentPadding: EdgeInsets.zero,
                leading: const Icon(Icons.phonelink_lock),
                title: const Text('Hardware ID (HWID)'),
                subtitle: SelectableText(hwid.isNotEmpty ? hwid : (snapshot.hasError ? 'Unavailable' : 'Loading…')),
                trailing: IconButton(
                  tooltip: 'Copy HWID',
                  icon: const Icon(Icons.copy),
                  onPressed: hwid.isEmpty ? null : () async {
                    await Clipboard.setData(ClipboardData(text: hwid));
                    if (context.mounted) {
                      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('HWID copied. Paste it into Config > Device HWID Lock.')));
                    }
                  },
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
          OutlinedButton(
            onPressed: () async {
              await context.read<ServerProvider>().clearAllCustom();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Custom configs cleared')));
              }
            },
            child: const Text('Clear All Custom Configs'),
          ),
          const SizedBox(height: 12),
          OutlinedButton.icon(
            icon: const Icon(Icons.system_update_alt),
            label: const Text('Check Update'),
            onPressed: () => EtuzaUpdateService.checkAndPrompt(context, force: true),
          ),
          const SizedBox(height: 24),
          const Text('Made with DNSTT VPN', textAlign: TextAlign.center, style: TextStyle(color: Colors.white38)),
        ],
      ),
    );
  }
}
