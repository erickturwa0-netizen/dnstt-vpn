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
    final subtitle = server.isLocked
        ? (server.isExpired
            ? 'Locked config • Expired'
            : server.expiresAt == null
                ? 'Locked config'
                : 'Locked config • Expires ' + server.expiresAt!.toLocal().toString().substring(0, 16))
        : server.isVless
            ? server.vlessHost + ':' + server.vlessPort.toString() + ' • VLESS WS + TLS'
            : server.domain + ' • ' + server.nameserver;

    return Card(
      margin: const EdgeInsets.only(bottom: 8),
      color: selected ? const Color(0xFF1B4332) : null,
      shape: RoundedRectangleBorder(
        borderRadius: BorderRadius.circular(14),
        side: selected
            ? const BorderSide(color: Color(0xFF00C853), width: 1.5)
            : BorderSide.none,
      ),
      child: ListTile(
        onTap: onTap,
        leading: CircleAvatar(
          backgroundColor: const Color(0xFF21262D),
          child: Text(
            server.country.toUpperCase().length >= 2
                ? server.country.toUpperCase().substring(0, 2)
                : server.country.toUpperCase(),
            style: const TextStyle(fontSize: 12, fontWeight: FontWeight.bold, color: Colors.white70),
          ),
        ),
        title: Row(
          children: [
            Expanded(child: Text(server.name, style: TextStyle(fontWeight: selected ? FontWeight.w700 : FontWeight.w500))),
            if (server.isLocked) const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.lock, size: 15, color: Colors.amber),
            ),
            if (server.isExpired) const Padding(
              padding: EdgeInsets.only(left: 6),
              child: Icon(Icons.timer_off, size: 15, color: Colors.redAccent),
            ),
          ],
        ),
        subtitle: Text(subtitle, style: const TextStyle(fontSize: 12, color: Colors.white54)),
        trailing: trailing ??
            (selected ? const Icon(Icons.check_circle, color: Color(0xFF00C853)) : null),
      ),
    );
  }
}
