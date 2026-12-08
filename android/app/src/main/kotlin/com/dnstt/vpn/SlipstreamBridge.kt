package com.dnstt.vpn
import android.content.Context
import android.util.Log
import java.io.BufferedReader
import java.io.File
import java.io.InputStreamReader
import java.net.ServerSocket
class SlipstreamBridge(context: Context, private val onOutput: (String) -> Unit = {}) {
 companion object {
  private const val TAG = "EtuzaSlipstream"
  fun binaryAvailable(context: Context): Boolean = File(context.applicationInfo.nativeLibraryDir,"libslipstream_client.so").isFile
 }
 private val binary=File(context.applicationInfo.nativeLibraryDir,"libslipstream_client.so")
 private var process:Process?=null
 private var outputThread:Thread?=null
 var lastError:String?=null; private set
 fun startClient(domain:String,dnsServer:String,port:Int,authoritative:Boolean):Boolean {
  if(!binary.isFile){lastError="Bundled libslipstream_client.so was not found";return false}
  if(process!=null){lastError="Slipstream client is already running";return false}
  if(domain.isBlank()||dnsServer.isBlank()||port !in 1024..65535){lastError="Slipstream domain, resolver and local port are required";return false}
  return try {
   if(!binary.canExecute()) binary.setExecutable(true,false)
   if(!binary.canExecute()) throw IllegalStateException("Slipstream binary is not executable")
   val args=mutableListOf(binary.absolutePath,"--tcp-listen-host","127.0.0.1","--tcp-listen-port",port.toString(),"--domain",domain.trim().trimEnd('.'))
   args.add(if(authoritative)"--authoritative" else "--resolver")
   args.add(if(dnsServer.contains(":"))dnsServer else "$dnsServer:53")
   args.add("--keep-alive-interval");args.add("400")
   val started=ProcessBuilder(args).redirectErrorStream(true).start();process=started
   outputThread=Thread({
    try { BufferedReader(InputStreamReader(started.inputStream)).use { rd -> while(true){val line=rd.readLine()?:break
     if(line.contains("error",true)||line.contains("fatal",true)){lastError=line;Log.w(TAG,line)}else Log.i(TAG,line);onOutput(line)
    } } } catch(e:Exception){if(process===started)onOutput("output monitor stopped: ${e.message}")}
   },"EtuzaSlipstreamOutput").apply{isDaemon=true;start()}
   val deadline=System.currentTimeMillis()+7000L;var ready=false
   while(System.currentTimeMillis()<deadline){
    if(!isRunning()){val code=try{started.exitValue()}catch(_:Exception){-1};throw IllegalStateException(lastError?:"Slipstream exited during startup (code $code)")}
    // Never open a probe socket: that would consume a live QUIC stream.
    ready=try{ServerSocket(port).use{false}}catch(_:Exception){true}
    if(ready)break
    Thread.sleep(150)
   }
   if(!ready)throw IllegalStateException("Slipstream TCP listener did not become ready")
   onOutput("Slipstream process and local TCP listener are ready on 127.0.0.1:$port");true
  }catch(e:Exception){lastError=e.message?:e.javaClass.simpleName;onOutput("Startup failed: $lastError");stopClient();false}
 }
 fun isRunning():Boolean {val p=process?:return false;return try{p.exitValue();false}catch(_:IllegalThreadStateException){true}catch(_:Exception){false}}
 fun stopClient(){
  val p=process;process=null
  try{p?.destroy();if(p!=null){val done=try{p.waitFor(1,java.util.concurrent.TimeUnit.SECONDS)}catch(_:Exception){false};if(!done)p.destroyForcibly()}}
  catch(e:Exception){Log.w(TAG,"Error stopping Slipstream: ${e.message}")}
  outputThread?.interrupt();outputThread=null
 }
}