import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/vpn_provider.dart';

class LogsScreen extends StatelessWidget {
  const LogsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final vpn = context.watch<VpnProvider>();
    final connected = vpn.isConnected;
    final entries = <({String title, String detail, IconData icon, Color color})>[
      (title: 'VPN status', detail: connected ? 'Android tunnel reports connected' : 'Tunnel is not connected', icon: Icons.shield_outlined, color: connected ? const Color(0xFF26C289) : Colors.white54),
      if (vpn.stage.isNotEmpty) (title: 'Current stage', detail: vpn.stage, icon: Icons.sync, color: const Color(0xFF00D5FF)),
      if (vpn.lastError != null) (title: 'Last error', detail: vpn.lastError!, icon: Icons.error_outline, color: const Color(0xFFFF5451)),
    ];
    return Scaffold(
      backgroundColor: const Color(0xFF080B12),
      appBar: AppBar(title: const Text('Connection Logs'), backgroundColor: const Color(0xFF080B12)),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('LIVE DIAGNOSTICS', style: TextStyle(color: Color(0xFF00D5FF), fontSize: 10, letterSpacing: 1.2)),
          const SizedBox(height: 12),
          ...entries.map((e) => Card(
            color: const Color(0xFF101827),
            child: ListTile(
              leading: Icon(e.icon, color: e.color),
              title: Text(e.title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              subtitle: Text(e.detail, style: const TextStyle(color: Color(0xFFA3ABBF))),
            ),
          )),
          const SizedBox(height: 12),
          const Text('This screen displays status events exposed by the current VPN service. Detailed packet-level logs are not yet provided by the native engine.',
            style: TextStyle(color: Color(0xFFA3ABBF), fontSize: 12, height: 1.5)),
        ],
      ),
    );
  }
}
