import 'dart:async';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import '../services/engine_module_service.dart';

class EngineManagerScreen extends StatefulWidget {
  const EngineManagerScreen({super.key});

  @override
  State<EngineManagerScreen> createState() => _EngineManagerScreenState();
}

class _EngineManagerScreenState extends State<EngineManagerScreen> {
  final EngineModuleService _service = EngineModuleService();
  late Future<List<Map<String, dynamic>>> _modules;
  final Map<String, int> _progress = <String, int>{};
  final Set<String> _busy = <String>{};
  StreamSubscription<Map<String, dynamic>>? _progressSubscription;

  @override
  void initState() {
    super.initState();
    _modules = _service.list();
    _progressSubscription = _service.progress.listen((event) {
      final id = event['engineId'] as String?;
      final value = event['progress'] as int?;
      if (id == null || value == null || !mounted) return;
      setState(() => _progress[id] = value.clamp(0, 100).toInt());
    }, onError: (_) {});
  }

  @override
  void dispose() {
    _progressSubscription?.cancel();
    super.dispose();
  }

  Future<void> _refresh() async {
    setState(() => _modules = _service.list());
    await _modules;
  }

  Future<void> _download(String id) async {
    setState(() {
      _busy.add(id);
      _progress[id] = 0;
    });
    try {
      await _service.download(id);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('$id module downloaded, verified and loaded.')),
      );
      await _refresh();
    } on PlatformException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message ?? 'Could not download $id.')),
      );
    } catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text('Could not download $id: $error')),
      );
    } finally {
      if (mounted) setState(() => _busy.remove(id));
    }
  }

  Future<void> _remove(String id) async {
    final approved = await showDialog<bool>(
          context: context,
          builder: (context) => AlertDialog(
            title: const Text('Remove engine module?'),
            content: Text('The cached $id engine files will be deleted. You can download the module again later.'),
            actions: [
              TextButton(onPressed: () => Navigator.pop(context, false), child: const Text('Cancel')),
              FilledButton(onPressed: () => Navigator.pop(context, true), child: const Text('Remove')),
            ],
          ),
        ) ??
        false;
    if (!approved || !mounted) return;
    try {
      await _service.remove(id);
      await _refresh();
    } on PlatformException catch (error) {
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text(error.message ?? 'Could not remove $id.')),
      );
    }
  }

  String _statusLabel(Map<String, dynamic> item) {
    switch (item['state']) {
      case 'installed':
        return 'Downloaded · verified';
      case 'available':
        return 'Ready to download';
      case 'needs_source':
        return 'Needs source / specification';
      default:
        return 'Implementation not ready';
    }
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      appBar: AppBar(
        title: const Text('Engine Manager'),
        actions: [
          IconButton(
            tooltip: 'Refresh',
            onPressed: _refresh,
            icon: const Icon(Icons.refresh),
          ),
        ],
      ),
      body: FutureBuilder<List<Map<String, dynamic>>>(
        future: _modules,
        builder: (context, snapshot) {
          if (snapshot.connectionState == ConnectionState.waiting) {
            return const Center(child: CircularProgressIndicator());
          }
          if (snapshot.hasError) {
            return Center(
              child: Padding(
                padding: const EdgeInsets.all(24),
                child: Column(
                  mainAxisSize: MainAxisSize.min,
                  children: [
                    const Icon(Icons.error_outline, size: 36),
                    const SizedBox(height: 12),
                    Text('Could not load engine catalog: ${snapshot.error}', textAlign: TextAlign.center),
                    const SizedBox(height: 12),
                    FilledButton(onPressed: _refresh, child: const Text('Try again')),
                  ],
                ),
              ),
            );
          }
          final modules = snapshot.data ?? const <Map<String, dynamic>>[];
          return ListView(
            padding: const EdgeInsets.all(16),
            children: [
              Card(
                child: Padding(
                  padding: const EdgeInsets.all(16),
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: const [
                      Row(
                        children: [
                          Icon(Icons.extension_outlined),
                          SizedBox(width: 10),
                          Expanded(child: Text('One ETUZA APK · Modular engines', style: TextStyle(fontWeight: FontWeight.w700))),
                        ],
                      ),
                      SizedBox(height: 8),
                      Text('Download engine modules only when needed. Files are stored in private app storage and checked against the ETUZA signing certificate and SHA-256 manifest. No separate engine APK is installed.'),
                    ],
                  ),
                ),
              ),
              const SizedBox(height: 12),
              for (final item in modules) _engineTile(item),
            ],
          );
        },
      ),
    );
  }

  Widget _engineTile(Map<String, dynamic> item) {
    final id = item['id'] as String? ?? '';
    final name = item['name'] as String? ?? id;
    final supported = item['supported'] == true;
    final installed = item['installed'] == true;
    final busy = _busy.contains(id);
    final progress = _progress[id] ?? 0;
    final note = (item['note'] as String?)?.trim() ?? '';
    return Card(
      child: Padding(
        padding: const EdgeInsets.all(14),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Row(
              children: [
                const Icon(Icons.memory_outlined),
                const SizedBox(width: 10),
                Expanded(
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [
                      Text(name, style: const TextStyle(fontWeight: FontWeight.w700)),
                      const SizedBox(height: 3),
                      Text(_statusLabel(item), style: Theme.of(context).textTheme.bodySmall),
                    ],
                  ),
                ),
                if (installed)
                  IconButton(
                    tooltip: 'Remove cached module',
                    onPressed: busy ? null : () => _remove(id),
                    icon: const Icon(Icons.delete_outline),
                  )
                else if (supported)
                  FilledButton.tonal(
                    onPressed: busy ? null : () => _download(id),
                    child: Text(busy ? 'Downloading…' : 'Download'),
                  )
                else
                  const Icon(Icons.lock_clock_outlined, color: Colors.white54),
              ],
            ),
            if (busy) ...[
              const SizedBox(height: 10),
              LinearProgressIndicator(value: progress == 0 ? null : progress / 100),
              const SizedBox(height: 4),
              Text(progress == 0 ? 'Preparing secure download…' : '$progress%', style: Theme.of(context).textTheme.bodySmall),
            ],
            if (note.isNotEmpty) ...[
              const SizedBox(height: 8),
              Text(note, style: Theme.of(context).textTheme.bodySmall),
            ],
          ],
        ),
      ),
    );
  }
}
