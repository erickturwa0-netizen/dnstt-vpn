import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/vpn_provider.dart';
import '../providers/server_provider.dart';
import '../services/notification_service.dart';
import '../widgets/connect_button.dart';
import '../widgets/stats_bar.dart';
import '../widgets/server_card.dart';

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});
  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  @override
  void initState() {
    super.initState();
    WidgetsBinding.instance.addPostFrameCallback((_) async {
      await NotificationService.requestPermission();
    });
  }

  @override
  Widget build(BuildContext context) {
    final vpn = context.watch<VpnProvider>();
    final servers = context.watch<ServerProvider>();

    return Scaffold(
      appBar: AppBar(
        title: const Text('ETUZA TUNNEL PLUS', style: TextStyle(fontWeight: FontWeight.w700)),
        actions: [
          IconButton(
            tooltip: 'Update Servers',
            icon: servers.loading
                ? const SizedBox(width: 20, height: 20, child: CircularProgressIndicator(strokeWidth: 2))
                : const Icon(Icons.refresh),
            onPressed: servers.loading ? null : () async {
              final ok = await servers.updateServers();
              if (context.mounted) {
                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                  content: Text(ok ? 'Servers Updated - ' + servers.lastUpdatedCount.toString() + ' server(s) found' : 'Failed to update servers, check internet'),
                  backgroundColor: ok ? Colors.green : Colors.red,
                ));
              }
            },
          ),
        ],
      ),
      body: SafeArea(
        child: Column(
          children: [
            StatsBar(
              ip: vpn.currentIp,
              download: vpn.downloadSpeed,
              upload: vpn.uploadSpeed,
              ping: vpn.ping,
              duration: vpn.connectionTime,
              connected: vpn.isConnected,
              downloadTotalBytes: vpn.downloadTotalBytes,
              uploadTotalBytes: vpn.uploadTotalBytes,
            ),
            if (vpn.lastError != null)
              Padding(
                padding: const EdgeInsets.all(12),
                child: Text(vpn.lastError!, style: const TextStyle(color: Colors.redAccent)),
              ),
            if (vpn.logs.isNotEmpty)
              Padding(
                padding: const EdgeInsets.symmetric(horizontal: 12, vertical: 6),
                child: Container(
                  width: double.infinity,
                  padding: const EdgeInsets.all(12),
                  decoration: BoxDecoration(
                    color: const Color(0xFF111820),
                    borderRadius: BorderRadius.circular(12),
                    border: Border.all(color: const Color(0xFF263442)),
                  ),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(
                        children: [
                          const Icon(Icons.terminal, size: 18, color: Colors.greenAccent),
                          const SizedBox(width: 8),
                          const Expanded(
                            child: Text('VPN CONNECTION LOGS',
                              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 12)),
                          ),
                          Text(
                            vpn.isConnected
                                ? 'CONNECTED'
                                : vpn.isConnecting
                                    ? 'CONNECTING'
                                    : vpn.lastError != null
                                        ? 'FAILED'
                                        : 'DISCONNECTED',
                            style: TextStyle(
                              color: vpn.isConnected
                                  ? Colors.greenAccent
                                  : vpn.lastError != null
                                      ? Colors.redAccent
                                      : vpn.isConnecting
                                          ? Colors.orangeAccent
                                          : Colors.white54,
                              fontSize: 10,
                              fontWeight: FontWeight.bold,
                            ),
                          ),
                        ],
                      ),
                      const SizedBox(height: 8),
                      Container(
                        constraints: const BoxConstraints(maxHeight: 150),
                        width: double.infinity,
                        child: SingleChildScrollView(
                          reverse: true,
                          child: SelectableText(
                            vpn.logs.join('\n'),
                            style: const TextStyle(
                              fontFamily: 'monospace', fontSize: 11,
                              color: Color(0xFFB8C7D9), height: 1.45),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            Expanded(
              child: Center(
                child: ConnectButton(
                  status: vpn.status,
                  stage: vpn.stage,
                  onTap: () async {
                    if (vpn.isConnected || vpn.isConnecting) {
                      await vpn.disconnect();
                    } else {
                      final server = servers.selected;
                      if (server == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Select a server first')),
                        );
                        return;
                      }
                      if (server.isExpired) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Selected config has expired')),
                        );
                        return;
                      }
                      await vpn.connect(server);
                    }
                  },
                ),
              ),
            ),
            Padding(
              padding: const EdgeInsets.fromLTRB(14, 4, 14, 6),
              child: Row(
                children: [
                  const Expanded(
                    child: Text('AVAILABLE SERVERS',
                      style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 0.5)),
                  ),
                  Text(servers.servers.length.toString() + ' profiles',
                    style: const TextStyle(fontSize: 12, color: Colors.white54)),
                ],
              ),
            ),
            Expanded(
              child: Container(
                margin: const EdgeInsets.fromLTRB(10, 0, 10, 10),
                padding: const EdgeInsets.all(8),
                decoration: BoxDecoration(
                  borderRadius: BorderRadius.circular(16),
                  border: Border.all(color: Theme.of(context).dividerColor),
                ),
                child: servers.servers.isEmpty
                    ? Center(
                        child: Column(
                          mainAxisSize: MainAxisSize.min,
                          children: [
                            const Icon(Icons.dns_outlined, size: 34, color: Colors.white38),
                            const SizedBox(height: 8),
                            const Text('Your server profiles will appear here',
                              style: TextStyle(color: Colors.white60)),
                            const SizedBox(height: 4),
                            TextButton.icon(
                              onPressed: servers.loading ? null : () async {
                                final ok = await servers.updateServers();
                                if (!context.mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(SnackBar(
                                  content: Text(ok ? 'Servers updated' : 'Server update failed'),
                                ));
                              },
                              icon: const Icon(Icons.cloud_download),
                              label: const Text('UPDATE SERVERS'),
                            ),
                          ],
                        ),
                      )
                    : ListView.builder(
                        padding: const EdgeInsets.symmetric(horizontal: 2),
                        itemCount: servers.servers.length,
                        itemBuilder: (_, i) {
                          final server = servers.servers[i];
                          return ServerCard(
                            server: server,
                            selected: servers.selected?.name == server.name,
                            onTap: () {
                              if (server.isExpired) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('This config has expired')),
                                );
                              } else if (!vpn.isConnected && !vpn.isConnecting) {
                                servers.selectServer(server);
                              }
                            },
                          );
                        },
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
