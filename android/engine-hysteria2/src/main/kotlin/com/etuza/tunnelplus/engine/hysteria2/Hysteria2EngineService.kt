package com.etuza.tunnelplus.engine.hysteria2
import android.app.Service
import android.content.Intent
import android.os.IBinder
import android.util.Log
import com.etuza.engine.api.IEtuzaCoreEngine
import mobile.Mobile
import org.json.JSONArray
import org.json.JSONObject
class Hysteria2EngineService: Service() {
 companion object { private const val TAG="ETUZA-hysteria2"; private const val PORT=10880 }
 @Volatile private var lastError=""
 private fun invoke(method:String,payload:JSONObject=JSONObject()):JSONObject {
  val req=JSONObject().put("apiVersion",3).put("method",method).put("payload",payload)
  val res=JSONObject(Mobile.invoke(req.toString()))
  if(!res.optBoolean("success")) throw IllegalStateException(res.optString("error").ifBlank{"Core operation failed"})
  return res
 }
 private fun prepare(raw:String):String {
  require(raw.isNotBlank() && raw.toByteArray(Charsets.UTF_8).size<=12*1024*1024){"Configuration is empty or too large"}
  val root=JSONObject(raw); val outs=root.optJSONArray("outbounds")
  require(outs!=null && outs.length()>0){"At least one outbound is required"}
  val valid=(0 until outs.length()).any { i ->
   val o=outs.optJSONObject(i) ?: return@any false
   val s=o.optJSONObject("settings"); val t=o.optJSONObject("streamSettings")
   o.optString("protocol")=="hysteria" && s != null && s.optInt("version",-1)==2 &&
   s.optString("address").isNotBlank() && s.optInt("port",0) in 1..65535 &&
   t != null && t.optString("network")=="hysteria" && t.optJSONObject("hysteriaSettings")?.optInt("version",-1)==2
  }
  require(valid){"Valid Hysteria 2 outbound (protocol=hysteria, version=2) is required"}
  val ins=root.optJSONArray("inbounds") ?: JSONArray()
  val has=(0 until ins.length()).any { i -> val v=ins.optJSONObject(i) ?: return@any false
   v.optString("protocol")=="socks" && v.optString("listen","127.0.0.1")=="127.0.0.1" && v.optInt("port",-1)==PORT
  }
  if(!has) ins.put(JSONObject().put("tag","etuza-local-socks").put("listen","127.0.0.1").put("port",PORT).put("protocol","socks").put("settings",JSONObject().put("auth","noauth").put("udp",false)))
  root.put("inbounds",ins); return root.toString()
 }
 private fun startCore(raw:String):Boolean=try {
  try{invoke("stopXray")}catch(_:Exception){}
  invoke("runXray",JSONObject().put("xrayJson",prepare(raw))); lastError=""; true
 }catch(e:Exception){lastError=e.message?:e.javaClass.simpleName;Log.e(TAG,lastError,e);false}
 private fun running():Boolean=try{invoke("getXrayState").optJSONObject("data")?.optBoolean("running")==true}catch(_:Exception){false}
 private val binder=object:IEtuzaCoreEngine.Stub(){
  override fun getEngineId():String="hysteria2"
  override fun start(configJson:String):Boolean=startCore(configJson)
  override fun stop(){try{invoke("stopXray");lastError=""}catch(e:Exception){lastError=e.message?:e.javaClass.simpleName}}
  override fun isRunning():Boolean=running()
  override fun getLocalSocksPort():Int=if(running())PORT else 0
  override fun getLastError():String=lastError
 }
 override fun onBind(intent:Intent?):IBinder=binder
 override fun onUnbind(intent:Intent?):Boolean{try{invoke("stopXray")}catch(_:Exception){};return false}
 override fun onDestroy(){try{invoke("stopXray")}catch(_:Exception){};super.onDestroy()}
}