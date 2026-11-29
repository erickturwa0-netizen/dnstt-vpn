import 'package:flutter/material.dart';
import '../providers/vpn_provider.dart';

class ConnectButton extends StatelessWidget {
  final VpnStatus status;
  final String stage;
  final VoidCallback onTap;

  const ConnectButton({
    super.key,
    required this.status,
    this.stage = '',
    required this.onTap,
  });

  @override
  Widget build(BuildContext context) {
    final isConnected = status == VpnStatus.connected;
    final isConnecting = status == VpnStatus.connecting ||
        status == VpnStatus.disconnecting;

    Color color;
    String label;
    IconData icon;

    if (isConnected) {
      color = const Color(0xFF00C853);
      label = 'CONNECTED';
      icon = Icons.shield;
    } else if (isConnecting) {
      color = Colors.orangeAccent;
      label = stage.isNotEmpty ? stage : 'CONNECTING...';
      icon = Icons.sync;
    } else {
      color = const Color(0xFF3A3F47);
      label = 'CONNECT';
      icon = Icons.power_settings_new;
    }

    return GestureDetector(
      onTap: isConnecting && status != VpnStatus.disconnecting ? null : onTap,
      child: AnimatedContainer(
        duration: const Duration(milliseconds: 300),
        width: 200,
        height: 200,
        decoration: BoxDecoration(
          shape: BoxShape.circle,
          color: color.withOpacity(0.15),
          border: Border.all(color: color, width: 4),
          boxShadow: isConnected
              ? [BoxShadow(color: color.withOpacity(0.4), blurRadius: 30, spreadRadius: 4)]
              : null,
        ),
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            if (isConnecting)
              const SizedBox(
                width: 36,
                height: 36,
                child: CircularProgressIndicator(strokeWidth: 3, color: Colors.orangeAccent),
              )
            else
              Icon(icon, size: 48, color: color),
            const SizedBox(height: 10),
            Padding(
              padding: const EdgeInsets.symmetric(horizontal: 12),
              child: Text(
                label,
                textAlign: TextAlign.center,
                style: TextStyle(
                  color: color,
                  fontWeight: FontWeight.w700,
                  fontSize: stage.isNotEmpty && isConnecting ? 12 : 14,
                  letterSpacing: 0.8,
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }
}
