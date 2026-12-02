import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/server.dart';
import '../providers/server_provider.dart';
import '../utils/dns_validator.dart';
import '../utils/hardware_id.dart';

class AddConfigScreen extends StatefulWidget {
  final Server? edit;
  const AddConfigScreen({super.key, this.edit});
  @override
  State<AddConfigScreen> createState() => _AddConfigScreenState();
}

class _AddConfigScreenState extends State<AddConfigScreen> {
  late final _name = TextEditingController(text: widget.edit?.name);
  late final _domain = TextEditingController(text: widget.edit?.domain);
  late final _pubkey = TextEditingController(text: widget.edit?.pubkey);
  late final _user = TextEditingController(text: widget.edit?.sshUser);
  late final _pass = TextEditingController(text: widget.edit?.sshPass);
  late final _dns = TextEditingController(text: widget.edit?.nameserver ?? '8.8.8.8:53');
  final _cloudConfigUrl = TextEditingController();
  bool _cloudImporting = false;
  bool _obscure = true;
  String _dnsTransport = 'udp';
  bool _authoritativeMode = true;
  bool _autoTune = true;
  String _dnsQuerySize = 'Full';
  String _tunnelType = 'dnstt';
  late final _vlessHost = TextEditingController(text: widget.edit?.vlessHost ?? 'umc-cdn.secb2b.com');
  late final _vlessPort = TextEditingController(text: (widget.edit?.vlessPort ?? 443).toString());
  late final _vlessUuid = TextEditingController(text: widget.edit?.vlessUuid ?? 'ca5951d1-1c80-5e19-9242-26939872937e');
  late final _vlessSni = TextEditingController(text: widget.edit?.vlessSni ?? 'd233e9p71h54um.cloudfront.net');
  late final _vlessHostHeader = TextEditingController(text: widget.edit?.vlessHostHeader ?? 'd233e9p71h54um.cloudfront.net');
  late final _vlessPath = TextEditingController(text: widget.edit?.vlessPath ?? '/vless');
  late final _vlessNetwork = TextEditingController(text: widget.edit?.vlessNetwork ?? 'ws');
  late final _vlessSecurity = TextEditingController(text: widget.edit?.vlessSecurity ?? 'tls');
  late final _vlessFingerprint = TextEditingController(text: widget.edit?.vlessFingerprint ?? 'chrome');
  bool _vlessAllowInsecure = true;
  bool _hardwareIdLock = false;
  late final _hardwareId = TextEditingController(text: widget.edit?.hardwareId ?? '');
  bool _loadingHardwareId = false;
  
  @override
  void initState() {
    super.initState();
    _tunnelType = widget.edit?.type == 'vless' ? 'vless' : 'dnstt';
    _vlessAllowInsecure = widget.edit?.vlessAllowInsecure ?? true;
    _dnsTransport = widget.edit?.dnsTransport ?? 'udp';
    _authoritativeMode = widget.edit?.authoritativeMode ?? true;
    _autoTune = widget.edit?.autoTune ?? true;
    _dnsQuerySize = widget.edit?.dnsQuerySize ?? 'Full';
    _hardwareIdLock = widget.edit?.hardwareIdLock ?? false;
    if (_hardwareIdLock && _hardwareId.text.isEmpty) _loadCurrentHardwareId();
  }
  String? _dnsError;

  @override
  void dispose() {
    _cloudConfigUrl.dispose();
    _hardwareId.dispose();
    _name.dispose();
    _domain.dispose();
    _pubkey.dispose();
    _user.dispose();
    _pass.dispose();
    _dns.dispose();
    _vlessHost.dispose();
    _vlessPort.dispose();
    _vlessUuid.dispose();
    _vlessSni.dispose();
    _vlessHostHeader.dispose();
    _vlessPath.dispose();
    _vlessNetwork.dispose();
    _vlessSecurity.dispose();
    _vlessFingerprint.dispose();
    super.dispose();
  }

  Future<void> _importCloudConfig() async {
    if (_cloudImporting) return;
    setState(() => _cloudImporting = true);
    try {
      final count = await context.read<ServerProvider>().importCloudConfig(_cloudConfigUrl.text);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Imported $count profile(s) from Cloud Config')),
      );
      Navigator.pop(context);
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Cloud Config import failed: $e')),
      );
    } finally {
      if (mounted) setState(() => _cloudImporting = false);
    }
  }

  Future<void> _loadCurrentHardwareId() async {
    setState(() => _loadingHardwareId = true);
    try {
      final info = await HardwareId.getCurrentInfo();
      if (!mounted) return;
      setState(() => _hardwareId.text = info.toShareText());
    } catch (e) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not read Hardware ID: $e')),
      );
    } finally {
      if (mounted) setState(() => _loadingHardwareId = false);
    }
  }

  bool get _canSave =>
      _name.text.trim().isNotEmpty && (_tunnelType == 'vless'
          ? _vlessHost.text.trim().isNotEmpty && _vlessUuid.text.trim().isNotEmpty &&
              (int.tryParse(_vlessPort.text.trim()) ?? 0) > 0 && (int.tryParse(_vlessPort.text.trim()) ?? 0) <= 65535
          : _domain.text.trim().isNotEmpty &&
              _pubkey.text.trim().isNotEmpty &&
              _user.text.trim().isNotEmpty &&
              _pass.text.trim().isNotEmpty &&
              DnsValidator.isValid(_dns.text)) &&
      (!_hardwareIdLock || HardwareId.isValidShareText(_hardwareId.text));



  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.edit != null ? 'Edit Config' : 'Add Custom Config')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          Card(
            child: Padding(
              padding: const EdgeInsets.all(14),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  const Row(
                    children: [
                      Icon(Icons.cloud_download_outlined, color: Color(0xFF00C853)),
                      SizedBox(width: 8),
                      Text('IMPORT FROM CLOUD CONFIG', style: TextStyle(fontWeight: FontWeight.bold)),
                    ],
                  ),
                  const SizedBox(height: 8),
                  const Text(
                    'Paste the published ETUZA Server Manager Cloud Config URL. DNSTT and VLESS profiles are supported.',
                    style: TextStyle(fontSize: 12, color: Colors.white70),
                  ),
                  const SizedBox(height: 10),
                  TextField(
                    controller: _cloudConfigUrl,
                    keyboardType: TextInputType.url,
                    decoration: const InputDecoration(
                      labelText: 'Cloud Config URL',
                      hintText: 'https://your-server-manager/configs.json',
                      prefixIcon: Icon(Icons.link),
                      border: OutlineInputBorder(),
                    ),
                    onChanged: (_) => setState(() {}),
                  ),
                  const SizedBox(height: 10),
                  SizedBox(
                    width: double.infinity,
                    child: OutlinedButton.icon(
                      onPressed: _cloudImporting || _cloudConfigUrl.text.trim().isEmpty
                          ? null
                          : _importCloudConfig,
                      icon: _cloudImporting
                          ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                          : const Icon(Icons.cloud_download),
                      label: Text(_cloudImporting ? 'IMPORTING...' : 'IMPORT CLOUD CONFIG'),
                    ),
                  ),
                ],
              ),
            ),
          ),
          const SizedBox(height: 16),
          TextField(controller: _name, decoration: const InputDecoration(labelText: 'Config Name'), onChanged: (_) => setState(() {})),
          const SizedBox(height: 12),
          Card(
            child: Padding(
              padding: const EdgeInsets.all(12),
              child: Column(
                crossAxisAlignment: CrossAxisAlignment.start,
                children: [
                  Align(
                    alignment: Alignment.centerLeft,
                    child: OutlinedButton.icon(
                      onPressed: _loadingHardwareId ? null : () async {
                        try {
                          final info = await HardwareId.getCurrentInfo();
                          await Clipboard.setData(ClipboardData(text: info.toShareText()));
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            const SnackBar(content: Text('Your device HWID copied. Send it to the config creator.')),
                          );
                        } catch (e) {
                          if (!mounted) return;
                          ScaffoldMessenger.of(context).showSnackBar(
                            SnackBar(content: Text('Could not copy HWID: $e')),
                          );
                        }
                      },
                      icon: const Icon(Icons.copy),
                      label: const Text('COPY MY HWID'),
                    ),
                  ),
                  const SizedBox(height: 8),
                  CheckboxListTile(
                    contentPadding: EdgeInsets.zero,
                    controlAffinity: ListTileControlAffinity.leading,
                    title: const Text('Lock Config with Hardware ID'),
                    subtitle: const Text('Encrypt the exported etv:// config for one authorized phone only.'),
                    value: _hardwareIdLock,
                    onChanged: (value) async {
                      setState(() => _hardwareIdLock = value ?? false);
                      if (_hardwareIdLock && _hardwareId.text.trim().isEmpty) {
                        await _loadCurrentHardwareId();
                      }
                    },
                  ),
                  if (_hardwareIdLock) ...[
                    TextField(
                      controller: _hardwareId,
                      minLines: 2,
                      maxLines: 4,
                      decoration: InputDecoration(
                        labelText: 'Authorized Hardware ID / Device Key',
                        helperText: 'Paste the full device key copied from the recipient phone. The private key never leaves that phone.',
                        suffixIcon: IconButton(
                          tooltip: 'Paste target device ID',
                          icon: const Icon(Icons.content_paste),
                          onPressed: () async {
                            final clip = await Clipboard.getData(Clipboard.kTextPlain);
                            if (clip?.text != null) {
                              _hardwareId.text = clip!.text!.trim();
                              setState(() {});
                            }
                          },
                        ),
                      ),
                      onChanged: (_) => setState(() {}),
                    ),
                    const SizedBox(height: 8),
                    Row(
                      children: [
                        Expanded(
                          child: OutlinedButton.icon(
                            onPressed: _loadingHardwareId ? null : _loadCurrentHardwareId,
                            icon: _loadingHardwareId
                                ? const SizedBox(width: 16, height: 16, child: CircularProgressIndicator(strokeWidth: 2))
                                : const Icon(Icons.phone_android),
                            label: const Text('USE THIS PHONE'),
                          ),
                        ),
                        const SizedBox(width: 8),
                        Expanded(
                          child: FilledButton.icon(
                            onPressed: _loadingHardwareId ? null : () async {
                              try {
                                final info = await HardwareId.getCurrentInfo();
                                await Clipboard.setData(ClipboardData(text: info.toShareText()));
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  const SnackBar(content: Text('Hardware ID copied. Send it to the config creator.')),
                                );
                              } catch (e) {
                                if (!mounted) return;
                                ScaffoldMessenger.of(context).showSnackBar(
                                  SnackBar(content: Text('Copy failed: $e')),
                                );
                              }
                            },
                            icon: const Icon(Icons.copy),
                            label: const Text('COPY ID'),
                          ),
                        ),
                      ],
                    ),
                  ],
                ],
              ),
            ),
          ),
          const SizedBox(height: 12),
          DropdownButtonFormField<String>(
            value: _tunnelType,
            decoration: const InputDecoration(labelText: 'Tunnel Type'),
            items: const [
              DropdownMenuItem(value: 'dnstt', child: Text('DNSTT')),
              DropdownMenuItem(value: 'vless', child: Text('VLESS WS + TLS')),
            ],
            onChanged: (value) => setState(() => _tunnelType = value ?? 'dnstt'),
          ),
          const SizedBox(height: 12),
          if (_tunnelType == 'vless') ...[
            TextField(controller: _vlessHost, decoration: const InputDecoration(labelText: 'Server / Host'), onChanged: (_) => setState(() {})),
            const SizedBox(height: 10),
            TextField(controller: _vlessPort, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'Port'), onChanged: (_) => setState(() {})),
            const SizedBox(height: 10),
            TextField(controller: _vlessUuid, decoration: const InputDecoration(labelText: 'UUID'), onChanged: (_) => setState(() {})),
            const SizedBox(height: 10),
            TextField(controller: _vlessSni, decoration: const InputDecoration(labelText: 'SNI')),
            const SizedBox(height: 10),
            TextField(controller: _vlessHostHeader, decoration: const InputDecoration(labelText: 'Host Header')),
            const SizedBox(height: 10),
            TextField(controller: _vlessPath, decoration: const InputDecoration(labelText: 'Path')),
            const SizedBox(height: 10),
            TextField(controller: _vlessNetwork, decoration: const InputDecoration(labelText: 'Network')),
            const SizedBox(height: 10),
            TextField(controller: _vlessSecurity, decoration: const InputDecoration(labelText: 'Security')),
            const SizedBox(height: 10),
            TextField(controller: _vlessFingerprint, decoration: const InputDecoration(labelText: 'Fingerprint')),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              title: const Text('Allow Insecure'),
              subtitle: const Text('Disables TLS certificate validation; use only with trusted endpoints.'),
              value: _vlessAllowInsecure,
              onChanged: (value) => setState(() => _vlessAllowInsecure = value),
            ),
          ],
          if (_tunnelType == 'dnstt') ...[
          TextField(controller: _domain, decoration: const InputDecoration(labelText: 'Server / Domain'), onChanged: (_) => setState(() {})),
          const SizedBox(height: 12),
          TextField(
            controller: _pubkey, maxLines: 3,
            decoration: InputDecoration(
              labelText: 'Public Key',
              suffixIcon: IconButton(
                icon: const Icon(Icons.content_paste),
                onPressed: () async {
                  final d = await Clipboard.getData(Clipboard.kTextPlain);
                  if (d?.text != null) { _pubkey.text = d!.text!; setState(() {}); }
                },
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(controller: _user, decoration: const InputDecoration(labelText: 'Username (SSH)'), onChanged: (_) => setState(() {})),
          const SizedBox(height: 12),
          TextField(
            controller: _pass, obscureText: _obscure,
            decoration: InputDecoration(
              labelText: 'Password (SSH)',
              suffixIcon: IconButton(
                icon: Icon(_obscure ? Icons.visibility : Icons.visibility_off),
                onPressed: () => setState(() => _obscure = !_obscure),
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: _dns,
            decoration: InputDecoration(
              labelText: 'DNS Resolver',
              hintText: '8.8.8.8:53',
              errorText: _dnsError,
            ),
            onChanged: (v) => setState(() => _dnsError = v.isEmpty ? null : DnsValidator.validate(v)),
          ),
          const SizedBox(height: 18),
          const Divider(),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('SLIPNET DNS SETTINGS',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          ),
          DropdownButtonFormField<String>(
            value: _dnsTransport,
            decoration: const InputDecoration(
              labelText: 'DNS Transport',
              helperText: 'Chagua UDP, TCP, DoT, DoH, DoQ au DoH kupitia HTTP/3.',
            ),
            items: const [
              DropdownMenuItem(value: 'udp', child: Text('UDP')),
              DropdownMenuItem(value: 'tcp', child: Text('TCP')),
              DropdownMenuItem(value: 'dot', child: Text('DoT')),
              DropdownMenuItem(value: 'doh', child: Text('DoH')),
              DropdownMenuItem(value: 'doq', child: Text('DoQ (QUIC)')),
              DropdownMenuItem(value: 'doh3', child: Text('DoH over HTTP/3')),
            ],
            onChanged: (v) => setState(() => _dnsTransport = v ?? 'udp'),
          ),
          const SizedBox(height: 12),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Authoritative Mode'),
            subtitle: const Text('Aggressive query rate for faster speeds'),
            value: _authoritativeMode,
            onChanged: (v) => setState(() => _authoritativeMode = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Auto-Tune'),
            subtitle: const Text('Probe resolver at connect time to pick query length'),
            value: _autoTune,
            onChanged: (v) => setState(() => _autoTune = v),
          ),
          DropdownButtonFormField<String>(
            value: _dnsQuerySize,
            decoration: const InputDecoration(
              labelText: 'DNS Query Size',
              helperText: 'Full capacity (fastest)',
            ),
            items: const [
              DropdownMenuItem(value: 'Full', child: Text('Full')),
              DropdownMenuItem(value: '100', child: Text('100')),
              DropdownMenuItem(value: '80', child: Text('80')),
              DropdownMenuItem(value: '60', child: Text('60')),
              DropdownMenuItem(value: '50', child: Text('50')),
            ],
            onChanged: (v) => setState(() => _dnsQuerySize = v ?? 'Full'),
          ),
          ],
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _canSave ? () async {
              final s = Server(
                name: _name.text.trim(),
                type: _tunnelType,
                domain: _tunnelType == 'vless' ? _vlessHost.text.trim() : _domain.text.trim(),
                pubkey: _tunnelType == 'vless' ? '' : _pubkey.text.trim(),
                nameserver: _tunnelType == 'vless' ? '8.8.8.8:53' : _dns.text.trim(),
                sshUser: _tunnelType == 'vless' ? '' : _user.text.trim(),
                sshPass: _tunnelType == 'vless' ? '' : _pass.text.trim(),
                dnsTransport: _dnsTransport,
                authoritativeMode: _authoritativeMode,
                autoTune: _autoTune,
                dnsQuerySize: _dnsQuerySize,
                isCustom: true, id: widget.edit?.id,
                vlessHost: _vlessHost.text.trim(),
                vlessPort: int.tryParse(_vlessPort.text.trim()) ?? 443,
                vlessUuid: _vlessUuid.text.trim(),
                vlessSni: _vlessSni.text.trim(),
                vlessHostHeader: _vlessHostHeader.text.trim(),
                vlessPath: _vlessPath.text.trim().startsWith('/') ? _vlessPath.text.trim() : '/' + _vlessPath.text.trim(),
                vlessNetwork: _vlessNetwork.text.trim(),
                vlessSecurity: _vlessSecurity.text.trim(),
                vlessFingerprint: _vlessFingerprint.text.trim(),
                vlessAllowInsecure: _vlessAllowInsecure,
                hardwareIdLock: _hardwareIdLock,
                hardwareId: _hardwareIdLock ? _hardwareId.text.trim() : '',
              );
              final sp = context.read<ServerProvider>();
              if (widget.edit != null) { await sp.updateCustom(s); } else { await sp.addCustom(s); }
              if (context.mounted) Navigator.pop(context);
            } : null,
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853), minimumSize: const Size.fromHeight(48)),
            child: const Text('SAVE CONFIG'),
          ),
        ],
      ),
    );
  }
}
