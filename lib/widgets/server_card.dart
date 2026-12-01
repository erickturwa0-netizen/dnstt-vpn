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
    final subtitle=server.isLocked
      ? (server.isExpired?'Locked config • Expired':server.expiresAt==null?'Locked config':'Locked config • Expires '+server.expiresAt!.toLocal().toString().substring(0,16))
      : server.isVless
        ? server.vlessHost+':'+server.vlessPort.toString()+' • VLESS WS + TLS'
        : server.domain+' • '+server.nameserver;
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
              Container(width:42,height:42,decoration:BoxDecoration(color:const Color(0xFF1B3324),borderRadius:BorderRadius.circular(13)),child:Center(child:Text(server.country.toUpperCase().length>=2?server.country.toUpperCase().substring(0,2):server.country.toUpperCase(),style:const TextStyle(color:Color(0xFF25D366),fontSize:11,fontWeight:FontWeight.w900)))),
              const SizedBox(width:12),
              Expanded(child:Column(crossAxisAlignment:CrossAxisAlignment.start,children:[
                Row(children:[
                  Flexible(child:Text(server.name,overflow:TextOverflow.ellipsis,style:TextStyle(color:Colors.white,fontSize:13,fontWeight:selected?FontWeight.w800:FontWeight.w600))),
                  if(server.isLocked) const Padding(padding:EdgeInsets.only(left:5),child:Icon(Icons.lock_outline,size:13,color:Color(0xFFFFC66D))),
                  if(server.isExpired) const Padding(padding:EdgeInsets.only(left:5),child:Icon(Icons.timer_off,size:13,color:Color(0xFFFF7272))),
                ]),
                const SizedBox(height:4),
                Text(subtitle,maxLines:1,overflow:TextOverflow.ellipsis,style:const TextStyle(color:Color(0xFF91A69A),fontSize:10)),
              ])),
              const SizedBox(width:8),
              trailing??(selected?const Icon(Icons.check_circle_rounded,color:Color(0xFF25D366),size:20):const Icon(Icons.chevron_right,color:Color(0xFF718579))),
            ]),
          ),
        ),
      ),
    );
  }
}
