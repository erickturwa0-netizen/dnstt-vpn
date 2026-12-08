import 'package:flutter/material.dart';
import 'package:provider/provider.dart';
import 'package:shared_preferences/shared_preferences.dart';
import '../providers/vpn_provider.dart';
import '../providers/server_provider.dart';
import '../utils/dns_validator.dart';

const _bg = Color(0xFF050D09);
const _panel = Color(0xFF0D1D17);
const _panelHigh = Color(0xFF142A20);
const _blue = Color(0xFF16C784);
const _cyan = Color(0xFF35E6A0);
const _muted = Color(0xFFA3ABBF);
const _line = Color(0xFF1E4532);

class _BoosterMetric extends StatelessWidget {
  const _BoosterMetric({required this.value, required this.label});

  final String value;
  final String label;

  @override
  Widget build(BuildContext context) {
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 9, horizontal: 5),
      decoration: BoxDecoration(
        color: _bg,
        borderRadius: BorderRadius.circular(9),
        border: Border.all(color: _line),
      ),
      child: Column(children: [
        Text(value, style: const TextStyle(color: _cyan, fontSize: 18, fontWeight: FontWeight.w900)),
        const SizedBox(height: 2),
        Text(label, textAlign: TextAlign.center, style: const TextStyle(color: _muted, fontSize: 9)),
      ]),
    );
  }
}

class HomeScreen extends StatefulWidget {
  const HomeScreen({super.key});

  @override
  State<HomeScreen> createState() => _HomeScreenState();
}

class _HomeScreenState extends State<HomeScreen> {
  bool _showFloatingLogs = false;
  bool _accessDialogVisible = false;
  bool _superDnsEnabled = false;
  int _superDnsFrequency = 3;
  bool _superDnsLoading = true;
  bool _superDnsSaving = false;
  final TextEditingController _superDnsResolver = TextEditingController(text: '169.255.187.58:53');

  @override
  void initState() {
    super.initState();
    _loadSuperDnsSettings();
  }

  @override
  void dispose() {
    _superDnsResolver.dispose();
    super.dispose();
  }

  Future<void> _loadSuperDnsSettings() async {
    final prefs = await SharedPreferences.getInstance();
    var savedResolver = (prefs.getString('home_superdns_resolver') ?? '169.255.187.58:53').trim();
    // Migrate the previous app default, but preserve any other user-entered resolver.
    if (const {'8.8.8.8', '8.8.8.8:53', 'udp://8.8.8.8'}.contains(savedResolver.toLowerCase())) {
      savedResolver = '169.255.187.58:53';
      await prefs.setString('home_superdns_resolver', savedResolver);
    }
    if (!mounted) return;
    setState(() {
      _superDnsEnabled = prefs.getBool('home_superdns_enabled') ?? false;
      _superDnsResolver.text = savedResolver;
      _superDnsFrequency = ((prefs.getInt('home_superdns_frequency') ?? 3).clamp(1, 10)).toInt();
      _superDnsLoading = false;
    });
  }

  Future<void> _saveSuperDnsSettings({bool validateResolver = true}) async {
    if (validateResolver && _superDnsEnabled) {
      final error = DnsValidator.validate(_superDnsResolver.text);
      if (error != null) {
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
        return;
      }
    }
    setState(() => _superDnsSaving = true);
    try {
      final prefs = await SharedPreferences.getInstance();
      await prefs.setBool('home_superdns_enabled', _superDnsEnabled);
      await prefs.setString('home_superdns_resolver', DnsValidator.normalize(_superDnsResolver.text));
      await prefs.setInt('home_superdns_frequency', _superDnsFrequency);
      if (!mounted) return;
      setState(() => _superDnsSaving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(
        content: Text(_superDnsEnabled
            ? 'SuperDNS settings saved. Will apply on next VPN connection.'
            : 'SuperDNS disabled. Profile DNS will be used.'),
      ));
    } catch (e) {
      if (!mounted) return;
      setState(() => _superDnsSaving = false);
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Could not save SuperDNS: $e')));
    }
  }

  Future<void> _editSuperDnsSettings() async {
    final resolver = TextEditingController(text: _superDnsResolver.text);
    var frequency = _superDnsFrequency;
    String? resolverError;

    try {
      final saved = await showDialog<bool>(
        context: context,
        builder: (dialogContext) => StatefulBuilder(
          builder: (dialogContext, setDialogState) => AlertDialog(
            backgroundColor: _panel,
            title: const Text('EDIT SUPER DNS', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800)),
            content: SingleChildScrollView(
              child: Column(
                mainAxisSize: MainAxisSize.min,
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  TextField(
                    controller: resolver,
                    keyboardType: TextInputType.url,
                    autocorrect: false,
                    enableSuggestions: false,
                    style: const TextStyle(color: Colors.white),
                    onChanged: (_) {
                      if (resolverError != null) {
                        setDialogState(() => resolverError = null);
                      }
                    },
                    decoration: InputDecoration(
                      labelText: 'DNS Resolver',
                      hintText: '169.255.187.58:53',
                      errorText: resolverError,
                      labelStyle: const TextStyle(color: _cyan),
                      hintStyle: const TextStyle(color: _muted, fontSize: 11),
                      filled: true,
                      fillColor: _bg,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                  ),
                  const SizedBox(height: 16),
                  DropdownButtonFormField<int>(
                    value: frequency,
                    dropdownColor: _panelHigh,
                    decoration: InputDecoration(
                      labelText: 'Resolver retry checks',
                      labelStyle: const TextStyle(color: _cyan),
                      filled: true,
                      fillColor: _bg,
                      border: OutlineInputBorder(borderRadius: BorderRadius.circular(10)),
                    ),
                    items: List.generate(10, (index) => index + 1)
                        .map((value) => DropdownMenuItem<int>(
                              value: value,
                              child: Text('$value', style: const TextStyle(color: Colors.white)),
                            ))
                        .toList(),
                    onChanged: (value) {
                      if (value != null) setDialogState(() => frequency = value);
                    },
                  ),
                  const SizedBox(height: 12),
                  const Text(
                    'SuperDNS selects a UDP resolver for the active DNSTT connection. It is not a standalone VPN tunnel.',
                    style: TextStyle(color: _muted, fontSize: 11, height: 1.4),
                  ),
                ],
              ),
            ),
            actions: [
              TextButton(
                onPressed: () => Navigator.of(dialogContext).pop(false),
                child: const Text('CANCEL'),
              ),
              FilledButton(
                onPressed: () {
                  final error = DnsValidator.validate(resolver.text);
                  if (error != null) {
                    setDialogState(() => resolverError = error);
                    return;
                  }
                  Navigator.of(dialogContext).pop(true);
                },
                child: const Text('SAVE'),
              ),
            ],
          ),
        ),
      );

      if (saved == true && mounted) {
        setState(() {
          _superDnsResolver.text = DnsValidator.normalize(resolver.text);
          _superDnsFrequency = frequency;
        });
        await _saveSuperDnsSettings();
      }
    } finally {
      resolver.dispose();
    }
  }

  Widget _superDnsCard(bool connected) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: _superDnsEnabled ? _cyan.withOpacity(.55) : _line),
        boxShadow: _superDnsEnabled
            ? [BoxShadow(color: _cyan.withOpacity(.08), blurRadius: 16)]
            : null,
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(color: _blue.withOpacity(.14), borderRadius: BorderRadius.circular(10)),
            child: const Icon(Icons.dns, color: _cyan),
          ),
          const SizedBox(width: 10),
          const Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('SUPER DNS', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, letterSpacing: .8)),
              SizedBox(height: 3),
              Text('Independent DNS profile for DNSTT', style: TextStyle(color: _muted, fontSize: 10)),
            ],
          )),
          Switch(
            value: _superDnsEnabled,
            activeColor: _cyan,
            onChanged: (_superDnsLoading || _superDnsSaving) ? null : (value) async {
              if (value) {
                final error = DnsValidator.validate(_superDnsResolver.text);
                if (error != null) {
                  ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text(error)));
                  return;
                }
              }
              setState(() => _superDnsEnabled = value);
              await _saveSuperDnsSettings(validateResolver: value);
            },
          ),
          PopupMenuButton<String>(
            tooltip: 'SuperDNS options',
            icon: const Icon(Icons.more_vert, color: _muted),
            onSelected: (action) {
              if (action == 'edit') _editSuperDnsSettings();
            },
            itemBuilder: (menuContext) => const [
              PopupMenuItem<String>(
                value: 'edit',
                child: Row(children: [
                  Icon(Icons.edit_outlined, size: 18),
                  SizedBox(width: 10),
                  Text('Edit'),
                ]),
              ),
            ],
          ),
        ]),
        if (_superDnsLoading || _superDnsSaving)
          const Padding(
            padding: EdgeInsets.only(top: 8),
            child: LinearProgressIndicator(minHeight: 2),
          ),
        const SizedBox(height: 6),
        Text(
          _superDnsEnabled
              ? 'ON • ${_superDnsResolver.text} • checks: $_superDnsFrequency'
              : 'OFF • ${_superDnsResolver.text}',
          style: const TextStyle(color: _muted, fontSize: 11),
        ),
        if (_superDnsEnabled)
          Padding(
            padding: const EdgeInsets.only(top: 5),
            child: Text(
              connected
                  ? 'Changes apply after disconnecting and reconnecting.'
                  : 'Uses the configured resolver first, then connection fallbacks if it is unreachable.',
              style: const TextStyle(color: _muted, fontSize: 10, height: 1.35),
            ),
          ),
      ]),
    );
  }

  Widget _boosterStatusCard(bool connected) {
    return Container(
      padding: const EdgeInsets.all(14),
      decoration: BoxDecoration(
        color: _panel,
        borderRadius: BorderRadius.circular(14),
        border: Border.all(color: connected ? _cyan.withOpacity(.55) : _line),
      ),
      child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
        Row(children: [
          Container(
            width: 38,
            height: 38,
            decoration: BoxDecoration(
              color: _cyan.withOpacity(.13),
              borderRadius: BorderRadius.circular(10),
            ),
            child: const Icon(Icons.speed_rounded, color: _cyan),
          ),
          const SizedBox(width: 10),
          const Expanded(child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text('ETUZA BOOSTER',
                style: TextStyle(color: Colors.white, fontWeight: FontWeight.w800, letterSpacing: .8)),
              SizedBox(height: 3),
              Text('Automatic DNS and connection optimization',
                style: TextStyle(color: _muted, fontSize: 10)),
            ],
          )),
          Container(
            padding: const EdgeInsets.symmetric(horizontal: 9, vertical: 5),
            decoration: BoxDecoration(
              color: connected ? _cyan.withOpacity(.14) : Colors.white.withOpacity(.06),
              borderRadius: BorderRadius.circular(20),
            ),
            child: Text(
              connected ? 'ACTIVE' : 'READY',
              style: TextStyle(
                color: connected ? _cyan : _muted,
                fontSize: 10,
                fontWeight: FontWeight.w800,
              ),
            ),
          ),
        ]),
        const SizedBox(height: 12),
        const Row(children: [
          Expanded(child: _BoosterMetric(value: '20', label: 'DNS workers')),
          SizedBox(width: 8),
          Expanded(child: _BoosterMetric(value: '50', label: 'Queued queries')),
          SizedBox(width: 8),
          Expanded(child: _BoosterMetric(value: '20', label: 'Pooled channels')),
        ]),
        const SizedBox(height: 10),
        const Text(
          'Reuses DNS-over-TCP connections through SSH to reduce repeated setup time. UDP/443 receives a fast TCP-fallback signal for apps that support fallback.',
          style: TextStyle(color: _muted, fontSize: 10, height: 1.4),
        ),
        const SizedBox(height: 5),
        const Text(
          'Note: this does not create extra internet bandwidth. General UDP/voice/gaming traffic still needs a UDP relay on the VPN server.',
          style: TextStyle(color: Colors.white54, fontSize: 10, height: 1.4),
        ),
      ]),
    );
  }


  String _duration(Duration d) {
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  String _data(double mb) => mb >= 1024
      ? '${(mb / 1024).toStringAsFixed(2)} GB'
      : '${mb.toStringAsFixed(1)} MB';

  Future<void> _showAccessCodeDialog(VpnProvider vpn) async {
    final controller = TextEditingController();
    String? errorText;
    bool submitting = false;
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
                const Text('Your connection grace period has ended. Enter the one-time code supplied by the ETUZA administrator. The code is linked to this device.', style: TextStyle(color: _muted, fontSize: 12, height: 1.45)),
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
      controller.dispose();
    }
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
              padding: const EdgeInsets.fromLTRB(16, 20, 16, 110),
              sliver: SliverList.list(children: [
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
                    width: 232, height: 232,
                    child: Stack(alignment: Alignment.center, children: [
                      Container(
                        width: 224, height: 224,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _line, width: 1.5),
                        ),
                      ),
                      Container(
                        width: 204, height: 204,
                        decoration: BoxDecoration(
                          shape: BoxShape.circle,
                          border: Border.all(color: _blue.withOpacity(.35), width: 2),
                          boxShadow: connected ? [BoxShadow(color: _blue.withOpacity(.16), blurRadius: 28)] : null,
                        ),
                      ),
                      Container(
                        width: 150, height: 150,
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
                            onTap: (connecting || vpn.accessCodeRequired) ? null : () async {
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
                              await context.read<VpnProvider>().connect(selected);
                            },
                            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
                              Icon(
                                connecting ? Icons.sync : connected ? Icons.power_settings_new : Icons.power_settings_new,
                                size: 42,
                                color: connected ? _cyan : connecting ? const Color(0xFFEE9800) : _muted,
                              ),
                              const SizedBox(height: 8),
                              Text(
                                connecting ? 'PLEASE WAIT' : connected ? 'DISCONNECT' : 'CONNECT',
                                style: const TextStyle(color: Colors.white, fontSize: 12,
                                  fontWeight: FontWeight.w800, letterSpacing: 1.1),
                              ),
                              const SizedBox(height: 5),
                              Text(connected ? _duration(vpn.connectionTime) : connecting ? 'HANDSHAKE...' : 'ETUZA VPN',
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
                if (vpn.stage.isNotEmpty || vpn.lastError != null) ...[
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
                _superDnsCard(connected),
                const SizedBox(height: 12),
                _boosterStatusCard(connected),
                const SizedBox(height: 12),
                _InfoCard(
                  icon: Icons.dns_outlined, eyebrow: 'CURRENT SERVER',
                  title: server?.name ?? 'No server selected',
                  subtitle: server == null ? 'Open Servers to choose a server' : server.domain,
                  trailing: server?.country ?? '—',
                  onTap: () => ScaffoldMessenger.of(context).showSnackBar(
                    const SnackBar(content: Text('Tumia kichupo cha Servers kuchagua server.')),
                  ),
                ),
                const SizedBox(height: 10),
                _InfoCard(
                  icon: Icons.bolt, eyebrow: 'SELECTED PROTOCOL',
                  title: server == null ? 'DNSTT + SSH' : '${server.type.toUpperCase()} + SSH',
                  subtitle: 'DNS transport: ${server?.transport.toUpperCase() ?? 'UDP'}',
                  trailing: 'TUN',
                ),
                const SizedBox(height: 12),
                Container(
                  padding: const EdgeInsets.all(14),
                  decoration: BoxDecoration(color: _panel.withOpacity(.7), borderRadius: BorderRadius.circular(13), border: Border.all(color: _line)),
                  child: Row(children: [
                    const Icon(Icons.verified_user_outlined, color: _cyan, size: 19),
                    const SizedBox(width: 10),
                    const Expanded(child: Text('VPN connection status is linked to the Android tunnel service.',
                      style: TextStyle(color: _muted, fontSize: 11, height: 1.4))),
                    Text(connected ? 'ACTIVE' : 'IDLE', style: TextStyle(
                      color: statusColor, fontSize: 9, fontWeight: FontWeight.bold, letterSpacing: 1,
                    )),
                  ]),
                ),
                const SizedBox(height: 10),
                if (servers.loading)
                  const Center(child: Padding(padding: EdgeInsets.all(12), child: CircularProgressIndicator(strokeWidth: 2))),
                if (!servers.loading && servers.error != null)
                  Text('Server update: ${servers.error}', style: const TextStyle(color: Colors.orangeAccent, fontSize: 11)),
              ]),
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
                            vpn.logs.isEmpty ? 'No logs available yet.' : vpn.logs.join('\\n'),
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

class _MetricCard extends StatelessWidget {
  final IconData icon;
  final String label, value, unit, foot;
  final Color accent;
  const _MetricCard({required this.icon, required this.label, required this.value,
    required this.unit, required this.foot, required this.accent});

  @override
  Widget build(BuildContext context) => Container(
    padding: const EdgeInsets.all(14),
    decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(14), border: Border.all(color: _line)),
    child: Column(crossAxisAlignment: CrossAxisAlignment.start, children: [
      Row(children: [
        Expanded(child: Text(label, style: const TextStyle(color: _muted, fontSize: 10, letterSpacing: .7))),
        Icon(icon, size: 17, color: accent),
      ]),
      const SizedBox(height: 12),
      Row(crossAxisAlignment: CrossAxisAlignment.baseline, textBaseline: TextBaseline.alphabetic, children: [
        Text(value, style: const TextStyle(color: Colors.white, fontSize: 22, fontWeight: FontWeight.w700, fontFamily: 'monospace')),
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
  final VoidCallback? onTap;
  const _InfoCard({required this.icon, required this.eyebrow, required this.title,
    required this.subtitle, required this.trailing, this.onTap});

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
          Container(width: 42, height: 42, decoration: BoxDecoration(
            color: _blue.withOpacity(.14), borderRadius: BorderRadius.circular(11),
          ), child: Icon(icon, color: _cyan, size: 22)),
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
