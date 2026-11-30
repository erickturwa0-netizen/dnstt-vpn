import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../providers/vpn_provider.dart';

class ConnectButton extends StatefulWidget {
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
  State<ConnectButton> createState() => _ConnectButtonState();
}

class _ConnectButtonState extends State<ConnectButton>
    with SingleTickerProviderStateMixin {
  late final AnimationController _lights;

  @override
  void initState() {
    super.initState();
    _lights = AnimationController(
      vsync: this,
      duration: const Duration(milliseconds: 115),
    );
    _syncLights();
  }

  @override
  void didUpdateWidget(covariant ConnectButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status) _syncLights();
  }

  void _syncLights() {
    if (widget.status == VpnStatus.connected) {
      _lights.repeat(reverse: true);
    } else {
      _lights.stop();
      _lights.value = 0;
    }
  }

  @override
  void dispose() {
    _lights.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final isConnected = widget.status == VpnStatus.connected;
    final isConnecting = widget.status == VpnStatus.connecting ||
        widget.status == VpnStatus.disconnecting;
    final label = isConnected
        ? 'CONNECTED'
        : isConnecting
            ? (widget.stage.isNotEmpty ? widget.stage : 'CONNECTING...')
            : 'CONNECT';

    return GestureDetector(
      onTap: isConnecting && widget.status != VpnStatus.disconnecting
          ? null
          : widget.onTap,
      child: AnimatedBuilder(
        animation: _lights,
        builder: (context, child) {
          final blue = _lights.value < 0.5;
          final light = blue ? const Color(0xFF168BFF) : const Color(0xFFFF2638);
          final border = isConnected
              ? light
              : isConnecting
                  ? Colors.orangeAccent
                  : const Color(0xFF64748B);
          return AnimatedContainer(
            duration: const Duration(milliseconds: 120),
            width: 232,
            height: 232,
            padding: const EdgeInsets.all(9),
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              color: border.withOpacity(0.09),
              border: Border.all(color: border, width: isConnected ? 5 : 3),
              boxShadow: isConnected
                  ? [
                      BoxShadow(color: light.withOpacity(0.85), blurRadius: 25, spreadRadius: 3),
                      BoxShadow(color: (blue ? Colors.redAccent : Colors.blueAccent).withOpacity(0.55), blurRadius: 34, spreadRadius: 1),
                    ]
                  : null,
            ),
            child: child,
          );
        },
        child: Column(
          mainAxisAlignment: MainAxisAlignment.center,
          children: [
            SizedBox(
              width: 164,
              height: 164,
              child: SvgPicture.asset(
                'assets/etuza_tunnel_plus.svg',
                fit: BoxFit.contain,
              ),
            ),
            const SizedBox(height: 3),
            if (isConnecting)
              const SizedBox(
                width: 18,
                height: 18,
                child: CircularProgressIndicator(strokeWidth: 2, color: Colors.orangeAccent),
              ),
            Text(
              label,
              maxLines: 1,
              textAlign: TextAlign.center,
              style: TextStyle(
                color: isConnected ? const Color(0xFF48E6FF) : isConnecting ? Colors.orangeAccent : Colors.white,
                fontWeight: FontWeight.w900,
                fontSize: widget.stage.isNotEmpty && isConnecting ? 10 : 13,
                letterSpacing: 1.2,
                shadows: isConnected
                    ? [Shadow(color: const Color(0xFF168BFF).withOpacity(0.9), blurRadius: 10)]
                    : null,
              ),
            ),
          ],
        ),
      ),
    );
  }
}