import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/server.dart';
import '../providers/server_provider.dart';
import '../services/device_identity.dart';
import '../services/cloud_config_service.dart';
import '../utils/config_crypto.dart';

const _pageBg = Color(0xFF101318);
const _panelBg = Color(0xFF191E27);
const _accent = Color(0xFFB7C9FF);
const _muted = Color(0xFF9CA3B4);

class ExportConfigScreen extends StatefulWidget {
  final Server server;
  const ExportConfigScreen({super.key, required this.server});

  @override
  State<ExportConfigScreen> createState() => _ExportConfigScreenState();
}

class _ExportConfigScreenState extends State<ExportConfigScreen> {
  final _hwid = TextEditingController();
  final _password = TextEditingController();
  final _note = TextEditingController();
  bool _lockConfig = false;
  bool _hwidEnabled = false;
  bool _passwordEnabled = false;
  bool _expiryEnabled = false;
  bool _noteEnabled = false;
  bool _showPassword = false;
  bool _generating = false;
  DateTime? _expiresAt;
  String? _link;

  @override
  void dispose() {
    _hwid.dispose();
    _password.dispose();
    _note.dispose();
    super.dispose();
  }

  Future<void> _useThisDevice() async {
    try {
      final id = await DeviceIdentity.getHardwareId();
      if (!mounted) return;
      setState(() => _hwid.text = id);
    } catch (e) {
      _message('Could not read this device HWID: $e', error: true);
    }
  }

  Future<void> _pickExpiry() async {
    final now = DateTime.now();
    final initial = _expiresAt ?? now.add(const Duration(days: 30));
    final date = await showDatePicker(
      context: context,
      initialDate: initial,
      firstDate: now,
      lastDate: DateTime(now.year + 10),
    );
    if (date == null || !mounted) return;
    final time = await showTimePicker(
      context: context,
      initialTime: TimeOfDay.fromDateTime(initial),
    );
    if (time == null) return;
    setState(() => _expiresAt = DateTime(
      date.year, date.month, date.day, time.hour, time.minute,
    ));
  }

  void _message(String text, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: error ? Colors.red.shade800 : Colors.green.shade700,
    ));
  }

  Future<void> _generate() async {
    if (widget.server.configLocked) {
      _message('This imported configuration is locked and cannot be exported again.', error: true);
      return;
    }
    if (widget.server.configExpiresAt != null &&
        !DateTime.now().isBefore(widget.server.configExpiresAt!)) {
      _message('This configuration has expired and cannot be exported.', error: true);
      return;
    }
    if (_hwidEnabled && _hwid.text.trim().isEmpty) {
      _message('Enter the Hardware ID or use This Device.', error: true);
      return;
    }
    if (_passwordEnabled && _password.text.length < 6) {
      _message('Export password must be at least 6 characters.', error: true);
      return;
    }
    if (_expiryEnabled && _expiresAt == null) {
      _message('Choose the expiry date and time.', error: true);
      return;
    }
    if (_noteEnabled && _note.text.trim().isEmpty) {
      _message('Enter a note or switch Note off.', error: true);
      return;
    }

    setState(() {
      _generating = true;
      _link = null;
    });
    try {
      final profile = widget.server.toJson()
        ..remove('id')
        ..remove('configLocked')
        ..remove('configHwid')
        ..remove('configExpiresAt')
        ..remove('configNote');

      final payload = <String, dynamic>{
        'format': 'etuza-vpn-config',
        'schema': 1,
        'profile': profile,
        'policy': <String, dynamic>{
          'lockConfig': _lockConfig,
          'hwidEnabled': _hwidEnabled,
          if (_hwidEnabled) 'hwid': _hwid.text.trim(),
          'expiryEnabled': _expiryEnabled,
          if (_expiryEnabled) 'expiresAt': _expiresAt!.toUtc().toIso8601String(),
          'noteEnabled': _noteEnabled,
          if (_noteEnabled) 'note': _note.text.trim(),
        },
      };
      final result = await ConfigCrypto.encryptPayload(
        payload,
        password: _passwordEnabled ? _password.text : null,
      );
      if (!mounted) return;
      setState(() => _link = result);
    } catch (e) {
      _message('Export failed: $e', error: true);
    } finally {
      if (mounted) setState(() => _generating = false);
    }
  }

  Widget _switchTile(String title, String subtitle, bool value,
      ValueChanged<bool> onChanged, IconData icon) {
    return SwitchListTile(
      value: value,
      onChanged: onChanged,
      activeColor: _accent,
      secondary: Icon(icon, color: _accent),
      title: Text(title, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.w600)),
      subtitle: Text(subtitle, style: const TextStyle(color: _muted, fontSize: 12)),
      contentPadding: const EdgeInsets.symmetric(horizontal: 14),
    );
  }

  Widget _input(String label, TextEditingController controller,
      {bool obscure = false, Widget? suffix, int maxLines = 1}) {
    return TextField(
      controller: controller,
      obscureText: obscure,
      maxLines: obscure ? 1 : maxLines,
      style: const TextStyle(color: Colors.white),
      decoration: InputDecoration(
        labelText: label,
        labelStyle: const TextStyle(color: _muted),
        filled: true,
        fillColor: _panelBg,
        suffixIcon: suffix,
        border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
      ),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _pageBg,
      appBar: AppBar(
        title: const Text('Export VPN Config'),
        backgroundColor: _pageBg,
      ),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          Card(
            color: _panelBg,
            child: ListTile(
              leading: const Icon(Icons.dns, color: _accent),
              title: Text(widget.server.name, style: const TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              subtitle: Text(widget.server.domain, style: const TextStyle(color: _muted)),
            ),
          ),
          const SizedBox(height: 12),
          const Text('OPTIONAL RESTRICTIONS', style: TextStyle(color: _accent, fontWeight: FontWeight.bold, letterSpacing: 1)),
          const SizedBox(height: 8),
          Card(
            color: _panelBg,
            child: Column(children: [
              _switchTile('Lock Configure', 'Imported profile becomes read-only.', _lockConfig,
                  (v) => setState(() => _lockConfig = v), Icons.lock_outline),
              const Divider(height: 1, color: Colors.white12),
              _switchTile('HWID Lock', 'Only the selected Android device can import and use it.', _hwidEnabled,
                  (v) => setState(() => _hwidEnabled = v), Icons.phonelink_lock),
              if (_hwidEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                  child: _input('Hardware ID', _hwid, suffix: TextButton(
                    onPressed: _useThisDevice,
                    child: const Text('THIS DEVICE'),
                  )),
                ),
              const Divider(height: 1, color: Colors.white12),
              _switchTile('Password', 'Ask for this password before importing.', _passwordEnabled,
                  (v) => setState(() => _passwordEnabled = v), Icons.password),
              if (_passwordEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                  child: _input('Export Password (min. 6 characters)', _password,
                    obscure: !_showPassword,
                    suffix: IconButton(
                      onPressed: () => setState(() => _showPassword = !_showPassword),
                      icon: Icon(_showPassword ? Icons.visibility_off : Icons.visibility, color: _muted),
                    )),
                ),
              const Divider(height: 1, color: Colors.white12),
              _switchTile('Expire Date & Time', 'Profile stops connecting after this time.', _expiryEnabled,
                  (v) => setState(() => _expiryEnabled = v), Icons.timer_outlined),
              if (_expiryEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                  child: OutlinedButton.icon(
                    onPressed: _pickExpiry,
                    icon: const Icon(Icons.calendar_month),
                    label: Text(_expiresAt == null
                        ? 'SELECT DATE & TIME'
                        : _expiresAt!.toLocal().toString().substring(0, 16)),
                  ),
                ),
              const Divider(height: 1, color: Colors.white12),
              _switchTile('Note', 'Show a note on the imported profile.', _noteEnabled,
                  (v) => setState(() => _noteEnabled = v), Icons.sticky_note_2_outlined),
              if (_noteEnabled)
                Padding(
                  padding: const EdgeInsets.fromLTRB(14, 0, 14, 14),
                  child: _input('Note', _note, maxLines: 3),
                ),
            ]),
          ),
          const SizedBox(height: 12),
          Card(
            color: _panelBg,
            child: const ListTile(
              leading: Icon(Icons.verified_user, color: Colors.greenAccent),
              title: Text('Encryption: ALWAYS ON', style: TextStyle(color: Colors.white, fontWeight: FontWeight.bold)),
              subtitle: Text('AES-256-GCM authenticated encryption. A password adds stronger secrecy; without one, the embedded app key can be extracted by reverse engineering.', style: TextStyle(color: _muted, fontSize: 12)),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              onPressed: _generating ? null : _generate,
              icon: _generating
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.lock),
              label: Text(_generating ? 'ENCRYPTING...' : 'EXPORT / GENERATE'),
            ),
          ),
          if (_link != null) ...[
            const SizedBox(height: 18),
            const Text('YOUR ENCRYPTED VPN LINK', style: TextStyle(color: _accent, fontWeight: FontWeight.bold)),
            const SizedBox(height: 8),
            Container(
              padding: const EdgeInsets.all(12),
              decoration: BoxDecoration(color: _panelBg, borderRadius: BorderRadius.circular(12), border: Border.all(color: Colors.white24)),
              child: SelectableText(_link!, style: const TextStyle(color: Colors.white, fontSize: 12, height: 1.4)),
            ),
            const SizedBox(height: 10),
            SizedBox(
              height: 48,
              child: OutlinedButton.icon(
                onPressed: () async {
                  await Clipboard.setData(ClipboardData(text: _link!));
                  if (mounted) _message('VPN link copied.');
                },
                icon: const Icon(Icons.copy),
                label: const Text('COPY VPN LINK'),
              ),
            ),
          ],
        ],
      ),
    );
  }
}

class ImportConfigScreen extends StatefulWidget {
  const ImportConfigScreen({super.key});

  @override
  State<ImportConfigScreen> createState() => _ImportConfigScreenState();
}

class _ImportConfigScreenState extends State<ImportConfigScreen> {
  final _link = TextEditingController();
  bool _importing = false;

  @override
  void dispose() {
    _link.dispose();
    super.dispose();
  }

  void _message(String text, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: error ? Colors.red.shade800 : Colors.green.shade700,
    ));
  }

  Future<String?> _askPassword() async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      barrierDismissible: false,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Config Password'),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Enter export password'),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CANCEL')),
          FilledButton(onPressed: () => Navigator.pop(dialogContext, controller.text), child: const Text('UNLOCK')),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _import() async {
    final value = _link.text.trim();
    final isLocalEncryptedLink = value.startsWith(ConfigCrypto.scheme);
    final isCloudLink = value.startsWith('https://etuza-tunnel-plus-web.vercel.app/c/');
    if (!isLocalEncryptedLink && !isCloudLink) {
      _message('Paste a valid ETUZA VPN or Cloud Configure link first.', error: true);
      return;
    }

    setState(() => _importing = true);
    try {
      late final Server server;
      if (isCloudLink) {
        server = await CloudConfigService.importLink(
          value,
          provider: context.read<ServerProvider>(),
        );
      } else {
        String? password;
        if (ConfigCrypto.requiresPassword(value)) {
          password = await _askPassword();
          if (password == null) return;
          if (password.isEmpty) throw const FormatException('Password is required.');
        }
        final hwid = await DeviceIdentity.getHardwareId();
        server = await context.read<ServerProvider>().importVpnConfig(
          value,
          password: password,
          currentHwid: hwid,
        );
      }
      if (!mounted) return;
      _message('Imported ' + server.name + ' successfully.');
      Navigator.pop(context);
    } catch (e) {
      if (mounted) _message(e.toString().replaceFirst('FormatException: ', ''), error: true);
    } finally {
      if (mounted) setState(() => _importing = false);
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: _pageBg,
      appBar: AppBar(title: const Text('Import VPN Config'), backgroundColor: _pageBg),
      body: ListView(
        padding: const EdgeInsets.all(16),
        children: [
          const Text('Paste an encrypted ETUZA VPN link or a Cloud Configure share link below.', style: TextStyle(color: _muted)),
          const SizedBox(height: 12),
          TextField(
            controller: _link,
            minLines: 5,
            maxLines: 9,
            keyboardType: TextInputType.multiline,
            style: const TextStyle(color: Colors.white, fontSize: 13),
            decoration: InputDecoration(
              hintText: 'vpn://... or https://etuza-tunnel-plus-web.vercel.app/c/...',
              hintStyle: const TextStyle(color: Colors.white38),
              filled: true,
              fillColor: _panelBg,
              border: OutlineInputBorder(borderRadius: BorderRadius.circular(12)),
              suffixIcon: IconButton(
                tooltip: 'Paste',
                icon: const Icon(Icons.content_paste),
                onPressed: () async {
                  final data = await Clipboard.getData(Clipboard.kTextPlain);
                  if (data?.text != null) setState(() => _link.text = data!.text!.trim());
                },
              ),
            ),
          ),
          const SizedBox(height: 16),
          SizedBox(
            height: 52,
            child: FilledButton.icon(
              onPressed: _importing ? null : _import,
              icon: _importing
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.download),
              label: Text(_importing ? 'CHECKING & IMPORTING...' : 'IMPORT CONFIG'),
            ),
          ),
          const SizedBox(height: 14),
          const Card(
            color: _panelBg,
            child: Padding(
              padding: EdgeInsets.all(14),
              child: Text(
                'The app verifies the encryption, optional password, HWID lock and expiry before saving the profile. A locked profile is read-only.',
                style: TextStyle(color: _muted, fontSize: 12, height: 1.5),
              ),
            ),
          ),
        ],
      ),
    );
  }
}
