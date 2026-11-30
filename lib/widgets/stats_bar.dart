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

  ({String number, String unit}) _speedParts(double mbps) {
    if (mbps < 0.1) return (number: '0', unit: 'KB/s');
    if (mbps < 1) return (number: (mbps * 1024).toStringAsFixed(0), unit: 'KB/s');
    return (number: mbps.toStringAsFixed(1), unit: 'MB/s');
  }

  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '\${bytes} B';
    if (bytes < 1024 * 1024) return '\${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '\${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '\${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }

  String _fmtDuration(Duration d) {
    final h = d.inHours.toString().padLeft(2, '0');
    final m = (d.inMinutes % 60).toString().padLeft(2, '0');
    final s = (d.inSeconds % 60).toString().padLeft(2, '0');
    return '\$h:\$m:\$s';
  }

  @override
  Widget build(BuildContext context) {
    final down = _speedParts(download);
    final up = _speedParts(upload);
    return Container(
      margin: const EdgeInsets.symmetric(horizontal: 16, vertical: 8),
      padding: const EdgeInsets.symmetric(horizontal: 10, vertical: 14),
      decoration: BoxDecoration(
        color: const Color(0xFF161B22),
        borderRadius: BorderRadius.circular(16),
      ),
      child: Row(
        mainAxisAlignment: MainAxisAlignment.spaceAround,
        children: [
          _item(Icons.public, 'IP', connected ? ip : '—'),
          _speedItem(Icons.download_rounded, '↓ \${_fmtBytes(downloadTotalBytes)}', down.number, down.unit),
          _speedItem(Icons.upload_rounded, '↑ \${_fmtBytes(uploadTotalBytes)}', up.number, up.unit),
          _item(Icons.timer_outlined, 'Time', connected ? _fmtDuration(duration) : '00:00:00'),
        ],
      ),
    );
  }

  Widget _speedItem(IconData icon, String label, String number, String unit) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: Colors.white70),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Row(
              mainAxisSize: MainAxisSize.min,
              crossAxisAlignment: CrossAxisAlignment.baseline,
              textBaseline: TextBaseline.alphabetic,
              children: [
                Text(number, style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w800,
                  fontSize: 19, height: 1,
                )),
                const SizedBox(width: 3),
                Text(unit, style: const TextStyle(
                  color: Colors.white, fontWeight: FontWeight.w600, fontSize: 10,
                )),
              ],
            ),
          ),
          const SizedBox(height: 5),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(label, style: const TextStyle(fontSize: 9, color: Colors.white60)),
          ),
        ],
      ),
    );
  }

  Widget _item(IconData icon, String label, String value) {
    return Expanded(
      child: Column(
        mainAxisSize: MainAxisSize.min,
        children: [
          Icon(icon, size: 18, color: Colors.white70),
          const SizedBox(height: 6),
          FittedBox(
            fit: BoxFit.scaleDown,
            child: Text(value, style: const TextStyle(
              color: Colors.white, fontWeight: FontWeight.w700, fontSize: 14,
            )),
          ),
          const SizedBox(height: 5),
          Text(label, style: const TextStyle(fontSize: 9, color: Colors.white60)),
        ],
      ),
    );
  }
}
