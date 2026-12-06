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
                            const PopupMenuItem<String>(
                              value: 'export',
                              child: Row(children: [
                                Icon(Icons.ios_share, size: 18),
                                SizedBox(width: 10),
                                Text('Export'),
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
