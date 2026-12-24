import 'package:flutter/material.dart';
import '../models/server.dart';
import 'network_logo.dart';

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
        leading: NetworkLogo(
          fallbackUrl: server.logoUrl,
          fallbackLabel: server.name,
          size: 48,
        ),
        // The server picker intentionally shows only the profile name.
        // Domain, resolver, expiry and lock details remain inside profile settings.
        title: Text(server.name, style: TextStyle(fontWeight: selected ? FontWeight.w700 : FontWeight.w500)),
        trailing: Row(
          mainAxisSize: MainAxisSize.min,
          children: [
            if (!server.isCustom)
              const Padding(
                padding: EdgeInsets.only(right: 8),
                child: Icon(Icons.lock_outline, color: Color(0xFF9AA4B2), size: 17),
              ),
            if (trailing != null)
              trailing!
            else if (selected)
              const Icon(Icons.check_circle, color: Color(0xFF00C853)),
          ],
        ),
      ),
    );
  }
}
