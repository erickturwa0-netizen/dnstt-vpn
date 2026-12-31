package com.dnstt.vpn
import android.content.ComponentName
import android.content.Context
import android.content.Intent
import android.content.ServiceConnection
import android.os.IBinder
import com.etuza.engine.api.IEtuzaCoreEngine
import java.util.concurrent.CountDownLatch
import java.util.concurrent.TimeUnit
class CoreEngineModuleClient private constructor(private val context:Context,private val connection:ServiceConnection,val remote:IEtuzaCoreEngine){
 fun close(){try{context.unbindService(connection)}catch(_:Exception){}}
 companion object{
  fun bind(context:Context,engineId:String):CoreEngineModuleClient{
   require(engineId=="xray"||engineId=="hysteria2")
   require(EngineModuleClient.isInstalledAndTrusted(context,engineId,1L)){"Signed ETUZA $engineId engine is not installed."}
   val pkg=EngineModuleClient.packageFor(engineId)
   val cls=if(engineId=="xray")"com.etuza.tunnelplus.engine.xray.XrayEngineService" else "com.etuza.tunnelplus.engine.hysteria2.Hysteria2EngineService"
   val latch=CountDownLatch(1);var binder:IEtuzaCoreEngine?=null
   val conn=object:ServiceConnection{
    override fun onServiceConnected(name:ComponentName?,service:IBinder?){binder=IEtuzaCoreEngine.Stub.asInterface(service);latch.countDown()}
    override fun onServiceDisconnected(name:ComponentName?){binder=null}
   }
   check(context.applicationContext.bindService(Intent("com.etuza.tunnelplus.engine.BIND").setComponent(ComponentName(pkg,cls)),conn,Context.BIND_AUTO_CREATE)){"Android refused to bind $engineId engine"}
   if(!latch.await(15,TimeUnit.SECONDS)||binder==null){try{context.applicationContext.unbindService(conn)}catch(_:Exception){};throw IllegalStateException("Timed out binding $engineId engine")}
   check(binder!!.getEngineId()==engineId){"Engine identity mismatch"}
   return CoreEngineModuleClient(context.applicationContext,conn,binder!!)
  }
 }
}
