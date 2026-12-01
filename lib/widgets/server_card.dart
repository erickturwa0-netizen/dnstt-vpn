import 'package:flutter/material.dart';
import '../models/server.dart';

class ServerCard extends StatelessWidget {
  final Server server;
  final bool selected;
  final VoidCallback onTap;
  final Widget? trailing;
  const ServerCard({super.key,required this.server,required this.selected,required this.onTap,this.trailing});

  @override
  Widget build(BuildContext context) {
    return Container(
      margin: const EdgeInsets.only(bottom:8),
      decoration: BoxDecoration(
        color:selected?const Color(0xFF172B1E):const Color(0xFF111B16),
        borderRadius:BorderRadius.circular(15),
        border:Border.all(color:selected?const Color(0xFF25D366).withOpacity(.75):const Color(0xFF26372D),width:selected?1.4:1),
      ),
      child: Material(
        color:Colors.transparent,
        child: InkWell(
          borderRadius:BorderRadius.circular(15),
          onTap:onTap,
          child: Padding(
            padding:const EdgeInsets.symmetric(horizontal:12,vertical:12),
            child:Row(children:[
              Expanded(child: Text(server.name, maxLines: 1, overflow: TextOverflow.ellipsis, style: TextStyle(color: Colors.white, fontSize: 13, fontWeight: selected ? FontWeight.w800 : FontWeight.w600))),
              const SizedBox(width:8),
              trailing??(selected?const Icon(Icons.check_circle_rounded,color:Color(0xFF25D366),size:20):const Icon(Icons.chevron_right,color:Color(0xFF718579))),
            ]),
          ),
        ),
      ),
    );
  }
}
