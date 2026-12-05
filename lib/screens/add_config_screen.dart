import 'dart:async';
import 'dart:convert';
import 'dart:io';
import 'dart:math';
import 'dart:typed_data';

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
    text: widget.edit?.nameserver ?? '8.8.8.8:53',
  );

  bool _obscure = true;
  String _sshAuthMode = 'password';
  bool _authoritativeMode = true;
  bool _autoTune = true;
  bool _scanning = false;
  int _querySize = 100;
  String? _dnsError;

  static const _background = Color(0xFF121318);
  static const _panel = Color(0xFF191B23);
  static const _accent = Color(0xFFB7C9FF);
  static const _muted = Color(0xFF9CA3B4);

  @override
  void initState() {
    super.initState();
    _authoritativeMode = widget.edit?.authoritativeMode ?? true;
    _autoTune = widget.edit?.autoTune ?? true;
    _querySize = widget.edit?.dnsQuerySize ?? 100;
    _sshAuthMode = widget.edit?.sshAuthMode ?? 'password';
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

  bool get _canSave =>
      _name.text.trim().isNotEmpty &&
      _domain.text.trim().isNotEmpty &&
      _pubkey.text.trim().isNotEmpty &&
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

  Widget _choiceRow(
    List<String> options,
    String selected, {
    required ValueChanged<String> onSelected,
    required Set<String> enabled,
  }) {
    return Row(
      children: options.map((option) {
        final active = selected == option;
        final canSelect = enabled.contains(option);
        return Expanded(
          child: Padding(
            padding: const EdgeInsets.only(right: 8),
            child: ChoiceChip(
              label: SizedBox(
                width: double.infinity,
                child: Text(option, textAlign: TextAlign.center),
              ),
              selected: active,
              onSelected: canSelect ? (_) => onSelected(option) : null,
              showCheckmark: false,
              labelStyle: TextStyle(
                color: active ? const Color(0xFF111827) : (canSelect ? Colors.white : _muted),
                fontWeight: FontWeight.w600,
              ),
              selectedColor: _accent,
              backgroundColor: _panel,
              disabledColor: _panel,
              side: BorderSide(
                color: active ? _accent : const Color(0xFF777B88),
              ),
              padding: const EdgeInsets.symmetric(vertical: 10),
            ),
          ),
        );
      }).toList(),
    );
  }

  void _notSupported(String feature) {
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text('$feature is not enabled in the current tunnel engine yet.'),
        backgroundColor: const Color(0xFF303443),
      ),
    );
  }

  Uint8List _makeDnsQuery(int id) {
    final header = Uint8List(12);
    header[0] = (id >> 8) & 0xff;
    header[1] = id & 0xff;
    header[2] = 0x01; // recursion desired
    header[5] = 0x01; // one question

    final body = BytesBuilder();
    for (final label in 'example.com'.split('.')) {
      final bytes = ascii.encode(label);
      body.addByte(bytes.length);
      body.add(bytes);
    }
    body.add([0, 0, 1, 0, 1]); // root, A record, IN class
    return Uint8List.fromList([...header, ...body.toBytes()]);
  }

  Future<bool> _probeResolver(String endpoint) async {
    final parts = endpoint.trim().split(':');
    if (parts.length != 2) return false;
    final host = parts[0].trim();
    final port = int.tryParse(parts[1].trim());
    if (host.isEmpty || port == null || port < 1 || port > 65535) {
      return false;
    }

    try {
      final addresses = InternetAddress.tryParse(host) != null
          ? <InternetAddress>[InternetAddress(host)]
          : await InternetAddress.lookup(host).timeout(const Duration(seconds: 3));
      final ipv4 = addresses.where((a) => a.type == InternetAddressType.IPv4).toList();
      if (ipv4.isEmpty) return false;

      final socket = await RawDatagramSocket.bind(
        InternetAddress.anyIPv4,
        0,
      ).timeout(const Duration(seconds: 3));
      final id = Random.secure().nextInt(65536);
      final completer = Completer<bool>();
      late final StreamSubscription<RawSocketEvent> subscription;
      subscription = socket.listen((event) {
        if (event != RawSocketEvent.read || completer.isCompleted) return;
        final datagram = socket.receive();
        if (datagram == null || datagram.data.length < 12) return;
        final data = datagram.data;
        final responseId = (data[0] << 8) | data[1];
        final flags = (data[2] << 8) | data[3];
        final answers = (data[6] << 8) | data[7];
        final valid = responseId == id &&
            (flags & 0x8000) != 0 &&
            (flags & 0x000f) == 0 &&
            answers > 0;
        if (valid) completer.complete(true);
      }, onError: (_) {
        if (!completer.isCompleted) completer.complete(false);
      });

      try {
        socket.send(_makeDnsQuery(id), ipv4.first, port);
        return await completer.future.timeout(
          const Duration(seconds: 2),
          onTimeout: () => false,
        );
      } finally {
        await subscription.cancel();
        socket.close();
      }
    } catch (_) {
      return false;
    }
  }

  Future<void> _scanResolvers() async {
    if (_scanning) return;
    setState(() => _scanning = true);
    final candidates = <String>[
      _dns.text.trim(),
      '8.8.8.8:53',
      '1.1.1.1:53',
      '9.9.9.9:53',
      '169.255.187.58:53',
    ].where((value) => value.isNotEmpty).toSet().toList();

    String? working;
    for (final candidate in candidates) {
      if (await _probeResolver(candidate)) {
        working = candidate;
        break;
      }
    }

    if (!mounted) return;
    setState(() {
      _scanning = false;
      if (working != null) {
        _dns.text = working;
        _dnsError = null;
      }
    });
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(
        content: Text(
          working == null
              ? 'No working UDP DNS resolver was found. Check your internet connection.'
              : 'Working resolver found: $working',
        ),
        backgroundColor: working == null ? Colors.redAccent : Colors.green,
      ),
    );
  }

  Future<void> _save() async {
    if (!_canSave) return;
    final normalizedDns = DnsValidator.normalize(_dns.text);
    final sshHost = _sshHost.text.trim().isEmpty
        ? _domain.text.trim()
        : _sshHost.text.trim();

    final server = Server(
      name: _name.text.trim(),
      domain: _domain.text.trim(),
      pubkey: _pubkey.text.trim(),
      nameserver: normalizedDns,
      transport: 'udp',
      dnsQuerySize: _querySize,
      authoritativeMode: _authoritativeMode,
      autoTune: _autoTune,
      sshUser: _user.text.trim(),
      sshPass: _pass.text,
      sshAuthMode: _sshAuthMode,
      sshHost: sshHost,
      sshPort: int.parse(_sshPort.text),
      isCustom: true,
      id: widget.edit?.id,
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
          _field(_name, 'Profile Name'),
          const SizedBox(height: 18),
          _field(
            _domain,
            'Domain',
            helper: 'DNSTT tunnel domain',
            suggestions: false,
          ),
          const SizedBox(height: 18),
          _field(
            _pubkey,
            'Public Key',
            helper: "Server's Noise protocol public key in hex format",
            suggestions: false,
            suffixIcon: IconButton(
              tooltip: 'Paste public key',
              icon: const Icon(Icons.content_paste, color: _accent),
              onPressed: () async {
                final data = await Clipboard.getData(Clipboard.kTextPlain);
                if (data?.text != null) {
                  _pubkey.text = data!.text!.trim();
                  setState(() {});
                }
              },
            ),
          ),

          _sectionTitle('DNS Transport'),
          _choiceRow(
            const ['UDP', 'TCP', 'DoT', 'DoH'],
            'UDP',
            enabled: const {'UDP'},
            onSelected: (_) {},
          ),
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'UDP is supported by the current DNSTT engine. TCP, DoT and DoH are shown for the planned options but are not enabled yet.',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
          ),

          _sectionTitle('DNS Resolver'),
          _field(
            _dns,
            'DNS Resolver',
            helper: 'IP or domain (host:port)',
            keyboardType: TextInputType.url,
            suggestions: false,
            errorText: _dnsError,
            suffixIcon: TextButton(
              onPressed: () {
                _dns.text = '8.8.8.8:53';
                setState(() => _dnsError = null);
              },
              child: const Text('Local', style: TextStyle(color: _accent)),
            ),
          ),
          const SizedBox(height: 14),
          SizedBox(
            height: 50,
            child: FilledButton.icon(
              onPressed: _scanning ? null : _scanResolvers,
              icon: _scanning
                  ? const SizedBox(
                      height: 18,
                      width: 18,
                      child: CircularProgressIndicator(strokeWidth: 2),
                    )
                  : const Icon(Icons.search),
              label: Text(_scanning ? 'SCANNING RESOLVERS…' : 'SCAN FOR WORKING RESOLVERS'),
              style: FilledButton.styleFrom(
                backgroundColor: _accent,
                foregroundColor: const Color(0xFF101522),
              ),
            ),
          ),

          _sectionTitle('Connection Options'),
          _settingRow(
            'Authoritative Mode',
            'Aggressive query rate for faster speeds',
            _authoritativeMode,
            (value) => setState(() => _authoritativeMode = value),
          ),
          const Divider(color: Color(0xFF444754), height: 24),
          _settingRow(
            'Auto-tune',
            'Probe resolver at connect time to pick query length',
            _autoTune,
            (value) => setState(() => _autoTune = value),
          ),
          const SizedBox(height: 8),
          ListTile(
            contentPadding: EdgeInsets.zero,
            title: const Text('DNS Query Size', style: TextStyle(color: Colors.white)),
            subtitle: Text('$_querySize bytes per query', style: const TextStyle(color: _muted)),
            trailing: DropdownButton<int>(
              value: _querySize,
              dropdownColor: _panel,
              underline: const SizedBox.shrink(),
              style: const TextStyle(color: Colors.white),
              items: const [100, 120, 140, 160, 180, 200]
                  .map((size) => DropdownMenuItem<int>(
                        value: size,
                        child: Text('$size bytes'),
                      ))
                  .toList(),
              onChanged: (value) {
                if (value != null) setState(() => _querySize = value);
              },
            ),
          ),

          _sectionTitle('Connection Method'),
          _choiceRow(
            const ['SOCKS', 'SSH'],
            'SSH',
            enabled: const {'SSH'},
            onSelected: (_) {},
          ),
          const Padding(
            padding: EdgeInsets.only(top: 6),
            child: Text(
              'SSH chaining is the active connection method in this build.',
              style: TextStyle(color: _muted, fontSize: 12),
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
                onSelected: (_) => setState(() => _sshAuthMode = 'password'),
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
                onSelected: (_) => setState(() => _sshAuthMode = 'keyboard-interactive'),
                showCheckmark: false,
                selectedColor: _accent,
                backgroundColor: _panel,
                labelStyle: TextStyle(
                  color: _sshAuthMode == 'keyboard-interactive' ? const Color(0xFF111827) : Colors.white,
                  fontWeight: FontWeight.w600,
                ),
              ),
              ChoiceChip(
                label: const Text('Key'),
                selected: false,
                onSelected: (_) => _notSupported('SSH private-key authentication'),
                showCheckmark: false,
                backgroundColor: _panel,
                side: const BorderSide(color: Color(0xFF777B88)),
                labelStyle: const TextStyle(color: _muted, fontWeight: FontWeight.w600),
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
          const SizedBox(height: 14),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            collapsedIconColor: _muted,
            iconColor: _accent,
            title: const Text(
              'Advanced SSH Host',
              style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600),
            ),
            subtitle: const Text(
              'Optional. Defaults to the Domain above.',
              style: TextStyle(color: _muted, fontSize: 12),
            ),
            children: [
              Padding(
                padding: const EdgeInsets.only(bottom: 12),
                child: _field(
                  _sshHost,
                  'SSH Host (optional)',
                  suggestions: false,
                  action: TextInputAction.done,
                ),
              ),
            ],
          ),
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

  Widget _settingRow(
    String title,
    String subtitle,
    bool value,
    ValueChanged<bool> onChanged,
  ) {
    return Row(
      children: [
        Expanded(
          child: Column(
            crossAxisAlignment: CrossAxisAlignment.start,
            children: [
              Text(title, style: const TextStyle(color: Colors.white, fontSize: 16)),
              const SizedBox(height: 2),
              Text(subtitle, style: const TextStyle(color: _muted, fontSize: 12)),
            ],
          ),
        ),
        Switch(
          value: value,
          onChanged: onChanged,
          activeColor: _accent,
        ),
      ],
    );
  }
}
