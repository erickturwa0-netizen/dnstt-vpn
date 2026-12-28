import 'dart:convert';
import 'dart:io';

import 'package:file_picker/file_picker.dart';
import 'package:path_provider/path_provider.dart';
import 'package:share_plus/share_plus.dart';
import 'package:flutter/material.dart';
import 'package:provider/provider.dart';

import '../models/server.dart';
import '../providers/server_provider.dart';
import '../providers/vpn_provider.dart';
import '../services/etuza_profile_codec.dart';
import '../widgets/server_card.dart';
import 'add_config_screen.dart';
import 'config_transfer_screen.dart';

class ConfigScreen extends StatelessWidget {
  const ConfigScreen({super.key});

  static void _etuzaMessage(BuildContext context, String text, {bool error = false}) {
    ScaffoldMessenger.of(context).showSnackBar(SnackBar(
      content: Text(text),
      backgroundColor: error ? Colors.red.shade800 : Colors.green.shade700,
      duration: const Duration(seconds: 5),
    ));
  }

  static Future<Map<String, String>?> _askEtuzaPasswords(BuildContext context) async {
    final sshPassword = TextEditingController();
    final socksPassword = TextEditingController();
    final result = await showDialog<Map<String, String>>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        title: const Text('Profile passwords'),
        content: Column(mainAxisSize: MainAxisSize.min, children: [
          const Text(
            'Passwords are not included in .etuza files. Enter this device’s credentials.',
            style: TextStyle(fontSize: 12),
          ),
          const SizedBox(height: 12),
          TextField(
            controller: sshPassword,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'SSH password'),
          ),
          const SizedBox(height: 8),
          TextField(
            controller: socksPassword,
            obscureText: true,
            decoration: const InputDecoration(labelText: 'Slipstream SOCKS password (optional)'),
          ),
        ]),
        actions: [
          TextButton(onPressed: () => Navigator.pop(dialogContext), child: const Text('CANCEL')),
          FilledButton(
            onPressed: () => Navigator.pop(dialogContext, {
              'ssh': sshPassword.text,
              'socks': socksPassword.text,
            }),
            child: const Text('CONTINUE'),
          ),
        ],
      ),
    );
    sshPassword.dispose();
    socksPassword.dispose();
    return result;
  }

  static Future<void> _importEtuzaFile(BuildContext context) async {
    try {
      final selection = await FilePicker.platform.pickFiles(
        type: FileType.custom,
        allowedExtensions: const ['etuza'],
        withData: true,
      );
      if (selection == null || selection.files.isEmpty) return;
      final picked = selection.files.single;
      final bytes = picked.bytes ??
          (picked.path == null ? null : await File(picked.path!).readAsBytes());
      if (bytes == null) {
        throw const FormatException('Could not read the selected .etuza file.');
      }
      final passwords = await _askEtuzaPasswords(context);
      if (passwords == null || !context.mounted) return;
      final server = EtuzaProfileCodec.decode(
        utf8.decode(bytes),
        sshPassword: passwords['ssh'] ?? '',
        slipstreamSocksPassword: passwords['socks'] ?? '',
      );
      await context.read<ServerProvider>().addCustom(server);
      if (context.mounted) {
        _etuzaMessage(context, 'Imported ${server.name}. Credentials are stored on this device.');
      }
    } catch (error) {
      if (context.mounted) {
        _etuzaMessage(
          context,
          error.toString().replaceFirst('FormatException: ', ''),
          error: true,
        );
      }
    }
  }

  static Future<void> _exportEtuzaFile(BuildContext context, Server server) async {
    try {
      if (server.configLocked) {
        throw const FormatException('This profile is locked and cannot be exported.');
      }
      final contents = EtuzaProfileCodec.encode(server);
      final directory = await getTemporaryDirectory();
      final safeName = server.name
          .replaceAll(RegExp(r'[^A-Za-z0-9_-]+'), '_')
          .replaceAll(RegExp(r'^_+|_+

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
                  final foundServers = ok && servers.lastUpdatedCount > 0;
                  final message = foundServers
                      ? 'Servers updated - ${servers.lastUpdatedCount} server(s) found'
                      : servers.error ??
                          (ok
                              ? 'No compatible servers were found on the website.'
                              : 'Server update failed. Check your internet connection and try again.');
                  messenger.showSnackBar(SnackBar(
                    content: Text(message),
                    backgroundColor: foundServers ? Colors.green : Colors.orange,
                    duration: const Duration(seconds: 6),
                  ));
                },
                icon: servers.loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_download),
                label: const Text('UPDATE SERVERS'),
              ),
            ),
          ),
          if (servers.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(.10),
                  border: Border.all(color: Colors.orange.withOpacity(.35)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.info_outline, color: Colors.orange, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        servers.error!,
                        style: const TextStyle(fontSize: 12, height: 1.4),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(children: [
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: OutlinedButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const ImportConfigScreen())),
                    icon: const Icon(Icons.download),
                    label: const Text('IMPORT'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: FilledButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const AddConfigScreen())),
                    icon: const Icon(Icons.add),
                    label: const Text('ADD CONFIG'),
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853)),
                  ),
                ),
              ),
            ]),
          ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: SizedBox(
              width: double.infinity,
              height: 44,
              child: OutlinedButton.icon(
                onPressed: () => _importEtuzaFile(context),
                icon: const Icon(Icons.file_open),
                label: const Text('IMPORT UNIVERSAL .ETUZA FILE'),
              ),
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
                  selected: servers.selected?.name == server.name,
                  onTap: () {
                    if (!vpn.isConnected) servers.selectServer(server);
                  },
                  trailing: server.isCustom
                      ? PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert),
                          onSelected: (action) {
                            if (action == 'edit') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => AddConfigScreen(edit: server),
                              ));
                            } else if (action == 'export') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => ExportConfigScreen(server: server),
                              ));
                            } else if (action == 'export_etuza') {
                              _exportEtuzaFile(context, server);
                            } else if (action == 'delete' && server.id != null) {
                              servers.deleteCustom(server.id!);
                            }
                          },
                          itemBuilder: (menuContext) => [
                            PopupMenuItem<String>(
                              value: 'edit',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.edit, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Edit (Read-only)' : 'Edit'),
                              ]),
                            ),
                            PopupMenuItem<String>(
                              value: 'export',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.ios_share, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Export (Blocked)' : 'Export'),
                              ]),
                            ),
                            PopupMenuItem<String>(
                              value: 'export_etuza',
                              enabled: !server.configLocked,
                              child: const Row(children: [
                                Icon(Icons.file_download_outlined, size: 18),
                                SizedBox(width: 10),
                                Text('Export universal .etuza'),
                              ]),
                            ),
                            const PopupMenuItem<String>(
                              value: 'delete',
                              child: Row(children: [
                                Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                                SizedBox(width: 10),
                                Text('Delete'),
                              ]),
                            ),
                          ],
                        )
                      : IconButton(
                          tooltip: 'Export universal .etuza',
                          icon: const Icon(Icons.ios_share),
                          onPressed: () => _exportEtuzaFile(context, server),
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
), '');
      final fileName = '${safeName.isEmpty ? 'etuza-profile' : safeName}.etuza';
      final file = File('${directory.path}/$fileName');
      await file.writeAsString(contents, flush: true);
      await Share.shareXFiles(
        [XFile(file.path)],
        subject: 'ETUZA Tunnel Plus profile',
        text: 'Portable profile. Enter passwords again on the receiving device.',
      );
    } catch (error) {
      if (context.mounted) {
        _etuzaMessage(
          context,
          error.toString().replaceFirst('FormatException: ', ''),
          error: true,
        );
      }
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
                  final foundServers = ok && servers.lastUpdatedCount > 0;
                  final message = foundServers
                      ? 'Servers updated - ${servers.lastUpdatedCount} server(s) found'
                      : servers.error ??
                          (ok
                              ? 'No compatible servers were found on the website.'
                              : 'Server update failed. Check your internet connection and try again.');
                  messenger.showSnackBar(SnackBar(
                    content: Text(message),
                    backgroundColor: foundServers ? Colors.green : Colors.orange,
                    duration: const Duration(seconds: 6),
                  ));
                },
                icon: servers.loading
                  ? const SizedBox(width: 18, height: 18, child: CircularProgressIndicator(strokeWidth: 2))
                  : const Icon(Icons.cloud_download),
                label: const Text('UPDATE SERVERS'),
              ),
            ),
          ),
          if (servers.error != null)
            Padding(
              padding: const EdgeInsets.fromLTRB(16, 0, 16, 10),
              child: Container(
                width: double.infinity,
                padding: const EdgeInsets.all(12),
                decoration: BoxDecoration(
                  color: Colors.orange.withOpacity(.10),
                  border: Border.all(color: Colors.orange.withOpacity(.35)),
                  borderRadius: BorderRadius.circular(10),
                ),
                child: Row(
                  crossAxisAlignment: CrossAxisAlignment.start,
                  children: [
                    const Icon(Icons.info_outline, color: Colors.orange, size: 18),
                    const SizedBox(width: 8),
                    Expanded(
                      child: Text(
                        servers.error!,
                        style: const TextStyle(fontSize: 12, height: 1.4),
                      ),
                    ),
                  ],
                ),
              ),
            ),
          Padding(
            padding: const EdgeInsets.fromLTRB(16, 0, 16, 12),
            child: Row(children: [
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: OutlinedButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const ImportConfigScreen())),
                    icon: const Icon(Icons.download),
                    label: const Text('IMPORT'),
                  ),
                ),
              ),
              const SizedBox(width: 10),
              Expanded(
                child: SizedBox(
                  height: 48,
                  child: FilledButton.icon(
                    onPressed: () => Navigator.push(context,
                      MaterialPageRoute(builder: (_) => const AddConfigScreen())),
                    icon: const Icon(Icons.add),
                    label: const Text('ADD CONFIG'),
                    style: FilledButton.styleFrom(backgroundColor: const Color(0xFF00C853)),
                  ),
                ),
              ),
            ]),
          ),
          Expanded(
            child: ListView.builder(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              itemCount: servers.servers.length,
              itemBuilder: (_, i) {
                final server = servers.servers[i];
                return ServerCard(
                  server: server,
                  selected: servers.selected?.name == server.name,
                  onTap: () {
                    if (!vpn.isConnected) servers.selectServer(server);
                  },
                  trailing: server.isCustom
                      ? PopupMenuButton<String>(
                          icon: const Icon(Icons.more_vert),
                          onSelected: (action) {
                            if (action == 'edit') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => AddConfigScreen(edit: server),
                              ));
                            } else if (action == 'export') {
                              Navigator.push(context, MaterialPageRoute(
                                builder: (_) => ExportConfigScreen(server: server),
                              ));
                            } else if (action == 'delete' && server.id != null) {
                              servers.deleteCustom(server.id!);
                            }
                          },
                          itemBuilder: (menuContext) => [
                            PopupMenuItem<String>(
                              value: 'edit',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.edit, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Edit (Read-only)' : 'Edit'),
                              ]),
                            ),
                            PopupMenuItem<String>(
                              value: 'export',
                              enabled: !server.configLocked,
                              child: Row(children: [
                                Icon(server.configLocked ? Icons.lock : Icons.ios_share, size: 18),
                                const SizedBox(width: 10),
                                Text(server.configLocked ? 'Export (Blocked)' : 'Export'),
                              ]),
                            ),
                            const PopupMenuItem<String>(
                              value: 'delete',
                              child: Row(children: [
                                Icon(Icons.delete_outline, size: 18, color: Colors.redAccent),
                                SizedBox(width: 10),
                                Text('Delete'),
                              ]),
                            ),
                          ],
                        )
                      : null,
                );
              },
            ),
          ),
        ],
      ),
    );
  }
}
