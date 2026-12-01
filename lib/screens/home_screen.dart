import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../providers/vpn_provider.dart';
import '../providers/server_provider.dart';
import '../services/notification_service.dart';
import '../widgets/connect_button.dart';
import '../widgets/stats_bar.dart';
import '../widgets/server_card.dart';

const _bg = Color(0xFF080D0B);
const _panel = Color(0xFF111B16);
const _green = Color(0xFF25D366);
const _muted = Color(0xFF91A69A);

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

  Future<void> _updateServers(ServerProvider servers) async {
    final ok = await servers.updateServers();
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(ok ? 'Servers updated • ${servers.lastUpdatedCount} profile(s)' : 'Server update failed. Check your internet.'),
      backgroundColor: ok ? const Color(0xFF176B3A) : const Color(0xFF9F3030),
    ));
  }

  @override
  Widget build(BuildContext context) {
    final vpn = context.watch<VpnProvider>();
    final servers = context.watch<ServerProvider>();
    final connected = vpn.isConnected;
    final connecting = vpn.isConnecting;
    final status = connected ? 'CONNECTED' : connecting ? 'CONNECTING' : vpn.lastError != null ? 'CONNECTION FAILED' : 'NOT CONNECTED';
    final statusColor = connected ? _green : connecting ? const Color(0xFFFFC66D) : vpn.lastError != null ? const Color(0xFFFF7272) : _muted;

    return Scaffold(
      backgroundColor: _bg,
      body: SafeArea(
        child: ListView(
          padding: const EdgeInsets.fromLTRB(18, 12, 18, 22),
          children: [
            Row(
              children: [
                Container(
                  width: 44, height: 44,
                  decoration: BoxDecoration(
                    color: const Color(0xFF14271B),
                    borderRadius: BorderRadius.circular(14),
                    border: Border.all(color: _green.withOpacity(.35)),
                  ),
                  child: Padding(padding: const EdgeInsets.all(5), child: SvgPicture.asset('assets/etuza_logo.svg', fit: BoxFit.contain)),
                ),
                const SizedBox(width: 12),
                const Expanded(child: Column(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    Text('ETUZA TUNNEL PLUS', style: TextStyle(color: Colors.white, fontSize: 16, fontWeight: FontWeight.w900, letterSpacing: .5)),
                    SizedBox(height: 3),
                    Text('PRIVATE • SECURE • CONNECTED', style: TextStyle(color: _muted, fontSize: 9, letterSpacing: 1.2, fontWeight: FontWeight.w600)),
                  ],
                )),
                IconButton(
                  tooltip: 'Update servers',
                  onPressed: servers.loading ? null : () => _updateServers(servers),
                  icon: servers.loading
                    ? const SizedBox(width: 19, height: 19, child: CircularProgressIndicator(strokeWidth: 2, color: _green))
                    : const Icon(Icons.cloud_sync_rounded, color: _green),
                ),
              ],
            ),
            const SizedBox(height: 20),
            Container(
              padding: const EdgeInsets.all(16),
              decoration: BoxDecoration(
                gradient: const LinearGradient(colors: [Color(0xFF14251B), Color(0xFF101914)], begin: Alignment.topLeft, end: Alignment.bottomRight),
                borderRadius: BorderRadius.circular(22),
                border: Border.all(color: _green.withOpacity(.22)),
                boxShadow: [BoxShadow(color: Colors.black.withOpacity(.22), blurRadius: 18, offset: const Offset(0, 8))],
              ),
              child: Column(
                children: [
                  Row(children: [
                    Container(width: 8, height: 8, decoration: BoxDecoration(color: statusColor, shape: BoxShape.circle, boxShadow: [BoxShadow(color: statusColor.withOpacity(.6), blurRadius: 8)])),
                    const SizedBox(width: 9),
                    Text(status, style: TextStyle(color: statusColor, fontSize: 11, fontWeight: FontWeight.w800, letterSpacing: 1.4)),
                    const Spacer(),
                    Text(connected ? 'PROTECTED' : 'READY TO CONNECT', style: const TextStyle(color: _muted, fontSize: 9, letterSpacing: .8)),
                  ]),
                  const SizedBox(height: 8),
                  Text(connected ? 'Your connection is protected' : connecting ? 'Establishing secure tunnel…' : 'Your privacy starts here', style: const TextStyle(color: Colors.white, fontSize: 17, fontWeight: FontWeight.w800)),
                  const SizedBox(height: 2),
                  const Text('Choose a server and tap the connect button.', style: TextStyle(color: _muted, fontSize: 11)),
                  const SizedBox(height: 12),
                  StatsBar(
                    ip: vpn.currentIp, download: vpn.downloadSpeed, upload: vpn.uploadSpeed,
                    ping: vpn.ping, duration: vpn.connectionTime, connected: connected,
                    downloadTotalBytes: vpn.downloadTotalBytes, uploadTotalBytes: vpn.uploadTotalBytes,
                  ),
                  const SizedBox(height: 8),
                  ConnectButton(
                    status: vpn.status,
                    stage: vpn.stage,
                    onTap: () async {
                      if (vpn.isConnected || vpn.isConnecting) {
                        await vpn.disconnect();
                      } else {
                        final server = servers.selected;
                        if (server == null) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Select a server first')));
                          return;
                        }
                        if (server.isExpired) {
                          ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Selected config has expired')));
                          return;
                        }
                        await vpn.connect(server);
                      }
                    },
                  ),
                ],
              ),
            ),
            if (vpn.lastError != null) ...[
              const SizedBox(height: 12),
              _InfoPanel(icon: Icons.error_outline, color: const Color(0xFFFF7272), title: 'Connection error', message: vpn.lastError!),
            ],
            const SizedBox(height: 20),
            Row(children: [
              const Expanded(child: Text('SELECTED SERVER', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 12, letterSpacing: 1))),
              Text('${servers.servers.length} profiles', style: const TextStyle(color: _muted, fontSize: 11)),
            ]),
            const SizedBox(height: 10),
            if (servers.selected != null)
              Container(
                padding: const EdgeInsets.all(13),
                decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(16), border: Border.all(color: _green.withOpacity(.3))),
                child: Row(children: [
                  const Icon(Icons.public_rounded, color: _green, size: 22),
                  const SizedBox(width: 12),
                  Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                    Text(servers.selected!.name, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700)),
                    const SizedBox(height: 3),
                    Text(servers.selected!.isVless ? 'VLESS WS + TLS' : 'DNSTT + SSH', style: const TextStyle(color: _muted, fontSize: 11)),
                  ])),
                  const Icon(Icons.check_circle, color: _green),
                ]),
              )
            else
              const _InfoPanel(icon: Icons.dns_outlined, color: _muted, title: 'No server selected', message: 'Choose a profile below or update your server list.'),
            const SizedBox(height: 18),
            Row(children: [
              const Expanded(child: Text('AVAILABLE SERVERS', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 12, letterSpacing: 1))),
              TextButton.icon(onPressed: servers.loading ? null : () => _updateServers(servers), icon: const Icon(Icons.refresh, size: 16), label: const Text('UPDATE')),
            ]),
            if (servers.servers.isEmpty)
              const _InfoPanel(icon: Icons.cloud_download_outlined, color: _muted, title: 'No profiles yet', message: 'Your server profiles will appear here after importing or updating.'),
            ...servers.servers.map((server) => ServerCard(
              server: server,
              selected: servers.selected?.name == server.name,
              onTap: () {
                if (server.isExpired) {
                  ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('This config has expired')));
                } else if (!vpn.isConnected && !vpn.isConnecting) {
                  servers.selectServer(server);
                }
              },
            )),
            if (vpn.logs.isNotEmpty) ...[
              const SizedBox(height: 12),
              Container(
                padding: const EdgeInsets.all(14),
                decoration: BoxDecoration(color: const Color(0xFF0C1410), borderRadius: BorderRadius.circular(16), border: Border.all(color: const Color(0xFF26372D))),
                child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
                  Row(children: [
                    const Icon(Icons.terminal_rounded, color: _green, size: 17),
                    const SizedBox(width: 8),
                    const Expanded(child: Text('VPN CONNECTION LOGS', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, fontSize: 11, letterSpacing: .7))),
                    Text(status, style: TextStyle(color: statusColor, fontSize: 9, fontWeight: FontWeight.bold)),
                  ]),
                  const SizedBox(height: 10),
                  ConstrainedBox(
                    constraints: const BoxConstraints(maxHeight: 150),
                    child: SingleChildScrollView(reverse: true, child: SelectableText(vpn.logs.join('\n'), style: const TextStyle(color: Color(0xFFB8C7D9), fontFamily: 'monospace', fontSize: 10, height: 1.5))),
                  ),
                ]),
              ),
            ],
          ],
        ),
      ),
    );
  }
}

class _InfoPanel extends StatelessWidget {
  final IconData icon;
  final Color color;
  final String title;
  final String message;
  const _InfoPanel({required this.icon, required this.color, required this.title, required this.message});
  @override
  Widget build(BuildContext context) => Container(
    width: double.infinity,
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(color: const Color(0xFF111B16), borderRadius: BorderRadius.circular(15), border: Border.all(color: const Color(0xFF26372D))),
    child: Row(children: [
      Icon(icon, color: color, size: 22),
      const SizedBox(width: 11),
      Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 12)),
        const SizedBox(height: 3),
        Text(message, style: const TextStyle(color: Color(0xFF91A69A), fontSize: 10)),
      ])),
    ]),
  );
}
