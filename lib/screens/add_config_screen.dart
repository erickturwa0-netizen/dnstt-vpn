
import 'dart:async';
import 'dart:convert';
import 'dart:io';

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
    text: widget.edit == null
        ? '169.255.187.58:53'
        : widget.edit!.type == 'slowdns_vless' &&
                (widget.edit!.nameserver.trim() == '169.255.187.58' ||
                 widget.edit!.nameserver.trim() == '169.255.187.58:53')
            ? 'auto'
            : widget.edit!.nameserver,
  );
  late final _keepAlive = TextEditingController(
    text: '5000',
  );
  late final _socksUser = TextEditingController(text: widget.edit?.slipstreamSocksUsername ?? '');
  late final _socksPass = TextEditingController(text: widget.edit?.slipstreamSocksPassword ?? '');
  late final _vlessAddress = TextEditingController(text: widget.edit?.vlessServerAddress ?? '127.0.0.1');
  late final _vlessPort = TextEditingController(text: (widget.edit?.vlessServerPort ?? 10086).toString());
  late final _vlessUuid = TextEditingController(text: widget.edit?.vlessUuid ?? '');
  late final _vlessPath = TextEditingController(text: widget.edit?.vlessWsPath ?? '/vless');
  late final _vlessSni = TextEditingController(text: widget.edit?.vlessSni ?? '');
  late final _vlessJson = TextEditingController();
  bool _vlessTls = false;
  bool _importedConfigLocked = false;
  DateTime? _importedExpiresAt;
  String? _importedConfigNote;

  bool _obscure = true;
  bool _slipstreamAuthoritativeMode = false;
  bool _slipstreamGso = false;
  bool _scanningResolvers = false;
  String _congestionControl = 'auto';
  String _tunnelType = 'dnstt';
  String _slipstreamConnectionMethod = 'ssh';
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
    _tunnelType = widget.edit?.type == 'slipstream'
        ? 'slipstream'
        : widget.edit?.type == 'slowdns_vless'
            ? 'slowdns_vless'
            : 'dnstt';
    _vlessTls = widget.edit?.vlessTls ?? false;
    _slipstreamAuthoritativeMode = widget.edit?.authoritativeMode ?? false;
    _congestionControl = 'auto';
    _slipstreamGso = widget.edit?.slipstreamGso ?? false;
    _slipstreamConnectionMethod = widget.edit?.slipstreamConnectionMethod ?? 'ssh';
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
    _keepAlive.dispose();
    _socksUser.dispose();
    _socksPass.dispose();
    _vlessAddress.dispose();
    _vlessPort.dispose();
    _vlessUuid.dispose();
    _vlessPath.dispose();
    _vlessSni.dispose();
    _vlessJson.dispose();
    super.dispose();
  }

  bool get _readOnly => widget.edit?.configLocked ?? false;

  bool get _canSave =>
      !_readOnly &&
      _name.text.trim().isNotEmpty &&
      _domain.text.trim().isNotEmpty &&
      (_tunnelType == 'slipstream' || _pubkey.text.trim().isNotEmpty) &&
      (_tunnelType == 'slowdns_vless' ||
          (_tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks') ||
          (_user.text.trim().isNotEmpty && _pass.text.trim().isNotEmpty)) &&
      (_tunnelType == 'slowdns_vless' ||
          (_tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks') ||
          ((int.tryParse(_sshPort.text) ?? 0) > 0 && (int.tryParse(_sshPort.text) ?? 65536) <= 65535)) &&
      (_tunnelType != 'dnstt' || _pubkey.text.trim().isNotEmpty) &&
      (_tunnelType != 'slowdns_vless' ||
          ((_vlessAddress.text.trim() == '127.0.0.1' || _vlessAddress.text.trim() == 'localhost') &&
           (int.tryParse(_vlessPort.text) ?? 0) >= 1024 &&
           (int.tryParse(_vlessPort.text) ?? 65536) <= 65535 &&
           _vlessUuid.text.trim().isNotEmpty &&
           _vlessPath.text.trim().startsWith('/'))) &&
      (_tunnelType != 'slipstream' || _slipstreamConnectionMethod != 'socks' ||
          ((_socksUser.text.trim().isEmpty && _socksPass.text.isEmpty) ||
           (_socksUser.text.trim().isNotEmpty && _socksPass.text.isNotEmpty && _socksUser.text.length <= 255 && _socksPass.text.length <= 255))) &&
      DnsValidator.isValid(_dns.text) &&
      (_tunnelType != 'slipstream' || ((int.tryParse(_keepAlive.text) ?? 0) >= 1 && (int.tryParse(_keepAlive.text) ?? 65536) <= 65535));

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
    bool readOnly = false,
    Widget? suffixIcon,
    int maxLines = 1,
    String? errorText,
    List<TextInputFormatter>? formatters,
  }) {
    return TextField(
      enabled: !_readOnly,
      readOnly: readOnly,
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

  Future<bool> _probeResolver(String endpoint) async {
    RawDatagramSocket? socket;
    StreamSubscription<RawSocketEvent>? subscription;
    try {
      final trimmed = endpoint.trim();
      final separator = trimmed.lastIndexOf(':');
      final host = separator > 0 ? trimmed.substring(0, separator) : trimmed;
      final port = separator > 0 ? int.tryParse(trimmed.substring(separator + 1)) ?? 53 : 53;
      if (host.isEmpty || port < 1 || port > 65535) return false;
      final addresses = await InternetAddress.lookup(host, type: InternetAddressType.IPv4);
      if (addresses.isEmpty) return false;
      socket = await RawDatagramSocket.bind(InternetAddress.anyIPv4, 0);
      final transactionId = DateTime.now().microsecondsSinceEpoch & 0xFFFF;
      final query = <int>[
        (transactionId >> 8) & 0xFF, transactionId & 0xFF,
        0x01, 0x00, 0x00, 0x01, 0x00, 0x00, 0x00, 0x00, 0x00, 0x00,
        7, 101, 120, 97, 109, 112, 108, 101, 3, 99, 111, 109, 0,
        0x00, 0x01, 0x00, 0x01,
      ];
      final reply = Completer<bool>();
      subscription = socket.listen((event) {
        if (event != RawSocketEvent.read) return;
        final datagram = socket?.receive();
        if (datagram == null || datagram.data.length < 12) return;
        final bytes = datagram.data;
        final idMatches = bytes[0] == ((transactionId >> 8) & 0xFF) && bytes[1] == (transactionId & 0xFF);
        final isResponse = (bytes[2] & 0x80) != 0;
        if (idMatches && isResponse && !reply.isCompleted) reply.complete(true);
      });
      socket.send(query, addresses.first, port);
      return await reply.future.timeout(const Duration(seconds: 2), onTimeout: () => false);
    } catch (_) {
      return false;
    } finally {
      await subscription?.cancel();
      socket?.close();
    }
  }

  Future<void> _scanResolvers() async {
    if (_scanningResolvers || _readOnly) return;
    setState(() => _scanningResolvers = true);
    final candidates = <String>{
      _dns.text.trim(),
      '169.255.187.57:53',
      '169.255.187.58:53',
      '8.8.8.8:53',
      '8.8.4.4:53',
      '1.1.1.1:53',
    }.where((value) => value.isNotEmpty).toList();
    String? working;
    for (final candidate in candidates) {
      if (await _probeResolver(candidate)) {
        working = candidate;
        break;
      }
    }
    if (mounted) {
      if (working != null) {
        _dns.text = working;
        ScaffoldMessenger.of(context).showSnackBar(SnackBar(content: Text('Working DNS resolver found: $working')));
      } else {
        ScaffoldMessenger.of(context).showSnackBar(const SnackBar(content: Text('No tested DNS resolver responded on this network.')));
      }
      setState(() => _scanningResolvers = false);
    }
  }

  void _importVlessJson() {
    try {
      final decoded = jsonDecode(_vlessJson.text.trim());
      final dynamic source = decoded is List
          ? decoded.firstWhere((item) => item is Map, orElse: () => null)
          : decoded;
      if (source is! Map) {
        throw const FormatException('JSON must contain one V2Ray DNS profile object or an array of profiles.');
      }
      final profile = Map<String, dynamic>.from(source);
      final resolvers = profile['dnsResolvers'];
      setState(() {
        _tunnelType = 'slowdns_vless';
        _name.text = (profile['name'] as String? ?? 'Slow DNS - VLESS').trim();
        _domain.text = (profile['nsDomain'] as String? ?? profile['domain'] as String? ?? '').trim();
        _pubkey.text = (profile['publicKey'] as String? ?? profile['pubkey'] as String? ?? '').trim();
        _dns.text = resolvers is List && resolvers.isNotEmpty ? resolvers.first.toString() : 'auto';
        _vlessAddress.text = (profile['serverAddress'] as String? ?? '127.0.0.1').trim();
        _vlessPort.text = ((profile['serverPort'] as num?)?.toInt() ?? 10086).toString();
        _vlessUuid.text = (profile['uuid'] as String? ?? '').trim();
        _vlessPath.text = (profile['wsPath'] as String? ?? '/vless').trim();
        _vlessTls = profile['tls'] == true;
        _vlessSni.text = (profile['sni'] as String? ?? '').trim();
        _importedConfigLocked = profile['locked'] == true;
        final expiry = profile['expiresAtMillis'];
        final expiryMillis = expiry is num ? expiry.toInt() : int.tryParse(expiry?.toString() ?? '');
        _importedExpiresAt = expiryMillis == null || expiryMillis <= 0
            ? null
            : DateTime.fromMillisecondsSinceEpoch(expiryMillis);
        _importedConfigNote = profile['_notice'] as String?;
      });
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text('V2Ray DNS profile imported. Check the DNS domain, resolver and VLESS endpoint before saving.')),
      );
    } catch (error) {
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not import V2Ray DNS JSON: $error')),
      );
    }
  }

  Future<void> _save() async {
    if (!_canSave) return;
    final normalizedDns = DnsValidator.normalize(_dns.text);
    final sshHost = _tunnelType == 'slowdns_vless'
        ? ''
        : _sshHost.text.trim().isEmpty
            ? _domain.text.trim()
            : _sshHost.text.trim();

    final server = Server(
      name: _name.text.trim(),
      domain: _domain.text.trim(),
      pubkey: _tunnelType == 'slipstream' ? '' : _pubkey.text.trim(),
      type: _tunnelType,
      vlessServerAddress: _vlessAddress.text.trim(),
      vlessServerPort: int.tryParse(_vlessPort.text) ?? 10086,
      vlessUuid: _vlessUuid.text.trim(),
      vlessNetwork: 'ws',
      vlessWsPath: _vlessPath.text.trim(),
      vlessSecurity: _vlessTls ? 'tls' : 'none',
      vlessTls: _vlessTls,
      vlessSni: _vlessSni.text.trim(),
      nameserver: normalizedDns,
      transport: 'udp',
      authoritativeMode: _tunnelType == 'slipstream' ? _slipstreamAuthoritativeMode : true,
      slipstreamKeepAliveInterval: 5000,
      slipstreamCongestionControl: 'auto',
      slipstreamGso: _tunnelType == 'slipstream' && _slipstreamGso,
      sshUser: _tunnelType == 'slowdns_vless' || (_tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks') ? '' : _user.text.trim(),
      sshPass: _tunnelType == 'slowdns_vless' || (_tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks') ? '' : _pass.text,
      sshAuthMode: _sshAuthMode,
      sshHost: sshHost,
      sshPort: int.tryParse(_sshPort.text) ?? 22,
      slipstreamConnectionMethod: _tunnelType == 'slipstream' ? _slipstreamConnectionMethod : 'ssh',
      slipstreamSocksUsername: _tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks' && _socksUser.text.trim().isNotEmpty ? _socksUser.text.trim() : null,
      slipstreamSocksPassword: _tunnelType == 'slipstream' && _slipstreamConnectionMethod == 'socks' && _socksPass.text.isNotEmpty ? _socksPass.text : null,
      isCustom: true,
      id: widget.edit?.id ?? DateTime.now().microsecondsSinceEpoch.toString(),
      configLocked: widget.edit?.configLocked ?? _importedConfigLocked,
      configHwid: widget.edit?.configHwid,
      configExpiresAt: widget.edit?.configExpiresAt ?? _importedExpiresAt,
      configNote: widget.edit?.configNote ?? _importedConfigNote,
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
          const SizedBox(height: 10),
          ExpansionTile(
            tilePadding: EdgeInsets.zero,
            collapsedIconColor: _accent,
            iconColor: _accent,
            title: const Text('Import V2Ray DNS profile JSON', style: TextStyle(color: Colors.white)),
            subtitle: const Text('Paste the profile JSON exported by V2Ray DNS.', style: TextStyle(color: _muted, fontSize: 12)),
            children: [
              TextField(
                enabled: !_readOnly,
                controller: _vlessJson,
                minLines: 3,
                maxLines: 7,
                autocorrect: false,
                enableSuggestions: false,
                style: const TextStyle(color: Colors.white, fontSize: 13),
                decoration: _decoration('V2Ray DNS JSON'),
              ),
              const SizedBox(height: 10),
              SizedBox(
                width: double.infinity,
                child: OutlinedButton.icon(
                  onPressed: _readOnly ? null : _importVlessJson,
                  icon: const Icon(Icons.file_download_outlined),
                  label: const Text('Import profile fields'),
                ),
              ),
            ],
          ),
          const SizedBox(height: 18),
          DropdownButtonFormField<String>(
            value: _tunnelType,
            dropdownColor: _panel,
            decoration: _decoration('Tunnel Type', helper: 'Choose the tunnel engine for this custom profile'),
            style: const TextStyle(color: Colors.white, fontSize: 16),
            items: const [
              DropdownMenuItem(value: 'dnstt', child: Text('DNSTT + SSH')),
              DropdownMenuItem(value: 'slipstream', child: Text('Slipstream + SSH')),
              DropdownMenuItem(value: 'slowdns_vless', child: Text('Slow DNS + VLESS')),
            ],
            onChanged: _readOnly ? null : (value) => setState(() {
              final previousType = _tunnelType;
              _tunnelType = value ?? 'dnstt';
              if (_tunnelType == 'slowdns_vless' &&
                  (_dns.text.trim().isEmpty ||
                   _dns.text.trim() == '169.255.187.58' ||
                   _dns.text.trim() == '169.255.187.58:53')) {
                _dns.text = 'auto';
              } else if (previousType == 'slowdns_vless' &&
                  _tunnelType != 'slowdns_vless' &&
                  _dns.text.trim().toLowerCase() == 'auto') {
                _dns.text = '169.255.187.58:53';
              }
              if (_tunnelType == 'slipstream') _slipstreamAuthoritativeMode = false;
            }),
          ),
          const SizedBox(height: 18),
          _field(
            _domain,
            'Tunnel Domain',
            helper: _tunnelType == 'slipstream'
                ? 'Slipstream server domain'
                : _tunnelType == 'slowdns_vless'
                    ? 'Slow DNS domain (nsDomain from the imported profile)'
                    : 'DNSTT tunnel domain',
            suggestions: false,
          ),
          if (_tunnelType != 'slipstream') ...[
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
            child: Row(
              children: [
                Icon(Icons.check_circle, color: _accent, size: 18),
                SizedBox(width: 10),
                Expanded(
                  child: Text(
                    _tunnelType == 'slipstream'
                        ? 'Slipstream uses QUIC over DNS/UDP. SSH connects through the local Slipstream endpoint.'
                        : _tunnelType == 'slowdns_vless'
                            ? 'Slow DNS carries the TCP stream over DNS/UDP. Xray then runs VLESS over WebSocket and exposes a local SOCKS5 proxy.'
                            : 'DNSTT uses DNS over UDP. SuperDNS settings are managed from the Home screen.',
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
            helper: _tunnelType == 'slowdns_vless'
                ? 'Use auto to select the active mobile-network DNS, or enter a resolver IPv4 address.'
                : 'IPv4/hostname, host:53 or udp://IP (UDP port 53)',
            keyboardType: TextInputType.url,
            suggestions: false,
            errorText: _dnsError,
            suffixIcon: TextButton(
              onPressed: _readOnly ? null : () {
                _dns.text = _tunnelType == 'slowdns_vless' ? 'auto' : '169.255.187.58:53';
                setState(() => _dnsError = null);
              },
              child: const Text('Default', style: TextStyle(color: _accent)),
            ),
          ),
          if (_tunnelType == 'slowdns_vless') ...[
            _sectionTitle('VLESS + WebSocket'),
            _field(
              _vlessAddress,
              'VLESS Local Server Address',
              helper: 'Must remain 127.0.0.1 because DNSTT forwards the remote service here.',
              suggestions: false,
            ),
            const SizedBox(height: 18),
            _field(
              _vlessPort,
              'VLESS Local Server Port',
              keyboardType: TextInputType.number,
              suggestions: false,
              formatters: [FilteringTextInputFormatter.digitsOnly],
            ),
            const SizedBox(height: 18),
            _field(_vlessUuid, 'VLESS UUID', suggestions: false),
            const SizedBox(height: 18),
            _field(_vlessPath, 'WebSocket Path', suggestions: false),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              activeColor: _accent,
              title: const Text('TLS', style: TextStyle(color: Colors.white)),
              subtitle: const Text('Off for the supplied Slow DNS profile (security: none).', style: TextStyle(color: _muted, fontSize: 12)),
              value: _vlessTls,
              onChanged: _readOnly ? null : (value) => setState(() => _vlessTls = value),
            ),
            if (_vlessTls) ...[
              const SizedBox(height: 8),
              _field(_vlessSni, 'TLS SNI (optional)', suggestions: false),
            ],
          ] else if (_tunnelType == 'slipstream') ...[
            const SizedBox(height: 18),
            SizedBox(
              width: double.infinity,
              child: OutlinedButton.icon(
                onPressed: _readOnly || _scanningResolvers ? null : _scanResolvers,
                icon: _scanningResolvers
                    ? const SizedBox(width: 17, height: 17, child: CircularProgressIndicator(strokeWidth: 2))
                    : const Icon(Icons.search),
                label: Text(_scanningResolvers ? 'Scanning DNS resolvers…' : 'Scan for Working Resolvers'),
              ),
            ),
            _sectionTitle('Slipstream QUIC Settings'),
            _field(
              _keepAlive,
              'Keep-Alive (Adaptive)',
              helper: 'Stored baseline: 5000 ms. Runtime: 400 ms while screen is on; 5000 ms when screen is off.',
              keyboardType: TextInputType.number,
              suggestions: false,
              readOnly: true,
              formatters: [FilteringTextInputFormatter.digitsOnly],
            ),
            const SizedBox(height: 18),
            DropdownButtonFormField<String>(
              value: _congestionControl,
              dropdownColor: _panel,
              decoration: _decoration('Congestion Control', helper: 'Auto uses the Slipstream native default for the selected DNS mode.'),
              style: const TextStyle(color: Colors.white, fontSize: 16),
              items: const [
                DropdownMenuItem(value: 'auto', child: Text('Auto (Recommended)')),
              ],
              onChanged: null,
            ),
            const SizedBox(height: 10),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              activeColor: _accent,
              title: const Text('Authoritative Mode', style: TextStyle(color: Colors.white)),
              subtitle: const Text('Use authoritative DNS resolution (--authoritative)', style: TextStyle(color: _muted, fontSize: 12)),
              value: _slipstreamAuthoritativeMode,
              onChanged: _readOnly ? null : (value) => setState(() => _slipstreamAuthoritativeMode = value),
            ),
            SwitchListTile(
              contentPadding: EdgeInsets.zero,
              activeColor: _accent,
              title: const Text('GSO (Generic Segmentation Offload)', style: TextStyle(color: Colors.white)),
              subtitle: const Text('Experimental: the bundled Slipstream engine currently reports GSO as not implemented.', style: TextStyle(color: _muted, fontSize: 12)),
              value: _slipstreamGso,
              onChanged: _readOnly ? null : (value) => setState(() => _slipstreamGso = value),
            ),
            _sectionTitle('Connection Method'),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                ChoiceChip(
                  label: const Text('SOCKS'),
                  selected: _slipstreamConnectionMethod == 'socks',
                  onSelected: _readOnly ? null : (_) => setState(() => _slipstreamConnectionMethod = 'socks'),
                  showCheckmark: false,
                  selectedColor: _accent,
                  backgroundColor: _panel,
                  labelStyle: TextStyle(color: _slipstreamConnectionMethod == 'socks' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600),
                ),
                ChoiceChip(
                  label: const Text('SSH'),
                  selected: _slipstreamConnectionMethod == 'ssh',
                  onSelected: _readOnly ? null : (_) => setState(() => _slipstreamConnectionMethod = 'ssh'),
                  showCheckmark: false,
                  selectedColor: _accent,
                  backgroundColor: _panel,
                  labelStyle: TextStyle(color: _slipstreamConnectionMethod == 'ssh' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600),
                ),
              ],
            ),
            if (_slipstreamConnectionMethod == 'socks') ...[
              const SizedBox(height: 14),
              _sectionTitle('SOCKS5 Credentials (Optional)'),
              _field(_socksUser, 'Username', helper: 'Remote SOCKS5 username; leave blank if authentication is disabled.', suggestions: false),
              const SizedBox(height: 18),
              _field(
                _socksPass,
                'Password',
                obscure: _obscure,
                suggestions: false,
                keyboardType: TextInputType.visiblePassword,
                action: TextInputAction.done,
                suffixIcon: TextButton(
                  onPressed: () => setState(() => _obscure = !_obscure),
                  child: Text(_obscure ? 'Show' : 'Hide', style: const TextStyle(color: _accent)),
                ),
              ),
              const Padding(
                padding: EdgeInsets.only(top: 8),
                child: Text('The Slipstream server must route its tunnel target to a SOCKS5 proxy. ETUZA sends these optional credentials inside the QUIC tunnel.', style: TextStyle(color: _muted, fontSize: 12)),
              ),
            ] else ...[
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
                    labelStyle: TextStyle(color: _sshAuthMode == 'password' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600),
                  ),
                  ChoiceChip(
                    label: const Text('Keyboard Interactive'),
                    selected: _sshAuthMode == 'keyboard-interactive',
                    onSelected: _readOnly ? null : (_) => setState(() => _sshAuthMode = 'keyboard-interactive'),
                    showCheckmark: false,
                    selectedColor: _accent,
                    backgroundColor: _panel,
                    labelStyle: TextStyle(color: _sshAuthMode == 'keyboard-interactive' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600),
                  ),
                ],
              ),
              if (_sshAuthMode == 'keyboard-interactive')
                const Padding(
                  padding: EdgeInsets.only(top: 8),
                  child: Text('Uses the saved password for a single SSH keyboard-interactive prompt. One-time-code or multi-prompt challenges are not supported yet.', style: TextStyle(color: _muted, fontSize: 12)),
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
                title: const Text('SSH Host (optional)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
                subtitle: const Text('Defaults to the tunnel domain when left blank.', style: TextStyle(color: _muted, fontSize: 12)),
                children: [
                  Padding(
                    padding: const EdgeInsets.only(bottom: 12),
                    child: _field(_sshHost, 'SSH Host', suggestions: false, action: TextInputAction.done),
                  ),
                ],
              ),
            ],
          ],
          if (_tunnelType == 'dnstt') ...[
            _sectionTitle('SSH Credentials'),
            _field(_sshPort, 'SSH Port', keyboardType: TextInputType.number, suggestions: false, formatters: [FilteringTextInputFormatter.digitsOnly]),
            const SizedBox(height: 18),
            _field(_user, 'SSH Username', suggestions: false),
            const SizedBox(height: 18),
            Wrap(
              spacing: 10,
              runSpacing: 8,
              children: [
                ChoiceChip(label: const Text('Password'), selected: _sshAuthMode == 'password', onSelected: _readOnly ? null : (_) => setState(() => _sshAuthMode = 'password'), showCheckmark: false, selectedColor: _accent, labelStyle: TextStyle(color: _sshAuthMode == 'password' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600)),
                ChoiceChip(label: const Text('Keyboard Interactive'), selected: _sshAuthMode == 'keyboard-interactive', onSelected: _readOnly ? null : (_) => setState(() => _sshAuthMode = 'keyboard-interactive'), showCheckmark: false, selectedColor: _accent, backgroundColor: _panel, labelStyle: TextStyle(color: _sshAuthMode == 'keyboard-interactive' ? const Color(0xFF111827) : Colors.white, fontWeight: FontWeight.w600)),
              ],
            ),
            if (_sshAuthMode == 'keyboard-interactive')
              const Padding(padding: EdgeInsets.only(top: 8), child: Text('Uses the saved password for a single SSH keyboard-interactive prompt. One-time-code or multi-prompt challenges are not supported yet.', style: TextStyle(color: _muted, fontSize: 12))),
            const SizedBox(height: 18),
            _field(_pass, _sshAuthMode == 'keyboard-interactive' ? 'Keyboard Interactive Response' : 'SSH Password', obscure: _obscure, suggestions: false, keyboardType: TextInputType.visiblePassword, action: TextInputAction.done, suffixIcon: TextButton(onPressed: () => setState(() => _obscure = !_obscure), child: Text(_obscure ? 'Show' : 'Hide', style: const TextStyle(color: _accent)))),
            ExpansionTile(
              tilePadding: EdgeInsets.zero,
              collapsedIconColor: _muted,
              iconColor: _accent,
              title: const Text('SSH Host (optional)', style: TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
              subtitle: const Text('Defaults to the tunnel domain when left blank.', style: TextStyle(color: _muted, fontSize: 12)),
              children: [Padding(padding: const EdgeInsets.only(bottom: 12), child: _field(_sshHost, 'SSH Host', suggestions: false, action: TextInputAction.done))],
            ),
          ],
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
