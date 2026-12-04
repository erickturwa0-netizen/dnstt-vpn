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
  late final _sshHost = TextEditingController(text: widget.edit?.sshHost);
  late final _sshPort = TextEditingController(text: (widget.edit?.sshPort ?? 22).toString());
  late final _dns = TextEditingController(text: widget.edit?.nameserver);
  bool _obscure = true;
  String? _dnsError;

  bool get _canSave =>
      _name.text.trim().isNotEmpty &&
      _domain.text.trim().isNotEmpty &&
      _pubkey.text.trim().isNotEmpty &&
      _user.text.trim().isNotEmpty &&
      _pass.text.trim().isNotEmpty &&
      _sshHost.text.trim().isNotEmpty &&
      (int.tryParse(_sshPort.text) ?? 0) > 0 &&
      (int.tryParse(_sshPort.text) ?? 65536) <= 65535 &&
      DnsValidator.isValid(_dns.text);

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
          TextField(controller: _sshHost, decoration: const InputDecoration(labelText: 'SSH Server Host', hintText: 'e.g. ssh.example.com'), onChanged: (_) => setState(() {})),
          const SizedBox(height: 12),
          TextField(controller: _sshPort, keyboardType: TextInputType.number, decoration: const InputDecoration(labelText: 'SSH Port', hintText: '22'), onChanged: (_) => setState(() {})),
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
          const SizedBox(height: 24),
          FilledButton(
            onPressed: _canSave ? () async {
              final s = Server(
                name: _name.text.trim(), domain: _domain.text.trim(),
                pubkey: _pubkey.text.trim(), nameserver: _dns.text.trim(),
                sshUser: _user.text.trim(), sshPass: _pass.text.trim(),
                sshHost: _sshHost.text.trim(), sshPort: int.parse(_sshPort.text),
                isCustom: true, id: widget.edit?.id,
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
