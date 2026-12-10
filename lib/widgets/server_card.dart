import 'package:flutter/material.dart';
import '../models/server.dart';

class ServerCard extends StatelessWidget {
  final Server server;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;

  const ServerCard({
    super.key,
    required this.server,
    required this.selected,
    required this.onTap,
    this.trailing,
  });

  @override
  Widget build(BuildContext context) {
    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: selected ? const Color(0xFF1B4332) : const Color(0xFF161B22),
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: selected
            ? const BorderSide(color: Color(0xFF00C853), width: 1.5)
            : BorderSide.none,
      ),
      child: ListTile(
        onTap: onTap,
        leading: server.logoUrl?.isNotEmpty == true
            ? Container(
                width: 48,
                height: 48,
                clipBehavior: Clip.antiAlias,
                decoration: BoxDecoration(
                  color: const Color(0xFF21262D),
                  borderRadius: BorderRadius.circular(12),
                ),
                child: Image.network(
                  server.logoUrl!,
                  fit: BoxFit.contain,
                  errorBuilder: (context, error, stackTrace) => Center(
                    child: Text(
                      server.country.toUpperCase().length >= 2
                          ? server.country.toUpperCase().substring(0, 2)
                          : server.country.toUpperCase(),
                      style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white70),
                    ),
                  ),
                ),
              )
            : CircleAvatar(
                backgroundColor: const Color(0xFF21262D),
                child: Text(
                  server.country.toUpperCase().length >= 2
                      ? server.country.toUpperCase().substring(0, 2)
                      : server.country.toUpperCase(),
                  style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white70),
                ),
              ),
        title: Text(server.name, style: TextStyle(fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
        subtitle: Text(
          [
            '${server.domain} • ${server.nameserver}',
            if (server.configNote?.isNotEmpty == true) 'NOTE: ${server.configNote}',
            if (server.configExpiresAt != null)
              'Expires: ${server.configExpiresAt!.toLocal().toString().substring(0, 16)}',
            if (server.configHwid != null) 'HWID locked',
            if (server.configLocked) 'Read-only',
          ].join(' • '),
          maxLines: 2,
          overflow: TextOverflow.ellipsis,
          style: const TextStyle(fontSize: 12, color: Colors.white54),
        ),
        trailing: trailing ??
            (selected ? const Icon(Icons.check_circle, color: Color(0xFF00C853)) : null),
      ),
    );
  }
}
