import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:provider/provider.dart';

import '../models/server.dart';
import '../providers/server_provider.dart';
import '../providers/vpn_provider.dart';
import '../utils/config_crypto.dart';
import '../widgets/server_card.dart';
import 'add_config_screen.dart';

class ConfigScreen extends StatelessWidget {
  const ConfigScreen({super.key});

  Future<Map<String, dynamic>?> _exportOptions(BuildContext context, {bool forceLock = false}) async {
    final now = DateTime.now();
    var expiry = now.add(const Duration(days: 7));
    var expiryTime = TimeOfDay.fromDateTime(expiry);
    var locked = forceLock;
    var error = '';
    final passwordController = TextEditingController();
    final confirmController = TextEditingController();
    final hwidController = TextEditingController();
    var hwidEnabled = false;

    final result = await showDialog<Map<String, dynamic>>(
      context: context,
      builder: (dialogContext) => StatefulBuilder(
        builder: (context, setState) => AlertDialog(
          title: const Text('Export Config'),
          content: SingleChildScrollView(
            child: Column(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.start,
              children: [
                const Text('Choose when this exported config expires.'),
                const SizedBox(height: 12),
                OutlinedButton.icon(
                  icon: const Icon(Icons.calendar_month),
                  label: Text(MaterialLocalizations.of(context).formatMediumDate(expiry)),
                  onPressed: () async {
                    final picked = await showDatePicker(
                      context: context,
                      initialDate: expiry,
                      firstDate: DateTime(now.year, now.month, now.day),
                      lastDate: DateTime(now.year + 5, 12, 31),
                    );
                    if (picked != null) {
                      setState(() {
                        expiry = DateTime(
                          picked.year, picked.month, picked.day,
                          expiryTime.hour, expiryTime.minute,
                        );
                      });
                    }
                  },
                ),
                OutlinedButton.icon(
                  icon: const Icon(Icons.schedule),
                  label: Text(expiryTime.format(context)),
                  onPressed: () async {
                    final picked = await showTimePicker(
                      context: context,
                      initialTime: expiryTime,
                    );
                    if (picked != null) {
                      setState(() {
                        expiryTime = picked;
                        expiry = DateTime(
                          expiry.year, expiry.month, expiry.day,
                          picked.hour, picked.minute,
                        );
                      });
                    }
                  },
                ),
                const Divider(height: 24),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: locked,
                  onChanged: forceLock ? null : (value) => setState(() {
                    locked = value ?? false;
                    error = '';
                  }),
                  title: const Text('Lock 🔐 Config'),
                  subtitle: Text(forceLock
                      ? 'Already locked: export will stay password-protected'
                      : 'Hide server details and disable editing after import'),
                ),
                CheckboxListTile(
                  contentPadding: EdgeInsets.zero,
                  controlAffinity: ListTileControlAffinity.leading,
                  value: hwidEnabled,
                  onChanged: (value) => setState(() {
                    hwidEnabled = value ?? false;
                    if (!hwidEnabled) hwidController.clear();
                  }),
                  title: const Text('HWID Lock'),
                  subtitle: const Text('Bind this exported config to one device'),
                ),
                if (hwidEnabled) ...[
                  TextField(
                    controller: hwidController,
                    textCapitalization: TextCapitalization.characters,
                    decoration: InputDecoration(
                      labelText: 'Device HWID',
                      hintText: 'Paste HWID copied from Profile',
                      suffixIcon: IconButton(
                        tooltip: 'Paste HWID',
                        icon: const Icon(Icons.content_paste),
                        onPressed: () async {
                          final clip = await Clipboard.getData(Clipboard.kTextPlain);
                          if (clip?.text != null) {
                            hwidController.text = clip!.text!.trim();
                            setState(() {});
                          }
                        },
                      ),
                    ),
                  ),
                ],
                if (locked) ...[
                  TextField(
                    controller: passwordController,
                    obscureText: true,
                    decoration: const InputDecoration(
                      labelText: 'Config password',
                      helperText: 'At least 8 characters',
                    ),
                  ),
                  const SizedBox(height: 8),
                  TextField(
                    controller: confirmController,
                    obscureText: true,
                    decoration: const InputDecoration(labelText: 'Confirm password'),
                  ),
                ],
                if (error.isNotEmpty)
                  Padding(
                    padding: const EdgeInsets.only(top: 8),
                    child: Text(error, style: const TextStyle(color: Colors.red)),
                  ),
              ],
            ),
          ),
          actions: [
            TextButton(
              onPressed: () => Navigator.pop(dialogContext),
              child: const Text('Cancel'),
            ),
            FilledButton.icon(
              icon: const Icon(Icons.ios_share),
              label: const Text('Export'),
              onPressed: () {
                if (!expiry.isAfter(DateTime.now())) {
                  setState(() => error = 'Expiry date and time must be in the future.');
                  return;
                }
                if (hwidEnabled && hwidController.text.trim().isEmpty) {
                  setState(() => error = 'Paste the device HWID or turn off HWID Lock.');
                  return;
                }
                if (locked) {
                  if (passwordController.text.trim().length < 8) {
                    setState(() => error = 'Password must contain at least 8 characters.');
                    return;
                  }
                  if (passwordController.text != confirmController.text) {
                    setState(() => error = 'Passwords do not match.');
                    return;
                  }
                }
                Navigator.pop(dialogContext, {
                  'expiresAt': expiry,
                  'locked': locked,
                  'password': locked ? passwordController.text : null,
                  'hwid': hwidEnabled ? hwidController.text.trim() : null,
                });
              },
            ),
          ],
        ),
      ),
    );

    passwordController.dispose();
    confirmController.dispose();
    hwidController.dispose();
    return result;
  }

  Future<void> _exportServer(BuildContext context, Server server) async {
    try {
      final options = await _exportOptions(context, forceLock: server.isLocked);
      if (options == null || !context.mounted) return;
      final hwid = options['hwid'] as String?;
      final exportServer = (hwid != null && hwid.isNotEmpty)
          ? server.copyWith(deviceHwid: hwid)
          : server.copyWith(deviceHwid: '');
      final bundle = await ConfigCrypto.exportBundle(
        config: exportServer.toJson(),
        expiresAt: options['expiresAt'] as DateTime,
        locked: options['locked'] as bool,
        password: options['password'] as String?,
      );
      final code = 'etv//' + base64Url.encode(utf8.encode(bundle)).replaceAll('=', '');
      if (!context.mounted) return;
      await showDialog<void>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('ETUZA export code'),
          content: SizedBox(
            width: double.maxFinite,
            child: SelectableText(code, style: const TextStyle(fontSize: 12)),
          ),
          actions: [
            TextButton(
              onPressed: () async {
                await Clipboard.setData(ClipboardData(text: code));
                if (dialogContext.mounted) Navigator.pop(dialogContext);
                if (context.mounted) ScaffoldMessenger.of(context).showSnackBar(
                  const SnackBar(content: Text('etv// code copied. Paste it in IMPORT.')),
                );
              },
              child: const Text('COPY CODE'),
            ),
            TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CLOSE')),
          ],
        ),
      );
    } catch (e) {
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Export failed: ' + e.toString())),
      );
    }
  }

  Future<String?> _askImportPassword(BuildContext context) async {
    final controller = TextEditingController();
    final result = await showDialog<String>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Unlock Config'),
        content: TextField(
          controller: controller,
          obscureText: true,
          autofocus: true,
          decoration: const InputDecoration(labelText: 'Config password'),
          onSubmitted: (value) => Navigator.pop(dialogContext, value),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext),
            child: const Text('Cancel'),
          ),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, controller.text),
            child: const Text('Unlock'),
          ),
        ],
      ),
    );
    controller.dispose();
    return result;
  }

  Future<void> _importConfig(BuildContext context) async {
    try {
      final codeController = TextEditingController();
      final source = await showDialog<String>(
        context: context,
        builder: (dialogContext) => AlertDialog(
          title: const Text('Import Config'),
          content: Column(mainAxisSize: MainAxisSize.min, children: [
            const Text('Chagua faili la JSON au bandika code ya etv//.'),
            const SizedBox(height: 12),
            TextField(controller: codeController, minLines: 2, maxLines: 5,
              decoration: const InputDecoration(labelText: 'etv// import code', hintText: 'etv//...')),
          ]),
          actions: [
            TextButton(onPressed: () => Navigator.pop(dialogContext, 'file'), child: const Text('CHOOSE FILE')),
            FilledButton(onPressed: () => Navigator.pop(dialogContext, codeController.text.trim()), child: const Text('IMPORT CODE')),
          ],
        ),
      );
      codeController.dispose();
      if (source == null) return;
      String content;
      if (source == 'file') {
        final picked = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: ['json'],
        withData: true,
      );
        if (picked == null || picked.files.isEmpty) return;
        final file = picked.files.single;
        content = file.bytes != null ? utf8.decode(file.bytes!) : await File(file.path!).readAsString();
      } else {
        if (!source.startsWith('etv//')) {
          throw const FormatException('Invalid import code. Code must start with etv//');
        }
        var encoded = source.substring(5).trim();
        while (encoded.length % 4 != 0) { encoded += '='; }
        content = utf8.decode(base64Url.decode(encoded));
      }

      String? password;
      if (ConfigCrypto.requiresPassword(content)) {
        password = await _askImportPassword(context);
        if (password == null || !context.mounted) return;
      }
      final count = await context.read<ServerProvider>().importFromContent(
        content,
        password: password,
      );
      if (!context.mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Imported ' + count.toString() + ' config(s)')),
      );
    } catch (e) {
      if (!context.mounted) return;
      var message = e.toString();
      if (message.contains('CONFIG_EXPIRED')) {
        message = 'This config has expired and cannot be imported.';
      } else if (message.contains('Wrong password')) {
        message = 'Wrong password or damaged config file.';
      } else if (message.contains('PASSWORD_REQUIRED')) {
        message = 'This config requires a password.';
      }
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Import failed: ' + message)),
      );
    }
  }

  @override
  Widget build(BuildContext context) {
    final servers = context.watch<ServerProvider>();
    final vpn = context.watch<VpnProvider>();
    return Scaffold(
      appBar: AppBar(title: const Text('Config / Servers')),
      body: Column(
        children: [
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 16, 16, 8),
            child: SizedBox(
              width: double.infinity,
              height: 48,
              child: OutlinedButton.icon(
                onPressed: servers.loading ? null : () async {
                  final messenger = ScaffoldMessenger.of(context);
                  final ok = await servers.updateServers();
                  if (!context.mounted) return;
                  messenger.showSnackBar(SnackBar(
                    content: Text(ok
                      ? 'Servers Updated - ' + servers.lastUpdatedCount.toString() + ' server(s) found'
                      : 'Failed to update servers, check internet'),
                    backgroundColor: ok ? Colors.green : Colors.red,
                  ));
                },
                icon: servers.loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_download),
                label: const Text('UPDATE SERVERS'),
              ),
            ),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(
              children: [
                Expanded(
                  child: SizedBox(
                    height: 46,
                    child: FilledButton.icon(
                      onPressed: () => Navigator.push(context, MaterialPageRoute(builder: (_) => const AddConfigScreen())),
                      icon: const Icon(Icons.add),
                      label: const Text('ADD CONFIG'),
                      style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853)),
                    ),
                  ),
                ),
                const SizedBox(width: 10),
                Expanded(
                  child: SizedBox(
                    height: 46,
                    child: OutlinedButton.icon(
                      onPressed: () => _importConfig(context),
                      icon: const Icon(Icons.file_open),
                      label: const Text('IMPORT'),
                    ),
                  ),
                ),
              ],
            ),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: servers.servers.length,
              itemBuilder: (_, i) {
                final server = servers.servers[i];
                return ServerCard(
                  server: server,
                  selected: servers.selected?.id == server.id &&
                      servers.selected?.name == server.name,
                  onTap: () {
                    if (server.isExpired) {
                      ScaffoldMessenger.of(context).showSnackBar(
                        const SnackBar(content: Text('This config has expired')),
                      );
                    } else if (!vpn.isConnected && !vpn.isConnecting) {
                      servers.selectServer(server);
                    }
                  },
                  trailing: Row(
                    mainAxisSize: MainAxisSize.min,
                    children: [
                      if (servers.selected?.name == server.name)
                        const Icon(Icons.check_circle, color: Color(0xFF00C853), size: 20),
                      if (server.isCustom) PopupMenuButton<String>(
                        tooltip: 'Config options',
                        onSelected: (action) {
                          if (action == 'export') {
                            _exportServer(context, server);
                          } else if (action == 'edit' && server.isCustom && !server.isLocked) {
                            Navigator.push(
                              context,
                              MaterialPageRoute(builder: (_) => AddConfigScreen(edit: server)),
                            );
                          } else if (action == 'delete' && server.isCustom) {
                            servers.deleteCustom(server.id!);
                          }
                        },
                        itemBuilder: (context) => [
                          const PopupMenuItem(value: 'export', child: ListTile(
                            dense: true, leading: Icon(Icons.ios_share), title: Text('Export config'),
                          )),
                          if (server.isCustom && !server.isLocked)
                            const PopupMenuItem(value: 'edit', child: ListTile(
                              dense: true, leading: Icon(Icons.edit), title: Text('Edit'),
                            )),
                          if (server.isCustom)
                            const PopupMenuItem(value: 'delete', child: ListTile(
                              dense: true, leading: Icon(Icons.delete_outline), title: Text('Delete'),
                            )),
                        ],
                      ),
                    ],
                  ),
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
