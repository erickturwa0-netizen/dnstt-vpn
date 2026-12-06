import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:package_info_plus/package_info_plus.dart';
import 'package:url_launcher/url_launcher.dart';
import '../providers/settings_provider.dart';
import '../providers/server_provider.dart';
import '../providers/stats_provider.dart';
import '../services/app_update_service.dart';

class ProfileScreen extends StatelessWidget {
  const ProfileScreen({super.key});

  Future<void> _openUrl(String value) async {
    final uri = Uri.parse(value);
    if (!await launchUrl(uri, mode: LaunchMode.externalApplication)) {
      throw Exception('Could not open $value');
    }
  }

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
                  Text('Total Data: ${(stats.totalDownloadMb + stats.totalUploadMb).toStringAsFixed(1)} MB'),
                  Text('Time: ${stats.totalTimeFormatted}'),
                  Text('Last Server: ${stats.lastServerName ?? "—"}'),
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
