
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
  late final _name = TextEditingController(text: widget.edit?.name ?? '');
  late final _domain = TextEditingController(text: widget.edit?.domain ?? '');
  late final _pubkey = TextEditingController(text: widget.edit?.pubkey ?? '');
  late final _user = TextEditingController(text: widget.edit?.sshUser ?? '');
  late final _pass = TextEditingController(text: widget.edit?.sshPass ?? '');
  late final _sshHost = TextEditingController(text: widget.edit?.sshHost ?? '');
  late final _sshPort = TextEditingController(
    text: (widget.edit?.sshPort ?? 22).toString(),
  );
  late final _dns = TextEditingController(
    text: widget.edit?.nameserver ?? '169.255.187.58:53',
  );

  bool _obscure = true;
  String _tunnelType = 'dnstt';
  String _sshAuthMode = 'password';
  String? _dnsError;

  static const _background = Color(0xFF121318);
  static const _panel = Color(0xFF191B23);
  static const _accent = Color(0xFFB7C9FF);
  static const _muted = Color(0xFF9CA3B4);

  @override
  void initState() {
    super.initState();
    _sshAuthMode = widget.edit?.sshAuthMode ?? 'password';
    _tunnelType = widget.edit?.type == 'slipstream' ? 'slipstream' : 'dnstt';
  }

  @override
  void dispose() {
    _name.dispose();
    _domain.dispose();
    _pubkey.dispose();
    _user.dispose();
    _pass.dispose();
    _sshHost.dispose();
    _sshPort.dispose();
    _dns.dispose();
    super.dispose();
  }

  bool get _readOnly => widget.edit?.configLocked ?? false;

  bool get _canSave =>
      !_readOnly &&
      _name.text.trim().isNotEmpty &&
      _domain.text.trim().isNotEmpty &&
      (_tunnelType == 'slipstream' || _pubkey.text.trim().isNotEmpty) &&
      _user.text.trim().isNotEmpty &&
      _pass.text.trim().isNotEmpty &&
      (int.tryParse(_sshPort.text) ?? 0) > 0 &&
      (int.tryParse(_sshPort.text) ?? 65536) <= 65535 &&
      DnsValidator.isValid(_dns.text);

  InputDecoration _decoration(
    String label, {
    String? helper,
    Widget? suffixIcon,
  }) {
    return InputDecoration(
      labelText: label,
      helperText: helper,
      suffixIcon: suffixIcon,
      filled: true,
      fillColor: _panel,
      contentPadding: const EdgeInsets.symmetric(horizontal: 16, vertical: 18),
      labelStyle: const TextStyle(color: _muted),
      helperStyle: const TextStyle(color: _muted, fontSize: 12),
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: const BorderSide(color: Color(0xFF777B88)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: const BorderSide(color: Color(0xFF777B88)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: const BorderSide(color: _accent, width: 2),
      ),
      errorBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(7),
        borderSide: const BorderSide(color: Colors.redAccent),
      ),
    );
  }

  Widget _field(
    TextEditingController controller,
    String label, {
    String? helper,
    TextInputType keyboardType = TextInputType.text,
    TextInputAction action = TextInputAction.next,
    bool obscure = false,
    bool suggestions = true,
    Widget? suffixIcon,
    int maxLines = 1,
    String? errorText,
    List<TextInputFormatter>? formatters,
  }) {
    return TextField(
      enabled: !_readOnly,
      controller: controller,
      keyboardType: keyboardType,
      textInputAction: action,
      obscureText: obscure,
      autocorrect: suggestions,
      enableSuggestions: suggestions,
      maxLines: obscure ? 1 : maxLines,
      scrollPadding: const EdgeInsets.only(bottom: 150),
      inputFormatters: formatters,
      style: const TextStyle(color: Colors.white, fontSize: 16),
      decoration: _decoration(
        label,
        helper: helper,
        suffixIcon: suffixIcon,
      ).copyWith(errorText: errorText),
      onChanged: (_) => setState(() {}),
      onSubmitted: (_) {
        if (action == TextInputAction.next) {
          FocusScope.of(context).nextFocus();
        } else {
          FocusScope.of(context).unfocus();
        }
      },
    );
  }

  Widget _sectionTitle(String title) => Padding(
        padding: const EdgeInsets.only(top: 22, bottom: 10),
        child: Text(
          title,
          style: const TextStyle(
            color: Colors.white,
            fontSize: 17,
            fontWeight: FontWeight.w600,
          ),
        ),
      );

  Future<void> _save() async {
    if (!_canSave) return;
    final normalizedDns = DnsValidator.normalize(_dns.text);
    final sshHost = _sshHost.text.trim().isEmpty
        ? _domain.text.trim()
        : _sshHost.text.trim();

    final server = Server(
      name: _name.text.trim(),
      domain: _domain.text.trim(),
      pubkey: _tunnelType == 'slipstream' ? '' : _pubkey.text.trim(),
      type: _tunnelType,
      nameserver: normalizedDns,
      transport: 'udp',
      sshUser: _user.text.trim(),
      sshPass: _pass.text,
      sshAuthMode: _sshAuthMode,
      sshHost: sshHost,
      sshPort: int.parse(_sshPort.text),
      isCustom: true,
      id: widget.edit?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
      configLocked: widget.edit?.configLocked ?? false,
      configHwid: widget.edit?.configHwid,
      configExpiresAt: widget.edit?.configExpiresAt,
      configNote: widget.edit?.configNote,
    );

    final provider = context.read<ServerProvider>();
    if (widget.edit != null) {
      await provider.updateCustom(server);
    } else {
      await provider.addCustom(server);
    }
    if (mounted) Navigator.pop(context);
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _background,
      resizeToAvoidBottomInset: true,
      appBar: AppBar(
        backgroundColor: _background,
        foregroundColor: Colors.white,
        elevation: 0,
        title: Text(widget.edit != null ? 'Edit Profile' : 'Add Profile'),
        actions: [
          IconButton(
            tooltip: 'Save profile',
            icon: const Icon(Icons.check),
            onPressed: _canSave ? _save : null,
          ),
          const SizedBox(width: 8),
        ],
      ),
      body: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.fromLTRB(20, 12, 20, 28),
        children: [
          if (_readOnly)
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(14),
              decoration: BoxDecoration(
                color: const Color(0xFF3A2D12),
                borderRadius: BorderRadius.circular(10),
                border: Border.all(color: Colors.orangeAccent),
              ),
              child: const Row(children: [
                Icon(Icons.lock, color: Colors.orangeAccent),
                SizedBox(width: 10),
                Expanded(child: Text('This imported Configure is locked and read-only.',
                  style: TextStyle(color: Colors.white))),
              ]),
            ),
          if (widget.edit?.configNote?.isNotEmpty == true)
            Container(
              margin: const EdgeInsets.only(bottom: 16),
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: _panel, borderRadius: BorderRadius.circular(8)),
              child: Text('NOTE: ${widget.edit!.configNote}', style: const TextStyle(color: Colors.white70)),
            ),
          _field(_name, 'Profile Name'),
          const SizedBox(height: 18),
          DropdownButtonFormField<String>(
            value: _tunnelType,
            dropdownColor: _panel,
            decoration: _decoration('Tunnel Type', helper: 'Choose the tunnel engine for this custom profile'),
            style: const TextStyle(color: Colors.white, fontSize: 16),
            items: const [
              DropdownMenuItem(value: 'dnstt', child: Text('DNSTT + SSH')),
              DropdownMenuItem(value: 'slipstream', child: Text('Slipstream + SSH')),
            ],
            onChanged: _readOnly ? null : (value) => setState(() => _tunnelType = value ?? 'dnstt'),
          ),
          const SizedBox(height: 18),
          _field(
            _domain,
            'Tunnel Domain',
            helper: _tunnelType == 'slipstream' ? 'Slipstream server domain' : 'DNSTT tunnel domain',
            suggestions: false,
          ),
          if (_tunnelType == 'dnstt') ...[
            const SizedBox(height: 18),
            _field(
              _pubkey,
              'Public Key',
              helper: "Server's Noise protocol public key in hex format",
              suggestions: false,
              suffixIcon: IconButton(
                tooltip: 'Paste public key',
                icon: const Icon(Icons.content_paste, color: _accent),
                onPressed: _readOnly ? null : () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) {
                    _pubkey.text = data!.text!.trim();
                    setState(() {});
                  }
                },
              ),
            ),
          ],

          _sectionTitle('DNS Transport'),
          Container(
            padding: const EdgeInsets.all(14),
            decoration: BoxDecoration(
              color: _panel,
              borderRadius: BorderRadius.circular(8),
              border: Border.all(color: const Color(0xFF777B88)),
            ),
            child: const Row(
              children: [
                Icon(Icons.check_circle, color: _accent, size: 18),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _tunnelType == 'slipstream' ? 'Slipstream uses QUIC over DNS/UDP. SSH connects through the local Slipstream endpoint.' : 'DNSTT uses DNS over UDP. SuperDNS settings are managed from the Home screen.',
                    style: TextStyle(color: Colors.white),
                  ),
                ),
              ],
            ),
          ),

          _sectionTitle('DNS Resolver'),
          _field(
            _dns,
            'DNS Resolver',
            helper: 'IPv4/hostname, host:53 or udp://IP (UDP port 53)',
            keyboardType: TextInputType.url,
            suggestions: false,
            errorText: _dnsError,
            suffixIcon: TextButton(
              onPressed: _readOnly ? null : () {
                _dns.text = '169.255.187.58:53';
                setState(() => _dnsError = null);
              },
              child: const Text('Default', style: TextStyle(color: _accent)),
            ),
          ),
          _sectionTitle('SSH Credentials'),
          _field(
            _sshPort,
            'SSH Port',
            keyboardType: TextInputType.number,
            suggestions: false,
            formatters: [FilteringTextInputFormatter.digitsOnly],
          ),
          const SizedBox(height: 18),
          _field(_user, 'SSH Username', suggestions: false),
          const SizedBox(height: 18),
          Wrap(
            spacing: 10,
            runSpacing: 8,
            children: [
              ChoiceChip(
                label: const Text('Password'),
                selected: _sshAuthMode == 'password',
                onSelected: _readOnly ? null : (_) => setState(() => _sshAuthMode = 'password'),
                showCheckmark: false,
                selectedColor: _accent,
                labelStyle: TextStyle(
                  color: _sshAuthMode == 'password' ? const Color(0xFF111827) : Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
              ChoiceChip(
                label: const Text('Keyboard Interactive'),
                selected: _sshAuthMode == 'keyboard-interactive',
                onSelected: _readOnly ? null : (_) => setState(() => _sshAuthMode = 'keyboard-interactive'),
                showCheckmark: false,
                selectedColor: _accent,
                backgroundColor: _panel,
                labelStyle: TextStyle(
                  color: _sshAuthMode == 'keyboard-interactive' ? const Color(0xFF111827) : Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
            ],
          ),
          if (_sshAuthMode == 'keyboard-interactive')
            const Padding(
              padding: EdgeInsets.only(top: 8),
              child: Text(
                'Uses the saved password for a single SSH keyboard-interactive prompt. One-time-code or multi-prompt challenges are not supported yet.',
                style: TextStyle(color: _muted, fontSize: 12),
              ),
            ),
          const SizedBox(height: 18),
          _field(
            _pass,
            _sshAuthMode == 'keyboard-interactive' ? 'Keyboard Interactive Response' : 'SSH Password',
            obscure: _obscure,
            suggestions: false,
            keyboardType: TextInputType.visiblePassword,
            action: TextInputAction.done,
            suffixIcon: TextButton(
              onPressed: () => setState(() => _obscure = !_obscure),
              child: Text(_obscure ? 'Show' : 'Hide', style: const TextStyle(color: _accent)),
            ),
          ),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            collapsedIconColor: _muted,
            iconColor: _accent,
            title: const Text(
              'SSH Host (optional)',
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              'Defaults to the tunnel domain when left blank.',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: _field(
                  _sshHost,
                  'SSH Host',
                  suggestions: false,
                  action: TextInputAction.done,
                ),
              ),
            ],
          ),
          const SizedBox(height: 14),
          const SizedBox(height: 18),
          SizedBox(
            height: 52,
            child: FilledButton(
              onPressed: _canSave ? _save : null,
              style: FilledButton.styleFrom(
                backgroundColor: _accent,
                foregroundColor: const Color(0xFF101522),
                disabledBackgroundColor: const Color(0xFF3A3E49),
              ),
              child: const Text(
                'SAVE PROFILE',
                style: TextStyle(fontWeight: FontWeight.w700, letterSpacing: 0.6),
              ),
            ),
          ),
        ],
      ),
    );
  }


}
