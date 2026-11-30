import 'package:flutter/material.dart';

class StatsBar extends StatelessWidget {
  final String ip;
  final double download;
  final double upload;
  final int ping;
  final Duration duration;
  final bool connected;
  final int downloadTotalBytes;
  final int uploadTotalBytes;

  const StatsBar({
    super.key,
    required this.ip,
    required this.download,
    required this.upload,
    required this.ping,
    required this.duration,
    required this.connected,
    required this.downloadTotalBytes,
    required this.uploadTotalBytes,
  });

  String _fmtSpeed(double mbps) {
    if (mbps < 0.1) return '0 KB/s';
    if (mbps < 1) return '${(mbps * 1024).toStringAsFixed(0)} KB/s';
    return '${mbps.toStringAsFixed(1)} MB/s';
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '$bytes B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String _fmtDuration(Duration d) {
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '$h:$m:$s';
  }

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 12),
      decoration: BoxDecoration(
        color: const Color(0xFF161B22),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _item(Icons.public, 'IP', connected ? ip : '—'),
          _item(Icons.download_rounded, '↓ ${_fmtBytes(downloadTotalBytes)}', _fmtSpeed(download)),
          _item(Icons.upload_rounded, '↑ ${_fmtBytes(uploadTotalBytes)}', _fmtSpeed(upload)),
          _item(Icons.timer_outlined, 'Time', connected ? _fmtDuration(duration) : '00:00:00'),
        ],
      ),
    );
  }

  Widget _item(IconData icon, String label, String value) {
    return Column(
      mainAxisSize: MainAxisSize.min,
      children: [
        Icon(icon, size: 18, color: Colors.white54),
        const SizedBox(height: 4),
        Text(value, style: const TextStyle(fontWeight: FontWeight.w600, fontSize: 13)),
        Text(label, style: const TextStyle(fontSize: 10, color: Colors.white38)),
      ],
    );
  }
}
