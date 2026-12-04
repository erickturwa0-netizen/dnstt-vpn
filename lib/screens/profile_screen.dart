import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/settings_provider.dart';
import '../providers/server_provider.dart';
import '../providers/stats_provider.dart';
import '../services/app_update_service.dart';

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
          SwitchListTile(title: const Text('Kill Switch'), value: settings.killSwitch, onChanged: settings.setKillSwitch),
          SwitchListTile(title: const Text('Auto-Connect'), value: settings.autoConnect, onChanged: settings.setAutoConnect),
          SwitchListTile(title: const Text('Notifications'), value: settings.notificationsEnabled, onChanged: settings.setNotifications),
          Card(
            child: ListTile(
              leading: const Icon(Icons.system_update_alt),
              title: const Text('Check for Updates'),
              subtitle: const Text('Check the latest ETUZA release on GitHub'),
              trailing: const Icon(Icons.chevron_right),
              onTap: () => AppUpdateService.instance?.check(
                silent: false,
                forcePrompt: true,
              ),
            ),
          ),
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
          const Text('Made with ETUZA TUNNEL PLUS', textAlign: TextAlign.center, style: TextStyle(color: Colors.white38)),
        ],
      ),
    );
  }
}
