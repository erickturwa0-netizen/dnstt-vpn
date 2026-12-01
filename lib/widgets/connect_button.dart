import 'package:flutter/material.dart';
import 'package:flutter_svg/flutter_svg.dart';
import '../providers/vpn_provider.dart';

class ConnectButton extends StatefulWidget {
  final VpnStatus status;
  final String stage;
  final VoidCallback onTap;
  const ConnectButton({super.key, required this.status, this.stage = '', required this.onTap});
  @override
  State<ConnectButton> createState() => _ConnectButtonState();
}
class _ConnectButtonState extends State<ConnectButton> with SingleTickerProviderStateMixin {
  late final AnimationController _pulse;
  @override
  void initState() {
    super.initState();
    _pulse = AnimationController(vsync: this, duration: const Duration(milliseconds: 1400), lowerBound: .94, upperBound: 1)..value = 1;
    _sync();
  }
  @override
  void didUpdateWidget(covariant ConnectButton oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.status != widget.status) _sync();
  }
  void _sync() {
    if (widget.status == VpnStatus.connected || widget.status == VpnStatus.connecting) {
      _pulse.repeat(reverse: true);
    } else {
      _pulse.stop();
      _pulse.value = 1;
    }
  }
  @override
  void dispose() { _pulse.dispose(); super.dispose(); }
  @override
  Widget build(BuildContext context) {
    final connected = widget.status == VpnStatus.connected;
    final connecting = widget.status == VpnStatus.connecting || widget.status == VpnStatus.disconnecting;
    final label = connected ? 'CONNECTED' : connecting ? (widget.stage.isNotEmpty ? widget.stage : 'CONNECTING…') : 'CONNECT';
    final accent = connected ? const Color(0xFF25D366) : connecting ? const Color(0xFFFFC66D) : const Color(0xFF6F9A7D);
    return GestureDetector(
      onTap: connecting && widget.status != VpnStatus.disconnecting ? null : widget.onTap,
      child: ScaleTransition(
        scale: _pulse,
        child: Container(
          width: 190, height: 190,
          padding: const EdgeInsets.all(8),
          decoration: BoxDecoration(
            shape: BoxShape.circle,
            color: accent.withOpacity(.07),
            border: Border.all(color: accent.withOpacity(.85), width: 2),
            boxShadow: [BoxShadow(color: accent.withOpacity(connected ? .32 : .12), blurRadius: 28, spreadRadius: 3)],
          ),
          child: Container(
            decoration: BoxDecoration(
              shape: BoxShape.circle,
              gradient: const LinearGradient(begin: Alignment.topLeft, end: Alignment.bottomRight, colors: [Color(0xFF1B3324), Color(0xFF0B120D)]),
              border: Border.all(color: accent.withOpacity(.25)),
            ),
            child: Column(mainAxisAlignment: MainAxisAlignment.center, children: [
              SizedBox(width: 112, height: 112, child: SvgPicture.asset('assets/etuza_tunnel_plus.svg', fit: BoxFit.contain)),
              const SizedBox(height: 2),
              if (connecting) const SizedBox(width: 15, height: 15, child: CircularProgressIndicator(strokeWidth: 2, color: Color(0xFFFFC66D))),
              Text(label, maxLines: 1, textAlign: TextAlign.center, style: TextStyle(color: accent, fontWeight: FontWeight.w900, fontSize: widget.stage.isNotEmpty && connecting ? 9 : 12, letterSpacing: 1.2)),
            ]),
          ),
        ),
      ),
    );
  }
}
