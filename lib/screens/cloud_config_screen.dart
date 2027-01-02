import 'dart:convert';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';
import 'package:share_plus/share_plus.dart';

import '../models/server.dart';
import '../providers/server_provider.dart';
import '../services/cloud_config_service.dart';
import '../services/engine_module_service.dart';
import '../utils/dns_validator.dart';
import 'engine_manager_screen.dart';

const _cloudBg = Color(0xFF080B12);
const _cloudPanel = Color(0xFF101827);
const _cloudAccent = Color(0xFF67C6FF);
const _cloudMuted = Color(0xFF9CA3B4);

class CloudConfigScreen extends StatefulWidget {
  const CloudConfigScreen({super.key});

  @override
  State<CloudConfigScreen> createState() => _CloudConfigScreenState();
}

class _CloudConfigScreenState extends State<CloudConfigScreen> {
  final _name = TextEditingController();
  final _domain = TextEditingController();
  final _pubkey = TextEditingController();
  final _dns = TextEditingController(text: '169.255.187.57:53');
  final _sshHost = TextEditingController();
  final _sshPort = TextEditingController(text: '22');
  final _sshUser = TextEditingController();
  final _sshPassword = TextEditingController();
  final _socksUser = TextEditingController();
  final _socksPassword = TextEditingController();
  final _engineJson = TextEditingController();
  final _customMinutes = TextEditingController(text: '15');

  final EngineModuleService _engineService = EngineModuleService();
  List<Map<String, dynamic>> _engines = [];
  String? _engineId;
  String _slipstreamMethod = 'ssh';
  String _importLimit = '1';
  String _expiryPreset = '600';
  bool _loadingEngines = true;
  bool _creating = false;
  bool _hidePassword = true;
  bool _hideSocksPassword = true;
  CloudConfigLink? _createdLink;
  String? _error;

  @override
  void initState() {
    super.initState();
    _refreshEngines();
  }

  @override
  void dispose() {
    _name.dispose();
    _domain.dispose();
    _pubkey.dispose();
    _dns.dispose();
    _sshHost.dispose();
    _sshPort.dispose();
    _sshUser.dispose();
    _sshPassword.dispose();
    _socksUser.dispose();
    _socksPassword.dispose();
    _engineJson.dispose();
    _customMinutes.dispose();
    super.dispose();
  }

  bool get _isDnstt => (_engineId ?? '').toLowerCase().contains('dnstt');
  bool get _isSlipstream => (_engineId ?? '').toLowerCase().contains('slipstream');
  bool get _isXray => (_engineId ?? '').toLowerCase() == 'xray';
  bool get _usesGenericJson => !_isDnstt && !_isSlipstream;

  Future<void> _refreshEngines() async {
    setState(() {
      _loadingEngines = true;
      _error = null;
    });
    try {
      final installed = await _engineService.listInstalledForCustomConfigure();
      if (!mounted) return;
      setState(() {
        _engines = installed;
        if (_engineId == null || !installed.any((item) => item['id'] == _engineId)) {
          _engineId = installed.isNotEmpty ? installed.first['id'] as String? : null;
        }
        _loadingEngines = false;
      });
    } catch (error) {
      if (!mounted) return;
      setState(() {
        _loadingEngines = false;
        _error = 'Engine list could not be loaded: $error';
      });
    }
  }

  Future<void> _openEngineManager() async {
    await Navigator.of(context).push(
      MaterialPageRoute<void>(builder: (_) => const EngineManagerScreen()),
    );
    await _refreshEngines();
  }

  void _message(String message, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(message),
      backgroundColor: error ? Colors.red.shade800 : Colors.green.shade700,
      duration: const Duration(seconds: 5),
    ));
  }

  int? get _selectedImportLimit =>
      _importLimit == 'unlimited' ? null : int.tryParse(_importLimit);

  int? _expirySeconds() {
    if (_expiryPreset != 'custom') return int.tryParse(_expiryPreset);
    final minutes = int.tryParse(_customMinutes.text.trim());
    if (minutes == null || minutes < 1 || minutes > 43200) return null;
    return minutes * 60;
  }

  String? _validate() {
    if (_engineId == null || !_engines.any((item) => item['id'] == _engineId)) {
      return 'Select an installed engine first.';
    }
    if (_name.text.trim().isEmpty) return 'Enter a configuration name.';
    final expiry = _expirySeconds();
    if (expiry == null || expiry < 60 || expiry > 2592000) {
      return 'Import expiry must be between 1 minute and 30 days.';
    }

    if (_usesGenericJson) {
      try {
        final decoded = jsonDecode(_engineJson.text.trim());
        if (decoded is! Map) return 'Engine configuration must be a JSON object.';
        if (_isXray) {
          if (decoded['inbounds'] is! List || decoded['outbounds'] is! List) {
            return 'Xray JSON must contain inbounds and outbounds arrays.';
          }
        }
      } catch (_) {
        return 'Enter valid engine JSON configuration.';
      }
      return null;
    }

    if (_domain.text.trim().isEmpty) return 'Enter the tunnel domain.';
    if (_isDnstt && _pubkey.text.trim().isEmpty) return 'DNSTT requires a public key.';
    if (DnsValidator.validate(_dns.text.trim()) != null) {
      return 'Enter a valid UDP DNS resolver, for example 8.8.8.8:53.';
    }
    final host = _sshHost.text.trim().isEmpty ? _domain.text.trim() : _sshHost.text.trim();
    final port = int.tryParse(_sshPort.text.trim());
    if (host.isEmpty || port == null || port < 1 || port > 65535) {
      return 'Check the SSH host and port.';
    }
    if (_isDnstt || (_isSlipstream && _slipstreamMethod == 'ssh')) {
      if (_sshUser.text.trim().isEmpty || _sshPassword.text.isEmpty) {
        return 'Enter the SSH username and password.';
      }
    }
    if (_isSlipstream && _slipstreamMethod == 'socks' &&
        _socksUser.text.isNotEmpty && _socksPassword.text.isEmpty) {
      return 'Enter the SOCKS password or clear the SOCKS username.';
    }
    return null;
  }

  Future<void> _createLink() async {
    final validation = _validate();
    if (validation != null) {
      _message(validation, error: true);
      return;
    }

    setState(() {
      _creating = true;
      _createdLink = null;
    });

    try {
      final isSocks = _isSlipstream && _slipstreamMethod == 'socks';
      final server = Server(
        name: _name.text.trim(),
        type: _engineId!,
        xrayConfigJson: _usesGenericJson ? _engineJson.text.trim() : '',
        domain: _domain.text.trim(),
        pubkey: _isDnstt ? _pubkey.text.trim() : '',
        nameserver: _usesGenericJson ? '169.255.187.57:53' : DnsValidator.normalize(_dns.text.trim()),
        transport: 'udp',
        authoritativeMode: _isSlipstream ? false : true,
        sshUser: (_isDnstt || (_isSlipstream && !isSocks)) ? _sshUser.text.trim() : '',
        sshPass: (_isDnstt || (_isSlipstream && !isSocks)) ? _sshPassword.text : '',
        sshHost: _usesGenericJson ? '' : (_sshHost.text.trim().isEmpty ? _domain.text.trim() : _sshHost.text.trim()),
        sshPort: int.tryParse(_sshPort.text.trim()) ?? 22,
        slipstreamConnectionMethod: _isSlipstream ? _slipstreamMethod : 'ssh',
        slipstreamSocksUsername: isSocks && _socksUser.text.trim().isNotEmpty ? _socksUser.text.trim() : null,
        slipstreamSocksPassword: isSocks && _socksUser.text.trim().isNotEmpty ? _socksPassword.text : null,
        isCustom: true,
      );

      final profile = server.toJson()
        ..remove('id')
        ..remove('configLocked')
        ..remove('configHwid')
        ..remove('configExpiresAt')
        ..remove('configNote');

      final link = await CloudConfigService.createLink(
        profile: profile,
        importLimit: _selectedImportLimit,
        expiresInSeconds: _expirySeconds()!,
      );

      if (!mounted) return;
      setState(() => _createdLink = link);
    } catch (error) {
      if (mounted) _message('Cloud link could not be created: $error', error: true);
    } finally {
      if (mounted) setState(() => _creating = false);
    }
  }

  Widget _field(
    String label,
    TextEditingController controller, {
    bool obscure = false,
    int maxLines = 1,
    TextInputType? keyboardType,
    Widget? suffix,
    String? hint,
  }) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      maxLines: obscure ? 1 : maxLines,
      keyboardType: keyboardType,
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        labelText: label,
        hintText: hint,
        labelStyle: const TextStyle(color: _cloudMuted),
        hintStyle: const TextStyle(color: Colors.white38),
        filled: true,
        fillColor: _cloudPanel,
        suffixIcon: suffix,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  Widget _section(String title, List<Widget> children) {
    return Card(
      color: _cloudPanel,
      margin: const EdgeInsets.only(bottom: 14),
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Text(title, style: const TextStyle(color: _cloudAccent, fontWeight: FontWeight.w700)),
            const SizedBox(height: 12),
            ...children,
          ],
        ),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _cloudBg,
      appBar: AppBar(
        title: const Text('Cloud Configure'),
        backgroundColor: _cloudBg,
      ),
      body: ListView(
        keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
        padding: const EdgeInsets.all(16),
        children: [
          const Text(
            'Create a separate cloud configuration link. This form does not read or reuse Custom Configure fields.',
            style: TextStyle(color: _cloudMuted, height: 1.45),
          ),
          const SizedBox(height: 14),
          if (_error != null)
            Padding(
              padding: const EdgeInsets.only(bottom: 12),
              child: Text(_error!, style: const TextStyle(color: Colors.orangeAccent)),
            ),
          _section('CONFIGURATION', [
            _field('Configuration Name', _name, hint: 'My cloud profile'),
            const SizedBox(height: 12),
            if (_loadingEngines)
              const Center(child: CircularProgressIndicator())
            else if (_engines.isEmpty)
              Column(
                crossAxisAlignment: CrossAxisAlignment.stretch,
                children: [
                  const Text(
                    'No compatible downloaded engine is available yet. Download an engine first.',
                    style: TextStyle(color: Colors.orangeAccent),
                  ),
                  const SizedBox(height: 8),
                  OutlinedButton.icon(
                    onPressed: _openEngineManager,
                    icon: const Icon(Icons.download),
                    label: const Text('OPEN ENGINE MANAGER'),
                  ),
                  TextButton(onPressed: _refreshEngines, child: const Text('Refresh engines')),
                ],
              )
            else
              DropdownButtonFormField<String>(
                value: _engineId,
                dropdownColor: _cloudPanel,
                decoration: const InputDecoration(
                  labelText: 'Engine',
                  border: OutlineInputBorder(),
                ),
                items: _engines.map((engine) {
                  final id = engine['id'] as String? ?? '';
                  final name = engine['name'] as String? ?? id.toUpperCase();
                  return DropdownMenuItem<String>(value: id, child: Text(name));
                }).toList(),
                onChanged: (value) => setState(() {
                  _engineId = value;
                  _createdLink = null;
                }),
              ),
            const SizedBox(height: 12),
            if (_engineId != null && _usesGenericJson) ...[
              _field(
                _isXray ? 'Xray JSON Configuration' : 'Engine Configuration JSON',
                _engineJson,
                maxLines: 12,
                keyboardType: TextInputType.multiline,
                hint: '{ ... }',
              ),
            ],
            if (_engineId != null && !_usesGenericJson) ...[
              _field('Tunnel Domain', _domain, hint: 'tunnel.example.com'),
              const SizedBox(height: 12),
              if (_isDnstt) ...[
                _field('DNSTT Public Key', _pubkey, maxLines: 2),
                const SizedBox(height: 12),
              ],
              _field('DNS Resolver', _dns, hint: '8.8.8.8:53'),
              const SizedBox(height: 12),
              if (_isSlipstream) ...[
                DropdownButtonFormField<String>(
                  value: _slipstreamMethod,
                  decoration: const InputDecoration(
                    labelText: 'Slipstream connection method',
                    border: OutlineInputBorder(),
                  ),
                  items: const [
                    DropdownMenuItem(value: 'ssh', child: Text('SSH')),
                    DropdownMenuItem(value: 'socks', child: Text('SOCKS5')),
                  ],
                  onChanged: (value) => setState(() => _slipstreamMethod = value ?? 'ssh'),
                ),
                const SizedBox(height: 12),
              ],
              if (!_isSlipstream || _slipstreamMethod == 'ssh') ...[
                _field('SSH Host (optional)', _sshHost, hint: 'Defaults to tunnel domain'),
                const SizedBox(height: 12),
                _field('SSH Port', _sshPort, keyboardType: TextInputType.number,
                  suffix: const Padding(padding: EdgeInsets.all(12), child: Text('22'))),
                const SizedBox(height: 12),
                _field('SSH Username', _sshUser),
                const SizedBox(height: 12),
                _field('SSH Password', _sshPassword, obscure: _hidePassword,
                  suffix: IconButton(
                    onPressed: () => setState(() => _hidePassword = !_hidePassword),
                    icon: Icon(_hidePassword ? Icons.visibility : Icons.visibility_off),
                  )),
              ],
              if (_isSlipstream && _slipstreamMethod == 'socks') ...[
                _field('SOCKS5 Username (optional)', _socksUser),
                const SizedBox(height: 12),
                _field('SOCKS5 Password (optional)', _socksPassword, obscure: _hideSocksPassword,
                  suffix: IconButton(
                    onPressed: () => setState(() => _hideSocksPassword = !_hideSocksPassword),
                    icon: Icon(_hideSocksPassword ? Icons.visibility : Icons.visibility_off),
                  )),
              ],
            ],
          ]),
          _section('LINK RULES', [
            DropdownButtonFormField<String>(
              value: _importLimit,
              decoration: const InputDecoration(
                labelText: 'Maximum successful imports',
                border: OutlineInputBorder(),
              ),
              items: const [
                DropdownMenuItem(value: '1', child: Text('Once only')),
                DropdownMenuItem(value: '2', child: Text('2 imports')),
                DropdownMenuItem(value: '5', child: Text('5 imports')),
                DropdownMenuItem(value: '10', child: Text('10 imports')),
                DropdownMenuItem(value: 'unlimited', child: Text('Unlimited imports')),
              ],
              onChanged: (value) => setState(() {
                _importLimit = value ?? '1';
                _createdLink = null;
              }),
            ),
            const SizedBox(height: 12),
            DropdownButtonFormField<String>(
              value: _expiryPreset,
              decoration: const InputDecoration(
                labelText: 'Import link expires after',
                border: OutlineInputBorder(),
              ),
              items: const [
                DropdownMenuItem(value: '60', child: Text('1 minute')),
                DropdownMenuItem(value: '300', child: Text('5 minutes')),
                DropdownMenuItem(value: '600', child: Text('10 minutes')),
                DropdownMenuItem(value: '1800', child: Text('30 minutes')),
                DropdownMenuItem(value: '3600', child: Text('1 hour')),
                DropdownMenuItem(value: '21600', child: Text('6 hours')),
                DropdownMenuItem(value: '43200', child: Text('12 hours')),
                DropdownMenuItem(value: '86400', child: Text('1 day')),
                DropdownMenuItem(value: '604800', child: Text('7 days')),
                DropdownMenuItem(value: '2592000', child: Text('30 days')),
                DropdownMenuItem(value: 'custom', child: Text('Custom minutes')),
              ],
              onChanged: (value) => setState(() {
                _expiryPreset = value ?? '600';
                _createdLink = null;
              }),
            ),
            if (_expiryPreset == 'custom') ...[
              const SizedBox(height: 12),
              _field('Custom expiry (minutes, max 43200)', _customMinutes,
                keyboardType: TextInputType.number,
                suffix: const Padding(padding: EdgeInsets.all(12), child: Text('min'))),
            ],
            const SizedBox(height: 10),
            const Text(
              'The countdown starts immediately when you generate the link. A late import is rejected by the cloud server. Password and HWID locks from Custom Configure are not used here.',
              style: TextStyle(color: _cloudMuted, fontSize: 12, height: 1.45),
            ),
          ]),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              onPressed: _creating || _loadingEngines || _engines.isEmpty ? null : _createLink,
              icon: _creating
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_upload),
              label: Text(_creating ? 'CREATING SECURE LINK...' : 'GENERATE CLOUD LINK'),
            ),
          ),
          if (_createdLink != null) ...[
            const SizedBox(height: 18),
            _section('YOUR CLOUD CONFIG LINK', [
              SelectableText(_createdLink!.url,
                style: const TextStyle(color: Colors.white, fontSize: 12, height: 1.5)),
              const SizedBox(height: 10),
              Text(
                'Expires: \${_createdLink!.expiresAt.toLocal()}\\n'
                'Import limit: \${_createdLink!.importLimit?.toString() ?? 'Unlimited'}',
                style: const TextStyle(color: _cloudMuted, fontSize: 12),
              ),
              const SizedBox(height: 10),
              OutlinedButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: _createdLink!.url));
                  if (mounted) _message('Cloud link copied.');
                },
                icon: const Icon(Icons.copy),
                label: const Text('COPY LINK'),
              ),
              FilledButton.icon(
                onPressed: () => Share.share(
                  'Import this ETUZA Cloud Configure link in ETUZA TUNNEL PLUS:\\n\${_createdLink!.url}',
                  subject: 'ETUZA Cloud Configure',
                ),
                icon: const Icon(Icons.share),
                label: const Text('SHARE LINK'),
              ),
            ]),
          ],
        ],
      ),
    );
  }
}
