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
        title: const Text('DNSTT VPN', style: TextStyle(fontWeight: FontWeight.w700)),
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
                  content: Text(ok ? 'Servers Updated - ${servers.lastUpdatedCount} server(s) found' : 'Failed to update servers, check internet'),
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
                      final s = servers.selected;
                      if (s == null) {
                        ScaffoldMessenger.of(context).showSnackBar(
                          const SnackBar(content: Text('Select a server first')),
                        );
                        return;
                      }
                      await vpn.connect(s);
                    }
                  },
                ),
              ),
            ),
            if (vpn.stage.isNotEmpty && vpn.isConnecting)
              Padding(
                padding: const EdgeInsets.only(bottom: 8),
                child: Text(vpn.stage, style: const TextStyle(color: Colors.orangeAccent)),
              ),
            Expanded(
              child: ListView.builder(
                padding: const EdgeInsets.all(12),
                itemCount: servers.servers.length,
                itemBuilder: (_, i) {
                  final s = servers.servers[i];
                  return ServerCard(
                    server: s,
                    selected: servers.selected?.name == s.name,
                    onTap: () {
                      if (!vpn.isConnected && !vpn.isConnecting) servers.selectServer(s);
                    },
                  );
                },
              ),
            ),
          ],
        ),
      ),
    );
  }
}
