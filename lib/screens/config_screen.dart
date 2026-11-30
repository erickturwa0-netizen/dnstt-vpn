import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/server_provider.dart';
import '../providers/vpn_provider.dart';
import '../widgets/server_card.dart';
import 'add_config_screen.dart';

class ConfigScreen extends StatelessWidget {
  const ConfigScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final servers = context.watch<ServerProvider>();
    final vpn = context.watch<VpnProvider>();
    return Scaffold(
      appBar: AppBar(title: const Text('Config / Servers')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: OutlinedButton.icon(
                onPressed: servers.loading ? null : () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final ok = await servers.updateServers();
                  if (!context.mounted) return;
                  messenger.showSnackBar(SnackBar(
                    content: Text(ok
                      ? 'Servers Updated - ${servers.lastUpdatedCount} server(s) found'
                      : 'Failed to update servers, check internet'),
                    backgroundColor: ok ? Colors.green : Colors.red,
                  ));
                },
                icon: servers.loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_download),
                label: const Text('UPDATE SERVERS'),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: FilledButton.icon(
                onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddConfigScreen())),
                icon: const Icon(Icons.add),
                label: const Text('ADD CUSTOM CONFIG'),
                style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853)),
              ),
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: servers.servers.length,
              itemBuilder: (_, i) {
                final s = servers.servers[i];
                return ServerCard(
                  server: s,
                  selected: servers.selected?.name == s.name,
                  onTap: () {
                    if (!vpn.isConnected) servers.selectServer(s);
                  },
                  trailing: s.isCustom
                      ? Row(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            IconButton(
                              tooltip: 'Edit server settings',
                              icon: const Icon(Icons.edit, color: Colors.lightBlueAccent),
                              onPressed: () => Navigator.push(
                                context,
                                MaterialPageRoute(builder: (_) => AddConfigScreen(edit: s)),
                              ),
                            ),
                            IconButton(
                              tooltip: 'Delete server',
                              icon: const Icon(Icons.delete, color: Colors.redAccent),
                              onPressed: () => servers.deleteCustom(s.id!),
                            ),
                          ],
                        )
                      : null,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
