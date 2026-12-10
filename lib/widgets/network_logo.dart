import 'dart:async';

import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

/// Shows the currently registered cellular carrier when Android can identify
/// the active network. Falls back to the server's supplied logo or a neutral
/// network icon when the device is on Wi-Fi or the carrier is unavailable.
class NetworkLogo extends StatefulWidget {
  final String? fallbackUrl;
  final String? fallbackLabel;
  final double size;
  final IconData fallbackIcon;

  const NetworkLogo({
    super.key,
    this.fallbackUrl,
    this.fallbackLabel,
    this.size = 48,
    this.fallbackIcon = Icons.network_cell,
  });

  @override
  State<NetworkLogo> createState() => _NetworkLogoState();
}

class _NetworkLogoState extends State<NetworkLogo> {
  static const MethodChannel _channel = MethodChannel('com.dnstt.vpn/engine');
  Timer? _timer;
  String _operator = '';
  String? _carrierLogo;

  static const Map<String, String> _domains = {
    'vodacom': 'vodacom.co.tz',
    'vodafone': 'vodafone.com',
    'airtel': 'airtel.com',
    'halotel': 'halotel.co.tz',
    'tigo': 'yas.co.tz',
    'yas': 'yas.co.tz',
    'ttcl': 'ttcl.co.tz',
    'mtn': 'mtn.com',
    'orange': 'orange.com',
    'safaricom': 'safaricom.co.ke',
    'telkom': 'telkom.co.ke',
    'zain': 'zain.com',
    'stc': 'stc.com.sa',
    'ooredoo': 'ooredoo.com',
    'etisalat': 'etisalat.ae',
    'e&': 'eand.com',
    'du': 'du.ae',
    'jio': 'jio.com',
    'reliance': 'jio.com',
    'telefonica': 'telefonica.com',
    'movistar': 'movistar.com',
    'claro': 'claro.com',
    'tim': 'tim.com.br',
    'turkcell': 'turkcell.com.tr',
    't-mobile': 't-mobile.com',
    'tmobile': 't-mobile.com',
    'at&t': 'att.com',
    'verizon': 'verizon.com',
    'rogers': 'rogers.com',
    'bell': 'bell.ca',
    'telus': 'telus.com',
    'ee': 'ee.co.uk',
    'o2': 'o2.co.uk',
    'three': 'three.co.uk',
    'lycamobile': 'lycamobile.com',
    'jazz': 'jazz.com.pk',
    'ufone': 'ufone.com',
    'dialog': 'dialog.lk',
  };

  @override
  void initState() {
    super.initState();
    _refreshOperator();
    _timer = Timer.periodic(const Duration(seconds: 10), (_) => _refreshOperator());
  }

  @override
  void didUpdateWidget(covariant NetworkLogo oldWidget) {
    super.didUpdateWidget(oldWidget);
    if (oldWidget.fallbackUrl != widget.fallbackUrl ||
        oldWidget.fallbackLabel != widget.fallbackLabel) {
      setState(() {});
    }
  }

  Future<void> _refreshOperator() async {
    try {
      final value = (await _channel.invokeMethod<String>('getNetworkOperatorName') ?? '').trim();
      if (!mounted || value == _operator) return;
      final normalized = value.toLowerCase();
      String? domain;
      for (final entry in _domains.entries) {
        if (normalized.contains(entry.key)) {
          domain = entry.value;
          break;
        }
      }
      setState(() {
        _operator = value;
        _carrierLogo = domain == null ? null : 'https://logos.hunter.io/${domain}p';
      });
    } catch (_) {
      // Keep the safe fallback if Android does not expose carrier information.
    }
  }

  @override
  void dispose() {
    _timer?.cancel();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final profileLabel = (widget.fallbackLabel ?? '').trim().toLowerCase();
    String? profileDomain;
    for (final entry in _domains.entries) {
      if (profileLabel.contains(entry.key)) {
        profileDomain = entry.value;
        break;
      }
    }
    final inferredLogo = profileDomain == null ? null : 'https://logos.hunter.io/${profileDomain}p';
    final logo = _carrierLogo ?? widget.fallbackUrl ?? inferredLogo;
    final label = _operator.isNotEmpty
        ? _operator
        : (widget.fallbackLabel ?? '').trim();
    return Container(
      width: widget.size,
      height: widget.size,
      clipBehavior: Clip.antiAlias,
      decoration: BoxDecoration(
        color: const Color(0xFF21262D),
        borderRadius: BorderRadius.circular(widget.size * .24),
      ),
      child: logo != null && logo.isNotEmpty
          ? Image.network(
              logo,
              fit: BoxFit.contain,
              errorBuilder: (_, __, ___) => _fallback(label),
            )
          : _fallback(label),
    );
  }

  Widget _fallback(String label) {
    if (_operator.isNotEmpty) {
      return Center(
        child: Text(
          _operator.characters.take(2).toString().toUpperCase(),
          style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white70),
        ),
      );
    }
    if ((widget.fallbackUrl == null && label.isEmpty) || label.toUpperCase() == 'XX') {
      return Icon(widget.fallbackIcon, color: Colors.white70, size: widget.size * .48);
    }
    return Center(
      child: Text(
        label.characters.take(2).toString().toUpperCase(),
        style: const TextStyle(fontSize: 11, fontWeight: FontWeight.bold, color: Colors.white70),
      ),
    );
  }
}
