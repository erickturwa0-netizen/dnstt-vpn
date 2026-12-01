import 'dart:convert';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/server.dart';
import '../providers/server_provider.dart';
import '../utils/dns_validator.dart';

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
  
  @override
  void initState() {
    super.initState();
    _tunnelType = widget.edit?.type == 'vless' ? 'vless' : 'dnstt';
    _vlessAllowInsecure = widget.edit?.vlessAllowInsecure ?? true;
    _dnsTransport = widget.edit?.dnsTransport ?? 'udp';
    _authoritativeMode = widget.edit?.authoritativeMode ?? true;
    _autoTune = widget.edit?.autoTune ?? true;
    _dnsQuerySize = widget.edit?.dnsQuerySize ?? 'Full';
  }
  String? _dnsError;

  bool get _canSave =>
      _name.text.trim().isNotEmpty && (_tunnelType == 'vless'
          ? _vlessHost.text.trim().isNotEmpty && _vlessUuid.text.trim().isNotEmpty &&
              (int.tryParse(_vlessPort.text.trim()) ?? 0) > 0 && (int.tryParse(_vlessPort.text.trim()) ?? 0) <= 65535
          : _domain.text.trim().isNotEmpty &&
              _pubkey.text.trim().isNotEmpty &&
              _user.text.trim().isNotEmpty &&
              _pass.text.trim().isNotEmpty &&
              DnsValidator.isValid(_dns.text));


  Future<void> _importHttpTweak() async {
    final controller = TextEditingController();
    final raw = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Import HTTP Tweak JSON'),
        content: SizedBox(
          width: double.maxFinite,
          child: TextField(
            controller: controller,
            minLines: 8,
            maxLines: 14,
            decoration: const InputDecoration(
              hintText: 'Paste HTTP Tweak JSON here',
              border: OutlineInputBorder(),
            ),
          ),
        ),
        actions: [
          TextButton(onPressed: () async {
            final clip = await Clipboard.getData(Clipboard.kTextPlain);
            if (clip?.text != null) controller.text = clip!.text!;
          }, child: const Text('PASTE')),
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CANCEL')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('IMPORT')),
        ],
      ),
    );
    final content = raw;
    controller.dispose();
    if (content == null || content.trim().isEmpty) return;
    try {
      final decoded = jsonDecode(content.trim());
      if (decoded is! Map<String, dynamic> ||
          (decoded['v2rProtocol'] as String? ?? '').toLowerCase() != 'vless') {
        throw const FormatException('This JSON is not a supported VLESS HTTP Tweak profile.');
      }
      setState(() {
        _tunnelType = 'vless';
        _name.text = 'VLESS - ' + (decoded['v2rHost'] ?? 'Imported').toString();
        _vlessHost.text = (decoded['v2rHost'] ?? '').toString();
        _vlessPort.text = (decoded['v2rPort'] ?? '443').toString();
        _vlessUuid.text = (decoded['v2rUserId'] ?? '').toString();
        _vlessSni.text = (decoded['v2rTlsSni'] ?? '').toString();
        _vlessHostHeader.text = (decoded['v2rHttpHost'] ?? '').toString();
        _vlessPath.text = (decoded['v2rHttpPath'] ?? '/').toString();
        _vlessNetwork.text = (decoded['v2rNetwork'] ?? 'ws').toString();
        _vlessSecurity.text = (decoded['v2rTleSecurityType'] ?? 'tls').toString();
        _vlessFingerprint.text = (decoded['v2rTleFingerprintType'] ?? 'chrome').toString();
        _vlessAllowInsecure = decoded['v2rTlsAllowInsecure'] == true;
      });
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('VLESS fields imported. Tap SAVE CONFIG.')));
    } catch (e) {
      ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Import failed: $e')));
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(title: Text(widget.edit != null ? 'Edit Config' : 'Add Custom Config')),
      body: ListView(
        padding: const EdgeInsets.all(20),
        children: [
          TextField(controller: _name, decoration: const InputDecoration(labelText: 'Config Name'), onChanged: (_) => setState(() {})),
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
            OutlinedButton.icon(
              onPressed: _importHttpTweak,
              icon: const Icon(Icons.content_paste),
              label: const Text('IMPORT HTTP TWEAK JSON'),
            ),
            const SizedBox(height: 10),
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
              helperText: 'DNSTT engine currently connects using UDP; TCP / DoT / DoH need transport support.',
            ),
            items: const [
              DropdownMenuItem(value: 'udp', child: Text('UDP')),
              DropdownMenuItem(value: 'tcp', child: Text('TCP')),
              DropdownMenuItem(value: 'dot', child: Text('DoT')),
              DropdownMenuItem(value: 'doh', child: Text('DoH')),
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
