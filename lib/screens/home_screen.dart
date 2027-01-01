import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import '../providers/vpn_provider.dart';
import '../widgets/network_logo.dart';
import '../models/server.dart';
import '../providers/server_provider.dart';
import 'engine_manager_screen.dart';

const _bg = Color(0xFF050D09);
const _panel = Color(0xFF0D1D17);
const _panelHigh = Color(0xFF142A20);
const _blue = Color(0xFF16C784);
const _cyan = Color(0xFF35E6A0);
const _muted = Color(0xFFA3ABBF);
const _line = Color(0xFF1E4532);

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _showFloatingLogs = false;
  bool _accessDialogVisible = false;
  String _duration(Duration d) {
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  String _data(double mb) => mb >= 1024
      ? '${(mb / 1024).toStringAsFixed(2)} GB'
      : '${mb.toStringAsFixed(1)} MB';

  Future<void> _connectWithEngineCheck(Server server) async {
    final vpn = context.read<VpnProvider>();
    vpn.clearEngineAvailabilityPrompt();
    await vpn.connect(server);
    if (!mounted || vpn.missingEngineId == null) return;

    final canDownload = vpn.canDownloadMissingEngine;
    final engineName = vpn.missingEngineName ?? 'Engine';
    final message = vpn.engineAvailabilityMessage ?? 'Engine hii haipatikani.';
    final openManager = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: _panel,
        title: Text(canDownload ? 'Engine haijapakuliwa' : 'Engine haitumiki bado',
          style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
        content: Text(message, style: const TextStyle(color: _muted, height: 1.4)),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(dialogContext).pop(false),
            child: const Text('CLOSE'),
          ),
          if (canDownload)
            FilledButton.icon(
              onPressed: () => Navigator.of(dialogContext).pop(true),
              icon: const Icon(Icons.download),
              label: Text('DOWNLOAD ' + engineName.toUpperCase()),
            ),
        ],
      ),
    );
    vpn.clearEngineAvailabilityPrompt();
    if (openManager == true && mounted) {
      await Navigator.of(context).push(
        MaterialPageRoute<void>(builder: (_) => const EngineManagerScreen()),
      );
    }
  }
  Future<void> _showAccessCodeDialog(VpnProvider vpn) async {
    final controller = TextEditingController();
    String? errorText;
    bool submitting = false;
    bool dialogRouteOpen = true;
    void closeWhenBackgroundCodeIsAccepted() {
      if (submitting || !dialogRouteOpen || vpn.stage != 'ACCESS CODE ACCEPTED') return;
      dialogRouteOpen = false;
      if (mounted) {
        Navigator.of(context, rootNavigator: true).pop();
      }
    }
    vpn.addListener(closeWhenBackgroundCodeIsAccepted);
    try {
      await showDialog<void>(
        context: context,
        barrierDismissible: false,
        builder: (dialogContext) => PopScope(
          canPop: false,
          child: StatefulBuilder(
            builder: (dialogContext, setDialogState) => AlertDialog(
              backgroundColor: _panel,
              title: const Text('ETUZA ACCESS CODE', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
              content: Column(mainAxisSize: MainAxisSize.min, crossAxisAlignment: CrossAxisAlignment.start, children: [
                const Text('ETUZA asks for a code 10 seconds after the VPN connects. Once the prompt appears, you have 90 seconds to enter the code here or reply from the ETUZA notification. The code applies only to this VPN connection. Disconnecting and reconnecting will require a new code.', style: TextStyle(color: _muted, fontSize: 12, height: 1.45)),
                const SizedBox(height: 14),
                TextField(
                  controller: controller,
                  autofocus: true,
                  textCapitalization: TextCapitalization.characters,
                  autocorrect: false,
                  enableSuggestions: false,
                  style: const TextStyle(color: Colors.white, fontFamily: 'monospace'),
                  decoration: InputDecoration(
                    labelText: 'One-time access code',
                    hintText: 'ETZ-XXXX-XXXX-XXXX-XXXX-XXXX-XXXX',
                    errorText: errorText,
                    labelStyle: const TextStyle(color: _cyan),
                    hintStyle: const TextStyle(color: _muted, fontSize: 10),
                    enabledBorder: OutlineInputBorder(borderSide: BorderSide(color: _line), borderRadius: BorderRadius.circular(10)),
                    focusedBorder: OutlineInputBorder(borderSide: BorderSide(color: _cyan), borderRadius: BorderRadius.circular(10)),
                    errorBorder: OutlineInputBorder(borderSide: BorderSide(color: Colors.redAccent), borderRadius: BorderRadius.circular(10)),
                  ),
                ),
              ]),
              actions: [
                TextButton.icon(
                  onPressed: submitting ? null : () async {
                    setDialogState(() { submitting = true; errorText = null; });
                    final allowed = await vpn.refreshAccessGate();
                    if (!mounted) return;
                    if (allowed) {
                      Navigator.of(dialogContext).pop();
                    } else {
                      setDialogState(() {
                        submitting = false;
                        errorText = vpn.lastError ?? 'Access code is still required.';
                      });
                    }
                  },
                  icon: const Icon(Icons.refresh, size: 17),
                  label: const Text('CHECK AGAIN'),
                ),
                FilledButton.icon(
                  onPressed: submitting ? null : () async {
                    setDialogState(() { submitting = true; errorText = null; });
                    final accepted = await vpn.redeemAccessCode(controller.text.trim());
                    if (!mounted) return;
                    if (accepted) {
                      Navigator.of(dialogContext).pop();
                    } else {
                      setDialogState(() {
                        submitting = false;
                        errorText = vpn.lastError ?? 'Code not accepted. Check it and try again.';
                      });
                    }
                  },
                  icon: submitting
                      ? const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2))
                      : const Icon(Icons.lock_open, size: 17),
                  label: Text(submitting ? 'VERIFYING…' : 'VERIFY CODE'),
                ),
              ],
            ),
          ),
        ),
      );
    } finally {
      dialogRouteOpen = false;
      vpn.removeListener(closeWhenBackgroundCodeIsAccepted);
      controller.dispose();
    }
  }

  Future<void> _showServerPicker(ServerProvider servers, VpnProvider vpn) async {
    if (servers.servers.isEmpty) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('Hakuna server inayopatikana kwa sasa.')),
      );
      return;
    }

    final searchController = TextEditingController();
    await showModalBottomSheet<void>(
      context: context,
      isScrollControlled: true,
      backgroundColor: Colors.transparent,
      builder: (sheetContext) => StatefulBuilder(
        builder: (sheetContext, setSheetState) {
          final query = searchController.text.trim().toLowerCase();
          final filtered = servers.servers.where((item) =>
              item.name.toLowerCase().contains(query)).toList();
          return SafeArea(
            child: Container(
              height: MediaQuery.of(sheetContext).size.height * 0.72,
              decoration: const BoxDecoration(
                color: _panel,
                borderRadius: BorderRadius.vertical(top: Radius.circular(22)),
                border: Border(top: BorderSide(color: _line)),
              ),
              child: Column(
                children: [
                  const SizedBox(height: 12),
                  Container(
                    width: 42, height: 4,
                    decoration: BoxDecoration(color: _muted.withOpacity(.45), borderRadius: BorderRadius.circular(4)),
                  ),
                  Padding(
                    padding: const EdgeInsets.fromLTRB(18, 18, 18, 10),
                    child: Row(children: [
                      const Expanded(
                        child: Text('CHAGUA SERVER',
                          style: TextStyle(color: Colors.white, fontSize: 15, fontWeight: FontWeight.w800, letterSpacing: .6)),
                      ),
                      Text('${filtered.length} SERVER',
                        style: const TextStyle(color: _cyan, fontSize: 10, fontWeight: FontWeight.w700)),
                    ]),
                  ),
                  Padding(
                    padding: const EdgeInsets.symmetric(horizontal: 16),
                    child: TextField(
                      controller: searchController,
                      onChanged: (_) => setSheetState(() {}),
                      style: const TextStyle(color: Colors.white, fontSize: 13),
                      decoration: InputDecoration(
                        hintText: 'Tafuta kwa jina la profile...',
                        hintStyle: const TextStyle(color: _muted, fontSize: 12),
                        prefixIcon: const Icon(Icons.search, color: _cyan, size: 19),
                        filled: true,
                        fillColor: _panelHigh,
                        contentPadding: const EdgeInsets.symmetric(vertical: 12),
                        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12), borderSide: BorderSide.none),
                      ),
                    ),
                  ),
                  const SizedBox(height: 8),
                  Expanded(
                    child: filtered.isEmpty
                        ? const Center(child: Text('Hakuna server iliyopatikana.', style: TextStyle(color: _muted)))
                        : ListView.separated(
                            padding: const EdgeInsets.fromLTRB(12, 4, 12, 18),
                            itemCount: filtered.length,
                            separatorBuilder: (_, __) => Divider(color: _line.withOpacity(.7), height: 1),
                            itemBuilder: (context, index) {
                              final item = filtered[index];
                              final selected = identical(servers.selected, item) ||
                                  (servers.selected?.id != null && servers.selected?.id == item.id);
                              final inUse = vpn.status != VpnStatus.disconnected &&
                                  (identical(vpn.connectedServer, item) ||
                                   (vpn.connectedServer?.id != null && vpn.connectedServer?.id == item.id));
                              return ListTile(
                                contentPadding: const EdgeInsets.symmetric(horizontal: 10, vertical: 2),
                                leading: CircleAvatar(
                                  backgroundColor: _panelHigh,
                                  child: Icon(item.type == 'slipstream' ? Icons.bolt : Icons.dns_outlined, color: _cyan, size: 19),
                                ),
                                title: Text(item.name, maxLines: 1, overflow: TextOverflow.ellipsis,
                                  style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 13)),
                                // Keep the picker label minimal: profile name only.
                                trailing: Row(
                                  mainAxisSize: MainAxisSize.min,
                                  children: [
                                    if (item.accessCodeRequired)
                                      Row(
                                        mainAxisSize: MainAxisSize.min,
                                        children: [
                                          Icon(
                                            inUse && !vpn.accessCodeRequired
                                                ? Icons.lock_open_rounded
                                                : Icons.lock_rounded,
                                            color: inUse && !vpn.accessCodeRequired
                                                ? const Color(0xFF00C853)
                                                : const Color(0xFFFFC107),
                                            size: 17,
                                          ),
                                          const SizedBox(width: 4),
                                          Text(
                                            inUse && !vpn.accessCodeRequired ? 'UNLOCKED' : 'PAID',
                                            style: TextStyle(
                                              color: inUse && !vpn.accessCodeRequired
                                                  ? const Color(0xFF00C853)
                                                  : const Color(0xFFFFC107),
                                              fontSize: 9,
                                              fontWeight: FontWeight.w900,
                                            ),
                                          ),
                                        ],
                                      )
                                    else
                                      const Text(
                                        'FREE',
                                        style: TextStyle(
                                          color: Color(0xFF00C853),
                                          fontSize: 9,
                                          fontWeight: FontWeight.w900,
                                        ),
                                      ),
                                    if (inUse) ...[
                                      const SizedBox(width: 8),
                                      const Text('IN USE', style: TextStyle(color: _cyan, fontSize: 9, fontWeight: FontWeight.w800)),
                                    ] else if (selected) ...[
                                      const SizedBox(width: 8),
                                      const Icon(Icons.check_circle, color: _cyan, size: 20),
                                    ] else ...[
                                      const SizedBox(width: 8),
                                      const Icon(Icons.chevron_right, color: _muted, size: 20),
                                    ],
                                  ],
                                ),
                                onTap: () {
                                  servers.selectServer(item);
                                  Navigator.of(sheetContext).pop();
                                  final active = vpn.status != VpnStatus.disconnected;
                                  ScaffoldMessenger.of(context).showSnackBar(
                                    SnackBar(content: Text(active
                                        ? '${item.name} imechaguliwa; itatumika utakapounganisha VPN tena.'
                                        : '${item.name} imechaguliwa kama Current Server.')),
                                  );
                                },
                              );
                            },
                          ),
                  ),
                ],
              ),
            ),
          );
        },
      ),
    );
    searchController.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final vpn = context.watch<VpnProvider>();
    final servers = context.watch<ServerProvider>();
    final server = vpn.connectedServer ?? servers.selected;
    final connected = vpn.status == VpnStatus.connected;
    final tcpOnly = connected && vpn.stage == 'Connected (TCP Only - UDP Disabled)';
    final hevUdp = connected && vpn.stage == 'Connected (Hev UDP-over-TCP)';
    final connecting = vpn.isConnecting || vpn.status == VpnStatus.disconnecting;
    final pulseActive = vpn.status == VpnStatus.connecting || vpn.status == VpnStatus.degraded;
    final allLogs = <String>[...vpn.logs, ...servers.logs]..sort();
    final downloadMbps = vpn.downloadSpeed;
    final uploadMbps = vpn.uploadSpeed;
    final statusColor = tcpOnly ? const Color(0xFFEE9800)
        : connected ? const Color(0xFF26C289)
        : connecting ? const Color(0xFFEE9800) : const Color(0xFFFF5451);
    final statusText = connected ? (tcpOnly ? 'TCP ONLY - UDP DISABLED' : 'CONNECTED')
        : vpn.status == VpnStatus.degraded ? 'DEGRADED'
        : connecting ? (vpn.status == VpnStatus.disconnecting ? 'DISCONNECTING' : 'CONNECTING')
        : 'DISCONNECTED';

    if (vpn.accessCodeRequired && !_accessDialogVisible) {
      _accessDialogVisible = true;
      WidgetsBinding.instance.addPostFrameCallback((_) {
        if (!mounted) return;
        _showAccessCodeDialog(vpn).whenComplete(() {
          if (mounted) setState(() => _accessDialogVisible = false);
        });
      });
    }

    return Scaffold(
      backgroundColor: _bg,
      body: Stack(
        children: [
          SafeArea(
            bottom: false,
            child: CustomScrollView(
              physics: const NeverScrollableScrollPhysics(),
              slivers: [
            SliverToBoxAdapter(
              child: Container(
                padding: const EdgeInsets.fromLTRB(18, 14, 18, 14),
                decoration: const BoxDecoration(
                  color: _bg,
                  border: Border(bottom: BorderSide(color: Color(0x601E293B))),
                ),
                child: Row(
                  children: [
                    Container(
                      width: 42, height: 42,
                      decoration: BoxDecoration(
                        color: _panel, borderRadius: BorderRadius.circular(12),
                        border: Border.all(color: _blue.withOpacity(.55)),
                        boxShadow: [BoxShadow(color: _blue.withOpacity(.15), blurRadius: 16)],
                      ),
                      child: const Icon(Icons.shield_outlined, color: _cyan, size: 25),
                    ),
                    const SizedBox(width: 11),
                    const Expanded(child: Column(
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: [
                        const _MovingBrandText(),
                        SizedBox(height: 3),
                        Text('SECURE VPN CONNECTION', style: TextStyle(
                          color: _cyan, fontSize: 9, letterSpacing: 1.15,
                          fontFamily: 'monospace',
                        )),
                      ],
                    )),
                    Container(
                      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 8),
                      decoration: BoxDecoration(
                        color: _panel, borderRadius: BorderRadius.circular(30),
                        border: Border.all(color: _line),
                      ),
                      child: Row(children: [
                        Icon(Icons.network_check, color: connected ? const Color(0xFF26C289) : _muted, size: 16),
                        const SizedBox(width: 5),
                        Text(connected && vpn.ping > 0 ? '${vpn.ping} ms' : 'NETWORK',
                          style: const TextStyle(color: Colors.white70, fontSize: 10, fontFamily: 'monospace')),
                      ]),
                    ),
                  ],
                ),
              ),
            ),
            SliverPadding(
              padding: const EdgeInsets.fromLTRB(14, 6, 14, 4),
              sliver: SliverFillRemaining(
                hasScrollBody: false,
                child: LayoutBuilder(
                  builder: (context, constraints) => FittedBox(
                    fit: BoxFit.scaleDown,
                    alignment: Alignment.topCenter,
                    child: SizedBox(
                      width: constraints.maxWidth,
                      child: Column(children: [
                Center(
                  child: Container(
                    padding: const EdgeInsets.symmetric(horizontal: 15, vertical: 7),
                    decoration: BoxDecoration(
                      color: statusColor.withOpacity(.10),
                      border: Border.all(color: statusColor.withOpacity(.45)),
                      borderRadius: BorderRadius.circular(30),
                    ),
                    child: Row(mainAxisSize: MainAxisSize.min, children: [
                      Container(width: 7, height: 7, decoration: BoxDecoration(
                        color: statusColor, shape: BoxShape.circle,
                      )),
                      const SizedBox(width: 8),
                      Text(statusText, style: TextStyle(
                        color: statusColor, fontSize: 10, letterSpacing: 1.3,
                        fontWeight: FontWeight.w700, fontFamily: 'monospace',
                      )),
                    ]),
                  ),
                ),
                const SizedBox(height: 9),
                Center(
                  child: Column(children: [
                    Text(
                      connected ? (tcpOnly ? 'Connected (TCP Only - UDP Disabled)' : hevUdp ? 'Connected (Hev UDP-over-TCP)' : 'Your connection is protected') : connecting ? 'Securing your connection' : 'Your connection is not protected',
                      textAlign: TextAlign.center,
                      style: TextStyle(
                        color: connected ? const Color(0xFF35E6A0) : connecting ? const Color(0xFFEE9800) : Colors.white70,
                        fontSize: 17, fontWeight: FontWeight.w800,
                      ),
                    ),
                    const SizedBox(height: 5),
                    Text(
                      connected ? (tcpOnly ? 'UDP relay unavailable; TCP via SOCKS5 is active' : hevUdp ? 'TCP and UDP are relayed through Hev SOCKS5 UDP-in-TCP' : 'TCP and UDP tunnel checks passed') : connecting ? 'Checking DNSTT, SSH and UDP gateway' : 'Choose a server and tap the connect button.',
                      textAlign: TextAlign.center,
                      style: const TextStyle(color: _muted, fontSize: 11),
                    ),
                  ]),
                ),
                const SizedBox(height: 18),
                Center(
                  child: SizedBox(
                    width: 248, height: 248,
                    child: Stack(alignment: Alignment.center, children: [
                      Container(
                        width: 240, height: 240,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _line, width: 1.5),
                        ),
                      ),
                      Container(
                        width: 220, height: 220,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _blue.withOpacity(.35), width: 2),
                          boxShadow: connected ? [BoxShadow(color: _blue.withOpacity(.16), blurRadius: 28)] : null,
                        ),
                      ),
                      _PulseRings(active: pulseActive, color: statusColor),
                      Container(
                        width: 166, height: 166,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          color: _panel,
                          border: Border.all(color: connected ? _blue : connecting ? const Color(0xFFEE9800) : _line, width: 2),
                          boxShadow: connected ? [BoxShadow(color: _blue.withOpacity(.25), blurRadius: 30)] : null,
                        ),
                        child: Material(
                          color: Colors.transparent,
                          child: InkWell(
                            customBorder: const CircleBorder(),
                            onTap: (vpn.status == VpnStatus.disconnecting || vpn.accessCodeRequired) ? null : () async {
                              if (vpn.status == VpnStatus.connecting || vpn.status == VpnStatus.degraded) {
                                await context.read<VpnProvider>().disconnect();
                                return;
                              }
                              if (connected) {
                                await context.read<VpnProvider>().disconnect();
                                return;
                              }
                              final selected = context.read<ServerProvider>().selected;
                              if (selected == null) {
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Chagua server kwanza kwenye Servers.')),
                                );
                                return;
                              }
                              await _connectWithEngineCheck(selected);
                            },
                            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                              Icon(
                                connecting ? Icons.sync : connected ? Icons.power_settings_new : Icons.power_settings_new,
                                size: 46,
                                color: connected ? _cyan : connecting ? const Color(0xFFEE9800) : _muted,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                vpn.status == VpnStatus.disconnecting ? 'DISCONNECTING' : connecting ? 'TAP TO CANCEL' : connected ? 'DISCONNECT' : 'CONNECT',
                                style: const TextStyle(color: Colors.white, fontSize: 13,
                                  fontWeight: FontWeight.w800, letterSpacing: 1.1),
                              ),
                              const SizedBox(height: 5),
                              Text(connected ? _duration(vpn.connectionTime) : vpn.status == VpnStatus.disconnecting ? 'STOPPING VPN...' : connecting ? 'HANDSHAKE • TAP TO STOP' : 'ETUZA VPN',
                                style: const TextStyle(color: _cyan, fontSize: 10, fontFamily: 'monospace')),
                            ]),
                          ),
                        ),
                      ),
                      Positioned(top: 2, child: Container(width: 7, height: 7,
                        decoration: const BoxDecoration(color: _cyan, shape: BoxShape.circle))),
                      Positioned(right: 2, child: Container(width: 6, height: 6,
                        decoration: const BoxDecoration(color: _blue, shape: BoxShape.circle))),
                      Positioned(bottom: 2, child: Container(width: 7, height: 7,
                        decoration: const BoxDecoration(color: _cyan, shape: BoxShape.circle))),
                    ]),
                  ),
                ),
                if (vpn.stage.isNotEmpty && vpn.lastError == null) ...[
                  const SizedBox(height: 12),
                  Container(
                    padding: const EdgeInsets.all(12),
                    decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(12), border: Border.all(color: _line)),
                    child: Row(children: [
                      Icon(vpn.lastError != null ? Icons.error_outline : Icons.info_outline,
                        color: vpn.lastError != null ? const Color(0xFFFF5451) : _cyan, size: 18),
                      const SizedBox(width: 9),
                      Expanded(child: Text(vpn.lastError ?? vpn.stage,
                        style: TextStyle(color: vpn.lastError != null ? const Color(0xFFFF7777) : _muted, fontSize: 12))),
                    ]),
                  ),
                ],
                const SizedBox(height: 20),
                Row(children: [
                  Expanded(child: _MetricCard(
                    icon: Icons.south_rounded, label: 'DOWNLOAD',
                    value: connected ? (downloadMbps < 1 ? (downloadMbps * 1000).toStringAsFixed(0) : downloadMbps.toStringAsFixed(2)) : '0.0',
                    unit: connected && downloadMbps < 1 ? 'Kbps' : 'Mbps',
                    foot: 'Total: ${_data(vpn.totalDownloadMb)}', accent: _cyan,
                  )),
                  const SizedBox(width: 12),
                  Expanded(child: _MetricCard(
                    icon: Icons.north_rounded, label: 'UPLOAD',
                    value: connected ? (uploadMbps < 1 ? (uploadMbps * 1000).toStringAsFixed(0) : uploadMbps.toStringAsFixed(2)) : '0.0',
                    unit: connected && uploadMbps < 1 ? 'Kbps' : 'Mbps',
                    foot: 'Total: ${_data(vpn.totalUploadMb)}', accent: _blue,
                  )),
                ]),
                const SizedBox(height: 16),
                _InfoCard(
                  icon: Icons.dns_outlined, eyebrow: 'CURRENT SERVER',
                  title: server?.name ?? 'No server selected',
                  subtitle: server == null ? 'Gusa hapa kuchagua server' : 'Server iliyochaguliwa',
                  trailing: server?.country ?? '—',
                  logoUrl: server?.logoUrl,
                  onTap: () => _showServerPicker(servers, vpn),
                ),
                const SizedBox(height: 10),
                _InfoCard(
                  icon: Icons.bolt, eyebrow: 'SELECTED PROTOCOL',
                  title: server == null ? 'DNSTT + SSH' : '${server.type.toUpperCase()} + SSH',
                  subtitle: 'DNS transport: ${server?.transport.toUpperCase() ?? 'UDP'}',
                  trailing: 'TUN',
                ),
                      ]),
                    ),
                  ),
                ),
              ),
            ),
              ],
            ),
          ),
          if (_showFloatingLogs)
            Positioned(
              left: 14,
              right: 14,
              bottom: 76,
              child: Material(
                color: const Color(0xFF101820),
                elevation: 18,
                borderRadius: BorderRadius.circular(16),
                clipBehavior: Clip.antiAlias,
                child: Container(
                  padding: const EdgeInsets.all(13),
                  decoration: BoxDecoration(
                    border: Border.all(color: vpn.lastError != null
                        ? const Color(0xFF8F3939) : _line),
                    borderRadius: BorderRadius.circular(16),
                  ),
                  child: Column(
                    mainAxisSize: MainAxisSize.min,
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Row(children: [
                        const Icon(Icons.terminal, color: Color(0xFF56D6A5), size: 18),
                        const SizedBox(width: 8),
                        const Expanded(child: Text('VPN CONNECTION LOGS',
                          style: TextStyle(color: Colors.white, fontSize: 11,
                            fontWeight: FontWeight.w800, letterSpacing: .5))),
                        Text(vpn.lastError != null ? 'FAILED' : statusText,
                          style: TextStyle(color: statusColor, fontSize: 10,
                            fontWeight: FontWeight.bold)),
                        IconButton(
                          tooltip: 'Close logs',
                          visualDensity: VisualDensity.compact,
                          onPressed: () => setState(() => _showFloatingLogs = false),
                          icon: const Icon(Icons.close, color: Colors.white70, size: 19),
                        ),
                      ]),
                      const SizedBox(height: 6),
                      ConstrainedBox(
                        constraints: const BoxConstraints(maxHeight: 210),
                        child: SingleChildScrollView(
                          reverse: true,
                          child: SelectableText(
                            allLogs.isEmpty ? 'No logs available yet.' : allLogs.join('\n'),
                            style: const TextStyle(color: Color(0xFFB8C3D1),
                              fontSize: 10, height: 1.4, fontFamily: 'monospace'),
                          ),
                        ),
                      ),
                    ],
                  ),
                ),
              ),
            ),
          Positioned(
            right: 17,
            bottom: 14,
            child: FloatingActionButton.small(
              heroTag: 'home-floating-logs',
              tooltip: _showFloatingLogs ? 'Close logs' : 'Open logs',
              backgroundColor: _showFloatingLogs ? const Color(0xFF244637) : _panelHigh,
              foregroundColor: _cyan,
              elevation: 8,
              onPressed: () => setState(() => _showFloatingLogs = !_showFloatingLogs),
              child: Icon(_showFloatingLogs ? Icons.close : Icons.terminal, size: 21),
            ),
          ),
        ],
      ),
    );
  }
}

class _PulseRings extends StatefulWidget {
  final bool active;
  final Color color;

  const _PulseRings({required this.active, required this.color});

  @override
  State<_PulseRings> createState() => _PulseRingsState();
}

class _PulseRingsState extends State<_PulseRings>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 1800),
  );

  @override
  void initState() {
    super.initState();
    if (widget.active) _controller.repeat();
  }

  @override
  void didUpdateWidget(covariant _PulseRings oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (widget.active && !oldWidget.active) {
      _controller.repeat();
    } else if (!widget.active && oldWidget.active) {
      _controller.stop();
      _controller.value = 0;
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (!widget.active) return const SizedBox.shrink();

    return IgnorePointer(
      child: SizedBox(
        width: 248,
        height: 248,
        child: AnimatedBuilder(
          animation: _controller,
          builder: (context, _) => Stack(
            alignment: Alignment.center,
            children: List<Widget>.generate(3, (index) {
              final progress = (_controller.value + index / 3) % 1;
              final diameter = 166 + (82 * progress);
              final opacity = (1 - progress) * 0.48;
              return Container(
                width: diameter,
                height: diameter,
                decoration: BoxDecoration(
                  shape: BoxShape.circle,
                  border: Border.all(
                    color: widget.color.withOpacity(opacity),
                    width: 2.2,
                  ),
                ),
              );
            }),
          ),
        ),
      ),
    );
  }
}

class _MetricCard extends StatelessWidget {
  final IconData icon;
  final String label, value, unit, foot;
  final Color accent;
  const _MetricCard({required this.icon, required this.label, required this.value,
    required this.unit, required this.foot, required this.accent});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(16),
    decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(label, style: const TextStyle(color: _muted, fontSize: 10, letterSpacing: .7))),
        Icon(icon, size: 18, color: accent),
      ]),
      const SizedBox(height: 14),
      Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
        Text(value, style: const TextStyle(color: Colors.white, fontSize: 24, fontWeight: FontWeight.w700, fontFamily: 'monospace')),
        const SizedBox(width: 5),
        Text(unit, style: const TextStyle(color: _muted, fontSize: 9)),
      ]),
      const SizedBox(height: 5),
      Text(foot, style: const TextStyle(color: _muted, fontSize: 10)),
    ]),
  );
}

class _InfoCard extends StatelessWidget {
  final IconData icon;
  final String eyebrow, title, subtitle, trailing;
  final String? logoUrl;
  final VoidCallback? onTap;
  const _InfoCard({required this.icon, required this.eyebrow, required this.title,
    required this.subtitle, required this.trailing, this.logoUrl, this.onTap});

  @override
  Widget build(BuildContext context) => Material(
    color: _panel,
    borderRadius: BorderRadius.circular(14),
    child: InkWell(
      onTap: onTap,
      borderRadius: BorderRadius.circular(14),
      child: Container(
        padding: const EdgeInsets.all(14),
        decoration: BoxDecoration(borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
        child: Row(children: [
          Container(
            width: 42,
            height: 42,
            clipBehavior: Clip.antiAlias,
            decoration: BoxDecoration(
              color: _blue.withOpacity(.14),
              borderRadius: BorderRadius.circular(11),
            ),
            child: NetworkLogo(
              fallbackUrl: logoUrl,
              fallbackLabel: '$title $subtitle $trailing',
              size: 42,
              fallbackIcon: icon,
            ),
          ),
          const SizedBox(width: 12),
          Expanded(child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
            Text(eyebrow, style: const TextStyle(color: _muted, fontSize: 9, letterSpacing: .9)),
            const SizedBox(height: 4),
            Text(title, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14)),
            const SizedBox(height: 3),
            Text(subtitle, maxLines: 1, overflow: TextOverflow.ellipsis,
              style: const TextStyle(color: _muted, fontSize: 10)),
          ])),
          const SizedBox(width: 8),
          Text(trailing, style: const TextStyle(color: _cyan, fontSize: 10, fontFamily: 'monospace')),
          if (onTap != null) ...[
            const SizedBox(width: 4),
            const Icon(Icons.expand_more, color: _cyan, size: 18),
          ],
        ]),
      ),
    ),
  );
}

class _MovingBrandText extends StatefulWidget {
  const _MovingBrandText();

  @override
  State<_MovingBrandText> createState() => _MovingBrandTextState();
}

class _MovingBrandTextState extends State<_MovingBrandText>
    with SingleTickerProviderStateMixin {
  late final AnimationController _controller = AnimationController(
    vsync: this,
    duration: const Duration(milliseconds: 2200),
  )..repeat(reverse: true);

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) => AnimatedBuilder(
    animation: _controller,
    builder: (context, child) => Transform.translate(
      offset: Offset((_controller.value - .5) * 9, 0),
      child: child,
    ),
    child: const Text('ETUZA TUNNEL PLUS', style: TextStyle(
      color: Colors.white,
      fontWeight: FontWeight.w800,
      fontSize: 14,
      letterSpacing: .7,
    )),
  );
}
// CI validation after the home layout syntax fix.
