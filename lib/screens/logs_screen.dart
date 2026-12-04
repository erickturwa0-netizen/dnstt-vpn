import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../providers/vpn_provider.dart';

class LogsScreen extends StatelessWidget {
  const LogsScreen({super.key});

  @override
  Widget build(BuildContext context) {
    final vpn = context.watch<VpnProvider>();
    final logs = vpn.logs;
    final active = vpn.isConnected || vpn.isConnecting;

    return Scaffold(
      backgroundColor: const Color(0xFF080B12),
      appBar: AppBar(
        title: const Text('VPN CONNECTION LOGS'),
        backgroundColor: const Color(0xFF080B12),
        actions: [
          IconButton(
            tooltip: 'Copy logs',
            icon: const Icon(Icons.copy_all),
            onPressed: logs.isEmpty ? null : () {
              Clipboard.setData(ClipboardData(text: logs.join('\\n')));
              ScaffoldMessenger.of(context).showSnackBar(
                const SnackBar(content: Text('VPN logs copied')),
              );
            },
          ),
        ],
      ),
      body: Column(
        children: [
          Container(
            width: double.infinity,
            margin: const EdgeInsets.fromLTRB(14, 8, 14, 10),
            padding: const EdgeInsets.all(12),
            decoration: BoxDecoration(
              color: const Color(0xFF101827),
              borderRadius: BorderRadius.circular(10),
              border: Border.all(color: const Color(0xFF293041)),
            ),
            child: Row(
              children: [
                Icon(active ? Icons.sync : Icons.info_outline,
                  color: active ? const Color(0xFF26C289) : Colors.white54, size: 18),
                const SizedBox(width: 9),
                Expanded(child: Text(
                  vpn.lastError ?? (vpn.stage.isNotEmpty ? vpn.stage : 'Waiting for VPN connection events'),
                  style: const TextStyle(color: Colors.white70, fontSize: 12),
                )),
                Text('${logs.length} lines',
                  style: const TextStyle(color: Colors.white54, fontSize: 10, fontFamily: 'monospace')),
              ],
            ),
          ),
          Expanded(
            child: logs.isEmpty
                ? const Center(child: Text(
                    'No VPN logs yet. Start a connection to read live service logs.',
                    textAlign: TextAlign.center,
                    style: TextStyle(color: Colors.white54, fontSize: 12),
                  ))
                : ListView.builder(
                    padding: const EdgeInsets.fromLTRB(14, 0, 14, 18),
                    itemCount: logs.length,
                    itemBuilder: (context, index) {
                      final line = logs[index];
                      return Padding(
                        padding: const EdgeInsets.symmetric(vertical: 3),
                        child: SelectableText(line, style: TextStyle(
                          color: _lineColor(line), fontSize: 11,
                          height: 1.45, fontFamily: 'monospace',
                        )),
                      );
                    },
                  ),
          ),
        ],
      ),
    );
  }

  Color _lineColor(String line) {
    final upper = line.toUpperCase();
    if (upper.contains('ERROR') || upper.contains('FAILED') || upper.contains('FAILURE')) {
      return const Color(0xFFFF6B6B);
    }
    if (upper.contains('WARN') || upper.contains('DEGRADED')) {
      return const Color(0xFFFFC266);
    }
    if (upper.contains('CONNECTED') || upper.contains('PASSED') || upper.contains('SUCCEEDED')) {
      return const Color(0xFF26C289);
    }
    if (upper.contains('EVENT:')) return const Color(0xFF00D5FF);
    return const Color(0xFFCBD3DF);
  }
}
