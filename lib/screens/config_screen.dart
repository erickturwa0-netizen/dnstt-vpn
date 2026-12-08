import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../providers/server_provider.dart';
import '../providers/vpn_provider.dart';
import '../widgets/server_card.dart';
import 'add_config_screen.dart';
import 'config_transfer_screen.dart';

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
                  final foundServers = ok && servers.lastUpdatedCount > 0;
                  final message = foundServers
                      ? 'Servers updated - ${servers.lastUpdatedCount} server(s) found'
                      : servers.error ??
                          (ok
                              ? 'No compatible servers were found on the website.'
                              : 'Server update failed. Check your internet connection and try again.');
                  messenger.showSnackBar(SnackBar(
                    content: Text(message),
                    backgroundColor: foundServers ? Colors.green : Colors.orange,
                    duration: const Duration(seconds: 6),
                  ));
                },
                icon: servers.loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_download),
                label: const Text('UPDATE SERVERS'),
              ),
            ),
          ),
          if (servers.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(.10),
                  border: Border.all(color: Colors.orange.withOpacity(.35)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.info_outline, color: Colors.orange, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        servers.error!,
                        style: const TextStyle(fontSize: 12, height: 1.4),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(children: [
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: OutlinedButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const ImportConfigScreen())),
                    icon: const Icon(Icons.download),
                    label: const Text('IMPORT'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: FilledButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const AddConfigScreen())),
                    icon: const Icon(Icons.add),
                    label: const Text('ADD CONFIG'),
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853)),
                  ),
                ),
              ),
            ]),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: servers.servers.length,
              itemBuilder: (_, i) {
                final server = servers.servers[i];
                return ServerCard(
                  server: server,
                  selected: servers.selected?.name == server.name,
                  onTap: () {
                    if (!vpn.isConnected) servers.selectServer(server);
                  },
                  trailing: server.isCustom
                      ? PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert),
                          onSelected: (action) {
                            if (action == 'edit') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => AddConfigScreen(edit: server),
                              ));
                            } else if (action == 'export') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => ExportConfigScreen(server: server),
                              ));
                            } else if (action == 'delete' && server.id != null) {
                              servers.deleteCustom(server.id!);
                            }
                          },
                          itemBuilder: (menuContext) => [
                            PopupMenuItem<String>(
                              value: 'edit',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.edit, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Edit (Read-only)' : 'Edit'),
                              ]),
                            ),
                            PopupMenuItem<String>(
                              value: 'export',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.ios_share, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Export (Blocked)' : 'Export'),
                              ]),
                            ),
                            const PopupMenuItem<String>(
                              value: 'delete',
                              child: Row(children: [
                                Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                                SizedBox(width: 10),
                                Text('Delete'),
                              ]),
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
