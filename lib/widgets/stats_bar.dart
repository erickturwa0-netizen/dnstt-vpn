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
    super.key, required this.ip, required this.download, required this.upload,
    required this.ping, required this.duration, required this.connected,
    required this.downloadTotalBytes, required this.uploadTotalBytes,
  });

  ({String number, String unit}) _speedParts(double mbps) {
    if (mbps < 0.1) return (number: '0', unit: 'KB/s');
    if (mbps < 1) return (number: (mbps * 1024).toStringAsFixed(0), unit: 'KB/s');
    return (number: mbps.toStringAsFixed(1), unit: 'MB/s');
  }
  String _fmtBytes(int bytes) {
    if (bytes < 1024) return '${bytes} B';
    if (bytes < 1024 * 1024) return '${(bytes / 1024).toStringAsFixed(1)} KB';
    if (bytes < 1024 * 1024 * 1024) return '${(bytes / (1024 * 1024)).toStringAsFixed(1)} MB';
    return '${(bytes / (1024 * 1024 * 1024)).toStringAsFixed(2)} GB';
  }
  String _fmtDuration(Duration d) {
    final h=d.inHours.toString().padLeft(2,'0');
    final m=(d.inMinutes%60).toString().padLeft(2,'0');
    final s=(d.inSeconds%60).toString().padLeft(2,'0');
    return '$h:$m:$s';
  }
  @override
  Widget build(BuildContext context) {
    final down=_speedParts(download), up=_speedParts(upload);
    return Container(
      padding: const EdgeInsets.symmetric(vertical: 13, horizontal: 5),
      decoration: BoxDecoration(
        color: const Color(0xFF0B130E),
        borderRadius: BorderRadius.circular(15),
        border: Border.all(color: const Color(0xFF26372D)),
      ),
      child: Row(children: [
        _item(Icons.public_rounded,'IP',connected?ip:'—'),
        _speedItem(Icons.south_rounded,'DOWN',_fmtBytes(downloadTotalBytes),down.number,down.unit),
        _speedItem(Icons.north_rounded,'UP',_fmtBytes(uploadTotalBytes),up.number,up.unit),
        _item(Icons.timer_outlined,'TIME',connected?_fmtDuration(duration):'00:00:00'),
      ]),
    );
  }
  Widget _speedItem(IconData icon,String label,String total,String number,String unit)=>Expanded(child:Column(mainAxisSize:MainAxisSize.min,children:[
    Icon(icon,size:16,color:const Color(0xFF25D366)),
    const SizedBox(height:5),
    FittedBox(fit:BoxFit.scaleDown,child:Text('$number $unit',style:const TextStyle(color:Colors.white,fontSize:12,fontWeight:FontWeight.w800))),
    const SizedBox(height:3),
    FittedBox(fit:BoxFit.scaleDown,child:Text(total,style:const TextStyle(color:Color(0xFF91A69A),fontSize:9))),
    const SizedBox(height:2),
    Text(label,style:const TextStyle(color:Color(0xFF91A69A),fontSize:8,letterSpacing:.7)),
  ]));
  Widget _item(IconData icon,String label,String value)=>Expanded(child:Column(mainAxisSize:MainAxisSize.min,children:[
    Icon(icon,size:16,color:const Color(0xFF25D366)),
    const SizedBox(height:5),
    FittedBox(fit:BoxFit.scaleDown,child:Text(value,style:const TextStyle(color:Colors.white,fontSize:11,fontWeight:FontWeight.w800))),
    const SizedBox(height:8),
    Text(label,style:const TextStyle(color:Color(0xFF91A69A),fontSize:8,letterSpacing:.7)),
  ]));
}
