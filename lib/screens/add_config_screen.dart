import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import '../models/server.dart';
import '../providers/server_provider.dart';
import '../utils/dns_validator.dart';
import '../utils/config_crypto.dart';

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
  late final _hwid = TextEditingController(text: widget.edit?.deviceHwid ?? '');
  late final _exportPassword = TextEditingController();
  late final _confirmExportPassword = TextEditingController();
  bool _exportLocked = false;
  DateTime _exportExpiry = DateTime.now().add(const Duration(days: 7));
  bool _obscure = true;
  String _dnsTransport = 'udp';
  bool _authoritativeMode = true;
  bool _autoTune = true;
  bool _resolverFailover = true;
  String _dnsQuerySize = 'Full';
  
  @override
  void initState() {
    super.initState();
    _dnsTransport = widget.edit?.dnsTransport ?? 'udp';
    _authoritativeMode = widget.edit?.authoritativeMode ?? true;
    _autoTune = widget.edit?.autoTune ?? true;
    _resolverFailover = widget.edit?.resolverFailover ?? true;
    _dnsQuerySize = widget.edit?.dnsQuerySize ?? 'Full';
  }
  String? _dnsError;

  String? _validateDns(String value) => DnsValidator.validate(value, transport: _dnsTransport);

  void _changeDnsTransport(String? value) {
    final next = value ?? 'udp';
    final current = _dns.text.trim();
    setState(() {
      _dnsTransport = next;
      if (next == 'smart') {
        _dns.text = '8.8.8.8:53';
      } else if (next == 'doh' && !current.startsWith('https://')) {
        _dns.text = 'https://dns.google/dns-query';
      } else if (next == 'dot' && !current.startsWith('https://')) {
        _dns.text = current.split(':').first + ':853';
      } else if (next == 'doh3') {
        _dns.text = 'https://cloudflare-dns.com/dns-query';
      } else if (next == 'doh') {
        _dns.text = 'https://dns.google/dns-query';
      } else if (next == 'doq' || next == 'doq-v2') {
        _dns.text = 'dns.adguard-dns.com:853';
      } else if (next == 'dtls') {
        _dns.text = 'dns.google:853';
      } else if ((next == 'udp' || next == 'tcp' || next == 'tcp-fast-open') && !current.startsWith('https://')) {
        _dns.text = current.split(':').first + ':53';
      }
      _dnsError = _validateDns(_dns.text);
    });
  }

  bool get _canSave =>
      _name.text.trim().isNotEmpty &&
      _domain.text.trim().isNotEmpty &&
      _pubkey.text.trim().isNotEmpty &&
      _user.text.trim().isNotEmpty &&
      _pass.text.trim().isNotEmpty &&
      DnsValidator.isValid(_dns.text, transport: _dnsTransport);

  Server _buildServer() => Server(
    name: _name.text.trim(), domain: _domain.text.trim(),
    pubkey: _pubkey.text.trim(), nameserver: _dns.text.trim(),
    sshUser: _user.text.trim(), sshPass: _pass.text.trim(),
    deviceHwid: _hwid.text.trim(), dnsTransport: _dnsTransport,
    authoritativeMode: _authoritativeMode, autoTune: _autoTune,
    resolverFailover: _resolverFailover, dnsQuerySize: _dnsQuerySize,
    isCustom: true, id: widget.edit?.id,
  );

  Future<void> _saveAndExport() async {
    if (!_exportExpiry.isAfter(DateTime.now())) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Expiry must be in the future.')));
      return;
    }
    if (_exportLocked && (_exportPassword.text.length < 8 ||
        _exportPassword.text != _confirmExportPassword.text)) {
      ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('Set matching export passwords (at least 8 characters).')));
      return;
    }
    try {
      final server = _buildServer();
      final sp = context.read<ServerProvider>();
      if (widget.edit != null) { await sp.updateCustom(server); } else { await sp.addCustom(server); }
      final bundle = await ConfigCrypto.exportBundle(
        config: server.toJson(), expiresAt: _exportExpiry,
        locked: _exportLocked,
        password: _exportLocked ? _exportPassword.text : null,
      );
      final code = 'etv//' + base64Url.encode(utf8.encode(bundle)).replaceAll('=', '');
      if (!mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Export code ready'),
          content: SizedBox(width: double.maxFinite,
            child: SelectableText(code, style: const TextStyle(fontSize: 12))),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: code));
                if (dialogContext.mounted) Navigator.pop(dialogContext);
                if (mounted) ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('etv// code copied. Share it for import.')));
              },
              child: const Text('COPY CODE'),
            ),
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CLOSE')),
          ],
        ),
      );
    } catch (e) {
      if (mounted) ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Export failed: $e')));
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
              hintText: (_dnsTransport == 'doh' || _dnsTransport == 'doh3') ? (_dnsTransport == 'doh3' ? 'https://cloudflare-dns.com/dns-query' : 'https://dns.google/dns-query') : (_dnsTransport == 'doq' || _dnsTransport == 'doq-v2') ? 'dns.adguard-dns.com:853' : ((_dnsTransport == 'dot' || _dnsTransport == 'dtls') ? 'dns.google:853' : '8.8.8.8:53'),
              errorText: _dnsError,
            ),
            onChanged: (v) => setState(() => _dnsError = v.isEmpty ? null : _validateDns(v)),
          ),
          const SizedBox(height: 18),
          const Divider(),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('EXPORT & SECURITY',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          ),
          TextField(
            controller: _hwid,
            textCapitalization: TextCapitalization.characters,
            decoration: InputDecoration(
              labelText: 'Device HWID Lock (optional)',
              helperText: 'Paste HWID copied from Profile. Config will work only on that device.',
              suffixIcon: IconButton(
                tooltip: 'Paste HWID',
                icon: const Icon(Icons.content_paste),
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) {
                    _hwid.text = data!.text!.trim();
                    setState(() {});
                  }
                },
              ),
            ),
            onChanged: (_) => setState(() {}),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Lock 🔐 Config on Export'),
            subtitle: const Text('Require a password when importing this config'),
            value: _exportLocked,
            onChanged: (v) => setState(() => _exportLocked = v),
          ),
          if (_exportLocked) ...[
            TextField(controller: _exportPassword, obscureText: true,
              decoration: const InputDecoration(labelText: 'Export password', helperText: 'At least 8 characters')),
            const SizedBox(height: 8),
            TextField(controller: _confirmExportPassword, obscureText: true,
              decoration: const InputDecoration(labelText: 'Confirm export password')),
          ],
          ListTile(
            contentPadding: EdgeInsets.zero,
            leading: const Icon(Icons.event),
            title: const Text('Export expiry'),
            subtitle: Text(MaterialLocalizations.of(context).formatMediumDate(_exportExpiry)),
            trailing: const Icon(Icons.edit_calendar),
            onTap: () async {
              final picked = await showDatePicker(
                context: context, initialDate: _exportExpiry,
                firstDate: DateTime.now(),
                lastDate: DateTime.now().add(const Duration(days: 1825)),
              );
              if (picked != null) setState(() => _exportExpiry = DateTime(
                picked.year, picked.month, picked.day, _exportExpiry.hour, _exportExpiry.minute));
            },
          ),
          const Padding(
            padding: EdgeInsets.symmetric(vertical: 8),
            child: Text('SLIPNET DNS SETTINGS',
              style: TextStyle(fontWeight: FontWeight.bold, fontSize: 14)),
          ),
          DropdownButtonFormField<String>(
            value: _dnsTransport,
            decoration: InputDecoration(
              labelText: 'DNS Transport',
              helperText: _dnsTransport == 'smart'
                  ? 'Test supported transports and use the first working route; remembers the last successful route for 10 minutes.'
                  : 'Auto-failover across available DNS transports if the selected mode fails.',
            ),
            items: const [
              DropdownMenuItem(value: 'smart', child: Text('Smart DNS (Auto Select)')),
              DropdownMenuItem(value: 'udp', child: Text('UDP')),
              DropdownMenuItem(value: 'tcp', child: Text('TCP')),
              DropdownMenuItem(value: 'dot', child: Text('DoT')),
              DropdownMenuItem(value: 'doh', child: Text('DoH')),
              DropdownMenuItem(value: 'doh3', child: Text('DoH3 (HTTP/3)')),
              DropdownMenuItem(value: 'doq', child: Text('DoQ')),
              DropdownMenuItem(value: 'doq-v2', child: Text('DoQ (QUIC v2 preferred)')),
              DropdownMenuItem(value: 'tcp-fast-open', child: Text('TCP Fast Open (TCP fallback)')),
              DropdownMenuItem(value: 'dtls', child: Text('DNS over DTLS (experimental)')),
            ],
            onChanged: _changeDnsTransport,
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
            title: const Text('Smart Speed Engine'),
            subtitle: const Text('Measure DNS tunnel handshake and auto-tune query size / MTU'),
            value: _autoTune,
            onChanged: (v) => setState(() => _autoTune = v),
          ),
          SwitchListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('Smart DNS Resolver Failover'),
            subtitle: const Text('Try alternate DNS resolvers when the selected resolver fails; remembers the last working resolver'),
            value: _resolverFailover,
            onChanged: (v) => setState(() => _resolverFailover = v),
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
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _canSave ? () async {
              final s = _buildServer();
              final sp = context.read<ServerProvider>();
              if (widget.edit != null) { await sp.updateCustom(s); } else { await sp.addCustom(s); }
              if (context.mounted) Navigator.pop(context);
            } : null,
            style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853), minimumSize: const Size.fromHeight(48)),
            child: const Text('SAVE CONFIG'),
          ),
          const SizedBox(height: 10),
          OutlinedButton.icon(
            onPressed: _canSave ? _saveAndExport : null,
            icon: const Icon(Icons.ios_share),
            label: const Text('SAVE & EXPORT etv// CODE'),
            style: OutlinedButton.styleFrom(minimumSize: const Size.fromHeight(48)),
          ),
        ],
      ),
    );
  }
}
